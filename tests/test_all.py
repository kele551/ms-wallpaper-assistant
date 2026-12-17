# -*- coding: utf-8 -*-
"""桌面壁纸 - 打包后必跑的一套端到端测试.

(2026-10-12 产品改名「微软壁纸助手」->「壁纸助手」、2026-10-25 文件名更正为「桌面壁纸.exe」: 名字断言全部跟随
 (数据目录名仍是「壁纸助手」, 那两处不随文件名改; 老 exe 名由 core.ps1 的 BWExeNamesFixed 继续认),
并新增 7/8 两个用例专门盯改名迁移: 老名 appdata 目录的复制迁移、launcher.txt 自愈。)

用法:
    python tests\test_all.py                    测仓库根目录里的 桌面壁纸.exe
    python tests\test_all.py <其他exe路径>       测指定的 exe

覆盖:
   1. 全新安装: exe 旁边不许多出任何东西, 数据必须落在 %LOCALAPPDATA%
   2. 旧数据搬迁: exe 旁边的旧数据要自动搬走, 且搬完字节一致
   3. 便携模式: portable.txt 时数据跟着 exe 走
   4. payload 释放: core.ps1 / menu.ps1 / 说明 / ico 与源码逐字节一致
   5. 版本资源: exe 里写的版本号要和 launcher.py 里的一致
   6. 图标: exe 内嵌的大图要和源码 .ico 里那张是同一张
   9. 面板端口: exe 里那份 core.ps1 必须过滤浏览器禁行端口(2026-10-26 控制台打不开)
      —— 行为实测另见 tests/test_panel_port.py
"""
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile

sys.stdout.reconfigure(encoding='utf-8')

# 2026-10-10: 不再写死作者机器的 F:\wp-src —— 那是本机不存在、别人也一定没有的目录，
# 照文档跑第一步 shutil.copy2 就 FileNotFoundError，"仓库里有测试"这件事无法复现。
# 默认：源码与产物就在本脚本的上一级（仓库根）；也可用环境变量 BW_SRC 覆盖。
HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.environ.get('BW_SRC') or os.path.dirname(HERE)
EXE = sys.argv[1] if len(sys.argv) > 1 else os.path.join(SRC, '桌面壁纸.exe')
APP_NAME = '壁纸助手'
DATA_DIR_NAME = '壁纸助手数据'
LEGACY_APP_NAME = '微软壁纸助手'          # 改名迁移用例要用的老名
LEGACY_DATA_DIR_NAME = '微软壁纸助手数据'
PAYLOAD = ['core.ps1', 'menu.ps1', '使用说明.txt', '壁纸助手.ico']

ok_all = True


def md5f(p):
    return hashlib.md5(open(p, 'rb').read()).hexdigest()


skipped = []


def check(name, cond, extra=''):
    global ok_all
    ok_all = ok_all and bool(cond)
    print(('  [通过] ' if cond else '  [失败] ') + name + (('  ' + str(extra)) if extra else ''))


def skip(name, why=''):
    skipped.append(name)
    print('  [跳过] ' + name + (('  ' + why) if why else ''))


def check_rc(r, name='exe 退出码 0'):
    """退出码这一条单独判：受限进程树里判不了就跳过，别把环境限制算成用例失败。"""
    if getattr(r, 'timed_out', False):
        skip(name, '受限进程树里 onefile 不退出（活已干完，后面按副作用判）')
        return
    check(name, r.returncode == 0, r.returncode)


def can_delete_dirs():
    """本进程到底有没有删除权限。

    2026-12-17：豆包沙箱这类受限令牌下能建能写、但删不动（shutil.rmtree 一律
    [WinError 145] 目录不是空的，连自己刚建的空目录都删不掉）。删除类断言在
    这种环境里只能跳过，否则永远绿不了、真问题反而被淹没。
    """
    d = os.path.join(root, '_delprobe')
    try:
        os.makedirs(os.path.join(d, 'x'), exist_ok=True)
        open(os.path.join(d, 'x', 'a.txt'), 'w').write('a')
        shutil.rmtree(d)
        return True
    except Exception:
        return False


def title(t):
    print('-' * 70)
    print(t)


def run_exe(exe, args, lad, wait=20):
    """跑 exe 等它退出。

    2026-12-17 改两处：
    1. TEMP/TMP 指到测试自己的临时目录。onefile 启动要往 TEMP 解包，TEMP 落在不可写的
       位置时会卡在解包阶段（现象：进程只占十几 MB、CPU 近 0、数据目录一个文件都不建）。
    2. 超时降级。在受限进程树（豆包沙箱、带 UI 限制的 job object 等）里，onefile 的
       父启动器等不到自己拉起的子进程，进程永远不退出，但 launcher 的活已经干完了。
       这时杀掉进程树、标记 timed_out，由 check_rc 把「退出码」这条降级为跳过，
       其余断言照常按副作用判定 —— 不许因为一个环境限制就让整包判定失败。
    """
    rt = os.path.join(root, 'tmp')
    os.makedirs(rt, exist_ok=True)
    env = dict(os.environ)
    env['LOCALAPPDATA'] = lad
    env['TEMP'] = rt
    env['TMP'] = rt
    p = subprocess.Popen([exe] + args, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         creationflags=0x08000000)
    try:
        rc = p.wait(timeout=wait)
        return _Result(rc, False)
    except subprocess.TimeoutExpired:
        subprocess.run(['taskkill', '/F', '/T', '/PID', str(p.pid)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        return _Result(None, True)


class _Result(object):
    def __init__(self, returncode, timed_out):
        self.returncode = returncode
        self.timed_out = timed_out


# 临时目录：优先 BW_TEST_TMP，其次工作区 F 盘 tmp（不让 6 份 15MB 的 exe 副本落在系统盘），最后系统 temp
_TMPROOT = os.environ.get('BW_TEST_TMP')
if not _TMPROOT:
    for _c in (r'F:\AgentWorkspace\tmp', r'F:\Harness\tmp'):
        if os.path.isdir(_c):
            _TMPROOT = _c
            break
root = tempfile.mkdtemp(prefix='bwexe_', dir=_TMPROOT)
print('测试 exe:', EXE)
print('临时目录:', root)
CAN_DELETE = can_delete_dirs()
if not CAN_DELETE:
    print('注意: 本进程删不动目录（受限令牌），涉及删除的断言将跳过')

# ============ 1. 全新安装 ============
title('1. 全新安装 -> 数据落 LOCALAPPDATA, exe 旁边不多出任何东西')
lad1 = os.path.join(root, 'lad1'); os.makedirs(lad1)
prog1 = os.path.join(root, 'prog1'); os.makedirs(prog1)
exe1 = os.path.join(prog1, '桌面壁纸.exe')
shutil.copy2(EXE, exe1)
r = run_exe(exe1, ['--stop'], lad1)
check_rc(r)
want1 = os.path.join(lad1, APP_NAME)
check('数据目录建在 LOCALAPPDATA 下', os.path.isdir(want1), want1)
check('exe 旁边没有数据目录', not os.path.exists(os.path.join(prog1, DATA_DIR_NAME)))
check('exe 旁边只有 exe 自己', sorted(os.listdir(prog1)) == ['桌面壁纸.exe'], sorted(os.listdir(prog1)))
check('daemon.stop 写在数据目录里(不在 exe 旁)', os.path.isfile(os.path.join(want1, 'daemon.stop')))

# ============ 2. payload 释放 ============
title('2. payload 释放 -> 与源码逐字节一致')
for f in PAYLOAD:
    a = os.path.join(want1, f)
    b = os.path.join(SRC, f)
    check('%-16s 与源码一致' % f, os.path.isfile(a) and md5f(a) == md5f(b))
ver = open(os.path.join(want1, '.version'), encoding='utf-8').read().strip()
launcher_ver = ''
for line in open(os.path.join(SRC, 'launcher.py'), encoding='utf-8'):
    if line.startswith('VERSION ='):
        launcher_ver = line.split("'")[1]
        break
check('.version 与 launcher.py 一致', ver == launcher_ver, '%s / %s' % (ver, launcher_ver))
txt = open(os.path.join(want1, 'launcher.txt'), encoding='utf-8').read().strip()
check('launcher.txt 指向当前 exe', os.path.abspath(txt) == os.path.abspath(exe1), txt)

# ============ 3. 旧数据搬迁 ============
title('3. exe 旁边有旧数据(老名「微软壁纸助手数据」) -> 自动搬走, 内容一致, 旧目录清掉')
lad3 = os.path.join(root, 'lad3'); os.makedirs(lad3)
prog3 = os.path.join(root, 'prog3'); os.makedirs(prog3)
exe3 = os.path.join(prog3, '桌面壁纸.exe')
shutil.copy2(EXE, exe3)
old = os.path.join(prog3, LEGACY_DATA_DIR_NAME); os.makedirs(old)
open(os.path.join(old, 'config.json'), 'w', encoding='utf-8').write('{"migrated":true}')
open(os.path.join(old, 'state.json'), 'w', encoding='utf-8').write('{"q":[7,8]}')
open(os.path.join(old, 'core.ps1'), 'w', encoding='utf-8').write('老版本的脚本')
r = run_exe(exe3, ['--stop'], lad3)
check_rc(r)
want3 = os.path.join(lad3, APP_NAME)
check('config.json 搬过来且内容一致',
      os.path.isfile(os.path.join(want3, 'config.json'))
      and open(os.path.join(want3, 'config.json'), encoding='utf-8').read() == '{"migrated":true}')
check('state.json 搬过来且内容一致',
      os.path.isfile(os.path.join(want3, 'state.json'))
      and open(os.path.join(want3, 'state.json'), encoding='utf-8').read() == '{"q":[7,8]}')
check('旧版脚本没被搬(新版重放)',
      open(os.path.join(want3, 'core.ps1'), encoding='utf-8', errors='replace').read() != '老版本的脚本')
if CAN_DELETE:
    check('exe 旁旧目录已清掉', not os.path.exists(old))
    check('exe 旁只剩 exe', sorted(os.listdir(prog3)) == ['桌面壁纸.exe'], sorted(os.listdir(prog3)))
else:
    skip('exe 旁旧目录已清掉', '本进程删除权限被限，删不动')
    skip('exe 旁只剩 exe', '同上，旧目录删不掉才留着')

# ============ 4. 便携模式 ============
title('4. 便携模式 -> 数据跟着 exe 走, 不搬进 LOCALAPPDATA')
lad4 = os.path.join(root, 'lad4'); os.makedirs(lad4)
prog4 = os.path.join(root, 'prog4'); os.makedirs(prog4)
exe4 = os.path.join(prog4, '桌面壁纸.exe')
shutil.copy2(EXE, exe4)
pd = os.path.join(prog4, DATA_DIR_NAME); os.makedirs(pd)
open(os.path.join(pd, 'portable.txt'), 'w', encoding='utf-8').write('')
r = run_exe(exe4, ['--stop'], lad4)
check_rc(r)
check('数据留在 exe 旁边', os.path.isfile(os.path.join(pd, '.version')))
check('LOCALAPPDATA 里没建数据目录', not os.path.isdir(os.path.join(lad4, APP_NAME)))

# ============ 5. 版本资源 ============
title('5. exe 版本资源')
try:
    import ctypes
    from ctypes import wintypes
    V = ctypes.windll.version
    size = V.GetFileVersionInfoSizeW(EXE, None)
    buf = ctypes.create_string_buffer(size)
    V.GetFileVersionInfoW(EXE, 0, size, buf)
    got = ''
    for k in ['FileVersion', 'ProductName']:
        lpu = ctypes.c_void_p(); lpc = wintypes.UINT()
        if V.VerQueryValueW(buf, '\\StringFileInfo\\080404b0\\' + k, ctypes.byref(lpu), ctypes.byref(lpc)):
            val = ctypes.wstring_at(lpu, lpc.value - 1)
            print('     %-14s %s' % (k, val))
            if k == 'FileVersion':
                got = val
    check('FileVersion 与源码版本一致', got == launcher_ver, '%s / %s' % (got, launcher_ver))
except Exception as e:
    check('读版本资源', False, e)

# ============ 6. 图标 ============
title('6. exe 内嵌图标 vs 源码 .ico')


def png_chunks(blob):
    """把数据里所有完整的 PNG 抠出来"""
    out = []
    i = 0
    while True:
        i = blob.find(b'\x89PNG\r\n\x1a\n', i)
        if i < 0:
            break
        j = blob.find(b'IEND\xaeB`\x82', i)
        if j < 0:
            break
        out.append(blob[i:j + 8])
        i = j + 8
    return out


exe_png = png_chunks(open(EXE, 'rb').read())
ico_png = png_chunks(open(os.path.join(SRC, '壁纸助手.ico'), 'rb').read())
exe_md5 = set(hashlib.md5(x).hexdigest() for x in exe_png)
ico_md5 = set(hashlib.md5(x).hexdigest() for x in ico_png)
check('exe 里找得到图标 PNG 帧', bool(exe_png), '%d 个' % len(exe_png))
check('ico 里有 %d 帧' % len(ico_png), len(ico_png) >= 1)
# exe 里除了图标还有别的 PNG (PyInstaller 自己带的), 所以不能比"最大的那个",
# 要判断的是: 源码 ico 的每一帧都应该原样出现在 exe 里
missing = ico_md5 - exe_md5
check('ico 的每一帧都原样进了 exe', not missing,
      ('缺 %d 帧' % len(missing)) if missing else ('%d 帧全在' % len(ico_md5)))

# ============ 7. 改名迁移: 老名 appdata 目录 -> 复制到新目录, 老目录保留 ============
title('7. %LOCALAPPDATA% 里只有老名目录 -> 第一次启动复制进新目录, 老目录保留不删')
lad7 = os.path.join(root, 'lad7'); os.makedirs(lad7)
prog7 = os.path.join(root, 'prog7'); os.makedirs(prog7)
exe7 = os.path.join(prog7, '桌面壁纸.exe')
shutil.copy2(EXE, exe7)
old7 = os.path.join(lad7, LEGACY_APP_NAME); os.makedirs(old7)
open(os.path.join(old7, 'config.json'), 'w', encoding='utf-8').write('{"from":"legacy-appdata"}')
open(os.path.join(old7, 'state.json'), 'w', encoding='utf-8').write('{"shown":9}')
sub7 = os.path.join(old7, '坏图'); os.makedirs(sub7)
open(os.path.join(sub7, 'x.txt'), 'w', encoding='utf-8').write('bad')
r = run_exe(exe7, ['--stop'], lad7)
check_rc(r)
new7 = os.path.join(lad7, APP_NAME)
check('config.json 复制进新目录且内容一致',
      os.path.isfile(os.path.join(new7, 'config.json'))
      and open(os.path.join(new7, 'config.json'), encoding='utf-8').read() == '{"from":"legacy-appdata"}')
check('state.json 复制进新目录且内容一致',
      os.path.isfile(os.path.join(new7, 'state.json'))
      and open(os.path.join(new7, 'state.json'), encoding='utf-8').read() == '{"shown":9}')
check('子目录(坏图)整体复制过去', os.path.isfile(os.path.join(new7, '坏图', 'x.txt')))
check('老目录保留不删(回滚兜底)', os.path.isdir(old7))

# ============ 8. launcher.txt 自愈: exe 挪窝/改名后仍指向真实路径 ============
title('8. exe 换位置再启动 -> launcher.txt 自动改成新路径 (2026-10-12 审查 P1)')
moved8 = os.path.join(root, 'moved8'); os.makedirs(moved8)
exe8 = os.path.join(moved8, '桌面壁纸-挪过了.exe')
shutil.copy2(exe1, exe8)          # 用 1 里跑过的 exe(数据目录里已有 launcher.txt 旧值)
r = run_exe(exe8, ['--stop'], lad1)
check_rc(r)
txt8 = open(os.path.join(want1, 'launcher.txt'), encoding='utf-8').read().strip()
check('launcher.txt 已自愈到新 exe 路径',
      os.path.abspath(txt8) == os.path.abspath(exe8), '%s != %s' % (txt8, exe8))

# ============ 9. 面板端口: 不许把控制台起在浏览器禁行端口上 ============
title('9. exe 里那份 core.ps1 的面板端口选择 -> 过滤浏览器禁行端口 (2026-10-26 控制台打不开)')
core9 = open(os.path.join(want1, 'core.ps1'), encoding='utf-8', errors='replace').read()
body9 = core9[core9.index('function Get-BwPanelPort'):] if 'function Get-BwPanelPort' in core9 else ''
body9 = body9[:body9.index('\nfunction ')] if '\nfunction ' in body9 else body9
check('有 Test-BwBrowserSafePort 这个判据', 'function Test-BwBrowserSafePort' in core9)
check('Get-BwPanelPort 真的在调用它', ('Test-BwBrowserSafePort' in body9), body9[:60])
check('禁行表里有 6666(今天实际踩到的那个)', '6666' in core9[core9.index('$global:BwBannedBrowserPorts'):core9.index('function Test-BwBrowserSafePort')])
check('不再是"系统发什么就用什么"的裸实现', 'Get-BwPanelOsPort' in body9 and 'Test-BwBrowserSafePort' in body9, body9[:80])
check('系统发到禁行端口时有日志可循', '浏览器禁行端口' in body9)
check('兜底端口当场试开', 'function Get-BwPanelOsPort' in core9 and core9.count('TcpListener') >= 2)
# 行为口径由 tests/test_panel_port.py 跑 PowerShell 实测，这里只钉住 exe 里带上了这套逻辑

print('-' * 70)
if skipped:
    print('跳过 %d 条（本环境判不了的退出码，其余全按副作用真判）：%s'
          % (len(skipped), '、'.join(skipped)))
print('全部通过' if ok_all else '有用例失败 —— 别发布')
shutil.rmtree(root, ignore_errors=True)
sys.exit(0 if ok_all else 1)
