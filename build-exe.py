# -*- coding: utf-8 -*-
"""
一键打包: 把 launcher.py + core.ps1 + menu.ps1 + 使用说明.txt + 图标
打成一个单文件绿色 exe。

用法
----
    python build-exe.py              只出一份 (日常用)
    python build-exe.py --release    额外再出一份带版本号的 (要往 GitHub 发的时候)

前置条件
--------
    Python 3.9 以上, 打包依赖见仓库根目录 requirements.txt:
        python -m pip install -r requirements.txt
    2026-11-09 起独立控制面板窗口需要 pywebview + pythonnet(+clr_loader);
    这三个只进构建机、只影响 exe, 最终用户不用装 Python 也不用装任何包。

产物
----
    桌面壁纸.exe          固定名字, 日常就用这一份。
                          「开机自动换壁纸」和桌面快捷方式都指向这个名字,
                          以后升级直接同名覆盖, 链接不会断。

    桌面壁纸-vX.Y.Z.exe    只有加 --release 时才生成。名字带版本号,
                             是往 GitHub Release 上传用的那一份。
                             (平时不生成, 免得目录里摆两个看不出该点哪个。)

    --release 还会打一个发给客户的 zip (名字纯 ASCII, GitHub 不会因为中文
    把文件名剥掉), 里面就两样: 桌面壁纸.exe + 使用说明.txt。
    客户下载下来解压, 双击 exe 就能用 —— 不用挑, 不用装, 不用管别的。
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
# 2026-10-12 产品改名: 「微软壁纸助手」->「壁纸助手」(去商标前缀)。
# InternalName/zip 的 ASCII 名(MSWallpaperAssistant)与仓库名不动 —— 那是对外的稳定标识。
APP_NAME = '壁纸助手'
# 【2026-10-25 文件名更正】exe 文件名跟着**显示名**走, 叫 桌面壁纸.exe ——
# 和快捷方式名(桌面壁纸.lnk)、另外三款程序(LIVE直播源.exe / 热点新闻.exe)同一口径。
# APP_NAME 继续只管**数据目录**(%LOCALAPPDATA%\壁纸助手)和随包 .ico 的文件名:
# 那两处改名要把老用户的 config/state/图片索引一起搬家, 收益不值那个风险。
# 老文件名(壁纸助手.exe / 微软壁纸助手.exe)在 core.ps1 里照样是"固定名", 原地覆盖升级保持原名。
EXE_STEM = '桌面壁纸'
# 2026-10-27：仓库地址收成一处常量，CI 也读这里比对（以前写死在模板里，
# 四款的 exe 注释地址各写各的，主源 / 镜像分不清）。
# 【2026-11-25 红线第 36 条】只发 GitHub，APP_REPO 写主源 GitHub 地址。
APP_COMPANY = 'HaiFeng (kele551)'
APP_REPO = 'github.com/kele551/ms-wallpaper-assistant'
PAYLOAD_FILES = ['core.ps1', 'menu.ps1', '使用说明.txt', '壁纸助手.ico']
ICON = '壁纸助手.ico'


def read_version():
    """版本号以 launcher.py 里的 VERSION 为唯一来源, 免得三处各写各的。"""
    src = os.path.join(HERE, 'launcher.py')
    with open(src, 'r', encoding='utf-8') as f:
        m = re.search(r"^VERSION\s*=\s*['\"]([^'\"]+)['\"]", f.read(), re.M)
    if not m:
        raise SystemExit('launcher.py 里找不到 VERSION, 没法确定版本号')
    return m.group(1)


def make_version_file(path, version):
    """给 exe 写一份 Windows 版本资源: 右键 - 属性 - 详细信息里能看到版本号。

    语言 0804 = 简体中文, 代码页 1200 = Unicode。
    """
    parts = [int(x) for x in re.findall(r'\d+', version)]
    while len(parts) < 4:
        parts.append(0)
    vtuple = '({})'.format(', '.join(str(p) for p in parts[:4]))
    text = """# UTF-8
VSVersionInfo(
  ffi=FixedFileInfo(
    filevers={vt}, prodvers={vt},
    mask=0x3f, flags=0x0, OS=0x40004, fileType=0x1, subtype=0x0, date=(0, 0)
  ),
  kids=[
    StringFileInfo([
      StringTable(
        '080404b0',
        [
          StringStruct('CompanyName', '{company}'),
          StringStruct('FileDescription', '桌面壁纸 - 必应每日一图 + Windows 聚焦'),
          StringStruct('FileVersion', '{v}'),
          StringStruct('InternalName', 'MSWallpaperAssistant'),
          StringStruct('LegalCopyright', 'Copyright (C) 2026 HaiFeng (kele551)'),
          StringStruct('OriginalFilename', '桌面壁纸.exe'),
          StringStruct('ProductName', '桌面壁纸'),
          StringStruct('ProductVersion', '{v}'),
          StringStruct('Comments', '{repo}')
        ]
      )
    ]),
    VarFileInfo([VarStruct('Translation', [2052, 1200])])
  ]
)
""".format(vt=vtuple, v=version, company=APP_COMPANY, repo=APP_REPO)
    with open(path, 'w', encoding='utf-8') as f:
        f.write(text)


def main():
    # 2026-11-09: 独立窗口的后端依赖必须先装在构建机上。少了它 PyInstaller 照样能打包成功,
    # 但打出来的 exe 缺 WebView2 后端 -> 双击时会静默回退浏览器。这里先卡住, 不留暗坑。
    import importlib.util
    _lack = [m for m in ('webview', 'pythonnet', 'clr_loader')
             if importlib.util.find_spec(m) is None]
    if _lack:
        print('缺打包依赖: ' + ', '.join(_lack))
        print('先装一次: python -m pip install -r requirements.txt')
        return 1

    # 2026-10-16: _ed25519.py 也要进包 —— 它是 launcher.py --verify-update 的验签实现
    # (纯 Python、零第三方依赖)。不在 PAYLOAD_FILES 里(它不释放到数据目录), 但要跟 launcher.py
    # 一起拷进临时目录, PyInstaller 才会把它打进 exe, 否则 --verify-update 会报"验签模块缺失"。
    missing = [f for f in PAYLOAD_FILES + ['launcher.py', '_ed25519.py', 'panel_gui.py', '错误上报.py']
               if not os.path.isfile(os.path.join(HERE, f))]
    if missing:
        print('缺文件, 没法打包: ' + ', '.join(missing))
        return 1

    version = read_version()
    print('版本号: ' + version)

    # 2026-09-22 踩过的坑: .ps1 少一个 UTF-8 BOM, PowerShell 5.1 就按 ANSI 读,
    # 中文全乱、直接 ParserError —— 打出来的 exe 双击"一闪就退", 现场很难定位。
    # 所以在打包前先卡一道, 缺 BOM 直接不给打。
    bad_bom = []
    for f in PAYLOAD_FILES:
        if not f.lower().endswith('.ps1'):
            continue
        with open(os.path.join(HERE, f), 'rb') as fp:
            head = fp.read(3)
        if head != b'\xef\xbb\xbf':
            bad_bom.append(f)
    if bad_bom:
        print('这几个 .ps1 缺 UTF-8 BOM (PS 5.1 会把中文读成乱码并解析失败): ' + ', '.join(bad_bom))
        print('补救: 用 UTF8Encoding($true) 重写一遍再打包。')
        return 1

    work = tempfile.mkdtemp(prefix='mwa-build-')
    try:
        payload = os.path.join(work, 'payload')
        os.makedirs(payload, exist_ok=True)
        for f in PAYLOAD_FILES:
            shutil.copy2(os.path.join(HERE, f), os.path.join(payload, f))
        shutil.copy2(os.path.join(HERE, 'launcher.py'), os.path.join(work, 'launcher.py'))
        # 2026-10-16: 验签实现跟着 launcher.py 一起拷进临时目录, PyInstaller 才会打进去
        shutil.copy2(os.path.join(HERE, '_ed25519.py'), os.path.join(work, '_ed25519.py'))
        # 2026-11-09: 独立窗口模块也要进临时目录; launcher.py 里 import panel_gui,
        # PyInstaller 只有在这里找得到它才会把代码收进 exe。
        shutil.copy2(os.path.join(HERE, 'panel_gui.py'), os.path.join(work, 'panel_gui.py'))
        # 2026-12-01: 错误上报模块（launcher.py 里 import 错误上报），同样要进临时目录 + hidden-import
        shutil.copy2(os.path.join(HERE, '错误上报.py'), os.path.join(work, '错误上报.py'))

        vfile = os.path.join(work, 'file_version.txt')
        make_version_file(vfile, version)

        cmd = [
            sys.executable, '-m', 'PyInstaller',
            '--noconfirm', '--onefile', '--windowed',
            '--icon', os.path.join(HERE, ICON),
            '--version-file', vfile,
            '--add-data', 'payload;payload',
            # 2026-11-09: 脚本资源一律放 payload/ —— launcher.py 的 payload_src()
            # 固定读 _MEIPASS/payload。旧版把脚本放 exe 根目录, 数据目录里又缺脚本时,
            # 双击 exe 服务起不来、界面完全没反应(用户报的「双击打不开」就是这么来的)。
            '--hidden-import', 'panel_gui',
            # 2026-12-01: 错误上报（中文模块名），显式编进 PYZ，frozen 下 import 才成功
            '--hidden-import', '错误上报',
            # pywebview / pythonnet / clr_loader 没有官方 PyInstaller hook, 必须显式收集
            # 模块、.NET 程序集与 WebView2 Loader, 否则单文件 exe 里缺 DLL。
            '--collect-all', 'webview',
            '--collect-all', 'pythonnet',
            '--collect-all', 'clr_loader',
            '--name', EXE_STEM,
            '--distpath', os.path.join(work, 'dist'),
            '--workpath', os.path.join(work, 'build'),
            '--specpath', work,
            'launcher.py',
        ]
        print('正在打包, 大概半分钟...')
        r = subprocess.run(cmd, cwd=work)
        if r.returncode != 0:
            print('打包失败。')
            return r.returncode

        out = os.path.join(work, 'dist', EXE_STEM + '.exe')
        if not os.path.isfile(out):
            print('打包完了但没找到产物: ' + out)
            return 1
        # 默认只出固定名这一份 -- 拿到手不用挑, 双击就是它。
        # 带版本号那份只有 --release 时才出, 专供 GitHub Release 上传。
        plain = os.path.join(HERE, EXE_STEM + '.exe')
        shutil.copy2(out, plain)
        outs = [plain]
        if '--release' in sys.argv:
            tagged = os.path.join(HERE, '{}-v{}.exe'.format(EXE_STEM, version))
            shutil.copy2(out, tagged)
            outs.append(tagged)
            # 发给客户的 zip: 解压后双击 exe 就能用, 里面不放任何需要挑的东西
            zp = os.path.join(HERE, 'MSWallpaperAssistant-v{}.zip'.format(version))
            with zipfile.ZipFile(zp, 'w', zipfile.ZIP_DEFLATED) as z:
                z.write(tagged, EXE_STEM + '.exe')          # 包内用固定名, 客户不用挑
                # 2026-12-19: 必须和 exe 一起发。.NET Framework 会把 F 盘这类盘符
                # 当成"网络位置", 不加这个 .config 就拒绝加载 pythonnet 的程序集,
                # 面板原生窗口起不来、退化成开浏览器, 关掉页面后 250MB 的服务还在。
                cfg = os.path.join(HERE, EXE_STEM + '.exe.config')
                if os.path.isfile(cfg):
                    z.write(cfg, EXE_STEM + '.exe.config')
                z.write(os.path.join(HERE, '使用说明.txt'), '使用说明.txt')
            outs.append(zp)
        print('')
        for dst in outs:
            print('好了: ' + dst)
        print('大小: {:.1f} MB'.format(os.path.getsize(outs[0]) / 1024.0 / 1024.0))
        if len(outs) == 1:
            print('(只有一份。要往 GitHub 发的时候跑: python build-exe.py --release)')
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    sys.exit(main())
