# -*- coding: utf-8 -*-
# 作者: 海风（kele551）
"""桌面壁纸 2026-12-21：面板端口/令牌必须「上一次用过的那个」沿用下去。

现场（用户截图）：控制台整页「—」，红框写着「这一页没连上本机服务 (Failed to fetch)」。
根因不是壁纸坏了：服务闲置退出时把 panel.serve.json 删掉，下次打开必然现抢一个新端口
+ 新令牌；旧标签页既是另一个 origin、又拿着旧令牌，永远连不回去，只能手动重开面板。

修法：把「上次真正用过的端口 + 令牌」记进 panel.sticky.json（谁都不删），重启时优先沿用；
只有端口被别的程序占了、或落在浏览器禁行表里，才退回现抢一个。

本测试不跑 Start-BwPanelServer 那个阻塞的 accept 循环，而是把它的**真身代码**从前半段
（挑端口 / 挑令牌 / 开 listener / 落 sticky）原样切出来，补一句 return 交回结果 ——
测的是 core.ps1 里那段代码本身，不是测试里重抄一遍的判断。

用法：
    python tests\\test_panel_sticky.py
    python tests\\test_panel_sticky.py <core.ps1 路径>
"""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.environ.get('BW_SRC') or os.path.dirname(HERE)
CORE = sys.argv[1] if len(sys.argv) > 1 else os.path.join(SRC, 'core.ps1')

FAILS = []


def check(name, cond, extra=''):
    if cond:
        print('[ok] %s' % name)
    else:
        print('[X ] %s  %s' % (name, extra))
        FAILS.append(name)


def slice_funcs():
    """切出：禁行表 + 端口/令牌相关函数 + Start-BwPanelServer 的前半段（到落 sticky 为止）。"""
    lines = open(CORE, encoding='utf-8', errors='replace').read().splitlines()
    try:
        i_tbl = next(i for i, l in enumerate(lines) if l.startswith('$global:BwBannedBrowserPorts'))
        i_port_end = next(i for i, l in enumerate(lines) if l.startswith('function Send-BwPanelResponse'))
        i_free = next(i for i, l in enumerate(lines) if l.startswith('function Test-BwPortFree'))
        i_start = next(i for i, l in enumerate(lines) if l.startswith('function Start-BwPanelServer'))
    except StopIteration:
        check('core.ps1 里有 sticky / 端口相关定义', False, '锚点没找到（改名了要同步改本测试）')
        return None, None
    try:
        i_sticky = next(i for i, l in enumerate(lines[i_start:], i_start) if 'Set-BwPanelSticky $Port $token' in l)
    except StopIteration:
        check('Start-BwPanelServer 里落了 sticky', False, '没找到 Set-BwPanelSticky $Port $token')
        return None, None
    head = '\n'.join(lines[i_tbl:i_port_end])          # 禁行表 + 三个端口函数
    free = '\n'.join(lines[i_free:i_start])            # Test-BwPortFree + sticky 读写
    body = '\n'.join(lines[i_start:i_sticky + 1])      # 挑端口/令牌 + 开 listener + 落 sticky
    return head, free, body


def build_harness(head, free, body):
    """把切出来的真身代码包成可反复调用的 Try-PanelStart（不进入 accept 循环）。"""
    # body 以 "function Start-BwPanelServer {" 开头，结尾截到 Set-BwPanelSticky 那行；
    # 补 return 与收尾大括号，得到"只做到服务刚起来为止"的同一段逻辑。
    body_lines = body.splitlines()
    assert body_lines[0].startswith('function Start-BwPanelServer')
    body_lines[0] = 'function Try-PanelStart {'
    # 切出来的段只做到「服务刚起来」为止（不进 accept 循环）；真代码里这个 listener 会一直
    # 开着服务，测试里必须当场关掉，否则下一轮"同一个端口还空着吗"永远是被自己占着。
    tail = '''
  try { $listener.Stop() } catch {}
  return [ordered]@{ port = $Port; token = $token }
}
'''
    return head + '\n\n' + free + '\n\n' + '\n'.join(body_lines) + tail


def main():
    print('被测: %s' % CORE)
    got = slice_funcs()
    if got[0] is None:
        return 1
    head, free, body = got
    check('切出的 Start-BwPanelServer 前半段含端口判断', 'Get-BwPanelPort' in body)
    check('切出的前半段含 sticky 落盘', 'Set-BwPanelSticky $Port $token' in body)

    harness = build_harness(head, free, body) + r'''
$ErrorActionPreference = 'Stop'
$global:BWRoot = $env:BW_TEST_ROOT
New-Item -ItemType Directory -Force -Path $global:BWRoot | Out-Null
function Log($m, $lvl = '') { }
function Initialize-BwDesktopFx { }
function Open-BwBrowser($u) { return $true }
# Start-BwPanelServer 的形参得在切出来的那段之前声明
function Start-BwPanelServer { param([int]$Port = 0, [int]$IdleMinutes = 30, [switch]$NoBrowser) }
# 上面这条只是占位，真调用走 Try-PanelStart（它自带 port/token 逻辑）

$bad = @()
function Note($m) { Write-Host ('  ' + $m) }
function Read-Sticky {
  $f = Join-Path $global:BWRoot 'panel.sticky.json'
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  return (Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json)
}
function Kill-Listener($port) {
  # 服务是"起来就 return"的假进程，端口跟着 PowerShell 进程一起活；这里用真 listener 模拟
  # "端口被占"的场景（测试里另开一个 TcpListener 占住即可）。
}

# ---- 1) 全新（没有任何记录）：现抢一个，并把端口+令牌落进 sticky
$r1 = Try-PanelStart
$s1 = Read-Sticky
Note ('第一次: 端口 ' + $r1.port + '，令牌前 8 ' + $r1.token.Substring(0, 8))
if ($r1.port -lt 1024) { $bad += '第一次端口过低' }
if ($r1.token -notmatch '^[0-9a-f]{32}$') { $bad += '第一次令牌格式不对' }
if (-not $s1) { $bad += '第一次没写 sticky 文件' }
else {
  if ([int]$s1.port -ne [int]$r1.port) { $bad += 'sticky 里的端口与实起不一致' }
  if ([string]$s1.token -ne [string]$r1.token) { $bad += 'sticky 里的令牌与实起不一致' }
}

# ---- 2) 模拟"闲置退出"：删掉 panel.serve.json（老逻辑就是在这丢掉身份的）
$serve = Join-Path $global:BWRoot 'panel.serve.json'
Set-Content -LiteralPath $serve -Value '{"port":1}' -Encoding UTF8
Remove-Item -LiteralPath $serve -Force
$r2 = Try-PanelStart
Note ('第二次(闲置退出后重开): 端口 ' + $r2.port + '，令牌前 8 ' + $r2.token.Substring(0, 8))
if ([int]$r2.port -ne [int]$r1.port) { $bad += ('端口没沿用: ' + $r1.port + ' -> ' + $r2.port) }
if ([string]$r2.token -ne [string]$r1.token) { $bad += '令牌没沿用（旧标签页会 403）' }

# ---- 3) sticky 里的端口被别的程序占住：必须让开，不许硬抢
$occupyPort = [int]$r1.port
try {
  $blocker = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $occupyPort)
  $blocker.Start()
} catch { $bad += ('占端口失败: ' + $_.Exception.Message) }
$r3 = Try-PanelStart
$s3 = Read-Sticky
Note ('第三次(原端口被占): 端口 ' + $r3.port + '，令牌前 8 ' + $r3.token.Substring(0, 8))
if ([int]$r3.port -eq $occupyPort) { $bad += '原端口被占住了还硬用' }
if ([int]$r3.port -lt 1024) { $bad += '第三次端口过低' }
if ([string]$r3.token -ne [string]$r1.token) { $bad += '换端口不该换令牌（同一份本机身份）' }
if (-not $s3 -or [int]$s3.port -ne [int]$r3.port) { $bad += '新端口没更新进 sticky' }
try { $blocker.Stop() } catch { }

# ---- 4) sticky 坏掉（记成禁行端口 / 特权端口）：要当没记过，不许照着用
foreach ($poison in @('{"port":6666,"token":"0123456789abcdef0123456789abcdef"}',
                      '{"port":80,"token":"0123456789abcdef0123456789abcdef"}',
                      '{"port":0,"token":""}',
                      'not json at all')) {
  Set-Content -LiteralPath (Join-Path $global:BWRoot 'panel.sticky.json') -Value $poison -Encoding UTF8
  $r4 = Try-PanelStart
  Note ('第四次(毒化 ' + $poison.Substring(0, [Math]::Min(24, $poison.Length)) + '): 端口 ' + $r4.port)
  if ($r4.port -lt 1024) { $bad += ('毒化后端口过低: ' + $poison) }
  if ($global:BwBannedBrowserPorts -contains [int]$r4.port) { $bad += ('毒化后照用了禁行端口: ' + $poison) }
}

# ---- 5) Token 沿用不该把旧令牌写坏：sticky 里令牌格式不对时要换新的，不许原样记住
Set-Content -LiteralPath (Join-Path $global:BWRoot 'panel.sticky.json') -Value '{"port":0,"token":"???"}' -Encoding UTF8
$r5 = Try-PanelStart
if ($r5.token -notmatch '^[0-9a-f]{32}$') { $bad += 'sticky 令牌非法时没换新令牌' }
Note ('第五次(令牌非法): 新令牌前 8 ' + $r5.token.Substring(0, 8))

foreach ($b in $bad) { Write-Host ('[X ] ' + $b) }
Write-Host ('不符条数: ' + $bad.Count)
exit $(if ($bad.Count -eq 0) { 0 } else { 1 })
'''

    tmp = tempfile.mkdtemp(prefix='bwsticky-')
    ps1 = os.path.join(tmp, 't.ps1')
    open(ps1, 'w', encoding='utf-8-sig').write(harness)   # PowerShell 要 BOM，否则中文注释打断解析
    root = os.path.join(tmp, 'root')
    os.makedirs(root, exist_ok=True)
    env = dict(os.environ)
    env['BW_TEST_ROOT'] = root
    r = subprocess.run(['powershell', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ps1],
                       capture_output=True, env=env)
    out = (r.stdout.decode('gbk', 'ignore') or r.stderr.decode('gbk', 'ignore')).strip()
    print(out)
    check('沿用/让让/毒化 全部符合', r.returncode == 0, r.returncode)

    print('---- 6) 面板红框文案不再说"换随机端口"')
    core_txt = open(CORE, encoding='utf-8', errors='replace').read()
    check('offnote 文案已改口径',
          '服务会在<strong>同一个地址</strong>起来' in core_txt,
          '还是旧文案（会说瞎话：端口其实已经固定了）')
    check('menu.ps1 闲置改成 30 分钟',
          '-IdleMinutes 30' in open(os.path.join(SRC, 'menu.ps1'), encoding='utf-8', errors='replace').read())

    print('\n%s  失败 %d 条' % ('全部通过' if not FAILS else '有失败', len(FAILS)))
    return 0 if not FAILS else 1


if __name__ == '__main__':
    sys.exit(main())
