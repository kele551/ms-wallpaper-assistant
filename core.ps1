# 桌面壁纸 - 核心库
# 作者: 海风（kele551）   https://github.com/kele551/ms-wallpaper-assistant
# 协作: Cindy（只在源码里留档，不出现在界面上）
param([switch]$Update, [switch]$Cycle, [switch]$Quick, [switch]$DryRun, [string]$PanelReq, [string]$PanelOut, [string]$PanelExport, [string]$PanelJob, [string]$PanelJobArg)
$global:BWRoot = $PSScriptRoot
# 2026-11-29 用户「到时间根本不切换」「日志必须严格记录故障，不能漏记或者不记」：
# 到点换图这一段给一个**硬截止时间**，所有网络调用按剩余时间自己收手 ——
# 不许任何一个挂死的请求把换图拖住，也不许中间一声不吭。
$global:BWHardDeadline = $null
function Get-BwDeadlineLeft {
  # -1 = 没设截止(后台补货/普通抓取照旧)；>=0 = 还剩几秒。
  if (-not $global:BWHardDeadline) { return -1 }
  try { return [int](([datetime]$global:BWHardDeadline - (Get-Date)).TotalSeconds) } catch { return -1 }
}
function Get-BwLeftCap([int]$capSec) {
  # 2026-11-29 实测事故: 到点换图里除了 Get-BwBytes 之外的网络调用(有道翻译 / Nominatim 反查)
  # 还是固定 10 秒超时、也不看截止 —— 一个候选叠 2~3 次, 43 个候选叠起来就是几分钟静默,
  # core.ps1 整段跑过 150 秒被守护强杀, 用户看到的就是"到点不动 + 日志空白"。
  # 统一走这里: 给每个请求的超时套上剩余时间; 剩余 <= 2 秒就干脆不发(返回 0)。
  $left = Get-BwDeadlineLeft
  if ($left -lt 0) { if ($capSec -le 0) { return 20 }; return $capSec }
  if ($left -le 2) { return 0 }
  if (($capSec -le 0) -or ($left -lt $capSec)) { return [int]$left }
  return $capSec
}
$global:CfgPath = Join-Path $global:BWRoot 'config.json'
$global:BWLog = Join-Path $global:BWRoot 'wallpaper.log'
$global:BWState = Join-Path $global:BWRoot 'state.json'
# 下载流水账 (v1.6.3): 每成功下载一张就追加一行「图片编号」。
# 独立于 state.json 的原因见 Read-BwDlLedger 上方的注释 —— state 会被
# 菜单/后台的整份写回覆盖, 追加写不会。它同时充当「程序下载清单」。
$global:BWDlLedger = Join-Path $global:BWRoot 'dl_ledger.log'
$global:BWDry = [bool]$DryRun
$ProgressPreference = 'SilentlyContinue'
# ── 结构化运行日志（2026-11-29 用户定「日志不是单纯记录，要智能体直接调取」）──
# 与 wallpaper.log 并列落三个文件：
#   运行日志.jsonl  每行一条 JSON（ts/level/event/msg），512KB 轮转保留 2 份
#   运行日志.txt    人读顺手版（最近 40 行就是诊断尾）
#   错误摘要.json   WARN/ERROR 去重台账（同一句话只留一条，带次数与首末时间，最多 30 条）
$global:BWRunLog = Join-Path $global:BWRoot '运行日志.jsonl'
$global:BWRunText = Join-Path $global:BWRoot '运行日志.txt'
$global:BWErrSum = Join-Path $global:BWRoot '错误摘要.json'
function Rotate-BwRunLog([string]$path, [int]$limitBytes = 512KB) {
  try {
    $fi = Get-Item -LiteralPath $path -ErrorAction SilentlyContinue
    if ($fi -and $fi.Length -gt $limitBytes) {
      $old2 = "$path.2"; $old1 = "$path.1"
      Remove-Item -LiteralPath $old2 -Force -ErrorAction SilentlyContinue
      if (Test-Path -LiteralPath $old1) { Move-Item -LiteralPath $old1 -Destination $old2 -Force }
      Move-Item -LiteralPath $path -Destination $old1 -Force
    }
  } catch { }
}
function Get-BwErrFlat($node) {
  # 把摘要文件里可能出现的套娃数组摊平, 只留真正带 key 的条目(空壳、字符串、" " 这类脏东西全丢)
  $out = @()
  foreach ($x in @($node)) {
    if ($x -is [System.Array]) { $out += @(Get-BwErrFlat $x); continue }
    if ($x -and ($x.PSObject.Properties.Name -contains 'key')) { $out += $x; continue }
    # 老版本写坏的 {value:[...], Count:n} 壳子: 里面的条目还在, 钻进去捞出来
    if ($x -and ($x.PSObject.Properties.Name -contains 'value')) {
      $v = $x.value
      if ($v -is [System.Array]) { $out += @(Get-BwErrFlat $v) }
    }
  }
  return $out
}
function Add-BwErrSummary([string]$level, [string]$msg, [string]$ts) {
  try {
    $items = @()
    if (Test-Path -LiteralPath $global:BWErrSum) {
      $raw = Get-Content -LiteralPath $global:BWErrSum -Raw -Encoding UTF8
      if ($raw -and $raw.Trim()) {
        # 2026-11-29 修: 老写法把整份文件当成一条塞进数组, 反复追加后摘要变成
        # {"value":[...],"Count":n} 的套娃结构, 智能体/工具读不动。这里摊平重来。
        $items = @(Get-BwErrFlat ($raw | ConvertFrom-Json))
      }
    }
    $key = ('{0}|{1}' -f $level, ($msg.Substring(0, [Math]::Min(80, $msg.Length))))
    $hit = $null
    foreach ($it in $items) { if ($it.key -eq $key) { $hit = $it; break } }
    if ($hit) {
      $hit.hits = [int]$hit.hits + 1
      $hit.last_ts = $ts
    } else {
      $items += [pscustomobject]@{ key = $key; level = $level; msg = $msg; hits = 1; first_ts = $ts; last_ts = $ts }
    }
    while ($items.Count -gt 30) { $items = @($items | Select-Object -Skip 1) }
    # 逐条序列化再拼数组: 5.1 的 ConvertTo-Json 遇到空数组/混装会写成 {value,Count} 套娃, 直接拼最稳。
    $json = '[' + (($items | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 4 }) -join ',') + ']'
    Set-Content -LiteralPath $global:BWErrSum -Value $json -Encoding UTF8
  } catch { }
}
function Write-BwRunLog([string]$m, [string]$level) {
  try {
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $obj = [ordered]@{ ts = $ts; level = $level; event = '日志'; msg = $m }
    $json = ($obj | ConvertTo-Json -Compress)
    Rotate-BwRunLog $global:BWRunLog
    Add-Content -LiteralPath $global:BWRunLog -Value $json -Encoding UTF8
    Add-Content -LiteralPath $global:BWRunText -Value ('{0}  [{1}] {2}' -f $ts, $level, $m) -Encoding UTF8
    Rotate-BwRunLog $global:BWRunText
    if ($level -ne 'INFO' -or $m -match '失败|错误|异常|超时|打不开|连不上') {
      Add-BwErrSummary $(if ($level -eq 'INFO') { 'WARN' } else { $level }) $m $ts
    }
  } catch { }
}
# 日志函数：支持 INFO/WARN/ERROR 三级，默认 INFO
# 用法: Log "消息" 或 Log "消息" "WARN" 或 Log "消息" "ERROR"
function Log([string]$m, [string]$level = 'INFO') {
  $prefix = switch ($level.ToUpper()) {
    'WARN' { '[WARN] ' }
    'ERROR' { '[ERR]  ' }
    default { '' }
  }
  Add-Content -Path $global:BWLog -Value ('{0}  {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $prefix, $m) -Encoding UTF8
  $fi = Get-Item $global:BWLog -ErrorAction SilentlyContinue
  if ($fi -and $fi.Length -gt 256KB) { Set-Content -Path $global:BWLog -Value (Get-Content $global:BWLog -Tail 200 -Encoding UTF8) -Encoding UTF8 }
  Write-BwRunLog $m $level.ToUpper()
}
# 2026-10-24 (用户要求"读取本机状态别那么慢"): 面板只读接口的短缓存。
# 状态 2s / 图库 2s / 目录索引 8s; 任何写操作立刻失效(见 Invoke-BwPanelAction)。
$global:BwPanelIdxCache = $null
$global:BwPanelIdxAt = [DateTime]::MinValue
$global:BwPanelStateCache = ''
$global:BwPanelStateAt = [DateTime]::MinValue
$global:BwPanelGalleryCache = @{}
# ---- 保存位置: 不再写死 D 盘 ----
# 分享给朋友的机器可能只有 C 盘, 盘符也可能乱七八糟。定位置的规则:
#   1) 本地固定磁盘里挑可用空间最大的"非系统盘"
#   2) 只有 C 盘就用 C 盘
#   3) 连固定磁盘都读不到(极罕见)才退到 用户的"图片"文件夹
# 首次运行定一次并写进 config.json, 之后一直用那个位置, 不会自己漂。
# 结果在单次运行里缓存 —— Get-BwConfig 被调用得很频繁, 不能每次都去枚举磁盘。
#
# 盘根**能不能建文件夹**是独立的一件事, 必须每台机器单独实测, 不能写死。
# Windows 装机时会给数据盘根目录写上 `Authenticated Users:(M)`, 这样普通用户能建目录;
# 但用第三方分区/格式化工具做出来的盘常常只有 `Users:(OI)(CI)(RX)`, 于是:
#   - 这个盘的可用空间再大, 普通用户也建不出 <盘>\微软壁纸助手;
#   - 盘上**别的**已有目录可能反而是可写的 (权限是按目录给的, 不是按盘给的)。
# 所以"能不能用这个盘"必须现场探。探出来不能用的盘, 不是"坏盘", 是本机权限设置,
# 用户随时可以用管理员权限补一次 —— 见 Repair-BwBaseDir。
# 建目录统一走 .NET, 不用 New-Item: 本机 PowerShell 5.1 的 New-Item 参数表里
# **没有 -LiteralPath** (实测 Get-Command New-Item 只列 Path/Name/ItemType/Value/Force...),
# 传它会抛 ParameterBindingException。那是环境差异不是权限问题, 会让"能写的盘"
# 被误判成"写不进去"。.NET API 没有这个坑。
function Open-BwBrowser([string]$url) {
  # 2026-12-19 用户「一开机壁纸能换, 但控制面板打不开」：
  # 面板服务其实全好(端口在听、页面 200), 卡在最后「交给系统打开」这一步 ——
  # 开机那条链里 Start-Process <url> 直接报「找不到应用程序」, cmd start 也 Access denied,
  # 而浏览器本体是能起的。所以这里加第二道: 关联打不开就直接拉浏览器 exe。
  if (-not $url) { return $false }
  try { Start-Process $url -ErrorAction Stop; return $true } catch {}
  $exes = New-Object System.Collections.ArrayList
  $pf86 = $env:ProgramFiles
  try { $pf86 = [string][Environment]::GetEnvironmentVariable('ProgramFiles(x86)') } catch {}
  foreach ($k in @('HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\http\UserChoice',
                   'HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice')) {
    try {
      $prog = [string](Get-ItemProperty -LiteralPath $k -ErrorAction Stop).ProgId
      if (-not $prog) { continue }
      $cmd = [string](Get-ItemProperty -LiteralPath ('Registry::HKEY_CLASSES_ROOT\' + $prog + '\shell\open\command') -ErrorAction SilentlyContinue).'(default)'
      if ($cmd -match '"([^"]+\.exe)"') { [void]$exes.Add($Matches[1]) }
      elseif ($cmd -match '([A-Za-z]:\\[^"]*?\.exe)') { [void]$exes.Add($Matches[1]) }
    } catch {}
  }
  foreach ($c in @(
      (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
      (Join-Path $pf86 'Google\Chrome\Application\chrome.exe'),
      (Join-Path $pf86 'Microsoft\Edge\Application\msedge.exe'),
      (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
      (Join-Path $env:ProgramFiles 'Mozilla Firefox\firefox.exe'),
      (Join-Path $pf86 'Mozilla Firefox\firefox.exe'))) {
    if ($c) { [void]$exes.Add($c) }
  }
  foreach ($e in $exes) {
    if (-not $e) { continue }
    if (-not (Test-Path -LiteralPath $e)) { continue }
    try {
      Start-Process -FilePath $e -ArgumentList $url -ErrorAction Stop
      Log ('面板: 交给系统打开的关联起不来, 直接拉浏览器 -> ' + $e)
      return $true
    } catch {}
  }
  try {
    Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'start', '""', $url -WindowStyle Hidden -ErrorAction Stop
    Log '面板: 关联与直启都不行, 走 cmd start 兜底'
    return $true
  } catch {}
  return $false
}

function Get-BwDeviceId {
  # 本机匿名指纹：机器名 + MachineGuid 加盐取 hash，只发 12 位十六进制。
  # 分发给多人后靠它把上报按设备分开，同时不暴露机器名/用户名原文（2026-12-19）。
  if ($global:BwDeviceId) { return $global:BwDeviceId }
  $raw = 'bw-err-v1|'
  try { $raw += [string]$env:COMPUTERNAME } catch {}
  try {
    $g = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction SilentlyContinue).MachineGuid
    if ($g) { $raw += '|' + [string]$g }
  } catch {}
  try {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($raw))
    $hex = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    $global:BwDeviceId = $hex.Substring(0, 12)
  } catch { $global:BwDeviceId = 'unknown' }
  return $global:BwDeviceId
}

function Get-BwEnvFacts {
  # 一次算清运行环境（进程内缓存），字段与 错误上报.py 的 _env_facts 一一对应。
  # 2026-12-19 用户「机器的系统也能识别」「再想想加上什么信息，你好解决问题」：
  # 面板/换图出错时，光有版本号分不清是哪台机器、什么系统、有没有 WebView2/.NET，
  # 所以把这几个「一问就要用户截图」的项一次性带上；每一项单独 try，失败不影响上报。
  if ($global:BwEnvFacts) { return $global:BwEnvFacts }
  $f = [ordered]@{ host = ''; os_name = ''; ps_ver = ''; dotnet = ''; webview2 = ''
                   screen = ''; tz = ''; ui_lang = ''; admin = ''; boot_s = 0; proxy = '' }
  try { $f.host = [string]$env:COMPUTERNAME } catch {}
  try { $f.ps_ver = $PSVersionTable.PSVersion.ToString() } catch {}
  try {
    $cv = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
    $nm = [string]$cv.ProductName
    $br = [string]$cv.CurrentBuildNumber
    if ($br -match '^\d+$' -and [int]$br -ge 22000 -and $nm.StartsWith('Windows 10')) {
      $nm = 'Windows 11' + $nm.Substring(10)
    }
    $f.os_name = (($nm + ' ' + [string]$cv.DisplayVersion).Trim() + $(if ($br) { ' (' + $br + ')' } else { '' }))
  } catch {}
  try {
    $rel = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release -ErrorAction Stop).Release
    if ($rel -ge 533320) { $f.dotnet = '4.8.1' }
    elseif ($rel -ge 528040) { $f.dotnet = '4.8' }
    elseif ($rel -ge 461808) { $f.dotnet = '4.7.2' }
    elseif ($rel -ge 461308) { $f.dotnet = '4.7.1' }
    elseif ($rel -ge 460798) { $f.dotnet = '4.7' }
    elseif ($rel -ge 394802) { $f.dotnet = '4.6.2' }
    else { $f.dotnet = '4.6-' }
  } catch {}
  try {
    $wv = $null
    foreach ($p in @('HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
                     'HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
                     'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}')) {
      $wv = (Get-ItemProperty -Path $p -Name pv -ErrorAction SilentlyContinue).pv
      if ($wv) { break }
    }
    if ($wv) { $f.webview2 = [string]$wv } else { $f.webview2 = 'none' }
  } catch {}
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $f.screen = ('{0}x{1}' -f $b.Width, $b.Height)
    try {
      $lp = (Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop' -Name LogPixels -ErrorAction SilentlyContinue).LogPixels
      if ($lp -and $lp -ne 96) { $f.screen += ('@{0}%' -f [int]([math]::Round($lp * 100 / 96))) } else { $f.screen += '@100%' }
    } catch { $f.screen += '@?' }
  } catch {}
  try {
    $f.tz = [string](Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\TimeZoneInformation' -Name TimeZoneKeyName -ErrorAction SilentlyContinue).TimeZoneKeyName
  } catch {}
  try { $f.ui_lang = [System.Globalization.CultureInfo]::CurrentUICulture.Name } catch {}
  try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if ($pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { $f.admin = '1' } else { $f.admin = '0' }
  } catch {}
  try { $f.boot_s = [int]([Environment]::TickCount64 / 1000) } catch { try { $f.boot_s = [int]([Environment]::TickCount / 1000) } catch {} }
  try {
    $ie = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($ie.ProxyEnable -eq 1) { if ($ie.ProxyServer) { $f.proxy = [string]$ie.ProxyServer } else { $f.proxy = 'on' } }
    else { $f.proxy = 'off' }
  } catch {}
  $global:BwEnvFacts = $f
  return $f
}

function Write-BwReportEvent([string]$event, [string]$detail, [string]$kind = 'error', [string]$severity = 'error',
                             [string]$verOverride = '', [string]$buildOverride = '') {
  # 2026-12-19 用户「控制面板打不开不能上传错误应该修复」：
  # 面板/浏览器起不来以前只记 WARN 日志，云端错误库看不到。这里由 core.ps1 自己 POST 一行。
  # 为什么不走 Python 上报模块：错误上报.py 是被 --hidden-import 编进 exe 的 PYZ 的，
  # frozen 下 import 命中的是内嵌旧副本，热更换外部 .py 对它不生效（实测 2026-12-19）。
  # 只发快照里确实存在的列（9 个 v1 字段 + kind/severity），不发 diag_*（库还没建这几列）。
  # 失败（开机代理未就绪等）就落到 上报待发.jsonl，下次调用先补发，绝不丢。
  $dir = $global:BWRoot
  if (-not $dir) { return $false }
  $url = 'https://llemyzdbfxwzpnmwviwy.supabase.co/rest/v1/errors'
  # 与 错误上报.py 内置的是同一把 publishable key（RLS 只写不可读，可公开）
  $key = 'sb_publishable_tuepS2QT3eMYlKPq1KRWvg_uBv925I2'
  $pend = Join-Path $dir '上报待发.jsonl'
  $hdr = @{ apikey = $key; Authorization = ('Bearer ' + $key) }
  $enc = New-Object System.Text.UTF8Encoding($false)

  $post = {
    param([string]$line)
    try {
      Invoke-RestMethod -Uri $url -Method Post -Headers $hdr -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($line)) -TimeoutSec 8 | Out-Null
      return $true
    } catch { return $false }
  }

  # ① 先补发积压（开机那次发不出去的）
  $left = New-Object System.Collections.ArrayList
  if (Test-Path -LiteralPath $pend) {
    try {
      foreach ($ln in @(Get-Content -LiteralPath $pend -Encoding UTF8)) {
        if (-not $ln) { continue }
        if (-not (& $post $ln)) { [void]$left.Add($ln) }
      }
    } catch {}
  }

  # ② 再发本条
  $sent = $false
  if ($event) {
    $ver = ''
    try { $ver = [string]$global:BWVersion } catch {}
    # 2026-12-26：脚本心跳要报「脚本热更版本」，不能报 menu.ps1 那个常量，所以留了两个覆盖口。
    if ($verOverride) { $ver = $verOverride }
    $bv = $ver
    if ($buildOverride) { $bv = $buildOverride }
    $row = [ordered]@{
      project = 'wallpaper'
      report_id = ([guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N'))
      event = $event
      exc_type = ''
      stack_tail = [string]$detail
      version = $ver
      build_id = $bv
      provider = 'wallpaper'
      day = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
      kind = $kind
      severity = $severity
    }
    if (-not $global:BwNoDevice) { $row['device'] = (Get-BwDeviceId) }
    try {
      $envf = Get-BwEnvFacts
      foreach ($k in $envf.Keys) { $row[$k] = $envf[$k] }
    } catch {}
    $line = ($row | ConvertTo-Json -Compress)
    $sent = (& $post $line)
    if (-not $sent -and ($row.Contains('host') -or $row.Contains('device'))) {
      # 库里可能还没建 device / 环境列：把「可选列」一次全剥掉重发，绝不因为多一列丢整条
      foreach ($k in @('host', 'os_name', 'ps_ver', 'dotnet', 'webview2', 'screen',
                       'tz', 'ui_lang', 'admin', 'boot_s', 'proxy', 'device')) {
        if ($row.Contains($k)) { $row.Remove($k) }
      }
      if (-not $row.Contains('device')) { $global:BwNoDevice = $true }
      $line = ($row | ConvertTo-Json -Compress)
      $sent = (& $post $line)
    }
    if (-not $sent) { [void]$left.Add($line) }
  }

  # ③ 回写队列（最多留 20 条，防无限堆）
  try {
    if ($left.Count -gt 20) { $left = $left[($left.Count - 20)..($left.Count - 1)] }
    if ($left.Count -gt 0) { [IO.File]::WriteAllText($pend, (($left -join "`n") + "`n"), $enc) }
    elseif (Test-Path -LiteralPath $pend) { Remove-Item -LiteralPath $pend -Force }
  } catch {}
  return $sent
}

function Send-BwScriptHeartbeat {
  # 2026-12-26 用户「上报里带不上脚本热更版本？」：
  # 云端 errors.version 只有两个来源 —— launcher.py 的 VERSION（打进 exe，现为 2.5.12）和
  # menu.ps1 的 $global:BWVersion（2.5.9 常量）。脚本热更版本只写在数据目录 .version（2.5.14），
  # 从来没进过上报，于是「哪些机器升到 2.5.14、还有谁没升」在云端看不见，只能靠事件消失猜。
  # 这里每天发一条 usage 心跳：version = 脚本版本，build_id = 脚本 / 主程序，一台机器一天一条。
  # 节流靠数据目录里的 脚本心跳.json（同一天 + 同版本就不再发）；发送失败会落 上报待发.jsonl，
  # 下一次任何上报顺带补发，绝不因为心跳卡住换图。
  $dir = $global:BWRoot
  if (-not $dir) { return }
  $sv = ''
  try { $sv = [string](Get-BwLocalScriptVer) } catch {}
  if (-not $sv) { return }
  $lv = ''
  try { $lv = [string](Get-BwLauncherVer) } catch {}
  $today = [DateTime]::UtcNow.ToString('yyyy-MM-dd')
  $stamp = Join-Path $dir '脚本心跳.json'
  try {
    if (Test-Path -LiteralPath $stamp) {
      $o = (Get-Content -LiteralPath $stamp -Raw -Encoding UTF8) | ConvertFrom-Json
      if (([string]$o.day -eq $today) -and ([string]$o.ver -eq $sv)) { return }
    }
  } catch {}
  $ok = $false
  try { $ok = Write-BwReportEvent '使用心跳' ('脚本 ' + $sv + ' · 主程序 ' + $lv) 'usage' 'info' $sv ($sv + ' / ' + $lv) } catch { $ok = $false }
  # 发不出去也已经落进 上报待发.jsonl，后面任何一条上报都会顺带补发 —— 所以照样打标记，
  # 免得机器断网时每个节拍都白等一次 HTTP 超时。
  try {
    $e = New-Object System.Text.UTF8Encoding($false)
    $j = '{"day":"' + $today + '","ver":"' + $sv + '","at":"' + [DateTime]::UtcNow.ToString('s') + 'Z","sent":' + ([int][bool]$ok) + '}'
    [IO.File]::WriteAllText($stamp, $j, $e)
  } catch {}
  Log ('脚本心跳: 脚本 ' + $sv + ' / 主程序 ' + $lv + ' 已发送=' + [string]$ok)
}

function New-BwDir([string]$dir) {
  if (-not $dir) { return $false }
  if (Test-Path -LiteralPath $dir) { return $true }
  try { [void][System.IO.Directory]::CreateDirectory($dir); return $true } catch { return $false }
}
# ---- 图片格式的统一口径 ----
# 程序自己下载的只有 .jpg; 但用户往库里丢的照片什么格式都有
# (手机原图 .jpeg、截图 .png、网页存的 .webp ...)。
# 认外来图、浏览库列表都按 $BWImgExt 这个集合认 —— 只认 .jpg 的话,
# 用户丢的 png/webp 会完全隐形: 不标记、不提示、也没人管。
# 「能设成壁纸」的格式是另一个更小的集合 (Windows 换壁纸接口只认这几种)。
$script:BWImgExt  = @('.jpg','.jpeg','.png','.webp','.bmp','.gif','.tif','.tiff')
$script:BWWallExt = @('.jpg','.jpeg','.png','.bmp')
function Test-BwImgFile([string]$name) {
  if (-not $name) { return $false }
  return $script:BWImgExt -contains [System.IO.Path]::GetExtension([string]$name).ToLower()
}
function Test-BwWallFile([string]$name) {
  if (-not $name) { return $false }
  return $script:BWWallExt -contains [System.IO.Path]::GetExtension([string]$name).ToLower()
}
# 列出一个库目录里的图片文件 (不递归, 子目录不算 —— 和 jpg 口径一致)。
function Get-BwPicFiles([string]$dir) {
  if (-not ($dir -and (Test-Path -LiteralPath $dir))) { return @() }
  return @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { Test-BwImgFile $_.Name })
}
function Test-BwRootWritable([string]$root) {
  if (-not $root) { return $false }
  if (-not $global:BWWriteCache) { $global:BWWriteCache = @{} }
  $k = $root.ToUpper()
  if ($global:BWWriteCache.ContainsKey($k)) { return $global:BWWriteCache[$k] }
  $ok = $false
  $probe = Join-Path $root ('.wbwtest_' + [guid]::NewGuid().ToString('N'))
  try {
    [void][System.IO.Directory]::CreateDirectory($probe)
    $ok = $true
  } catch { $ok = $false }
  if ($ok) { try { [System.IO.Directory]::Delete($probe, $true) } catch {} }
  $global:BWWriteCache[$k] = $ok
  return $ok
}
# 「这个盘现在能不能拿来存壁纸」—— 这才是向导真正要回答的问题。
# 判据不是"盘根可写吗", 而是"本程序能不能在这个盘上用自己那个文件夹":
#   * 盘根可写                -> 能 (标准数据盘, 多数机器都是这样)
#   * 盘根不可写但库目录可写  -> 也能 (之前用管理员权限建过一次并已授权; 不该再提示)
#   * 两个都不行              -> 不能, 但可以一键修 (见 Repair-BwBaseDir)
# 分开判很重要: 用户修过一次之后, 不该每次运行都被再问一遍"这个盘要不要修"。
function Test-BwDriveUsable([string]$root) {
  if (-not $root) { return $false }
  $r = $root.TrimEnd('\') + '\'
  if (Test-BwRootWritable $r) { return $true }
  # 这是**老装机布局**盘根库目录(<盘>\微软壁纸助手), 老用户的目录还在原位、
  # 探测按老名保留(2026-10-12 产品改名不动这个兼容点; 新版不再往盘根造这个目录)。
  return (Test-BwWritable (Join-Path $r '微软壁纸助手'))
}
# 盘根写不进去时的一次性修复。
#
# 做法: 用管理员权限(弹一次 UAC) 建出 <盘>\微软壁纸助手\必应 和 \聚焦, 再把"修改"
# 权限**只**给这一个文件夹 —— `Authenticated Users:(OI)(CI)(M)`, 与 Windows 装机时
# 给数据盘根目录写的那条一模一样。
#
# 为什么必须提权: 建这个文件夹本身就要对盘根的写权限, 普通用户没有。
# 为什么授权范围只到这一个文件夹: 不动盘根, 不动盘上任何别的目录 —— 把
# <盘>\微软壁纸助手 删掉就等于完全回退, 不留任何权限改动。这也是它比
# `icacls <盘>\ /grant "Authenticated Users:(M)"` 那种"改整个盘根"做法克制的地方。
#
# 只处理本地盘符; UNC 网络路径这里修不了, 让用户自己先建好文件夹。
# 返回 $true 表示修完并且实测能写。
function Repair-BwBaseDir([string]$base) {
  if (-not $base) { return $false }
  $b = $base.TrimEnd('\')
  if ($b -notmatch '^[A-Za-z]:\\.') { return $false }   # 只认本地盘符 + 至少一层目录
  $bing = Join-Path $b '必应'
  $spot = Join-Path $b '聚焦'
  # 单引号字符串字面量, 顺带把路径里可能出现的单引号转义掉
  $lit = { param($s) "'" + ($s -replace "'", "''") + "'" }
  # 顺序要紧: 先建 $b -> 给 $b 授权 -> 再建子目录。
  # 反过来的话子目录会先继承盘根那条"只读"ACE, 之后还得靠 icacls /T 补救。
  $lines = @(
    '$ErrorActionPreference = ''Stop'''
    ('try { [void][System.IO.Directory]::CreateDirectory(' + (& $lit $b) + ') } catch { exit 2 }')
    ('$null = icacls ' + (& $lit $b) + ' /grant ' + (& $lit 'Authenticated Users:(OI)(CI)(M)'))
    'if ($LASTEXITCODE -ne 0) { exit 3 }'
    ('try { [void][System.IO.Directory]::CreateDirectory(' + (& $lit $bing) + ') } catch { exit 4 }')
    ('try { [void][System.IO.Directory]::CreateDirectory(' + (& $lit $spot) + ') } catch { exit 4 }')
    'exit 0'
  )
  # 提权那一侧的命令行转义太容易出错, 所以落成临时 .ps1 再 -File 执行。
  # 必须带 UTF-8 BOM: 不带 BOM 时 PowerShell 5.1 按 ANSI 读, 中文路径会乱码。
  $tmp = Join-Path $env:TEMP ('wbwfix_' + [guid]::NewGuid().ToString('N') + '.ps1')
  try {
    [System.IO.File]::WriteAllText($tmp, ($lines -join "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
  } catch { return $false }
  $code = -1
  try {
    # 2026-10-10: -File 的值必须显式加引号。PowerShell 5.1 只是把 ArgumentList 数组
    # 按空格拼成命令行, 不会替你补引号 —— 用户名或 %TEMP% 带空格时路径被截断, 提权那
    # 一侧一行都不执行, 界面直接报"没修成"。menu.ps1:65 早就是 ('"{0}"' -f ...) 的正确
    # 写法, 这里和下面 1078 行的升级小助手都漏了。
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -WindowStyle Hidden `
         -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $tmp))
    if ($p) { $code = $p.ExitCode }
  } catch {
    Log ('盘权限修复: 提权被取消或起不来 - ' + $_.Exception.Message)
    $code = -1
  }
  try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch {}
  if ($code -ne 0) { Log ('盘权限修复: 退出码 ' + $code + ' (2/3/4=建目录或授权失败, -1=提权被取消)'); return $false }
  # 盘根那条 ACL 是进程外改的, 进程内缓存里的旧结论作废, 重新实测
  if ($global:BWWriteCache) { $global:BWWriteCache.Remove(($b.Substring(0, 3)).ToUpper()) }
  $ok = ((Test-BwWritable $bing) -and (Test-BwWritable $spot))
  Log ('盘权限修复: ' + $b + ' -> 实测可写=' + $ok)
  return $ok
}
function Get-BwPickRoot {
  if ($global:BWPickRoot) { return $global:BWPickRoot }
  $sys = ''
  try { $sys = ([string]$env:SystemDrive).TrimEnd('\') } catch {}
  $fixed = @(); $net = @()
  try {
    foreach ($dr in [System.IO.DriveInfo]::GetDrives()) {
      try {
        if (-not $dr.IsReady) { continue }
        $n = ([string]$dr.Name).TrimEnd('\')
        if ((-not $n) -or ($n -eq 'A:') -or ($n -eq 'B:')) { continue }
        # 必须是 [PSCustomObject]。写成 [psobject]@{} 或 @{} 得到的是 Hashtable,
        # Sort-Object 取不到 .Free 属性 -> 排序**静默失效**, 结果按枚举顺序倒着来,
        # 实测恒返回 F: (哪怕 E: 的可用空间是它的两倍)。
        $item = [PSCustomObject]@{
          Name     = $n
          Free     = [long]$dr.AvailableFreeSpace
          Sys      = ($n -eq $sys)
          Writable = (Test-BwDriveUsable ($n + '\'))
        }
        if ($dr.DriveType -eq [System.IO.DriveType]::Fixed) { $fixed += $item }
        elseif ($dr.DriveType -eq [System.IO.DriveType]::Network) { $net += $item }
      } catch {}
    }
  } catch {}
  # 优先级: 非系统盘且可写 > 非系统盘 > 任意本地盘 > 可写网络盘 > 任意网络盘
  $pick = @($fixed | Where-Object { -not $_.Sys -and $_.Writable } | Sort-Object Free -Descending)
  if ($pick.Count -eq 0) { $pick = @($fixed | Where-Object { -not $_.Sys } | Sort-Object Free -Descending) }
  if ($pick.Count -eq 0) { $pick = @($fixed | Sort-Object Free -Descending) }
  if ($pick.Count -eq 0) { $pick = @($net | Where-Object { $_.Writable } | Sort-Object Free -Descending) }
  if ($pick.Count -eq 0) { $pick = @($net | Sort-Object Free -Descending) }
  if ($pick.Count -gt 0) { $global:BWPickRoot = ($pick[0].Name + '\') }
  else { $global:BWPickRoot = (Join-Path $env:USERPROFILE 'Pictures') }
  return $global:BWPickRoot
}
# 给首次运行向导用: 列出能拿来存壁纸的盘, 非系统盘排在前面, 同档按可用空间从大到小。
# 只要盘还在、能访问就算候选 —— C 盘以外任何一个盘都可以, 用户自己挑。
function Get-BwDriveChoices {
  $sys = ''
  try { $sys = ([string]$env:SystemDrive).TrimEnd('\') } catch {}
  $list = @()
  try {
    foreach ($dr in [System.IO.DriveInfo]::GetDrives()) {
      try {
        if (-not $dr.IsReady) { continue }
        $n = ([string]$dr.Name).TrimEnd('\')
        if ((-not $n) -or ($n -eq 'A:') -or ($n -eq 'B:')) { continue }
        $net = ($dr.DriveType -eq [System.IO.DriveType]::Network)
        if ((-not $net) -and ($dr.DriveType -ne [System.IO.DriveType]::Fixed)) { continue }
        $list += [PSCustomObject]@{
          Name     = $n
          Free     = [long]$dr.AvailableFreeSpace
          Sys      = ($n -eq $sys)
          Net      = $net
          Writable = (Test-BwDriveUsable ($n + '\'))
        }
      } catch {}
    }
  } catch {}
  if ($list.Count -eq 0) { return @() }
  # 能用的排前面, 其次非系统盘, 同档按可用空间从大到小 —— 第一个就是推荐值。
  # 排序只决定"谁排前面", **不筛掉任何盘**: 所有盘都要在向导里让用户自己选。
  # 原因是"这个盘能不能写"是每台机器各自的权限设置, 不是程序的产品规则;
  # 把用不了的盘从列表里剔除, 用户会以为"这程序不支持我的盘", 那是误导。
  # (v1.2.2 就是这么干的, 属于过度纠正, v1.2.3 改回来。)
  return @($list | Sort-Object @{ Expression = { if ($_.Writable) { 0 } else { 1 } } },
                                  @{ Expression = { if ($_.Sys) { 1 } else { 0 } } },
                                  @{ Expression = { $_.Free }; Descending = $true })
}
# ---- 盘符: 统一只留一个大写字母 ----
# 各处比较盘符时, 一会儿拿到 "C:" 一会儿拿到 "C", 于是 "C" -ne "C:" 恒为真 ——
# 系统盘从来没被排除过。表现是: 明明「图片」文件夹还在系统盘上, 程序却判定
# "你的图片文件夹本来就在系统盘以外", 老老实实把壁纸往 C 盘里塞 ——
# 而那正是绝大多数用户的默认情况 (也是壁纸越攒越多撑满系统盘的由来)。
# 以后比盘符一律走这两个函数, 别再手写 TrimEnd。
# 系统「图片」文件夹自己的名字: 你这台叫「我的图片」, 别人那台可能叫「图片」/「Pictures」。
# 兜底要造文件夹时跟着这台机器的叫法走, 不一刀切写成「图片」——
# 不然明明你自己的图片文件夹叫「我的图片」, 程序却在盘根另造一个「图片」跟它并列。
function Get-BwPicturesLeaf {
  $p = ''
  try { $p = Split-Path (Get-BwPicturesDir) -Leaf } catch { $p = '' }
  if (-not $p) { $p = '图片' }
  return $p
}

function Get-BwSysDriveLetter {
  try { return (([string]$env:SystemDrive).TrimEnd('\').TrimEnd(':')).ToUpper() } catch { return '' }
}
function Get-BwDriveLetter([string]$p) {
  if (-not $p) { return '' }
  if ($p -match '^([A-Za-z]):') { return $Matches[1].ToUpper() }
  return ''
}

# ---- 系统「图片」文件夹的真实位置 ----
# 这个文件夹是可以被改到别处的 (资源管理器里右键「图片」- 属性 - 位置 - 移动),
# 所以不能写死 C:\Users\xxx\Pictures。三档兜底: .NET -> 注册表 -> 主目录下的 Pictures。
function Get-BwPicturesDir {
  if ($global:BWPicturesDir) { return $global:BWPicturesDir }
  $p = ''
  try { $p = [string][Environment]::GetFolderPath('MyPictures') } catch { $p = '' }
  if (-not $p) {
    try {
      $v = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -Name 'My Pictures' -ErrorAction Stop).'My Pictures'
      if ($v) { $p = [Environment]::ExpandEnvironmentVariables([string]$v) }
    } catch {}
  }
  if (-not $p) { $p = (Join-Path $env:USERPROFILE 'Pictures') }
  $global:BWPicturesDir = $p
  return $global:BWPicturesDir
}
# ---- 在非系统盘上找「已经存在的图片文件夹」 ----
# 用户的规矩(2026-09-20): C 盘以外只要已经有放图片的文件夹, 就先定位到那里 ——
#   不要让用户自己挑, 更不要凭空在盘根再造一个「图片」出来。
#   以前的做法是挑一个非系统盘然后建 <盘>\图片\壁纸, 于是明明 F 盘上就有
#   「我的图片」, 盘根还是多出一个空的「图片」—— 用户的话: "它要造反吗?"。
# 只读扫描: 只看每个非系统盘的**根目录一层**, 只用"里面有没有 jpg"下判断,
# 全程不建任何目录 (Test-BwWritable 会建目录, 这里一个都不许调)。
function Test-BwHasJpg([string]$dir) {
  if (-not $dir) { return $false }
  if (-not (Test-Path -LiteralPath $dir)) { return $false }
  # 只看第一张就够: 上万张图的文件夹也能瞬间给结论, 不用把目录数完
  $one = @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue | Select-Object -First 1)
  return ($one.Count -gt 0)
}
function Test-BwDriveRoot([string]$p) {
  if (-not $p) { return $false }
  return ($p.TrimEnd('\') -match '^[A-Za-z]:$')
}
# ---- 「这个地方该不该放」 ----
# 用户 2026-09-22 的要求（他表弟机器上的真实事故）：程序得自己判断
# 「哪些地方可以放，哪些地方不能乱放」，不能把图库安顿进别人的资料/工作目录。
# 事故经过：表弟的「图片」文件夹在 C 盘，程序就去别的盘找现成图片文件夹，
# E 盘上 `V9筑龙资料云南版\图片` 里正好有一张 jpg，程序就把库建成了
# `E:\V9筑龙资料云南版\图片\壁纸` —— 住进了他的**资料目录**里，还建了「必应」。
#
# 判据刻意只看结构、不看盘符（盘符在别人机器上什么情况都有）：
#   1) 沿着 base 往上追，任何一层目录名带「资料/教程/课程/素材/项目/工程/源码/备份」
#      这类词 -> 那是别人的工作目录，不放；
#   2) base 的上上层（也就是「图片」文件夹所在的那一层，盘根除外）里混着
#      非图片文件（文档/表格/PDF/安装包/程序文件）-> 那是资料区，不放。
# 返回空串 = 没意见；返回一段人话 = 不许放，理由要显示给用户看。
# 注意：只约束**程序自动挑位置**这一步；用户在向导/设置里手动指定一个路径不受限制
# （那是他自己的决定，程序不能替他做主）。
function Test-BwUnsafePlace([string]$base) {
  if (-not $base) { return '' }
  $b = $base.TrimEnd('\')
  $pic = Split-Path $b -Parent                 # 「图片」那一层
  if (-not $pic) { return '' }
  # 1) 名字像资料/工作目录
  $badWords = @('资料', '教程', '课程', '课件', '素材', '项目', '工程', '源码', '代码', '备份', '存档', '培训', '标书', '图纸', '课件')
  $cur = $pic
  $depth = 0
  while ($cur -and ($depth -lt 6)) {
    $nm = ''
    try { $nm = Split-Path $cur -Leaf } catch { $nm = '' }
    if (-not $nm) { break }                    # 到盘根（X:\）了，Leaf 为空 -> 停
    foreach ($w in $badWords) {
      if ($nm.Contains($w)) { return ('「' + $nm + '」看着是资料/工作目录，不是放图的地方') }
    }
    $cur = Split-Path $cur -Parent
    $depth++
  }
  # 2) 「图片」文件夹的上家是普通目录，且里面混着非图片文件
  $gp = Split-Path $pic -Parent
  if ($gp -and -not (Test-BwDriveRoot $gp)) {
    $other = @(Get-ChildItem -LiteralPath $gp -File -ErrorAction SilentlyContinue |
               Where-Object { -not (Test-BwImgFile $_.Name) } | Select-Object -First 1)
    if ($other.Count -gt 0) {
      $gn = ''
      try { $gn = Split-Path $gp -Leaf } catch { $gn = '' }
      return ('「' + $gn + '」里混着文档/安装包这类文件，不是专门放图的地方')
    }
  }
  return ''
}
# ---- 把已有的图库搬到新位置（2026-09-22 加） ----
# 用途：图库被放在不该放的地方（例如别人的资料目录里），用户按 [S] -> [3] 换位置后，
# 已经下载的图不用重下 —— 把 <旧>\必应 和 <旧>\聚焦 里的图搬过去。
# 安全底线（必须在，因为这是往用户的目录里动文件）：
#   * 只搬图片文件（Test-BwImgFile 认的那几种），别的文件一个字都不动；
#   * 目标已存在同名文件 -> 跳过，绝不覆盖；
#   * 源目录清空了才删它，而且用**非递归**删除 —— 里面有别的东西时它会失败，
#     正好当保险丝：删不掉就说明还留着用户的文件，那就留着；
#   * 上面两层都空了，才把程序自己建的「壁纸」那层删掉（同样只删空的）。
# 返回搬过去的图片张数。
function Move-BwLibraryFiles([string]$fromBase, [string]$toBase) {
  if (-not ($fromBase -and $toBase)) { return 0 }
  $fb = $fromBase.TrimEnd('\'); $tb = $toBase.TrimEnd('\')
  if ($fb.ToUpper() -eq $tb.ToUpper()) { return 0 }
  if (-not (Test-Path -LiteralPath $fb)) { return 0 }
  $moved = 0
  # 四个图源平级: 必应 / 聚焦 / 万象 / 随拍 都要搬, 库目录之外的文件夹一个字都不碰。
  # 自定义过 src_*_dir 的源不在 <base> 下, 下面 Test-Path 会自然跳过, 不会被乱搬。
  $names = @('必应', '聚焦')
  try {
    foreach ($sdef in @(Get-BwSourceDefs)) {
      $sn = [string]$sdef.Name
      if ($sn -and ($names -notcontains $sn)) { $names += $sn }
    }
  } catch {}
  foreach ($nm in $names) {
    $src = Join-Path $fb $nm
    $dst = Join-Path $tb $nm
    if (-not (Test-Path -LiteralPath $src)) { continue }
    if (-not (New-BwDir $dst)) { continue }
    $pic = @(Get-ChildItem -LiteralPath $src -File -ErrorAction SilentlyContinue | Where-Object { Test-BwImgFile $_.Name })
    foreach ($f in $pic) {
      $to = Join-Path $dst $f.Name
      if (Test-Path -LiteralPath $to) { continue }
      try { [System.IO.File]::Move($f.FullName, $to); $moved++ } catch {}
    }
    $left = @(Get-ChildItem -LiteralPath $src -Force -ErrorAction SilentlyContinue)
    if ($left.Count -eq 0) { try { [System.IO.Directory]::Delete($src, $false) } catch {} }
  }
  $still = 0
  foreach ($nm in $names) { if (Test-Path -LiteralPath (Join-Path $fb $nm)) { $still++ } }
  if ($still -eq 0) { try { [System.IO.Directory]::Delete($fb, $false) } catch {} }
  return $moved
}
function Find-BwExistingBase {
  $sys = Get-BwSysDriveLetter
  $picNames = @('图片', '我的图片', 'Pictures', '照片', 'Images', '图库')
  $best = ''; $bestScore = -1; $bestWhy = ''
  try {
    foreach ($dr in [System.IO.DriveInfo]::GetDrives()) {
      try {
        if (-not $dr.IsReady) { continue }
        if ($dr.DriveType -ne [System.IO.DriveType]::Fixed) { continue }
        $root = ([string]$dr.Name).TrimEnd('\')          # 形如 F:
        $drv  = $root.TrimEnd(':').ToUpper()
        if (-not $drv -or ($drv -eq $sys)) { continue }   # 系统盘不参与
        # 1) 盘根就有个「壁纸」并且里面有图 -> 那已经是现成的库, 直接用
        $wp = Join-Path $root '壁纸'
        if ((Test-BwHasJpg $wp) -and 110 -gt $bestScore) {
          $bestScore = 110; $best = $wp
          $bestWhy = $drv + ': 上已经有放壁纸的文件夹'
        }
        # 2) 这一档: 盘上散着图片文件, 但没专门建图片文件夹 —— 那这个盘就是拿来放图的,
        #    壁纸归到它的「图片\壁纸」下。用户的意思: 一个现成的图片文件夹都没有时,
        #    程序自己造一个, 而不是退回系统盘。
        if (Test-BwHasJpg $root) {
          if (20 -gt $bestScore) {
            $bestScore = 20
            $best = (Join-Path $root ((Get-BwPicturesLeaf) + '\壁纸'))
            $bestWhy = $drv + ': 上散着图片文件, 但没有专门的图片文件夹'
          }
        }
        # 3) 已有的图片文件夹: 下面带「壁纸」子目录且里面有图 > 里面有图 > 空文件夹
        foreach ($nm in $picNames) {
          $p = Join-Path $root $nm
          if (-not (Test-Path -LiteralPath $p)) { continue }
          $sub = Join-Path $p '壁纸'
          $sc = 10
          $why = $drv + ': 上本来就有「' + $nm + '」文件夹'
          # 库是两层: <图片>\壁纸\必应 / 聚焦 / 万象 / 随拍。只数「壁纸」这一层会漏 ——
          # 那层只有子目录, 一张图都没有, 于是真正存着图的库被当成空文件夹。
          $hasLib = ((Test-BwHasJpg $sub) -or (Test-BwHasJpg (Join-Path $sub '必应')) -or (Test-BwHasJpg (Join-Path $sub '聚焦')) -or (Test-BwHasJpg (Join-Path $sub '万象')) -or (Test-BwHasJpg (Join-Path $sub '随拍')))
          if ($hasLib) { $sc = 100; $why = $why + ', 里面还留着以前下载的壁纸' }
          elseif (Test-BwHasJpg $p) { $sc = 50 }
          if ($sc -gt $bestScore) { $bestScore = $sc; $best = (Join-Path $p '壁纸'); $bestWhy = $why }
        }
        # 深度 2: 盘根下面一层里再找一遍。
        # 2026-09-22 修: 以前这里是"只要 <盘>\<某目录>\图片 里有一张 jpg"就认定它是
        # 本机的图片文件夹（打 45 分）。结果在用户表弟的机器上，E 盘那个
        # 「V9筑龙资料云南版\图片」正好有一张图，程序就把图库安顿进了他的**资料目录**，
        # 还在里面建了「壁纸\必应」。用户的原话：应该自动判断哪些地方可以放、
        # 哪些地方不能乱放 —— 只凭"有一张图"就下判断太草率，别人的资料盘里
        # 本来就可能存着几张图。
        # 现在只有**已经存在本程序自己的库结构**（壁纸\必应 或 \聚焦 里有图）才复用，
        # 那说明这台机器以前确实把它当库用；光有几张散图一律不再采纳。
        # 另外再加一道 Test-BwUnsafePlace：就算是老库，落在资料/工作目录里也不再回收。
        $subs = @(Get-ChildItem -LiteralPath ($root + '\') -Directory -ErrorAction SilentlyContinue | Select-Object -First 40)
        foreach ($sd in $subs) {
          foreach ($nm in $picNames) {
            $p2 = Join-Path $sd.FullName $nm
            if (-not (Test-Path -LiteralPath $p2)) { continue }
            $sub2 = Join-Path $p2 '壁纸'
            $hasLib2 = ((Test-BwHasJpg $sub2) -or (Test-BwHasJpg (Join-Path $sub2 '必应')) -or (Test-BwHasJpg (Join-Path $sub2 '聚焦')))
            if (-not $hasLib2) { continue }                         # 不是我们自己的库 -> 不碰
            if (Test-BwUnsafePlace $sub2) { continue }               # 落在资料目录里 -> 不用
            $why2 = $drv + ': 上的「' + $sd.Name + '\' + $nm + '」, 里面还留着以前下载的壁纸'
            if (95 -gt $bestScore) { $bestScore = 95; $best = $sub2; $bestWhy = $why2 }
          }
        }
      } catch {}
    }
  } catch {}
  if ($bestScore -lt 0) { return $null }
  return [PSCustomObject]@{ Base = $best; Why = $bestWhy }
}
# ---- 壁纸默认放「图片」文件夹里的「壁纸」----
# 用户的安排: 壁纸就该归在图片库里, 不要再往盘根丢一个 X:\微软壁纸助手。
# 但有个现实问题: 图片文件夹默认就在系统盘 (C:\Users\xxx\Pictures),
#   壁纸每天都攒, 几年下来好几个 GB, 会把系统盘撑满。所以:
#     * 图片文件夹在系统盘以外 -> 直接用 <图片>\壁纸 (尊重用户自己的安排)
#     * 图片文件夹在系统盘     -> 先找 C 盘以外**已经存在**的图片文件夹, 用它下面的「壁纸」;
#                                 一个都找不到, 才挑一个非系统盘用 <盘>\图片\壁纸
#     * 这台机器只有系统盘     -> 只能用 <图片>\壁纸, 并在向导里说清楚
# 挑盘的规则沿用 Get-BwPickRoot (非系统盘优先、可写优先、可用空间降序)。
function Get-BwDefaultBase {
  if ($global:BWDefaultBase) { return $global:BWDefaultBase }
  $pic = Get-BwPicturesDir
  $sys = Get-BwSysDriveLetter
  $drv = Get-BwDriveLetter $pic
  if ($drv -and ($drv -ne $sys)) {
    $global:BWDefaultBase = (Join-Path $pic '壁纸')
    $global:BWBaseReason  = '你的「图片」文件夹本来就在系统盘以外'
  } else {
    $found = Find-BwExistingBase
    if ($found) {
      $global:BWDefaultBase = $found.Base
      $global:BWBaseReason  = '「图片」文件夹在系统盘上, 而' + $found.Why + ' —— 壁纸归到它下面, 不再多造一个文件夹'
    } else {
      # 一个现成的图片文件夹都没有: 就放在「图片」文件夹自己的位置下面, 不再另起一条路径。
      # (以前这里是挑一个非系统盘凭空造 <盘>\图片\壁纸 —— 那正是用户说的"它要造反吗":
      #  明明盘上就有「我的图片」, 盘根却多出一个空的「图片」跟它并列。)
      # 目录不存在没关系, 建库的时候会自己创建出来。
      $global:BWDefaultBase = (Join-Path $pic '壁纸')
      $global:BWBaseReason  = '这台机器上没找到别的现成图片文件夹, 就放在你的「图片」文件夹里, 不再另外造一个'
    }
  }
  return $global:BWDefaultBase
}
function Get-BwDefaults {
  if ($global:BWDefaults) { return $global:BWDefaults }
  $base = Get-BwDefaultBase
  $global:BWDefaults = [PSCustomObject]@{
    base      = $base
    bing      = (Join-Path $base '必应')
    spotlight = (Join-Path $base '聚焦')
    reason    = $global:BWBaseReason
  }
  return $global:BWDefaults
}
# 目录不存在就建。建不成(权限/盘被拔了)返回 $false, 让调用方说人话, 而不是抛一堆栈。
function Ensure-BwDirs {
  $c = Get-BwConfig
  [void](New-BwDir $c.bing_save_dir)
  [void](New-BwDir $c.spotlight_save_dir)
  # 万象 / 随拍现在是"模式"(与必应、聚焦并列的独立图库), 不再是可选插件:
  # 两个文件夹一律自动生成, 与开关无关 —— 用户要求"图片库也是自动生成两个独立的文件夹"。
  foreach ($def in @(Get-BwSourceDefs)) {
    $d = Get-BwSrcDir $c $def.Key
    if ($d) { [void](New-BwDir $d) }
  }
  return [bool](Test-Path -LiteralPath $c.bing_save_dir)
}
# 真写一个临时文件再删, 比只看目录能不能访问准。
# 全程 .NET —— 之前用 New-Item/Set-Content/Remove-Item 的 -LiteralPath,
# 本机 New-Item 没这个参数会抛异常, 于是所有目录都被判成不可写(假阴性)。
function Test-BwWritable([string]$dir) {
  if (-not $dir) { return $false }
  if (-not (New-BwDir $dir)) { return $false }
  try {
    $t = Join-Path $dir ('.wtest_' + [guid]::NewGuid().ToString('N'))
    [System.IO.File]::WriteAllText($t, 'x', [System.Text.Encoding]::ASCII)
    [System.IO.File]::Delete($t)
    return $true
  } catch { return $false }
}
function Get-BwConfig {
  $c = $null
  if (Test-Path $global:CfgPath) { try { $c = Get-Content $global:CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
  # 2026-10-24(冷启动速度): 算"默认保存位置"要扫盘找「图片」文件夹(实测约 200 ms),
  # 而已经装过的用户 config.json 里两个目录都写着 —— 这条路径根本用不到默认值。
  # 改成**真缺字段时才去算**, 面板/后台每次启动都少等这 200 ms。老配置的兜底行为一个字都没变。
  $d = $null
  if (-not $c) {
    $freshCfg = $true   # 2026-10-12: 标记"config.json 原本不存在"(给下面 bing_cap 定默认用)
    $d = Get-BwDefaults
    $c = New-Object PSObject
    Add-Member -InputObject $c NoteProperty bing_save_dir $d.bing -Force
    Add-Member -InputObject $c NoteProperty spotlight_save_dir $d.spotlight -Force
    # 2026-10-10 晚: 默认从 uhd 改成 auto —— 按屏幕物理分辨率挑档。
    # 理由(用户提出): 1080p 屏的用户原来也在下 4K 图(3-6 MB/张), 纯占硬盘;
    # auto 档在 1080p 屏只下 1920x1080(约 1-2 MB/张), 画质在自己屏上看不出差别。
    Add-Member -InputObject $c NoteProperty resolution_mode 'auto' -Force
  }
  if (-not $c.bing_save_dir) {
    if (-not $d) { $d = Get-BwDefaults }
    Add-Member -InputObject $c NoteProperty bing_save_dir $d.bing -Force
  }
  if (-not $c.spotlight_save_dir) {
    # 默认放必应库旁边; 必应库要是在盘根, 就退回 "<盘>\聚焦"
    $par = Split-Path $c.bing_save_dir -Parent
    if ($par) { Add-Member -InputObject $c NoteProperty spotlight_save_dir (Join-Path $par '聚焦') -Force }
    else {
      if (-not $d) { $d = Get-BwDefaults }
      Add-Member -InputObject $c NoteProperty spotlight_save_dir $d.spotlight -Force
    }
  }
  # 2026-10-10 晚: 默认 'auto' —— 按屏幕挑档、省硬盘(见上面那段说明)。
  # 已经有 config.json 的用户不受影响: 他文件里写着 uhd 就还是 uhd, 只补缺失的字段。
  if (-not $c.resolution_mode) { Add-Member -InputObject $c NoteProperty resolution_mode 'auto' -Force }
  if (-not $c.spotlight_per_cycle) { Add-Member -InputObject $c NoteProperty spotlight_per_cycle 6 -Force }
  if (-not $c.cycle_minutes) { Add-Member -InputObject $c NoteProperty cycle_minutes 30 -Force }
  # 壁纸填充方式。默认 fill(填充) —— 与 v1.3.0 及更早的行为一致, 老用户升级后桌面不会变样。
  if (-not $c.wallpaper_style) { Add-Member -InputObject $c NoteProperty wallpaper_style 'fill' -Force }
  # 只在收藏里轮换。默认关。
  if (-not $c.fav_only) { Add-Member -InputObject $c NoteProperty fav_only $false -Force }
  # 必应模式: 只换必应(每天一张), 不轮换聚焦。默认关。
  # 2026-10-20 用户要求(与 GitHub #1 用户爱卡生同一诉求): 只想每天看必应当日图。
  if (-not $c.PSObject.Properties['bing_only']) { Add-Member -InputObject $c NoteProperty bing_only $false -Force }
  # 轮换模式(2026-11 新增·两免 Key 图源各自成模式): focus=混合池(聚焦+必应+开着的新图源+本地,
  # 半小时随机切换); bing=必应每日一张; commons=只轮万象库(独立循环, 对标聚焦随机切换);
  # picsum=只轮随拍库(同上)。默认 focus(老行为)。老配置只有 bing_only 时由 Get-BwMode 推导。
  # 老配置没有 wallpaper_mode: 必须按老字段 bing_only 推导, 否则老用户开着必应模式
  # 升级后会被静默打回聚焦模式(桌面突然开始半小时乱换)。
  if (-not $c.PSObject.Properties['wallpaper_mode']) {
    $wm = 'focus'
    if ($c.bing_only) { $wm = 'bing' }
    Add-Member -InputObject $c NoteProperty wallpaper_mode $wm -Force
  }
  # 两个字段必须同口径: 后台/前端还有多处直接读 bing_only(24 小时节奏、tick、历史筛选)。
  # 手改 config.json 只写了一个时, 这里以 wallpaper_mode 为准把另一个对齐。
  $wmNow = ([string]$c.wallpaper_mode).Trim().ToLower()
  if (@('focus','bing','commons','picsum','wallhaven') -notcontains $wmNow) { $wmNow = 'focus' }
  Add-Member -InputObject $c NoteProperty wallpaper_mode $wmNow -Force
  Add-Member -InputObject $c NoteProperty bing_only ([bool]($wmNow -eq 'bing')) -Force
  if (-not $c.PSObject.Properties['desktop_shortcut']) { Add-Member -InputObject $c NoteProperty desktop_shortcut 'on' -Force }
  # 图库上限: 聚焦库最多留多少张。超了就把**已经看过**的最老的几张移进回收站。
  # 没看过的一律不动 —— 那是等着换的, 删了就得重新下载。
  # 0 = 不限(老样子, 只增不减)。
  # 2026-10-09 用户要求: 默认从 100 上调到 200。理由 —— 聚焦源池总共就 800+ 张、官方每天
  # 只新增有限几张, 库越大、同样的图轮到第二次的间隔就越长(库 200 张 + 30 分钟一轮 ≈ 4 天才
  # 轮一遍)。**只改新装的默认值**: 已经有 config.json 的用户保持他自己那份, 不覆盖。
  if (-not $c.PSObject.Properties['lib_cap']) { Add-Member -InputObject $c NoteProperty lib_cap 200 -Force }
  # 必应库上限(2026-10-10 晚·用户提出「怕别的用户硬盘小」): 必应库原来**没有上限**,
  # 一天一张、4K 档一年就是约 1.4 GB, 几年攒成几个 GB 也没人管。
  # 默认跟图库上限一样 200 张; 超了同样把「已经看过的、最老的」移进回收站(能还原)。
  # 0 = 不限。想让它长期攒图就调大(菜单 [S] → [b])。
  # 2026-10-12 (审查 P1·用户拍板 A 案): **老用户**缺这个字段时补 0(不限) ——
  # 原来一律补 200, 等于攒了几年必应存档的人在下一次换图时被**静默批量移进回收站**,
  # 太惊吓。只有全新 config(这台机器第一次装)才默认 200; 老用户想省硬盘随时菜单 [S]→[b] 调小。
  if (-not $c.PSObject.Properties['bing_cap']) { Add-Member -InputObject $c NoteProperty bing_cap $(if ($freshCfg) { 200 } else { 0 }) -Force }
  # ---- 聚焦源池的三道闸 (2026-10-09 用户要求: 别把 800+ 张的源池一次抽干) ----
  # fetch_round_cap : 单轮最多抓几张(硬上限; 想一次抓更多也不给, 源池要慢慢放)
  # fetch_day_cap   : 每天最多抓几张(跨菜单/后台/向导统一算, 换天归零)
  # recycle_min_days: 老图回收的最小间隔(同一张图至少这么多天不再出现)
  if (-not $c.PSObject.Properties['fetch_round_cap'])  { Add-Member -InputObject $c NoteProperty fetch_round_cap 6 -Force }
  if (-not $c.PSObject.Properties['fetch_day_cap'])    { Add-Member -InputObject $c NoteProperty fetch_day_cap 80 -Force }
  # 2026-11-16 新增: 聚焦接口按区域轮换取图。原来没有这个字段时退化成**只有 cn 一个区域** ——
  # 官方每个区域一天只推 1 张，单区域意味着一整天只有那几张可下，抽 24 次也只成 1 张，
  # 队列永远补不满、每轮都得救急。实测 10 个区域 7 秒能拿到 9 张不重复的 4K 图。
  # 2026-11-16 再扩到 40 个区域: 实测 40 区域 27.9 秒 0 失败、37 张不重复 slug，
  # 是把"官方在推的素材"尽量一次捞全的唯一办法(同一批素材全球复用, 区域越多捞得越全)。
  # 字段缺失 = 用这份默认(老用户也会被补上)；想只留某几个区域就手改 config.json 的数组。
  if (-not $c.PSObject.Properties['spotlight_regions']) {
    Add-Member -InputObject $c NoteProperty spotlight_regions @(
      'cn|zh-CN','us|en-US','jp|ja-JP','gb|en-GB','de|de-DE','fr|fr-FR','ca|en-CA','au|en-AU','nz|en-NZ','it|it-IT',
      'es|es-ES','nl|nl-NL','se|sv-SE','no|nb-NO','dk|da-DK','fi|fi-FI','pl|pl-PL','pt|pt-PT','gr|el-GR','tr|tr-TR',
      'in|en-IN','sg|en-SG','hk|zh-HK','tw|zh-TW','kr|ko-KR','br|pt-BR','mx|es-MX','za|en-ZA','ae|en-AE','th|th-TH',
      'my|en-MY','id|id-ID','ph|en-PH','vn|vi-VN','ie|en-IE','ch|de-CH','at|de-AT','be|nl-BE','cz|cs-CZ','hu|hu-HU'
    ) -Force
  }
  if (-not $c.PSObject.Properties['recycle_min_days']) { Add-Member -InputObject $c NoteProperty recycle_min_days 30 -Force }
  # 2026-10-09: 两个试过的图源因"出的图不适合当壁纸"已按用户决定摘除, 上面这些配置键
  # (各自的开关 / 关键词 / 库容上限 / 画质线 / 只收横图)不再补默认值。
  # 用户机器上那份 config.json 里的旧字段**一个字节都不动** —— 读不到就不生效。
  # ---- 不放大显示 (2026-10-09 用户要求: "体验感不能减") ----
  # 两道线, 一个源的画质口径就是这两句话:
  #   *_min_width  : **能进候选的最低线** —— 比它窄的图直接跳过(太小的画放中间也不好看);
  #   *_full_width : **能满屏铺满的线** —— 到了这条线才走老的 fill(裁剪铺满, 最锐);
  #                  卡在两条线中间的走"不放大": 原图 1:1 居中 + 四周同一张图放大模糊作底。
  # 每张图的两道宽度线由各图源自己给(见 Get-BwSrcWidthCfg): 比最低线窄的不收,
  # 到了满屏线才裁剪铺满, 卡在中间的走"不放大"。0 = 不限(那一道门槛不生效)。
  # 不放大显示(默认开): 不到满屏线的图**绝不拉大** —— 糊的唯一来源就是拉大。
  # 关掉它就退回老样子(一律 fill, 小图会被放大), 留给"我就爱铺满"的用户。
  # 2026-10-23 用户要求: 桌面壁纸就是要满屏 —— 默认改成 'off'(拉大铺满)。
# 原来默认 'on' = 比屏幕小的图 1:1 居中 + 四周同图模糊; 1920 宽的图放到 2560 屏上
# 看着像"没铺满"。想要旧观感的人可以在控制台把「小图不放大」打开。
if (-not $c.PSObject.Properties['art_fit_mode']) { Add-Member -InputObject $c NoteProperty art_fit_mode 'off' -Force }
  # 2026-12-15 新增: 全屏程序在前台 / 笔记本用电池 -> 到点也不换图(不消耗库存, 恢复后第一轮立刻补换)。
  # 默认都开 —— 换了也看不见的时候不换, 这本就是用户认同的口径(对标开源动态壁纸引擎的省资源做法)。
  # 想关: 面板「设置 → 换图」里两个开关关掉, 或手改 config.json 写 off / false / 0 / 关。
  if (-not $c.PSObject.Properties['pause_fullscreen']) { Add-Member -InputObject $c NoteProperty pause_fullscreen 'on' -Force }
  if (-not $c.PSObject.Properties['pause_battery'])    { Add-Member -InputObject $c NoteProperty pause_battery 'on' -Force }
  # 2026-12-18 (GitHub #10 用户诉求「收藏 + 新增图里随意轮」): 轮换口径。
  #   $false = 老行为: 当前模式那个库优先, 用尽才串别的库(收藏库和必应库基本不混);
  #   $true  = 跨库打散: 当前模式的库 + 所有启用图源的库 + 收藏 + 必应存档合成一个池,
  #            随机打散后排队, 不设"本库优先"。
  # 默认关 —— 一天换一次的人多半还是想要顺序, 想随机的自己去面板打开。
  if (-not $c.PSObject.Properties['mix_pool']) { Add-Member -InputObject $c NoteProperty mix_pool $false -Force }
  # 2026-12-18 (GitHub #11 「图太小、想一行三张」): 图库密度。
  #   standard = 现状(每格 >=152px, 屏越宽一行越多); large = 大图(每格 >=300px, 1080p 一行 3~4 张,
  #   缩略图上的三个按钮常显不用悬停)。只影响面板怎么画, 不碰换图/抓取/裁剪任何逻辑。
  if (-not $c.PSObject.Properties['gallery_density']) { Add-Member -InputObject $c NoteProperty gallery_density 'standard' -Force }
  # 本地文件夹图源(2026-10-24 UI 整改新增): 一个目录路径。空串 = 不用这个图源。
  # 老配置里没有这个字段 = 空串 = 行为与以前完全一样(不扫目录、不进队列、不删用户文件)。
  if (-not $c.PSObject.Properties['local_src_dir']) { Add-Member -InputObject $c NoteProperty local_src_dir '' -Force }
  # 面板观感(2026-10-25 修「主题/配色换次开机就丢」): 明暗档 + 主色。
  # 原来只存在浏览器 localStorage 里, 而面板端口是每次开机现抢的随机口(实测 10845 -> 38919),
  # 端口一变就是另一个 origin, 存的东西再也读不出来, 用户选过的明暗等于静默丢失。
  # 现在用户点一次就落进 config.json, 出页面时注入回去(见 / 的 HTML 处理分支)。
  # **故意不补默认值**: 字段不存在 = "这人从没在面板上选过观感", 页面就该回落到他自己
  # 浏览器里的旧 localStorage(升级那一刻观感不变); 补个 'auto' 反而会把老用户的选择顶掉。
  # 单张图下载超时(秒)。这是**单张**的硬期限(Save-BwUrlToFile 每下载一张都重新计时, 不是整轮总额度)。
  # 万象大图经常返回未缩放的原图(3~4 MB), 实测 27~48 秒才能下完; 20 秒太短会把能下成的图
  # 也判超时丢弃。提到 90 秒: 后台补货时慢图也能下完, 且不挡前台换图(前台只从库里取已下好的)。
  # 同一个源连着两张超时才本轮不再取它(见 Invoke-BwSrcFetch)。改大/改小都在 [S] 里。
  if (-not $c.PSObject.Properties['src_timeout_sec']) { Add-Member -InputObject $c NoteProperty src_timeout_sec 90 -Force }
  # 队列里的图换完之后, 要不要自动下一批新图? 默认**关**:
  # 库里现有的图轮着用就够了, 不过程序自己跑去下载一堆, 库越攒越大。
  # 想要不断有新图就到菜单里打开它。
  if (-not $c.PSObject.Properties['auto_fetch']) { Add-Member -InputObject $c NoteProperty auto_fetch $false -Force }
  # 数值护栏: 读出来的同时就夹回允许范围 —— 不管是菜单里填的, 还是有人直接
  # 手改 config.json 写进去的。这样"菜单显示的"和"后台真正按的"永远一致,
  # 排错时不用再猜是哪一份数据在骗人。
  foreach ($k in @($global:BwLimit.Keys)) {
    if ($c.PSObject.Properties[$k]) {
      $c.PSObject.Properties[$k].Value = (Limit-BwNum $c.PSObject.Properties[$k].Value $k)
    }
  }
  return $c
}
# ---- 原子写: 状态文件一律"先写临时文件 -> 校验 -> 再原子替换" (2026-10-09 审查 H-7) ----
# 为什么必须这样: state.json / config.json 原来是 [IO.File]::WriteAllText 直接盖原文件。
# 写到一半被强杀(升级小助手的兜底强杀)、断电、磁盘写满, 原文件就只剩半截 JSON ——
# 下次读解析失败, Get-BwState 把版本当 0 直接重置: 收藏夹、队列、看过名单、换图进度
# 一声不吭全没了。改成原子写之后, 最坏情况是"这一次没写进去", 旧文件一个字节都没被动过。
# 返回 $true = 真的换成新的了; $false = 保持原样(原因已写进日志, 旧文件仍在)。
function Save-BwTextAtomic([string]$path, [string]$text) {
  # 2026-10-12 (审查 P1): 临时文件名带上本进程 PID —— 菜单与守护进程并发写同一份
  # state.json 时共用一个 .tmp 会互相覆盖、还互相删(校验不过的一方顺手把对方的 tmp 删了)。
  # 恢复侧(Repair-BwDamagedState)同步改成按 '<名>*.tmp' 找最新的一份。
  $tmp = $path + '.' + $PID + '.tmp'
  try {
    [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    # 写完先读回来比一遍再替换: 磁盘满/配额到顶会写出一个 0 字节的"成功"文件,
    # 不校验的话照样会把坏文件替换过去 —— 那就白原子了。
    $back = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)
    if ($back -ne $text) { throw ('临时文件校验不一致 (写入 ' + $text.Length + ' 字符, 读回 ' + $back.Length + ' 字符)') }
    if (Test-Path -LiteralPath $path) {
      # File.Replace = 同一卷内的原子替换 (原文件的属性与 ACL 也保留)。
      # !! 第三个参数必须写 [NullString]::Value, **不能写 $null**: PowerShell 会把 $null
      # 当空字符串传下去, .NET 直接抛"路径的形式不合法", 于是每一次写都以失败告终、
      # 旧文件被原样保留 —— 表面看"原子写真安全", 实际是"配置/进度根本存不下去"。
      # (2026-10-09 自测抓出来的: config.json 里的 update_url 死活存不进去。)
      [System.IO.File]::Replace($tmp, $path, [NullString]::Value)
    } else {
      [System.IO.File]::Move($tmp, $path)
    }
    # 最后再读回来核一遍: 落盘的字节必须跟我们写的一模一样。
    # 少了这一步, 上面任何一环静默失败都会变成"用户改了设置、程序却当没听见"。
    $again = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    if ($again -ne $text) { throw ('替换后读回的内容不一致 (写入 ' + $text.Length + ' 字符, 读回 ' + $again.Length + ' 字符)') }
    return $true
  } catch {
    Log ('写文件失败, 已保留原文件: ' + (Split-Path $path -Leaf) + ' - ' + $_.Exception.Message) 'WARN'
    try { if (Test-Path -LiteralPath $tmp) { [System.IO.File]::Delete($tmp) } } catch {}
    return $false
  }
}
function Save-BwJsonAtomic([string]$path, $obj) {
  return (Save-BwTextAtomic $path ($obj | ConvertTo-Json -Depth 5))
}

function Save-BwConfig([psobject]$c) {
  # 保存前自动备份 config.json.bak (防止用户手改出错后无法回滚)
  if (Test-Path -LiteralPath $global:CfgPath) {
    try { Copy-Item -LiteralPath $global:CfgPath -Destination ($global:CfgPath + '.bak') -Force -ErrorAction SilentlyContinue } catch {}
  }
  # 2026-10-09 (审查 H-7): 改原子写 —— 配置写坏会让程序悄悄退回默认保存位置,
  # 用户看到的是"壁纸怎么突然换地方存了"。
  [void](Save-BwJsonAtomic $global:CfgPath $c)
}

# ---- 数值护栏 ----
# 菜单里那几个用户可以自己填的数字, 都给一个"人还能理解"的范围。
# 限制不是跟用户过不去, 是防止一次手滑把程序搞瘫:
# 换图间隔填到 41.9 亿分钟以上(约 7978 年), 后台算"下次该几点换"时 AddMinutes
# 会越过 DateTime 的上限(9999-12-31)直接抛异常 —— 守护进程当场摔死,
# 表现就是"壁纸再也不换了"。就算没到那个量级, 填几百万分钟也等于永不换图。
# 实测(2026-09-21): 能加的极限是 4193538076 分钟, 4194000000 就崩, 不是猜的。
# 所以做法是**越界夹回边界**, 不是报错退出、也不是把用户打回去重填。
$global:BwLimit = @{
  # 换图间隔(分钟)。太快看着晃眼、也没人看得清一张图; 超过一天就不叫换壁纸了。
  cycle_minutes       = @{ Min = 5; Max = 1440; Def = 30;  Zero = $false }
  # 2026-11-16: 用户不在(空闲超过这个分钟数)就不换图, 0 = 关掉这个判断(老行为)。
  idle_skip_minutes   = @{ Min = 0; Max = 240;  Def = 10;  Zero = $true }
  # 一轮补几张聚焦图。太多了会让一轮补图跑很久, 像卡死。
  spotlight_per_cycle = @{ Min = 1; Max = 50;   Def = 6;   Zero = $false }
  # 图库上限(张)。0 = 不限; 上限卡在 2000, 再多就不是壁纸库而是冷备份了。
  # Def 同步成 200(新装默认值), 手改成读不出来的值时也退到这个数。
  lib_cap             = @{ Min = 5; Max = 2000; Def = 200; Zero = $true  }
  # 必应库上限(张)。0 = 不限; 范围与图库上限一致(4K 图一千张就是好几个 GB)。
  bing_cap            = @{ Min = 5; Max = 2000; Def = 200; Zero = $true  }
  # 聚焦源池保护(2026-10-09): 单轮上限 / 单日上限 / 老图回收间隔。都允许用户手改, 但有范围。
  fetch_round_cap     = @{ Min = 1; Max = 50;   Def = 6;   Zero = $false }
  fetch_day_cap       = @{ Min = 1; Max = 200;  Def = 80;  Zero = $false }
  recycle_min_days    = @{ Min = 1; Max = 3650; Def = 30;  Zero = $false }
  # 每个图源自己的库容上限 / 两道画质宽度线(像素), 由各源的静态定义给键名与默认值
  # (见 Get-BwSourceDefs / Get-BwSrcWidthCfg); 这里只留各源共用的一项。
  # 单张下载超时(秒): **0 = 用默认的 20 秒**(不是"不限" —— 不限就等于被一张慢图卡住整轮);
  # 1~4 抬到 5(再快会误杀正常图床); 上限 300 秒(与老版本写死的值一致)。
  src_timeout_sec     = @{ Min = 0; Max = 300; Def = 20; Zero = $true  }
}

# 把一个值按 kind 夹回合法范围。解析不出来的(被人手改成 "abc")退成默认值。
function Limit-BwNum($v, [string]$kind) {
  $r = $global:BwLimit[$kind]
  if (-not $r) { return 0 }
  $n = -1
  try { $n = [int]$v } catch { $n = -1 }
  if ($n -lt 0) { return $r.Def }
  # 只有明确允许 0 的项(目前就"图库上限 = 不限")才能取 0
  if ($r.Zero -and ($n -eq 0)) { return 0 }
  if ($n -lt $r.Min) { return $r.Min }
  if ($n -gt $r.Max) { return $r.Max }
  return $n
}

# 读"每多少分钟换一张"。各处都走这里, 保证菜单显示的数、后台按的数、
# 以及算出来的"下次几点换", 三者永远是同一个 —— 不出现两套口径。
function Get-BwCycleMinutes($c) {
  return (Limit-BwNum $c.cycle_minutes 'cycle_minutes')
}

# 用户有多久没动键盘鼠标(分钟)。2026-11-16 用户要求: 电脑不是 24 小时开着,
# 休眠/息屏/人不在的时段**不许切壁纸** —— 那时换了也看不见, 白白消耗库里的图。
# 取不到就返回 0(当成在用电脑), 宁可多换一次, 也不许因为一个 API 拿不到就永久不换。
function Test-BwUserIdleMinutes {
  try {
    if (-not ('BwIdle' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class BwIdle {
  [StructLayout(LayoutKind.Sequential)]
  private struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
  [DllImport("kernel32.dll")] private static extern uint GetTickCount();
  public static uint IdleMs() {
    LASTINPUTINFO li = new LASTINPUTINFO();
    li.cbSize = (uint)Marshal.SizeOf(li);
    if (!GetLastInputInfo(ref li)) return 0;
    uint now = GetTickCount();
    // GetTickCount 是 32 位, 49.7 天翻一次; 翻转时 now 会小于 dwTime, 那种情况按 0 处理
    return (now >= li.dwTime) ? (now - li.dwTime) : 0;
  }
}
'@ -ErrorAction Stop
    }
    return [math]::Round(([double]([BwIdle]::IdleMs()) / 60000.0), 1)
  } catch { return 0 }
}

# ---- 全屏程序 / 电池供电: 到点也不换图 (2026-12-15, 对标开源动态壁纸引擎 Sucrose 的省资源口径) ----
# 用户口径: 全屏游戏、全屏视频在前台时换了也看不见; 笔记本拔了电源, 换图纯粹白耗。
# 两条都**不消耗库存**: 只把本轮 $due 压下去, last_swap 不动, 退出全屏 / 插回电源第一轮立刻补换。
# 开关默认都开, 面板「设置 → 换图」里可以单独关; 手改 config.json 写 off / false / 0 / 关 也认。
function Test-BwSwitchOn($v, [bool]$def = $true) {
  if ($null -eq $v) { return $def }
  if ($v -is [bool]) { return [bool]$v }
  $s = ([string]$v).Trim().ToLower()
  if ($s -eq '') { return $def }
  if (@('off','false','0','no','关','否') -contains $s) { return $false }
  return $true
}
# 前台窗口是不是"真全屏"。
# 判据: 铺满整块显示器 **且没有标题栏(WS_CAPTION)**。
# 只看"铺满"会把最大化的浏览器 / Excel 也算成全屏, 那就整天不换图了 —— 用户那边看到的就是
# 「不换壁纸了」。独占全屏和无边框全屏都没有标题栏, 最大化窗口有, 用这条区分最稳。
# 返回一句可读的标识(窗口类名 + 尺寸), 空串 = 不是全屏。
function Test-BwForegroundFullscreen {
  try {
    if (-not ('BwForeground' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public class BwForeground {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
  [DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr hMon, ref MONITORINFO mi);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int idx);
  [DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern int GetClassName(IntPtr h, StringBuilder sb, int max);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  const int GWL_STYLE = -16;
  const int WS_CAPTION = 0x00C00000;
  public static string FullscreenInfo() {
    IntPtr h = GetForegroundWindow();
    if (h == IntPtr.Zero) return "";
    if (!IsWindowVisible(h)) return "";
    StringBuilder sb = new StringBuilder(256);
    GetClassName(h, sb, 256);
    string cls = sb.ToString();
    if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd") return "";
    RECT wr;
    if (!GetWindowRect(h, out wr)) return "";
    IntPtr mon = MonitorFromWindow(h, 2);
    MONITORINFO mi = new MONITORINFO();
    mi.cbSize = Marshal.SizeOf(mi);
    if (!GetMonitorInfo(mon, ref mi)) return "";
    int monW = mi.rcMonitor.Right - mi.rcMonitor.Left;
    int monH = mi.rcMonitor.Bottom - mi.rcMonitor.Top;
    int winW = wr.Right - wr.Left;
    int winH = wr.Bottom - wr.Top;
    if (monW <= 0 || monH <= 0) return "";
    if (winW < (int)(monW * 0.97) || winH < (int)(monH * 0.97)) return "";
    int style = GetWindowLong(h, GWL_STYLE);
    if ((style & WS_CAPTION) != 0) return "";
    return cls + "|" + winW + "x" + winH;
  }
}
'@ -ErrorAction Stop
    }
    return [string][BwForeground]::FullscreenInfo()
  } catch { return '' }
}
# 是不是正在用电池。ACLineStatus: 0=用电池, 1=接电源, 255=未知。只有明确"用电池"才算, 未知一律不拦。
function Test-BwOnBattery {
  try {
    if (-not ('BwPower' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class BwPower {
  [StructLayout(LayoutKind.Sequential)]
  public struct SYSTEM_POWER_STATUS {
    public byte ACLineStatus; public byte BatteryFlag; public byte BatteryLifePercent;
    public byte Reserved1; public int BatteryLifeTime; public int BatteryFullLifeTime;
  }
  [DllImport("kernel32.dll")] public static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS s);
  public static int Line() {
    SYSTEM_POWER_STATUS s = new SYSTEM_POWER_STATUS();
    if (!GetSystemPowerStatus(out s)) return 255;
    return (int)s.ACLineStatus;
  }
}
'@ -ErrorAction Stop
    }
    return ([BwPower]::Line() -eq 0)
  } catch { return $false }
}
# 这一轮该不该暂停。返回一句人话(空串 = 不暂停)。两个开关都可以在面板里关掉。
function Get-BwPauseReason($c) {
  try {
    if (-not $c) { $c = Get-BwConfig }
    $onFull = $true; $onBatt = $true
    if ($c.PSObject.Properties['pause_fullscreen']) { $onFull = Test-BwSwitchOn $c.pause_fullscreen $true }
    if ($c.PSObject.Properties['pause_battery'])    { $onBatt = Test-BwSwitchOn $c.pause_battery $true }
    if ($onFull) {
      $fs = Test-BwForegroundFullscreen
      if ($fs) { return ('全屏程序在前台（' + $fs + '）') }
    }
    if ($onBatt -and (Test-BwOnBattery)) { return '正在用电池供电' }
  } catch { }
  return ''
}
# 暂停 / 恢复的记账。同一条原因最多每 60 分钟记一次日志(笔记本整天用电池时不刷屏),
# 面板「更换节奏」卡和心跳都从这份文件读"现在为什么没换"。
function Set-BwPauseState([string]$why) {
  $f = Join-Path $global:BWRoot 'pause.json'
  $old = ''; $at = $null
  try {
    if (Test-Path -LiteralPath $f) {
      $pj = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
      $old = [string]$pj.why
      try { $at = [datetime]::Parse([string]$pj.at) } catch { $at = $null }
    }
  } catch { $old = ''; $at = $null }
  if ($why) {
    $need = ($why -ne $old)
    if (-not $need) {
      if (-not $at) { $need = $true }
      elseif (((Get-Date) - $at).TotalMinutes -ge 60) { $need = $true }
    }
    if ($need) {
      Log ('到点但不换图: ' + $why + ', 这轮先不动(不消耗库存), 恢复后第一轮立刻补换')
      try {
        $rec = [ordered]@{ why = $why; at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
        [IO.File]::WriteAllText($f, ($rec | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
      } catch {}
    }
    return
  }
  if ($old) {
    Log ('恢复换图: 之前是「' + $old + '」, 现在按节拍继续')
    # 2026-12-15: 恢复不靠删文件, 改成写一条空原因 —— 有些机器/安全软件会"删了还在",
    # 靠删除的话"暂停中"会一直挂在面板上, 用户以为程序坏了。空 why 就是没暂停。
    try {
      $rec = [ordered]@{ why = ''; at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
      [IO.File]::WriteAllText($f, ($rec | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
  }
}
function Get-BwPauseState {
  $f = Join-Path $global:BWRoot 'pause.json'
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try { return (Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

# 把 config 里那几个数字一次性夹回范围并落盘, 返回改了哪些(没改就是空数组)。
# 菜单进设置时先跑一遍: 允许手改 config.json, 但不允许改出一辆刹不住的车。
#
# 注意: 传进来的 $c 是 Get-BwConfig 的产物, 里面的数字**已经**被夹过了 ——
# 拿它跟自己比永远是"没变", 落盘净化就成了摆设。所以这里要重新读一遍磁盘上的
# 原始值来比对。目标是让文件里写的和程序真正按的保持一致,
# 免得用户打开文件看到 99999999、界面却显示 1440, 不知道该信哪个。
function Repair-BwConfig([psobject]$c) {
  $fix = @()
  $raw = $null
  if (Test-Path $global:CfgPath) {
    try { $raw = Get-Content $global:CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $raw = $null }
  }
  foreach ($k in @($global:BwLimit.Keys)) {
    if (-not $c.PSObject.Properties[$k]) { continue }
    $new = Limit-BwNum $c.PSObject.Properties[$k].Value $k
    # 2026-10-09: 用户文件里**根本没有这个字段**时跳过 —— 那种情况是"这一版新加的配置项",
    # Get-BwConfig 已经给它填了默认值, 不需要(也不该)借这次机会去改写用户手里的 config.json。
    # 以前这里会把"字段不存在"当成 -1、判成"超出范围", 于是进一次设置页就顺手改了用户的文件,
    # 还打一句"配置里有数字超出允许范围, 已夹回: 某个新字段 -1 -> 默认值"的假警报。
    if (-not ($raw -and $raw.PSObject.Properties[$k])) { continue }
    $oldN = -1
    try { $oldN = [int]$raw.PSObject.Properties[$k].Value } catch { $oldN = -1 }
    if ($oldN -ne $new) {
      $c.PSObject.Properties[$k].Value = $new
      $fix += ($k + ' ' + $oldN + ' -> ' + $new)
    }
  }
  if ($fix.Count -gt 0) {
    Save-BwConfig $c
    Log ('配置里的数字超出允许范围, 已夹回: ' + ($fix -join '; '))
  }
  return $fix
}
# ---- 自动升级 (2026-09-22, 用户要求) ----
# 这个程序的结构帮了大忙: exe 只是启动器, 真正的逻辑就是 core.ps1 / menu.ps1 两个脚本。
# 所以日常升级**只需要换这两个脚本** —— 不需要管理员权限(数据目录是自己的)、
# 不需要换 exe、不需要重启, 下一轮就生效。只有启动器本身升级时才要用户手动换一次 exe。
#
# 升级源 version.json（放仓库里, 也是发行版附件之一）长这样:
#   {"version":"2.0.6","min_launcher":"2.0.5","notes":"一句话",
#    "scripts":{"core.ps1":{"sha256":"...","url":"..."},"menu.ps1":{"sha256":"...","url":"..."}},
#    "launcher":{"sha256":"...","url":"...","size":7647107}}
# min_launcher = 这套脚本要求的最低启动器版本; 比本机启动器新 -> 只能提示手动换 exe。
# 下载后**必须校验 SHA256**: 对不上就整批放弃, 继续用旧脚本(绝不半个包)。
$global:BWUpdateFile = Join-Path $global:BWRoot 'update.json'
$global:BWUpdateUrls = @(
  # 【2026-11-25 红线第 36 条】只发 GitHub：version.json 升级源只留 GitHub raw。
  # 下面这个循环拿到**第一份能验签的 version.json** 就直接 return(见 1037 行起的 foreach)，
  # 不会再看后面的地址。GitCode（=AtomGit）只是 Pull 被动镜像、不再同步，留作兜底会取到
  # 停在过去那一版，等于"永远回答已是最新版"，把升级通道堵死，故整条移除。
  # 注意: version.json 里 scripts/launcher 的**下载地址**是写死的绝对地址(由
  # tools/make_version_json.py 生成, 指 GitHub 附件), 与本表无关。
  'https://raw.githubusercontent.com/kele551/ms-wallpaper-assistant/main/version.json'
)
function Get-BwVerTuple([string]$v) {
  $out = @()
  foreach ($x in ([string]$v).Trim().Split('.')) {
    $n = 0
    if ([int]::TryParse($x, [ref]$n)) { $out += $n } else { $out += 0 }
  }
  while ($out.Count -lt 3) { $out += 0 }
  return ,$out
}
function Compare-BwVer([string]$a, [string]$b) {
  $ta = Get-BwVerTuple $a; $tb = Get-BwVerTuple $b
  for ($i = 0; $i -lt 3; $i++) {
    if ($ta[$i] -ne $tb[$i]) { if ($ta[$i] -gt $tb[$i]) { return 1 } else { return -1 } }
  }
  return 0
}
# 启动器版本(启动器每次运行都会写这个文件) —— 用来判断"这版脚本要不要新启动器"
function Get-BwLauncherVer {
  $p = Join-Path $global:BWRoot '.launcher-version'
  if (Test-Path -LiteralPath $p) { try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim() } catch {} }
  return ''
}
# 数据目录里脚本的版本(= .version)
function Get-BwLocalScriptVer {
  $p = Join-Path $global:BWRoot '.version'
  if (Test-Path -LiteralPath $p) { try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim() } catch {} }
  return '0.0.0'
}
# 2026-10-16 (升级通道加固·演练隔离): 下载地址只认 https；唯一例外是**回环 http**
# (http://127.0.0.1 / http://localhost)，只给发版前升级演练用(本地起 http 服务当升级源)。
# 回环地址只有本机能连，远程攻击者拿不到也利用不了，生产安全不受影响。
function Test-BwIsLoopbackHttp([string]$url) {
  return ([string]$url) -match '^http://(127\.0\.0\.1|localhost)(:[0-9]+)?($|/)'
}
# 升级请求一律直连(不绕本机代理: 本机代理可能正是狐径, 而 Gitee 本来就直连更快)
# 系统代理对象(进程内缓存 60 秒)。2026-12-18 Wallhaven 用: 该站国内直连超时, 只能经 v2rayN 的
# HTTP 入站(127.0.0.1:10828)出去。实测 PS 5.1 下 GetSystemWebProxy() 返回的对象一握手就挂,
# 显式 New-Object System.Net.WebProxy('http://127.0.0.1:10828') 才 200, 所以从注册表自己读地址来建。
# 代理关着 / 读不到 -> 返回 $null, 调用方按直连处理(该源抓不到, 但不影响其它源)。
# 2026-12-18 晚: 原来只读一次就永久记住 —— 开机时代理没开, 之后开起来也不认, 得重启程序。
# 改成 60 秒 TTL: 开关代理后一分钟内自动跟手, 又不会每个请求都去读注册表。
$global:BWSysProxyObj = $null
$global:BWSysProxyAt = $null
function Get-BwSystemProxyObj {
  $now = Get-Date
  if ($global:BWSysProxyAt -and (($now - $global:BWSysProxyAt).TotalSeconds -lt 60)) { return $global:BWSysProxyObj }
  $global:BWSysProxyAt = $now
  $global:BWSysProxyObj = $null
  try {
    $reg = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($reg -and ([int]$reg.ProxyEnable -eq 1) -and [string]$reg.ProxyServer) {
      $ps = ([string]$reg.ProxyServer).Trim()
      if ($ps -notmatch '^[a-zA-Z]+://') { $ps = 'http://' + $ps }
      $wp = New-Object System.Net.WebProxy($ps)
      $wp.BypassProxyOnLocal = $false
      $global:BWSysProxyObj = $wp
    }
  } catch { $global:BWSysProxyObj = $null }
  return $global:BWSysProxyObj
}
function Get-BwBytes([string]$url, [int]$timeoutSec = 20, [int]$capPerTryMs = 0) {
  # 2026-10-12 (审查 P1): 原来用 WebClient.DownloadData —— $timeoutSec 根本没接到任何超时设置上,
  # 坏网口一次能挂满默认 100 秒, 三次重试叠加更久(后台巡检被一个死地址拖成好几分钟)。
  # 换 HttpWebRequest 显式设 Timeout/ReadWriteTimeout。
  # 顺带把 https 闸门做在总入口(审查 P1·安全): http:// 的下载地址一律拒绝 ——
  # version.json 里哈希与文件同源, http 源被中间人劫持就能同时伪造两者。
  if ($url -match '^http://' -and -not (Test-BwIsLoopbackHttp $url)) { Log ('下载: 拒绝非回环 http:// 地址(只允许 https 或回环 http): ' + $url) 'WARN'; return $null }
  $toMs = 20000
  try { if ($timeoutSec -gt 0) { $toMs = $timeoutSec * 1000 } } catch {}
  # 2026-11-29 用户「到时间根本不切换」「日志必须严格记录故障」：到点换图这一段有硬截止,
  # 剩余时间不够就按剩余时间收手、**一次都不再重试**(3 次 × 25 秒 = 一个请求挂 75 秒,
  # 几个候选叠起来就是十几分钟不换图, 而且中间什么都不写日志)。
  $maxTry = 3
  $left = Get-BwDeadlineLeft
  if ($left -ge 0) {
    if ($left -le 2) { Log ('到点换图: 硬截止已到, 放弃这次请求 -> ' + $url) 'WARN'; return $null }
    if (($left * 1000) -lt $toMs) { $toMs = [int]($left * 1000) }
    $maxTry = 1
  }
  # 2026-12-03 用户「抓图偶发卡死」实测: 同一个 Commons 接口连打 12 次, 有 2~3 次会挂满超时,
  # 其余 1~4 秒就回 —— 不是被反爬, 是链路偶发挂住。原来 3 次 × 25 秒 = 一个请求能挂 75 秒,
  # 一轮抓取被它拖垮, 日志里看着就是"图荒"。
  # $capPerTryMs > 0 时改成"按总预算花": $timeoutSec 变成这次调用的总时长上限, 单次尝试不超过 cap,
  # 失败立刻重来。时间花在多试几次上, 而不是干等一次。下载图片/升级包仍走原逻辑(不传这个参数)。
  $budget = $toMs
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  # 2026-12-21 用户「一直提示升级、外壳还是老版本，一晚也升不上去」真机复现的根因:
  # GitHub 的 release 资产直连被重置(实测 19.5 秒 0 字节, curl code=000),
  # 而同一台机器走 v2rayN 系统代理 2 秒就把 14.9MB 下完。原来除了 wallhaven 一律
  # $null 直连 -> 主程序永远下不下来, 只会在日志里留个"下载没成功", 下次再试还是直连。
  # 现在: GitHub 系域名先走系统代理, 代理不通再回落直连; 其它域名仍直连(不多绕一跳)。
  $isGH = $url -match '(?i)^https?://([a-z0-9-]+\.)*(github\.com|githubusercontent\.com|githubassets\.com)(/|$)'
  $isWH = $url -match '(?i)^https?://([a-z0-9-]+\.)*wallhaven\.(cc|net)(/|$)'
  $proxyPlan = @()
  if ($isGH -or $isWH) { $proxyPlan += 'sys' }
  if ($isGH -or (-not $isWH)) { $proxyPlan += 'direct' }
  foreach ($px in $proxyPlan) {
    for ($try = 1; $try -le $maxTry; $try++) {
      $attemptMs = $toMs
      if ($capPerTryMs -gt 0) {
        $remain = $budget - [int]$sw.ElapsedMilliseconds
        if ($remain -le 1200) { return $null }
        $attemptMs = [Math]::Min($capPerTryMs, $remain)
      }
      try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.UserAgent = 'MSWallpaperAssistant/2.4.3 (https://github.com/kele551/ms-wallpaper-assistant)'
        # 实测(PS 5.1): GetSystemWebProxy() 给的对象握手会挂("unexpected error occurred on a send"),
        # 显式 New-Object WebProxy('http://127.0.0.1:10828') 才 200 —— 必须走 Get-BwSystemProxyObj。
        if ($px -eq 'sys') { $req.Proxy = Get-BwSystemProxyObj } else { $req.Proxy = $null }
        $req.Timeout = $attemptMs
        $req.ReadWriteTimeout = $attemptMs
        $resp = $req.GetResponse()
        try {
          $stm = $resp.GetResponseStream()
          $ms = New-Object System.IO.MemoryStream
          $stm.CopyTo($ms)
          try { $stm.Dispose() } catch {}
          return $ms.ToArray()
        } finally { try { $resp.Close() } catch {} }
      } catch {
        if ($try -ge $maxTry) { break }
        if ($capPerTryMs -gt 0) { Start-Sleep -Milliseconds 250 } else { Start-Sleep -Seconds 2 }
      }
    }
  }
  return $null
}
function Get-BwText([string]$url, [int]$timeoutSec = 15) {
  # 2026-12-03: 取接口文本一律带单次 8 秒上限 + 总预算, 坏链路不会把一轮抓取拖住
  $b = Get-BwBytes $url $timeoutSec 8000
  if (-not $b) { return '' }
  return [System.Text.Encoding]::UTF8.GetString($b)
}
function Get-BwSha256Hex([byte[]]$bytes) {
  $sha = [System.Security.Cryptography.SHA256]::Create()
  return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '')
}
# 读升级信息(带 6 小时缓存; -Offline 只读缓存, 菜单画界面时用, 不联网)
# ---- 升级界面: 好看 + 动态 + 显示从哪个版本升到哪个版本 ----
# 用户 2026-09-22 要求:「升级界面要好看, 动态的, 从什么版本升级到什么版本」。
# 只用 ASCII 画(方块/箭头字符在部分控制台字体会变乱码), 靠颜色 + 流动动效撑场面。
# 风格跟程序里已有的「虚线增长 + 游标流动」保持一致。
$global:BWUpW = 22
function Show-BwUpGradeHead([string]$from, [string]$to) {
  Write-Host ''
  Write-Host '  ============================================' -ForegroundColor Cyan
  Write-Host '            桌面壁纸 · 在线升级' -ForegroundColor Cyan
  Write-Host '  ============================================' -ForegroundColor Cyan
  Write-Host ''
  # 版本迁移: 箭头沿着轨道流动, 最后变成一条实线箭头
  $W = 10
  for ($f = 0; $f -lt 12; $f++) {
    $pos = $f % $W
    $track = ''
    for ($i = 0; $i -lt $W; $i++) {
      if ($i -eq $pos) { $track += 'o' } elseif ($i -lt $pos) { $track += '=' } else { $track += '-' }
    }
    Write-Host ("`r     v" + $from + "   " + $track + ">   v" + $to) -NoNewline -ForegroundColor Yellow
    Start-Sleep -Milliseconds 80
  }
  Write-Host ("`r     v" + $from + "   " + ('=' * $W) + ">   v" + $to) -ForegroundColor Yellow
  Write-Host ''
}
function Show-BwUpGradeStep([int]$step, [int]$total, [string]$label, [bool]$done, [string]$extra) {
  $sb = New-Object System.Text.StringBuilder
  $sb.Append('     [' + $step + '/' + $total + '] ' + $label) > $null
  $pad = 26 - $label.Length
  if ($pad -gt 0) { $sb.Append(' ' * $pad) > $null }
  if ($done) { $sb.Append('OK') > $null } else { $sb.Append('..') > $null }
  if ($extra) { $sb.Append('   ' + $extra) > $null }
  Write-Host $sb.ToString() -ForegroundColor $(if ($done) { 'Green' } else { 'Gray' })
}
# 下载时的流动进度条(总量未知, 用游标流动表示"在动"), 和 Show-BwDashedCounter 一个路子
function Show-BwUpGradeFlow([string]$label, [int]$step, [int]$total, [int]$frame, [string]$extra) {
  $W = $global:BWUpW
  $cur = $frame % $W
  $sb = New-Object System.Text.StringBuilder
  $sb.Append('     [' + $step + '/' + $total + '] ' + $label + '  [') > $null
  for ($i = 0; $i -lt $W; $i++) {
    if ($i -eq $cur) { $sb.Append('>') > $null } elseif ($i -lt $cur) { $sb.Append('=') > $null } else { $sb.Append('-') > $null }
  }
  $sb.Append(']') > $null
  if ($extra) { $sb.Append('  ' + $extra) > $null }
  Write-Host ("`r" + $sb.ToString()) -NoNewline -ForegroundColor Gray
}
# 下载 + 动画(异步下载, 一边下一边流动); 失败返回 $null
function Get-BwBytesAnimated([string]$url, [int]$timeoutSec, [string]$label, [int]$step, [int]$total) {
  # 2026-10-12 (审查 P1·安全): 同 Get-BwBytes 的 https 闸门（2026-10-16 放行回环 http）。
  if ($url -match '^http://' -and -not (Test-BwIsLoopbackHttp $url)) { Log ('下载: 拒绝非回环 http:// 地址(只允许 https 或回环 http): ' + $url) 'WARN'; return $null }
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add('User-Agent', 'MSWallpaperAssistant/2.4.3 (https://github.com/kele551/ms-wallpaper-assistant)')
    $wc.Proxy = $null
    $task = $wc.DownloadDataTaskAsync($url)
    $frame = 0; $t0 = Get-Date
    while (-not $task.IsCompleted) {
      if (((Get-Date) - $t0).TotalSeconds -gt $timeoutSec) { try { $wc.CancelAsync() } catch {}; return $null }
      $frame++
      Show-BwUpGradeFlow $label $step $total $frame ''
      Start-Sleep -Milliseconds 90
    }
    $b = $task.Result
    Show-BwUpGradeFlow $label $step $total ($global:BWUpW - 1) ('已完成 ' + [Math]::Round($b.Length / 1KB) + ' KB')
    Write-Host ''
    return $b
  } catch { return $null }
}
function Show-BwUpGradeDone([bool]$ok, [string]$to, [string]$msg) {
  Write-Host ''
  if ($ok) {
    Write-Host '  ============================================' -ForegroundColor Green
    Write-Host ('   升级完成   ->   v' + $to) -ForegroundColor Green
    Write-Host ('   ' + $msg) -ForegroundColor DarkGray
    Write-Host '  ============================================' -ForegroundColor Green
  } else {
    Write-Host '  ============================================' -ForegroundColor Red
    Write-Host '   升级没有完成, 已保持原样(不会半个包)' -ForegroundColor Red
    Write-Host ('   ' + $msg) -ForegroundColor DarkGray
    Write-Host '  ============================================' -ForegroundColor Red
  }
  Write-Host ''
}
# 2026-10-16 (升级通道加固): 在"相信 version.json 之前"先用主程序内置公钥验签。
# 签名对象是 version.json 的**原始字节**, 签名在 <源地址>.sig (128 个十六进制字符)。
# 这里把原始字节与 .sig 都落到临时文件, 调 桌面壁纸.exe --verify-update 拿退出码:
#   0 = 通过; 非 0 = 拒绝(缺签名/格式错/不匹配, 主程序会打印人话并返回非 0)。
# 纯读纯计算: 除了写两个临时文件(验完即删), 不联网、不改任何状态。
function Test-BwUpdateSignature([byte[]]$rawBytes, [string]$source) {
  $exe = Get-BwExePath
  if (-not $exe) { Log '升级验签: 找不到主程序路径(launcher.txt), 无法验签, 拒绝这次升级信息' 'WARN'; return $false }
  $sigText = ''
  if ($source -match '^https://' -or (Test-BwIsLoopbackHttp $source)) {
    # 2026-10-17: 升级源可能带查询串（GitCode 的 ?ref=main），.sig 要插在 ? 之前。
    if ($source -match '\?') {
      $pp = $source.Substring(0, $source.IndexOf('?'))
      $qq = $source.Substring($source.IndexOf('?') + 1)
      $sigText = Get-BwText ($pp + '.sig?' + $qq) 10
    } else {
      $sigText = Get-BwText ($source + '.sig') 10
    }
  } elseif ($source -match '^http://') {
    Log ('升级验签: 拒绝非回环 http:// 升级源(只允许 https 或回环 http): ' + $source) 'WARN'
    return $false
  } else {
    $sp = $source + '.sig'
    if (Test-Path -LiteralPath $sp) { try { $sigText = [System.IO.File]::ReadAllText($sp) } catch { $sigText = '' } }
  }
  if (-not $sigText) { Log ('升级验签: 拿不到签名 ' + $source + '.sig, 拒绝这次升级信息') 'WARN'; return $false }
  $vjTmp = Join-Path $env:TEMP ('bwvj_' + $PID + '_' + [guid]::NewGuid().ToString('N') + '.json')
  $sigTmp = $vjTmp + '.sig'
  $rc = 1
  try {
    [System.IO.File]::WriteAllBytes($vjTmp, $rawBytes)
    [System.IO.File]::WriteAllText($sigTmp, $sigText, (New-Object System.Text.UTF8Encoding($false)))
    # exe 路径与文件路径都显式加引号(中文 + 空格安全), 用 Start-Process -Wait -PassThru 拿退出码
    $p = Start-Process -FilePath $exe -ArgumentList @('--verify-update', ('"' + $vjTmp + '"'), ('"' + $sigTmp + '"')) -WindowStyle Hidden -Wait -PassThru
    $rc = [int]$p.ExitCode
  } catch {
    Log ('升级验签: 调用主程序验签出错: ' + $_.Exception.Message) 'WARN'
    $rc = 1
  } finally {
    try { [System.IO.File]::Delete($vjTmp) } catch {}
    try { [System.IO.File]::Delete($sigTmp) } catch {}
  }
  if ($rc -ne 0) {
    Log ('升级验签: version.json 验签未通过(退出码 ' + $rc + '), 已拒绝这次升级信息') 'WARN'
    return $false
  }
  return $true
}
function Get-BwUpdateInfo {
  # 2026-11-29: -Quiet 给"打开面板就自动查一次更新"这条后台路径用 —— 那种检查是顺手做的,
  # 连不上 GitHub(国内网络时断时续)不该在日志里刷一条 [WARN], 用户会当成"程序又出错"。
  # 手动点"检查更新"不带 -Quiet, 失败照样 WARN, 不掩盖真问题。
  param([switch]$Force, [switch]$Offline, [switch]$Quiet)
  # 2026-10-16 (升级通道加固): 只认"验过签"的缓存。旧版(或之前那份)写的缓存没有 sig_ok 标记,
  # 当没缓存、重新联网验签 —— 否则"删掉 update.json / 读一份旧缓存"就成了跳过验签的后门。
  if (-not $Force -and (Test-Path -LiteralPath $global:BWUpdateFile)) {
    try {
      $c = Get-Content -LiteralPath $global:BWUpdateFile -Raw -Encoding UTF8 | ConvertFrom-Json
      $cachedOk = $false
      try { if ($c.PSObject.Properties['sig_ok'] -and $c.sig_ok) { $cachedOk = $true } } catch {}
      if (-not $cachedOk) {
        Log '升级缓存不是验签得来的(可能是旧版写的), 忽略它、重新联网验签' 'WARN'
      } else {
        $age = (Get-Date) - ([datetime]::FromFileTime([int64]$c.checked_ft))
        if ($age.TotalHours -lt 6) { return $c }
        if ($Offline) { return $c }
      }
    } catch {}
  } elseif ($Offline) { return $null }
  $urls = @()
  $cfgUrl = ''
  # 2026-10-10 (复核 P3): 这里原来是**二选一** —— 配了 update_url 就只用它(内置源连试都不试),
  # 读不出来或字段为空就一声不吭退回内置源。于是: 自建镜像不通时, 明明能用的官方地址
  # 根本不在候选里, 直接放弃; 反过来, 自己配的地址为什么没生效, 日志里一个字都没有。
  # 现在: 两边**一起进候选**, 按顺序挨个试; 读配置失败/字段为空都写日志, 成功了写清用的是哪个。
  $cfgHasKey = $false
  try {
    $cfg = Get-BwConfig
    if ($cfg -and $cfg.PSObject.Properties['update_url']) {
      $cfgHasKey = $true
      $cfgUrl = ([string]$cfg.update_url).Trim()
    }
  } catch {
    Log ('升级源: 读配置里的 update_url 失败, 这次只按内置升级源试: ' + $_.Exception.Message) 'WARN'
  }
  if ($cfgUrl) { $urls += $cfgUrl }
  elseif ($cfgHasKey) { Log '升级源: 配置里的 update_url 是空的, 这次只按内置升级源试' 'WARN' }
  foreach ($bu in @($global:BWUpdateUrls)) {
    if ($bu -and ($urls -notcontains $bu)) { $urls += $bu }
  }
  if ($urls.Count -eq 0) { Log '升级源: 候选地址是空的, 这次没法检查更新' 'WARN'; return $null }
  if ($cfgUrl) { Log ('升级源: 自定义地址与内置地址一起试(共 ' + $urls.Count + ' 个): ' + ($urls -join ' | ')) }
  foreach ($u in $urls) {
    $rawBytes = $null
    $raw = ''
    if ($u -match '^https://' -or (Test-BwIsLoopbackHttp $u)) {
      $rawBytes = Get-BwBytes $u
      if ($rawBytes) { $raw = [System.Text.Encoding]::UTF8.GetString($rawBytes) }
    }
    elseif ($u -match '^http://') { Log ('升级源: 拒绝非回环 http:// 地址(只允许 https 或回环 http): ' + $u) 'WARN' }
    elseif (Test-Path -LiteralPath $u) {
      try { $rawBytes = [System.IO.File]::ReadAllBytes($u); $raw = [System.Text.Encoding]::UTF8.GetString($rawBytes) } catch { $rawBytes = $null; $raw = '' }
    }
    if (-not $raw) { Log ('升级源: ' + $u + ' 没取到内容, 试下一个'); continue }
    # 2026-10-16 (升级通道加固): 先验签、后相信。验不过就整条作废、试下一个。
    if (-not (Test-BwUpdateSignature $rawBytes $u)) { continue }
    try {
      $j = $raw | ConvertFrom-Json
      if (-not $j.version) { Log ('升级源: ' + $u + ' 里没有 version 字段, 试下一个') 'WARN'; continue }
      $j | Add-Member -NotePropertyName checked_ft -NotePropertyValue ((Get-Date).ToFileTime()) -Force
      $j | Add-Member -NotePropertyName source -NotePropertyValue $u -Force
      # 2026-10-16 (升级通道加固): 标记"这份结果是验过签的", 缓存命中才能放心复用(见上面读缓存分支)
      $j | Add-Member -NotePropertyName sig_ok -NotePropertyValue $true -Force
      # 2026-10-09 (审查 H-7): 缓存也走原子写 —— 它被写坏只是白查一次,
      # 但既然有现成的原子写, 就没必要留一个"半截 JSON"在数据目录里。
      [void](Save-BwJsonAtomic $global:BWUpdateFile $j)
      Log ('升级源: 这次实际用的是 ' + $u + ' (升级源版本 v' + [string]$j.version + ', 已验签)')
      return $j
    } catch { Log ('升级源: ' + $u + ' 的内容解析不了, 试下一个') 'WARN'; continue }
  }
  Log ('升级源: ' + $urls.Count + ' 个地址全都没成功, 保持上次的结果') $(if ($Quiet) { 'INFO' } else { 'WARN' })
  return $null
}
# 执行升级: 只换脚本。返回 $true 表示脚本已经换成新的。
# ---- 主程序(exe)自动覆盖升级 ----
# 用户 2026-09-22 明确要求:「自动升级, 自动覆盖」。
# 正在运行的 exe 不能直接覆盖, 所以走这套: 自己先停 -> 小助手接管 -> 覆盖 -> 重新启动。
#   1) 新 exe 先下到 <当前 exe 同目录>\<exe 名>.new 并校验 SHA256(对不上立刻放弃);
#      (2026-10-12 改名: 覆盖是**原位替换、文件名不变** —— 老用户升上来还是老文件名, 新装是新文件名。)
#   2) 写一个独立的 .cmd 小助手, 由它: 让旧程序 --stop -> 等进程真的消失 ->
#      move /y .new 覆盖原 exe -> 启动新的 --daemon -> 删掉自己;
#   3) 本进程只负责把 .new 放好、把小助手放出去, 之后与它无关。
# 为什么能这么干: D:\Program Files 的 ACL 是 Authenticated Users:(F), 普通用户也写得进去,
# 所以**不用管理员、不弹 UAC**。目录写不进去时会明确说"要手动换", 绝不做半截。
function Q-Str([string]$x) { return ("'" + ([string]$x).Replace("'", "''") + "'") }
function Get-BwExePath {
  $p = Join-Path $global:BWRoot 'launcher.txt'
  if (Test-Path -LiteralPath $p) {
    try {
      $v = (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim()
      if ($v -and (Test-Path -LiteralPath $v)) { return $v }
    } catch {}
  }
  return ''
}
function Invoke-BwLauncherUpdate {
  param([switch]$Quiet, [object]$Info, [switch]$NoStart, [switch]$Animated, [switch]$ReopenMenu)
  # 2026-10-09 (审查 H-8): 试运行闸门放在最前面 —— 连"联网查一次升级源"都不做。
  # 原来这条路径上一个 DryRun 判断都没有: 谁跑一次 -DryRun, 只要升级源上有新版本,
  # 就真的会把本机 exe 换掉。要显示的版本号只从本地缓存读, 所以这里零联网、零写入。
  if ($global:BWDry) {
    $dv = ''
    try { if (-not $Info) { $Info = Get-BwUpdateInfo -Offline }; if ($Info -and $Info.version) { $dv = ' v' + [string]$Info.version } } catch {}
    Log ('试运行: 本应下载主程序' + $dv + '并自动覆盖替换 (不下载、不写 .new、不放小助手、不重启)')
    if (-not $Quiet) { Write-Host ('  试运行: 本来会下载并覆盖主程序' + $dv + ', 本次什么都不做。') -ForegroundColor DarkGray }
    return $false
  }
  if (-not $Info) { $Info = Get-BwUpdateInfo -Force }
  if (-not $Info) { return $false }
  $url = ''; $want = ''
  try { $url = [string]$Info.launcher.url; $want = ([string]$Info.launcher.sha256).ToUpper().Trim() } catch {}
  if (-not $url) {
    Log '升级: 需要新主程序, 但升级信息里没给下载地址'
    if (-not $Quiet) { Write-Host '  升级信息里没有主程序下载地址, 先不升。' -ForegroundColor Yellow }
    return $false
  }
  # 2026-10-09 (审查 H-9): 校验改 fail-closed。原来是 `if ($want -and ($got -ne $want))` ——
  # 升级源里没有 sha256 就整段短路, 等于"不校验、直接安装"。可校验可回滚的自动升级是
  # 这套东西的核心卖点, 少一个字段(有人手改 version.json / 将来换生成脚本漏写)就静默
  # 失效, 不能接受: 缺 sha256、缺尺寸一律拒绝, 连下载都不下。
  $wsize = 0
  try { if ($Info.PSObject.Properties['launcher']) { $wsize = [int64]$Info.launcher.size } } catch { $wsize = 0 }
  if (-not $want) {
    Log '升级失败: 升级源里没有主程序 sha256, 按 fail-closed 拒绝替换(保持旧版)'
    if (-not $Quiet) { Write-Host '  升级源缺少 sha256, 拒绝替换(保持旧版)。' -ForegroundColor Red }
    return $false
  }
  if ($wsize -le 0) {
    Log '升级失败: 升级源里没有主程序大小(size), 按 fail-closed 拒绝替换(保持旧版)'
    if (-not $Quiet) { Write-Host '  升级源缺少 size, 拒绝替换(保持旧版)。' -ForegroundColor Red }
    return $false
  }
  $exe = Get-BwExePath
  if (-not $exe) {
    Log '升级: 找不到主程序路径(launcher.txt 缺失), 不升'
    if (-not $Quiet) { Write-Host '  找不到主程序路径, 先不升。' -ForegroundColor Yellow }
    return $false
  }
  # 2026-10-05 修: 同一时刻**只允许一个小助手**在换 exe。
  # 实测现场: 菜单里按 [U] 的同时后台的每日检查也在升级 -> 起了两个小助手,
  # 互相抢着停进程、覆盖文件, 结果两个都失败, 而且日志还谎报"已覆盖主程序"。
  $lockf = Join-Path $global:BWRoot 'launcher-update.lock'
  if (Test-Path -LiteralPath $lockf) {
    $fresh = $false
    try { $fresh = (((Get-Date) - (Get-Item -LiteralPath $lockf).LastWriteTime).TotalMinutes -lt 10) } catch {}
    if ($fresh) {
      Log '升级: 已有一个主程序升级在进行中, 本次跳过'
      if (-not $Quiet) { Write-Host '  已经有一个升级在进行, 稍等它完成。' -ForegroundColor Yellow }
      return $false
    }
  }
  try { [System.IO.File]::WriteAllText($lockf, (Get-Date -Format 'o'), (New-Object System.Text.UTF8Encoding($false))) } catch {}
  if ($Animated) { Show-BwUpGradeStep 2 3 '下载主程序' $false ('约 ' + [Math]::Round(([double]$Info.launcher.size) / 1MB, 1) + ' MB') }
  $bytes = if ($Animated) { Get-BwBytesAnimated $url 300 '主程序' 2 3 } else { Get-BwBytes $url 120 }
  if (-not $bytes) {
    Log '升级失败: 主程序下载没成功, 保持旧版'
    if (-not $Quiet) { Write-Host '  主程序下载失败, 保持旧版。' -ForegroundColor Yellow }
    try { Remove-Item -LiteralPath $lockf -Force -ErrorAction SilentlyContinue } catch {}
    return $false
  }
  # 大小: 升级源写的字节数 vs 实际下到的字节数对不上 -> 拒绝(最外圈的一道防线)
  if ($wsize -ne $bytes.Length) {
    Log ('升级失败: 主程序大小不符 (升级源写 ' + $wsize + ' 字节, 实际下到 ' + $bytes.Length + ' 字节), 保持旧版')
    if (-not $Quiet) { Write-Host '  主程序大小不符, 已放弃(保持旧版)。' -ForegroundColor Red }
    try { Remove-Item -LiteralPath $lockf -Force -ErrorAction SilentlyContinue } catch {}
    return $false
  }
  $got = Get-BwSha256Hex $bytes
  if ($got -ne $want) {
    # 原来这里的 $want.Substring(0,16) 没有长度保护: 升级源里写个短哈希就会抛
    # ArgumentOutOfRangeException(脚本侧 983 行早就有 [Math]::Min, 这里补上)。
    Log ('升级失败: 主程序校验不过 (期望 ' + $want.Substring(0,[Math]::Min(16,$want.Length)) + ', 实际 ' + $got.Substring(0,16) + '), 保持旧版')
    if (-not $Quiet) { Write-Host '  主程序校验不过, 已放弃(保持旧版)。' -ForegroundColor Red }
    try { Remove-Item -LiteralPath $lockf -Force -ErrorAction SilentlyContinue } catch {}
    return $false
  }
  $nu = $exe + '.new'
  try { [System.IO.File]::WriteAllBytes($nu, $bytes) }
  catch {
    Log ('升级失败: 主程序目录写不进去(' + $_.Exception.Message + '), 需要手动换 exe: ' + $url)
    if (-not $Quiet) { Write-Host ('  程序目录写不进去, 这次要手动换: ' + $url) -ForegroundColor Yellow }
    try { Remove-Item -LiteralPath $lockf -Force -ErrorAction SilentlyContinue } catch {}
    return $false
  }
  # 小助手用 **PowerShell 脚本**而不是 .cmd:
  #   .cmd 由 cmd.exe 按控制台代码页读, 中文路径会变成问号 —— 沙箱实测过, --stop 与 move 全失败。
  #   .ps1 按 UTF-8(带 BOM) 读, 中文路径没问题。
  $logf = Join-Path $global:BWRoot 'update-launcher.log'
  $hl = @()
  $hl += 'function W($m) { try { Add-Content -LiteralPath $log -Value (''['' + (Get-Date -Format ''yyyy-MM-dd HH:mm:ss'') + ''] '' + $m) -Encoding UTF8 } catch {} }'
  $hl += 'W ''开始自动覆盖主程序'''
  $hl += 'Start-Sleep -Seconds 2'
  $hl += 'try { & $exe --stop | Out-Null } catch { W (''调 --stop 出错: '' + $_.Exception.Message) }'
  # 2026-10-09 (审查 H-6): 兜底强杀原来有两条风险:
  #   ① 按**进程名**一网打尽 —— 同名但装在别处的 exe 会被一起杀掉;
  #   ② 60 秒到点就杀, 而守护进程(以及它拉起的 powershell 子进程)可能正卡在补漏里写
  #      state.json —— 一刀下去就是半截 JSON, 下次读判定"版本 0"静默重置,
  #      用户的收藏夹/队列/换图进度全没了。
  # 现在: 只认"路径就是本 exe"的进程; 到点先再发一次停止信号 + 20 秒宽限(够它把这一轮
  # 的写盘收尾), 宽限后还在才兜底强杀。真被强杀也丢不了数据 —— 状态文件已经是
  # "临时文件 + 原子替换"(state.json.tmp 可恢复、坏文件留档、日志报 ERROR)。
  $hl += 'function Alive { $r = @(); foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) { $pth = $null; try { $pth = $p.Path } catch {}; if ($pth -and ($pth -eq $exe)) { $r += $p } }; return $r }'
  $hl += '$n = 0'
  $hl += 'while ($n -lt 60) { if (@(Alive).Count -eq 0) { break }; Start-Sleep -Seconds 1; $n++ }'
  $hl += 'if (@(Alive).Count -gt 0) {'
  $hl += '  W (''--stop 等了 '' + $n + '' 秒还没退; 再发一次停止信号并给 20 秒收尾(它可能正在写换图进度)'');'
  $hl += '  try { & $exe --stop | Out-Null } catch {}'
  $hl += '  $m = 0'
  $hl += '  while ($m -lt 20) { if (@(Alive).Count -eq 0) { break }; Start-Sleep -Seconds 1; $m++ }'
  $hl += '}'
  $hl += 'if (@(Alive).Count -gt 0) { W (''宽限结束仍未退出, 兜底结束(只杀路径 = 本 exe 的进程)''); try { @(Alive) | Stop-Process -Force -ErrorAction SilentlyContinue } catch {}; Start-Sleep -Seconds 3 }'
  $hl += 'W (''旧进程已退出(等了 '' + $n + '' 秒)'')'
  # 2026-10-05 修: 覆盖必须**真的换成功**才算数。
  # 原来写的是 `Move-Item ...; W '已覆盖主程序'`, 而脚本头部是 ErrorActionPreference=Continue,
  # Move-Item 失败只是非终止错误 -> 不抛异常 -> 照样写下"已覆盖主程序", 实际文件一个字节没动。
  $hl += '$done = $false'
  $hl += 'for ($k = 1; $k -le 20; $k++) {'
  $hl += '  try { Move-Item -LiteralPath $new -Destination $exe -Force -ErrorAction Stop } catch {'
  $hl += '    try { Copy-Item -LiteralPath $new -Destination $exe -Force -ErrorAction Stop; Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue } catch {}'
  $hl += '  }'
  $hl += '  if (-not (Test-Path -LiteralPath $new)) { $done = $true; break }'
  $hl += '  Start-Sleep -Seconds 2'
  $hl += '}'
  $hl += 'if ($done) { W (''已覆盖主程序: '' + (Get-Item -LiteralPath $exe).Length + '' 字节'') } else { W ''覆盖失败: 文件一直被占用, 保持旧版(临时文件已清理)''; Remove-Item -LiteralPath $new -Force -ErrorAction SilentlyContinue }'
  if (-not $NoStart) {
    $hl += 'Start-Process -FilePath $exe -ArgumentList ''--daemon'' -WindowStyle Hidden'
    $hl += 'W ''已用新版本重新启动'''
  if ($ReopenMenu) {
    # 用户要求: 升级完要把**新版本**的菜单窗口弹出来。
    # 但菜单自己不能等 (它在等新版本就位, 小助手在等菜单窗口关闭 -> 互等 60 秒),
    # 所以由小助手在换完 exe、拉起后台之后, 自己把菜单打开。
    $hl += 'Start-Sleep -Seconds 2'
    $hl += 'try { Start-Process -FilePath $exe; W ''已把新版本的菜单窗口打开'' } catch { W (''打开菜单失败: '' + $_.Exception.Message) }'
  }
  } else {
    $hl += 'W ''(测试模式: 不启动)'''
  }
  $hl += 'try { Remove-Item -LiteralPath $lock -Force -ErrorAction SilentlyContinue } catch {}'
  $hl += '$k = 0'
  $hl += 'while ($k -lt 10) { try { Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 500; $k++ } }'
  $head = @(
    '$ErrorActionPreference = ''Continue'''
    # 2026-10-09 真因修复(与狐径同一根因, 真机事故查出来的):
    # 升级小助手是**从主程序里起的**, 会继承主程序(PyInstaller 单文件 exe)的 _PYI_* 变量;
    # 新版本自己也是单文件 exe, 它的引导程序一看到 _PYI_PARENT_PROCESS_LEVEL 就以为
    # "我是子进程、已经解过包了", 于是跳过解包、去找那个早已被删掉的 _MEIxxxx 临时目录,
    # 结果 Failed to load Python DLL —— 新版永远起不来(用户看到的是"升级后程序没了")。
    # 所以起新版本之前, 先把这些变量从环境里擦掉(脚本里擦一次 + 主程序侧再擦一次, 双保险)。
    '$pyi = ''_PYI_PARENT_PROCESS_LEVEL'',''_PYI_APPLICATION_HOME_DIR'',''_PYI_ARCHIVE_FILE'',''_PYI_SPLASH_IPC'',''_MEIPASS'',''_MEIPASS2'''
    'foreach ($n in $pyi) { Remove-Item -LiteralPath (''Env:'' + $n) -ErrorAction SilentlyContinue }'
    ('$exe = ' + (Q-Str $exe))
    ('$new = ' + (Q-Str $nu))
    ('$log = ' + (Q-Str $logf))
    ('$lock = ' + (Q-Str $lockf))
  )
  $helper = Join-Path $env:TEMP ('bwupd_' + [guid]::NewGuid().ToString('N') + '.ps1')
  try {
    [System.IO.File]::WriteAllLines($helper, ($head + $hl), (New-Object System.Text.UTF8Encoding($true)))
    # 2026-10-10: -File 的值必须显式加引号(原因同上面提权那处)。
    # $helper 落在 %TEMP% 下, 用户名带空格的机器(如 C:\Users\Zhang San\AppData\Local\Temp)
    # 上路径会被截断, 小助手**一行都不执行** —— 而 exe 已经下好并校验通过、界面还弹绿框说
    # "程序会自己重启, 本窗口可以关掉", 实际一个字节没换, 程序目录多留一个约 7.7MB 的 .new,
    # 升级锁卡住 10 分钟, 每次启动重演一遍, 用户永远停在旧版。
    Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"{0}"' -f $helper)) -WindowStyle Hidden
  } catch {
    Log ('升级失败: 放小助手出错 ' + $_.Exception.Message)
    try { Remove-Item -LiteralPath $lockf -Force -ErrorAction SilentlyContinue } catch {}
    return $false
  }
  if ($Animated) { Show-BwUpGradeStep 3 3 '覆盖并重启' $true '已交给小助手, 几秒后自动完成'; Show-BwUpGradeDone $true ([string]$Info.version) '程序会自己重启, 本窗口可以关掉' }
  Log ('升级: 主程序 v' + $Info.version + ' 已下好(' + $bytes.Length + ' 字节, sha256=' + $got.Substring(0,16) + ')并通过校验, 已交给小助手自动覆盖并重启')
  if (-not $Quiet) { Write-Host ('  主程序 v' + $Info.version + ' 已下好, 几秒后自动覆盖并重启; 这个窗口可以关掉。') -ForegroundColor Green }
  return $true
}
# ---- 升级前的本地兜底备份 (2026-10-10 复核 P1: 固定名 .bak 会被后续发布逐步刷掉) ----
# 只给"这次真的要写的那几个文件"留备份 —— 没被换的文件一个字节都不碰;
# 备份名带上"被替换掉的那个版本号", 例如 core.ps1.bak-2.3.0 (版本号就照 .version 里那份写)。
# 为什么不能继续用固定名 core.ps1.bak:
#   ① 它是**唯一**的本地兜底, 而每一次升级都会把它重新覆盖一遍。只要有过一次"半新半旧"
#      的升级(核心脚本写成功、菜单那一步失败, 或反过来: 磁盘上两个文件不是同一版),
#      下一次升级再存 .bak, 就把当初那份"一切都正常"的副本刷成了这份半新半旧的内容;
#   ② 某一版有问题、用户升到下一版才发现时, .bak 里躺着的正好是**有问题的那一版**,
#      想退回"上一个一切正常的版本"已经没有副本了 —— 本地兜底越用越旧, 再也回不去。
# 带版本号之后: 同一个版本只留第一次存下的那一份, 后来的升级刷不掉它; 版本号读不出来
# (文件坏了/被清掉)就退回时间戳名, 一样是"谁都不覆盖谁"。
# 每个脚本最多留 $Keep 份(新的留下), 免得数据目录里越攒越多。
function Backup-BwScriptForUpdate([string]$path, [string]$ver, [int]$Keep = 5) {
  if (-not (Test-Path -LiteralPath $path)) { return '' }
  # 版本号来自升级源或本地 .version, 先洗一遍再拿去当文件名(只留 数字/字母/点/横线)。
  $tag = ([string]$ver).Trim()
  if ($tag) { $tag = ($tag -replace '[^0-9A-Za-z\.\-]', '_') }
  else { $tag = (Get-Date -Format 'yyyyMMdd-HHmmss') }
  $bak = $path + '.bak-' + $tag
  try {
    if (Test-Path -LiteralPath $bak) {
      # 同名备份已经在了 = 这个版本当初那份好副本还在, 一个字都不改。
      Log ('升级: ' + (Split-Path $path -Leaf) + ' 已有备份 ' + (Split-Path $bak -Leaf) + ', 不覆盖(留着当初那份)')
    } else {
      Copy-Item -LiteralPath $path -Destination $bak -Force
      # 时间戳显式写成"现在": 决定保留哪几份时看到的是"备份是什么时候存的",
      # 而不是源文件原来的修改时间(几个 .bak 的源文件时间戳可能一模一样)。
      try { [System.IO.File]::SetLastWriteTime($bak, (Get-Date)) } catch {}
      Log ('升级: 已备份本机脚本 ' + (Split-Path $path -Leaf) + ' -> ' + (Split-Path $bak -Leaf))
    }
  } catch {
    Log ('升级: 备份 ' + (Split-Path $path -Leaf) + ' 失败(不影响这次升级): ' + $_.Exception.Message) 'WARN'
    return ''
  }
  # 只清理"程序自己给这个文件留的备份", 最多留 $Keep 份; 目录里其它任何文件都不动。
  # 用 .NET 直接删: 本机 Remove-Item 走回收站, 中文路径下会报 trash 失败(见 Remove-BwFile)。
  try {
    $all = @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -File -Filter ((Split-Path $path -Leaf) + '.bak*') -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending)
    if ($Keep -gt 0 -and $all.Count -gt $Keep) {
      foreach ($f in @($all[$Keep..($all.Count - 1)])) { try { [System.IO.File]::Delete($f.FullName) } catch {} }
    }
  } catch {}
  return $bak
}
function Invoke-BwScriptUpdate {
  param([switch]$Quiet, [switch]$Force, [switch]$Animated, [switch]$ReopenMenu)
  # 2026-10-09 (审查 H-8): 试运行 = 什么都不做。升级要先联网, 之后写 core.ps1 / menu.ps1、
  # 写 .version, 必要时还会转去覆盖主程序 —— 这些在 -DryRun 下一律不许发生。
  # 想显示"本来会升到哪个版本", 只读本地那份缓存(不联网、不写缓存)。
  if ($global:BWDry) {
    $dv = ''
    try { $di = Get-BwUpdateInfo -Offline; if ($di -and $di.version) { $dv = ' v' + [string]$di.version } } catch {}
    Log ('试运行: 本应检查并自动升级脚本' + $dv + ' (不联网下载、不替换文件、不写版本号、不放小助手)')
    if (-not $Quiet) { Write-Host ('  试运行: 本来会升级到' + $dv + ', 本次什么都不做。') -ForegroundColor DarkGray }
    return $false
  }
  $info = Get-BwUpdateInfo -Force:$Force -Quiet:$Quiet
  if (-not $info) {
    if (-not $Quiet) { Write-Host '  连不上升级源(或还没发布升级信息), 稍后再试。' -ForegroundColor Yellow }
    return $false
  }  $local = Get-BwLocalScriptVer
  # 先算清"这次要升什么"：脚本要不要升、主程序要不要升。
  # 2026-12-21 真机事故: 原来的顺序是**先查主程序**(min_launcher)再升脚本, 而"下载主程序"
  # 那一步在老脚本里是直连 GitHub(必挂), 于是流程永远卡死在主程序这一关 —— 带修复的新脚本
  # 一次都没机会落地, 用户看到的就是"一直提示升级, 外壳一直是老版本"。
  # 现在: 脚本先升(走 raw, 直连就通), 装完再接着升主程序; 脚本已最新但主程序落后时也照样升。
  $lau = Get-BwLauncherVer
  $minL = ''
  try { if ($info.PSObject.Properties['min_launcher']) { $minL = [string]$info.min_launcher } } catch {}
  # 2026-12-21 (第二轮): 老脚本(<=2.5.11)一看到 min_launcher 比本机高就直接 return —— 脚本也不装、
  # 主程序也不下, 于是"带修复的新脚本"永远进不了那台机器(实测: 20:53 那条"转去自动覆盖主程序"之后
  # 直接"主程序下载没成功, 保持旧版")。所以线上 min_launcher 固定留在 2.5.9(所有 2.5.9 主程序都过得了
  # 这一关, 老脚本照旧先把脚本装进来), 改用新增的 launcher_version 表达"主程序该到哪个版本":
  # 老脚本不认识这个字段 = 不挡路; 新脚本认识 = 装完脚本顺手把主程序也覆盖掉。
  $tgtLau = $minL
  try {
    if ($info.PSObject.Properties['launcher_version']) {
      $lv = [string]$info.launcher_version
      if ($lv -and (($tgtLau -eq '') -or ((Compare-BwVer $lv $tgtLau) -gt 0))) { $tgtLau = $lv }
    }
  } catch {}
  $needLau = [bool]($tgtLau -and $lau -and ((Compare-BwVer $tgtLau $lau) -gt 0))
  # 2026-12-25（用户「版本号迭代太快」）：允许**同版本号**的脚本热更。
  # 以前只要 version <= 本机就直接 return，于是任何一个小修都必须先抬一版号才拉得到，
  # 一周能跳出好几个 2.5.x。现在：版本相同、而升级源里 scripts 段的 sha256 与本机文件
  # 对不上 —— 就是同号热更，照常下载安装（下载循环里还会跳过 sha 已一致的文件）。
  # 版本「低于」本机时一律不动（防降级），这条口径不变。
  $sameVerHot = $false
  if ((Compare-BwVer ([string]$info.version) $local) -eq 0) {
    try {
      if ($info.scripts) {
        foreach ($pS in @($info.scripts.PSObject.Properties)) {
          $nmS = [string]$pS.Name
          $wantS = ''
          try { $wantS = ([string]$pS.Value.sha256).ToUpper().Trim() } catch {}
          if ((-not $nmS) -or (-not $wantS)) { continue }
          if ($nmS -notmatch '^[A-Za-z0-9_\u4e00-\u9fa5\.\-]+\.(ps1|py)$') { continue }
          $lpS = Join-Path $global:BWRoot $nmS
          if (-not (Test-Path -LiteralPath $lpS)) { $sameVerHot = $true; break }
          $lsS = ''
          try { $lsS = Get-BwSha256Hex ([System.IO.File]::ReadAllBytes($lpS)) } catch { $lsS = '' }
          if ($lsS -ne $wantS) { $sameVerHot = $true; break }
        }
      }
    } catch {}
    if ($sameVerHot) { Log ('升级检查: 版本同为 v' + $local + '，但升级源里的脚本 sha256 与本机不一致 -> 按同号热更安装') }
  }
  if ((Compare-BwVer ([string]$info.version) $local) -le 0 -and (-not $sameVerHot)) {
    # 2026-10-05 修: 版本横幅要放在"是否真的需要升级"判断**之后**。
    # 本机脚本比升级源新时(例如刚热更过、而线上还没发新版), 原来会画出
    # `v2.0.8 ====> v2.0.7` 这种"从新指向旧"的箭头, 看着像要降级 —— 用户已经看到过。
    # 现在: 不需要升级就不画迁移箭头, 只说明本机与升级源各是什么版本。
    if ($Animated) { Write-Host ('  本机脚本 v' + $local + '  ·  升级源 v' + [string]$info.version + '  —— 脚本无需升级') -ForegroundColor DarkGray }
    Log ('升级检查: 脚本已是最新 (本机脚本 ' + $local + ', 升级源 ' + $info.version + ')')
    if (-not $Quiet) { Write-Host ('  脚本已是最新版 v' + $local) -ForegroundColor Green }
    if (-not $needLau) { return $false }
    Log ('升级: 脚本已最新(v' + $local + '), 但要求主程序 v' + $tgtLau + ' 以上 (本机 v' + $lau + '), 转去自动覆盖主程序')
    if (-not $Quiet) { Write-Host ('  脚本已最新, 主程序要从 v' + $lau + ' 升到 v' + $tgtLau) -ForegroundColor Yellow }
    return (Invoke-BwLauncherUpdate -Quiet:$Quiet -Info $info -Animated:$Animated -ReopenMenu:$ReopenMenu)
  }
  if ($Animated) { Show-BwUpGradeHead $local ([string]$info.version) }
  # 下载 -> 校验 -> 落地
  $plan = @()
if ($Animated) { Show-BwUpGradeStep 1 3 '连接升级源' $true ('升级源: ' + [string]$info.version) }
  # 2026-12-13：脚本热更名单不再写死 core.ps1/menu.ps1，按升级源 scripts 段的键走 ——
  # 这样错误上报.py 这类不被 exe 重打包的辅助模块也能单独热更（错误上报模块曾长期停在旧版发 9 字段）。
  $names = @('core.ps1', 'menu.ps1')
  try {
    if ($info.scripts) {
      foreach ($p in @($info.scripts.PSObject.Properties)) {
        $k = [string]$p.Name
        if ($k -and ($names -notcontains $k) -and ($k -match '^[A-Za-z0-9_\u4e00-\u9fa5\.\-]+\.(ps1|py)$')) { $names += $k }
      }
    }
  } catch {}
  foreach ($nm in $names) {
    $node = $null
    try { if ($info.scripts -and $info.scripts.PSObject.Properties[$nm]) { $node = $info.scripts.PSObject.Properties[$nm].Value } } catch {}
    if (-not $node) { continue }
    $url = [string]$node.url
    if (-not $url) { $url = 'https://raw.githubusercontent.com/kele551/ms-wallpaper-assistant/main/' + $nm }
    # 2026-10-09 (审查 H-9): fail-closed —— 先确认"该有的校验信息"齐全, 再下载。
    # 原来是 $want 为空就整段短路 = 不校验直接装, 升级源少一个字段就静默降级成
    # "无校验安装", 而且用户端既没提示也没日志。
    $want = ([string]$node.sha256).ToUpper().Trim()
    if (-not $want) {
      Log ('升级失败: 升级源里 ' + $nm + ' 没有 sha256, 按 fail-closed 拒绝升级(保持旧版)')
      if (-not $Quiet) { Write-Host ('  升级源缺少 ' + $nm + ' 的 sha256, 拒绝升级(保持旧版)') -ForegroundColor Red }
      return $false
    }
    # 2026-12-25：同号热更时不必重下已经一致的文件（core.ps1 已经 1MB 多，慢网口一次 60 秒）。
    if ($sameVerHot) {
      try {
        $lpN = Join-Path $global:BWRoot $nm
        if (Test-Path -LiteralPath $lpN) {
          $lsN = Get-BwSha256Hex ([System.IO.File]::ReadAllBytes($lpN))
          if ($lsN -eq $want) { Log ('升级(同号热更): ' + $nm + ' 本机 sha 已一致, 跳过下载'); continue }
        }
      } catch {}
    }
    # 2026-12-21 issue #12/#13 发包实测: core.ps1 已经 1MB 多，raw 慢网口要 60 秒上下，
    # 原来用默认 20 秒超时 -> "下载 core.ps1 没成功, 保持旧版"，用户永远收不到热更。
    # 脚本热更不是抓图，慢一点没关系，给足 90 秒。
    $bytes = if ($Animated) { Get-BwBytesAnimated $url 60 ('下载 ' + $nm) 2 3 } else { Get-BwBytes $url 90 }
    if (-not $bytes) { Log ('升级失败: 下载 ' + $nm + ' 没成功, 保持旧版'); if (-not $Quiet) { Write-Host ('  下载 ' + $nm + ' 失败, 保持旧版') -ForegroundColor Yellow }; return $false }
    $got = Get-BwSha256Hex $bytes
    if ($got -ne $want) {
      Log ('升级失败: ' + $nm + ' 校验不过 (期望 ' + $want.Substring(0,[Math]::Min(16,$want.Length)) + ', 实际 ' + $got.Substring(0,16) + '), 保持旧版')
      if (-not $Quiet) { Write-Host ('  ' + $nm + ' 校验不过, 已放弃(保持旧版)') -ForegroundColor Red }
      return $false
    }
    $plan += [PSCustomObject]@{ Name = $nm; Bytes = $bytes; Sha = $got }
  }
  if ($plan.Count -eq 0) { Log '升级失败: 升级信息里没有可用的脚本'; return $false }
  # 2026-10-10 (复核 P1): 备份**只为这次真的要写的文件**留(上面 $plan 里装的就是全部要写的),
  # 而且名字带上"被换掉的那个版本号"。老写法是固定名 <文件>.bak —— 每次升级都刷一遍,
  # 半新半旧的中间态、或"有问题的那一版"会把当初那份好副本盖掉, 本地兜底越用越旧。
  # 现在: 没被换的文件一个字节都不碰; 同名备份已存在就绝不覆盖; 每个脚本最多留 5 份。
  foreach ($it in $plan) {
    $dst = Join-Path $global:BWRoot $it.Name
    $bak = Backup-BwScriptForUpdate $dst $local
    # 2026-10-12 (审查 P1): 直接 WriteAllBytes 盖目标文件不是原子操作 —— 写到一半
    # 断电/被杀, 半截 core.ps1 会**永远留在数据目录里**(launcher 按 .version 判定
    # "已就位"就不再重拉), 等于砖化。改成: 临时文件 → 读回验 sha → 原子替换 →
    # 替换后再验一遍; 中途失败且有本次备份时, 用备份把目标恢复回旧版。
    $tmpU = $dst + '.' + $PID + '.updatetmp'
    try {
      [System.IO.File]::WriteAllBytes($tmpU, $it.Bytes)
      $back = [System.IO.File]::ReadAllBytes($tmpU)
      if ($back.Length -ne $it.Bytes.Length -or (Get-BwSha256Hex $back) -ne $it.Sha) { throw '临时文件读回校验不一致' }
      if (Test-Path -LiteralPath $dst) { [System.IO.File]::Replace($tmpU, $dst, [NullString]::Value) }
      else { [System.IO.File]::Move($tmpU, $dst) }
      $fin = [System.IO.File]::ReadAllBytes($dst)
      if ((Get-BwSha256Hex $fin) -ne $it.Sha) { throw '替换后读回校验不一致' }
      Log ('升级: ' + $it.Name + ' 已更新 (' + $it.Bytes.Length + ' 字节, sha256=' + $it.Sha.Substring(0,16) + ')')
    } catch {
      Log ('升级失败: 写 ' + $it.Name + ' 出错: ' + $_.Exception.Message + ' (保持旧版)')
      if (-not $Quiet) { Write-Host ('  写 ' + $it.Name + ' 失败: ' + $_.Exception.Message) -ForegroundColor Red }
      try { if (Test-Path -LiteralPath $tmpU) { [System.IO.File]::Delete($tmpU) } } catch {}
      try {
        $curSha = ''
        if (Test-Path -LiteralPath $dst) { $curSha = Get-BwSha256Hex ([System.IO.File]::ReadAllBytes($dst)) }
        if ($curSha -and $curSha -ne $it.Sha -and $bak -and (Test-Path -LiteralPath $bak)) {
          Copy-Item -LiteralPath $bak -Destination $dst -Force
          Log ('升级: 已用本机备份 ' + (Split-Path $bak -Leaf) + ' 恢复 ' + $it.Name)
        }
      } catch {}
      return $false
    }
  }
  # 2026-10-05 修: 这里**不能**用 Set-Content -Encoding UTF8 —— PS 5.1 会在文件开头加上
  # UTF-8 BOM(EF BB BF), 而 launcher.py 用 Python 读 `.version` 时 BOM 会把版本号解析坏
  # (当成 0.0), 于是 launcher 判定"数据目录里的脚本比 exe 旧", 下次启动就把刚升级好的
  # 脚本覆盖回旧版 —— 现象是"提示升级成功, 重启又变回旧版本"。改用 .NET 直写(不带 BOM)。
  try { [System.IO.File]::WriteAllText((Join-Path $global:BWRoot '.version'),  [string]$info.version, (New-Object System.Text.UTF8Encoding($false))) } catch {}
  try { [System.IO.File]::WriteAllText((Join-Path $global:BWRoot '.upgraded'), [string]$info.version, (New-Object System.Text.UTF8Encoding($false))) } catch {}
  if ($Animated) { Show-BwUpGradeStep 3 3 '校验与安装' $true 'sha256 全部通过'; Show-BwUpGradeDone $true ([string]$info.version) '下一次运行生效' }
  Log ('升级完成: 脚本 -> v' + $info.version + ' (已就位; 主程序仍是 v' + $lau + ')')
  if (-not $Quiet) { Write-Host ('  脚本已升到 v' + $info.version) -ForegroundColor Green }
  # 2026-12-21: 脚本刚落地, 同一次里接着把主程序也补上(新脚本的下载已经会走系统代理)。
  # 原来这里直接 return, 主程序那一关永远等"下一次运行", 而下次运行又先撞 min_launcher,
  # 于是能升脚本、永远升不了主程序。
  if ($needLau) {
    Log ('升级: 脚本已更新到 v' + $info.version + ', 继续把主程序升到 v' + $tgtLau + ' 以上 (本机 v' + $lau + ')')
    return (Invoke-BwLauncherUpdate -Quiet:$Quiet -Info $info -Animated:$Animated -ReopenMenu:$ReopenMenu)
  }
  return $true
}
# ---- 自动轮换进度 (state.json): 每次运行是独立进程, 靠这个文件把节奏串起来 ----
# 只记三件事: 今天切过必应没有 / 上次换壁纸是什么时候 / 上次开机时间。
# 聚焦的"不重复"靠 queue —— 把库里所有图洗一次牌按顺序发, 发完再下载 6 张重洗一轮。
# ---- 读 JSON 文件: 分清"文件不在"和"文件坏了" (2026-10-09 审查 H-6) ----
# 返回一个对象: Ok(能不能用) / Missing(文件在不在) / Value(读到的对象) / Why(坏在哪)。
# 为什么要专门写这个: 原来 state.json 一律 ConvertFrom-Json + try{}catch{}, 读失败
# 与"文件不存在"在后面的逻辑里长得一模一样 —— 于是被截断的 state.json 会被当成
# "老版本结构"静默重置, 用户只会发现自己的收藏夹不见了。
function Read-BwJsonState([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) {
    return [PSCustomObject]@{ Ok = $false; Missing = $true; Value = $null; Why = '文件不存在' }
  }
  $raw = ''
  try { $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) }
  catch { return [PSCustomObject]@{ Ok = $false; Missing = $false; Value = $null; Why = ('读不出来: ' + $_.Exception.Message) } }
  $t = $raw.Trim()
  if (-not $t) { return [PSCustomObject]@{ Ok = $false; Missing = $false; Value = $null; Why = '文件是空的(0 字节或只有空白)' } }
  # 尾部校验: 完整的 JSON 对象一定以 } 收尾。写盘写到一半被强杀, 最常见的样子就是
  # "连收尾括号都没有" —— 这一条比"能不能解析"更早、更准地认出截断。
  if (-not $t.EndsWith('}')) {
    return [PSCustomObject]@{ Ok = $false; Missing = $false; Value = $null; Why = ('内容不完整: 结尾没有右花括号, 像是写到一半被中断 (共 ' + $raw.Length + ' 字符)') }
  }
  try { $v = $raw | ConvertFrom-Json }
  catch { return [PSCustomObject]@{ Ok = $false; Missing = $false; Value = $null; Why = ('JSON 解析失败: ' + $_.Exception.Message) } }
  return [PSCustomObject]@{ Ok = $true; Missing = $false; Value = $v; Why = '' }
}
# 状态文件坏了之后的处理: 救 -> 留档 -> 出声(日志写 ERROR + 菜单提示一次)。
# 返回救回来的对象; 救不回来返回 $null(调用方按"新装"处理, 但用户已被明确告知)。
function Repair-BwDamagedState([string]$why) {
  $note = '换图进度文件(state.json)读不出来: ' + $why
  # 2026-10-12: 原子写的临时文件名带 PID(见 Save-BwTextAtomic), 这里按
  # "state.json*.tmp" 找**最新**的一份; 老的固定名 .tmp 也照样被这个通配捞到。
  $tmp = ''
  try {
    $tdir = Split-Path $global:BWState -Parent
    $tleaf = Split-Path $global:BWState -Leaf
    $tcand = @(Get-ChildItem -LiteralPath $tdir -File -Filter ($tleaf + '*.tmp') -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($tcand.Count -gt 0) { $tmp = [string]$tcand[0].FullName }
  } catch {}
  # 留档名要保证唯一: 同一秒里损坏两次(测试里就是这么撞上的)时, 重名会让
  # File.Move 直接失败 —— 那就等于"证据留不下来", 跟静默重置一样糟。
  $baseKeep = $global:BWState + '.corrupt-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
  $keep = $baseKeep
  $kn = 1
  while (Test-Path -LiteralPath $keep) { $kn++; $keep = $baseKeep + '-' + $kn }
  $obj = $null
  # 1) 先看原子写留下的临时文件: 写入被打断时, 完整的新内容往往就在它里面
  if ($tmp -and (Test-Path -LiteralPath $tmp)) {
    $r = Read-BwJsonState $tmp
    if ($r.Ok) { $obj = $r.Value }
  }
  # 2) 坏文件改名留档, 不删 —— 里面可能还有能手工认出来的收藏名单
  try {
    [System.IO.File]::Move($global:BWState, $keep)
    $note += '; 损坏的原文件已留档: ' + (Split-Path $keep -Leaf)
  } catch {
    $note += '; 损坏的原文件改名失败(' + $_.Exception.Message + '), 仍在原处'
  }
  # 3) 临时文件里那份完整内容顶上 —— 它就是"上次没来得及替换的那一份"
  if ($obj) {
    try {
      [System.IO.File]::Move($tmp, $global:BWState)
      $note += '; 已用未完成的临时文件里的完整内容恢复(收藏与进度都还在)'
    } catch {
      $obj = $null
      $note += '; 临时文件放回原位失败(' + $_.Exception.Message + ')'
    }
  }
  if (-not $obj) { $note += '; 队列/看过名单无法恢复, 收藏名单请从留档文件里手工找回' }
  Log $note 'ERROR'
  # 4) 留一个标记, 菜单下次进来提示一次(提示完自己删掉, 不刷屏)
  try { [System.IO.File]::WriteAllText((Join-Path $global:BWRoot 'state.corrupt.flag'), $note, (New-Object System.Text.UTF8Encoding($false))) } catch {}
  return $obj
}
function Get-BwState {
  $existed = Test-Path -LiteralPath $global:BWState
  $s = $null
  $damaged = $false
  $why = ''
  if ($existed) {
    $r = Read-BwJsonState $global:BWState
    if ($r.Ok) { $s = $r.Value } else { $damaged = $true; $why = [string]$r.Why }
  }
  $ver = 0
  $needImport = $false
  $needDl = $false
  if ($damaged) {
    # 2026-10-09 (审查 H-6): 文件在、但内容读不出来 = 被写坏了, 不是"老版本结构"。
    # 先尽量救(原子写留下的 .tmp 里往往就是完整的新内容), 救不回来就留档 + ERROR + 菜单提示一次。
    $s = Repair-BwDamagedState $why
    $existed = $false   # 上面已经明确处理过, 不要再按"老结构"多报一次"已重置"
  }
  if ($s) { try { $ver = [int]$s.schema } catch { $ver = 0 } }
  if ($ver -lt 3) {
    # 3 以前的结构不一样, 没法迁, 重置
    if ($existed) { Log ('节奏进度文件版本 ' + $ver + ' -> 8, 结构太老迁不动, 已重置 (下一次运行会重新切一次必应当日图)') }
    $s = New-Object PSObject
  } elseif ($ver -eq 3) {
    # 3 -> 4 只是多了两个字段, 原有的换图进度全部保留
    Log '节奏进度文件 3 -> 4: 保留原有进度, 新增必应水位线'
  } elseif ($ver -eq 4) {
    # 4 -> 5 多了收藏名单, 换图进度、队列、水位线一律保留
    Log '节奏进度文件 4 -> 5: 保留原有进度, 新增收藏名单'
  } elseif ($ver -eq 5) {
    # 5 -> 6 多了"看过"名单, 换图进度、队列、收藏一律保留
    Log '节奏进度文件 5 -> 6: 保留原有进度, 新增「看过」名单(用来避免重洗时又排回老图)'
    # 名单是新东西, 以前换过的图一张都没记过。不回填的话那批图重洗时照样排回来,
    # 等于换了版本照样重复。日志里每次换图都有记录, 从那儿捞回来。
    $needImport = $true
  } elseif ($ver -eq 6) {
    # 6 -> 7 多了「累计下载张数」(菜单首页要显示), 进度/队列/收藏/看过名单一律保留
    Log '节奏进度文件 6 -> 7: 新增累计下载张数 (菜单首页显示, 只增不减)'
    $needDl = $true
  } elseif ($ver -eq 7) {
    # 7 -> 8 多了「每张图最近一次换到桌面的时刻」(hist_at)。老图回收要靠它算
    # "这张图多少天没出现了", 所以必须留时间; 换图进度、队列、收藏、看过名单一律保留。
    # 老数据没有时间戳的那部分, 回收判定会退回按「看过」名单的位置当年龄。
    Log '节奏进度文件 7 -> 8: 新增每张图最近换图时间(给老图回收算间隔用), 进度/队列/收藏一律保留'
  }
  # bing_high_date : 必应补漏的水位线, 只往前不后退 (详见 Get-BwHighDate)
  # favorites      : 收藏的图片文件名, 只记名字 (和 queue 一个口径); 图被删掉也
  #                  留着, 取用时自然剔除, 不必提前清理 —— 万一手滑删了还能加回来。
  # history        : **看过**的图的唯一标识(不是文件名, 见 Get-BwNameKey)。
  #                  有了它, 队列洗牌时才能把看过的挑出去 —— 不然每洗一轮,
  #                  昨天看过的 18 张又排回来, 客户看到的就是"这张我昨天不是刚看过吗"。
  # dl_total       : 从装上那天起**累计下载过多少张**。只增不减 —— 图被删掉、
  #                  被移走、被库上限清进回收站, 这个数都不往回退(那是"下载过",
  #                  不是"现在还有")。删掉之后重新下载算新的一张, 如实再加一次。
  # dl_filled      : 老版本升级上来时做过回填没有(0/1)。回填只做一次。
  # strangers      : 库里"不是本程序下载的图"的图片编号 (见 Update-BwStrangers)。
  #                  只做记号, 图原地不动; 自动轮换时跳过它们。
  $def = [ordered]@{
    schema = 8; last_bing_date = ''; last_swap = ''; last_boot = ''
    queue = @(); refills = 0; shown = 0; last_wall = ''
    bing_high_date = ''; favorites = @(); history = @()
    dl_total = 0; dl_filled = 0; strangers = @()
    hist_at = @{}
  }
  foreach ($k in $def.Keys) {
    $p = $s.PSObject.Properties[$k]
    if ((-not $p) -or ($null -eq $p.Value)) { Add-Member -InputObject $s NoteProperty $k $def[$k] -Force }
  }
  # schema 要**强制**写成当前版本: 上面那个循环只在"字段缺失或为空"时才补,
  # 而 schema 永远是 3 (有值), 于是升完级还是 3, 每次进来都要再"升级"一遍。
  Add-Member -InputObject $s NoteProperty schema 8 -Force
  # 这时候 history 字段已经补齐了, 回填才安全
  if ($needImport) {
    $n = Import-BwHistFromLog $s
    if ($n -gt 0) { Log ('  从日志回填了 ' + $n + ' 张「看过」的图 (以前换过的现在也认得出来了)') }
  }
  if ($needDl -and ([int]$s.dl_filled -eq 0)) {
    # 老版本从没记过"下载过几张"。装上新版第一次进来时补一个基数:
    # 库里还剩下的 + 「看过」名单里记着的(删掉的图名字还留着) + 日志里能翻到的
    # 下载记录, 三处按图片编号去重后取并集 —— 能追溯到的都算上。
    $n2 = Fill-BwDlBase $s
    if ($n2 -gt 0) {
      $s.dl_filled = 1
      Log ('  累计下载张数: 按现有痕迹回填了 ' + $n2 + ' 张 (更早就下载过、又已经被清出名单的, 查不到了)')
      # 当场落盘: 回填只该做一次, 不落盘的话下次进来又要重算一遍。
      # !! 这里只能走最底层的整份写, 绝不能调 Save-BwStateKeepFav !!
      # Save-BwStateKeepFav 的第一件事就是再读一次 state (Get-BwState), 而磁盘
      # 此刻还是旧 schema -> 又进到这个分支 -> 再调 -> 无限递归, 直撞 PowerShell
      # 的调用深度上限 ("call depth overflow")。
      # 实测(2026-09-22, 沙箱复现): 20~35 秒刷约 595 行日志后抛异常, 且磁盘
      # state.json 始终写不进去 —— 升级结果永远落不了盘, 之后每次巡检都再撞一次,
      # 被 Invoke-BwCycle 的 catch 吞成一句"轮换异常", 表现就是"壁纸再也不自动换"。
      # 迁移写盘不需要合并/再读: 这份 $s 就是刚读出来的, 只改了 schema 和 dl_filled。
      # dl_total 只是显示缓存(真账在流水文件里), 落盘前按流水同步一次 —— 和
      # Save-BwState 的做法一致, 免得文件里写着 0、界面却显示真实张数。
      try { $s.dl_total = Get-BwDlTotal $s } catch {}
      # 2026-10-09 (审查 H-7): 原子写。这一份写盘发生在"老版本升上来"的迁移里,
      # 写坏了一样会被当成"结构不对"重置 —— 迁移期恰恰最不该丢数据。
      [void](Save-BwJsonAtomic $global:BWState $s)
    }
  }
  return $s
}

# ---- 累计下载张数 ----
# 用户要的是「从装上那天起一共下载过多少张」, 而且删掉的、被清走的都要算。
# v1.6.3 之前它只记在 state.json 的 dl_total 字段里 —— 有个致命漏洞:
# 菜单进程一直握着自己那份旧快照, 之后任何一次 Save-BwState 整份写回,
# 都会把下载时刚 +1 落盘的数打回旧值 (实测: 一天连下 6 张, 6 次 +1 全被
# 吞掉, 累计显示 53, 库里却有 59 张 —— 账对不上)。
# 现在改成**独立流水文件**: 每下载一张追加一行图片编号, 追加写不会被任何
# 进程覆盖; state.json 里的 dl_total 降级为显示缓存, 谁覆盖都不影响真账。
# 这份流水同时就是「程序下载清单」: 编号在流水里的 = 程序下载的;
# 库里出现编号不在流水里的图, 就是后来混进来的; 程序每次巡检会自动把它们移到各自库的「_外来待确认」, 不用用户动手校验。
# 读流水: 返回 @($总行数, $编号HashSet)。总行数 = 累计下载张数
# (删掉重下同一张会有两行, 如实算两张 —— "下载过"是次数, 不是品种);
# 编号集合 = 下载清单 (判断一张图是不是程序下的, 用它)。
function Read-BwDlLedger {
  $keys = New-Object 'System.Collections.Generic.HashSet[string]'
  $lines = 0
  try {
    if (Test-Path -LiteralPath $global:BWDlLedger) {
      foreach ($ln in @(Get-Content -LiteralPath $global:BWDlLedger -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        $k = ([string]$ln).Trim()
        if (-not $k) { continue }
        $lines++
        [void]$keys.Add($k)
      }
    }
  } catch {}
  return @($lines, $keys)
}
# 从现有痕迹建一次流水 (只在流水文件不存在时发生, 幂等):
#   1) 两个库里现在还剩下的图   2) 「看过」名单 —— 删掉的图编号还留着
# 查不到的部分不猜: 数字只会**偏小**, 不会凭空变大。之后每下载一张都真记一行。
function New-BwDlLedgerFromTraces($s) {
  try {
    if (Test-Path -LiteralPath $global:BWDlLedger) {
      $r = Read-BwDlLedger
      return [int]$r[0]
    }
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    try {
      $c = Get-BwConfig
      foreach ($d in @([string]$c.bing_save_dir, [string]$c.spotlight_save_dir)) {
        if ($d -and (Test-Path -LiteralPath $d)) {
          foreach ($f in @(Get-ChildItem -LiteralPath $d -File -Filter *.jpg -ErrorAction SilentlyContinue)) {
            $k = Get-BwNameKey $f.Name
            if ($k) { [void]$set.Add($k) }
          }
        }
      }
    } catch {}
    foreach ($h in @(Get-BwHist $s)) { if ($h) { [void]$set.Add([string]$h) } }
    $sb = New-Object System.Text.StringBuilder
    foreach ($k in $set) { [void]$sb.AppendLine($k) }
    [System.IO.File]::WriteAllText($global:BWDlLedger, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    Log ('下载流水账初始化: 登记了 ' + $set.Count + ' 张 (库里现有 + 看过名单; 更早下载、又被清出痕迹的查不到)')
    return $set.Count
  } catch { return 0 }
}
function Get-BwDlTotal($s) {
  # 流水文件在就以它为准 —— 哪怕里面是 0 行。少了这道判断, 库是空的
  # (新装的机器) 时每次显示"累计下载"都要把两个库重扫一遍。
  if (Test-Path -LiteralPath $global:BWDlLedger) { $r = Read-BwDlLedger; return [int]$r[0] }
  # 流水文件缺失: 从痕迹补建一次 (老版本升级 / 用户手动删过数据目录)
  try { $n = New-BwDlLedgerFromTraces $s; if ($n -gt 0) { return $n } } catch {}
  if ($s) { try { return [int]$s.dl_total } catch { return 0 } }
  return 0
}
# 下载清单 (编号集合)。自动校验图库 (Repair-BwVerifyLibrary) 用它分辨
# 「程序下载的」和「混进来的」。
function Get-BwDlKeys {
  if (-not (Test-Path -LiteralPath $global:BWDlLedger)) { New-BwDlLedgerFromTraces $null | Out-Null }
  $r = Read-BwDlLedger
  return $r[1]
}
# 图库里"不是本程序下载的那些图" —— **只做记号, 不动文件**。
#
# 依据: 每张程序下载的图都在 dl_ledger.log 登记了编号 (见 Add-BwDlCount)。
# 库里有、清单里没有的 = 你自己放进去的 / 改过名的 / 更老版本下的(痕迹查不到)。
#
# 记号记在 state.json 的 strangers 里 (只存图片编号, 和「看过」名单一个口径)。
# 打完记号的效果有两个, 都**不碰文件**:
#   1) 自动轮换时跳过它们 —— 程序只换自己下过的图, 你自己的图不会被换到桌面上;
#   2) 菜单里能看见: 首页报个数, 库列表里 [4] 那张标一个「外」字。
# 图本身原地不动、不改名、不删 —— 图库是你的地盘。
#
# 全程不用你管: 每次后台巡检自动跑一遍, 进了新的图自己就认出来了。
# -DryRun 时只算不写 —— 试运行的意思就是"什么都不改"。
# 返回做了记号的张数。
function Update-BwStrangers {
  try {
    $c = Get-BwConfig
    $keys = Get-BwDlKeys
    $list = @()
    foreach ($d in @([string]$c.bing_save_dir, [string]$c.spotlight_save_dir)) {
      if (-not ($d -and (Test-Path -LiteralPath $d))) { continue }
      foreach ($f in @(Get-BwPicFiles $d)) {
        $k = Get-BwNameKey $f.Name
        if ($k -and -not $keys.Contains($k)) { $list += $k }
      }
    }
    $list = @($list | Select-Object -Unique)
    if ($global:BWDry) {
      if ($list.Count -gt 0) { Log ('试运行: 认出 ' + $list.Count + ' 张不在下载清单里的图 (本应做记号, 不写盘)') }
      return $list.Count
    }
    $s = Get-BwState
    if (-not $s) { return $list.Count }
    $before = @(@($s.strangers) | Where-Object { $_ }).Count
    $s.strangers = $list
    if ($list.Count -ne $before) {
      Log ('图库记号: 不在下载清单里的图 ' + $before + ' -> ' + $list.Count + ' 张 (原地不动, 不参与自动轮换)')
    }
    Save-BwStateKeepFav $s
    return $list.Count
  } catch { return 0 }
}
# 老版本升级路径保留原函数名: 算痕迹并集, 回填 state 里的显示缓存。
function Fill-BwDlBase($s) {
  $n = New-BwDlLedgerFromTraces $s
  if ($n -gt (Get-BwDlTotal $s)) { $s.dl_total = $n }
  return (Get-BwDlTotal $s)
}
# 成功下载一张 +1: 往流水追加一行图片编号。追加写不怕并发,
# 也不会被任何整份写回覆盖 —— 这是它比记在 state.json 里可靠的根本原因。
function Add-BwDlCount([int]$n = 1, [string]$key) {
  if ($n -le 0) { return }
  try {
    # 流水还没建过的话先按痕迹建一次 (幂等) —— 别让第一行下载记录顶掉基数。
    # 判断"建过没有"看文件在不在, 不能看行数: 库是空的时流水本来就是 0 行,
    # 看行数的话每下载一张都要把两个库重扫一遍。
    if (-not (Test-Path -LiteralPath $global:BWDlLedger)) { New-BwDlLedgerFromTraces $null | Out-Null }
    if (-not $key) { $key = 'unknown-' + (Get-Date -Format 'yyyyMMddHHmmss') }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $n; $i++) { [void]$sb.AppendLine($key) }
    [System.IO.File]::AppendAllText($global:BWDlLedger, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
  # state 里的 dl_total 只是显示缓存, 尽力同步一下 (失败不影响真账)
  try {
    $s = Get-BwState
    if ($s) {
      $s.dl_total = Get-BwDlTotal $s
      Save-BwStateKeepFav $s
    }
  } catch {}
}
# ---- 图库上限 ----
# 库只增不减的话, 用几个月就攒到上千张好几个 GB。设个上限, 超了就把
# **已经看过**的最老的几张清走; 没看过的一律不动(那是等着换的, 删了还得重新下)。
function Get-BwLibCap {
  $c = Get-BwConfig
  $v = 0
  try { $v = [int]$c.lib_cap } catch { $v = 0 }
  return $v
}
# 必应库的上限(0 = 不限)。跟聚焦库**各算各的** —— 两个库用途不同:
# 聚焦是轮换主力, 必应是「每日一图」的存档, 用户可能想给不同的张数。
# (2026-10-10 晚新增, 起因: 用户担心别的用户硬盘小 —— 必应库原来根本没上限。)
function Get-BwBingCap {
  $c = Get-BwConfig
  $v = 0
  try { $v = [int]$c.bing_cap } catch { $v = 0 }
  return $v
}
# 移进回收站(能还原)。走不通就退到「已看过」文件夹 —— 绝不直接删文件。
function Move-BwToRecycle([string]$path) {
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  try {
    Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($path,
      [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
      [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
    return $true
  } catch {}
  try {
    $c = Get-BwConfig
    $par = Split-Path ([string]$c.spotlight_save_dir) -Parent
    if ($par) {
      $d2 = Join-Path $par '已看过'
      [void](New-BwDir $d2)
      Move-Item -LiteralPath $path -Destination (Join-Path $d2 (Split-Path $path -Leaf)) -Force -ErrorAction Stop
      return $true
    }
  } catch {}
  return $false
}
# 换完一张之后调一次: 库超上限就淘汰看过的最老的, 直到降到上限以内。
# 一个库的裁剪: 超过 $cap 张就把「已经看过的、最老的」移进回收站(能还原), 绝不动没看过的。
# $label 只用于日志(图库 / 必应库)。移进回收站**不释放空间**(回收站还在同一块盘上),
# 所以界面上别把"裁了"说成"腾出了空间" —— 想真腾地方得清空回收站。
function Trim-BwOneDir($s, [string]$dir, [int]$cap, [string]$label) {
  if ($cap -le 0) { return 0 }
  if (-not $dir) { return 0 }
  if (-not (Test-Path -LiteralPath $dir)) { return 0 }
  $files = @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue)
  $over = $files.Count - $cap
  if ($over -le 0) { return 0 }
  $hist = @(Get-BwHist $s)
  # 当前正显示的那张、收藏的图都不能动
  $curKey = ''
  if ($s.last_wall) { $curKey = Get-BwNameKey (Split-Path ([string]$s.last_wall) -Leaf) }
  $favKeys = @{}
  # 【2026-10-25 待办 #64 修·收藏的图会被"库上限"裁进回收站】
  # 两边口径不一样：「看过」名单(history)存的是 Get-BwNameKey 折出来的 **slug**
  # (聚焦那种 `日期_中文标题_hash_lakemisurinaitaly.jpg` 只留最后一段)，
  # 而收藏夹存的是**整文件名**。原来这里直接拿整文件名当键去比 slug，必然比不中 ——
  # 于是「收藏的图都不能动」这条对聚焦图**从来没生效过**。
  # 本机真账为证：state.json 的 favorites 是
  #   2026-10-15_逐高之争_858939eb_shanghaiskyscrapers.jpg（整文件名）
  # 而 history 里是 shanghaiskyscrapers（slug）。
  # 修法：收藏名单**两个口径都折一遍**再入表（整文件名 + 它的 key），
  # 老数据里"只记了 slug"的那种收藏也照样护得住。
  # 同一套折算在画廊那里早就有了（见 Get-BwPanelGalleryItems 的 $favKeys），这次是对齐口径。
  foreach ($fn in @(Get-BwFav $s)) {
    if (-not $fn) { continue }
    $favKeys[[string]$fn] = $true
    $fk = Get-BwNameKey ([string]$fn)
    if ($fk) { $favKeys[[string]$fk] = $true }
  }
  $picked = @{}
  $cand = @()
  # ① 先淘汰「已经看过的、最老的」—— 与改之前一致
  foreach ($h in $hist) {
    $hk = [string]$h
    if ((-not $hk) -or ($hk -eq $curKey) -or $favKeys.ContainsKey($hk) -or $picked.ContainsKey($hk)) { continue }
    $f = @($files | Where-Object { (Get-BwNameKey $_.Name) -eq $hk } | Select-Object -First 1)
    if ($f.Count -gt 0) { $cand += $f[0]; $picked[$hk] = $true }
    if ($cand.Count -ge $over) { break }
  }
  # ② 还不够(库里大量"从没轮到过"的图): 按文件名里的日期从早到晚补。
  #    2026-10-23 修: 原来只淘汰"看过的" —— 「必应库上限」形同虚设:
  #    用户设 200 张, 实际能长到 1110 张(4.6 GB), 因为绝大多数图一辈子没被轮到过。
  #    现在的口径: **上限就是上限**, 只保护「当前壁纸 / 收藏 / 做了记号的外来图」。
  if ($cand.Count -lt $over) {
    $rest = @($files | Where-Object {
        $k = Get-BwNameKey $_.Name
        ($k -ne $curKey) -and (-not $picked.ContainsKey([string]$k)) -and (-not $favKeys.ContainsKey([string]$k))
      } | Sort-Object -Property Name)
    foreach ($f in $rest) {
      $cand += $f
      if ($cand.Count -ge $over) { break }
    }
  }
  # 一轮最多搬这么多: 差得太多时别让一次换图卡在搬文件上, 剩下的下一轮继续
  $bulk = 250
  if ($cand.Count -gt $bulk) { $cand = @($cand | Select-Object -First $bulk) }
  $moved = 0
  foreach ($f in $cand) {
    if (Move-BwToRecycle $f.FullName) { $moved++ }
  }
  if ($moved -gt 0) {
    $more = ''
    if ($moved -lt $over) { $more = '; 还差 ' + ($over - $moved) + ' 张, 下一轮继续' }
    Log ($label + '上限 ' + $cap + ' 张: 库里 ' + $files.Count + ' 张, 超出 ' + $over + ' 张 -> 本轮移进回收站 ' + $moved + ' 张' + $more)
  }
  return $moved
}
# 2026-11-05: 队列洗不出来时, 把当前模式库里「已经用过」的最老几张移进回收站(可还原)。
# 只动用过的; 收藏、当前正在显示的那张都留着。删完由调用方强制下载新图补位。
function Clear-BwUsedOldest($s, [string]$mode, [int]$want) {
  if ($want -le 0) { return 0 }
  try {
    $c = Get-BwConfig
    if ($mode -eq 'commons') { $dir = Get-BwSrcDir $c 'commons' }
    elseif ($mode -eq 'picsum') { $dir = Get-BwSrcDir $c 'picsum' }
    elseif ($mode -eq 'wallhaven') { $dir = Get-BwSrcDir $c 'wallhaven' }
    elseif ($mode -eq 'bing') { $dir = [string]$c.bing_save_dir }
    else { $dir = [string]$c.spotlight_save_dir }
    if ((-not $dir) -or (-not (Test-Path -LiteralPath $dir -PathType Container))) { return 0 }
    # 2026-11-09 修: 万象/随拍库本来就小, 不该被"删一张补一张"掏空。
    # 保留下限与该源的库容上限一致(默认 200, 与聚焦/必应同一道闸): 只有库超过上限才淘汰,
    # 没满就一张都不删。删除仍只在「已经下到新图」之后(调用点已改), 一次最多删 $want 张。
    # 宁可重复用旧图, 也绝不把库掏空 —— 没图可换比重复严重得多。
    $allJpg = @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue)
    # 2026-11-09 用户「淘汰机制和聚焦/必应一样」: 万象/随拍库本来就小, 不该被"删一张补一张"掏空。
    # 保留下限与该源的库容上限一致 —— 只有库超过上限(与聚焦/必应同一道闸)才淘汰, 没满就一张都不删。
    if ($mode -eq 'commons') { $kc = Get-BwSrcCap $c 'commons' }
    elseif ($mode -eq 'picsum') { $kc = Get-BwSrcCap $c 'picsum' }
    elseif ($mode -eq 'wallhaven') { $kc = Get-BwSrcCap $c 'wallhaven' }
    elseif ($mode -eq 'bing') { $kc = Get-BwBingCap $c }
    else { $kc = Get-BwLibCap $c }
    if (($kc -le 0) -or ($kc -ge 99999)) { $keepMin = 999999 } else { $keepMin = $kc }
    $mayDelete = $allJpg.Count - $keepMin
    if ($mayDelete -le 0) {
      Log ('本模式库 ' + $allJpg.Count + ' 张, 未超过上限 ' + $keepMin + ', 不淘汰旧图(与聚焦/必应同口径)')
      return 0
    }
    $want = [Math]::Min($want, $mayDelete)
    $used = @{}
    foreach ($h in @(Get-BwHist $s)) { if ($h) { $used[[string]$h] = $true } }
    $cur = ''
    if ($s.last_wall) { $cur = Get-BwNameKey (Split-Path ([string]$s.last_wall) -Leaf) }
    $favKeys = @{}
    foreach ($fn in @(Get-BwFav $s)) {
      if (-not $fn) { continue }
      $favKeys[[string]$fn] = $true
      $favKeys[(Get-BwNameKey ([string]$fn))] = $true
    }
    $cand = @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue |
      Where-Object {
        $k = Get-BwNameKey $_.Name
        $used.ContainsKey($k) -and ($k -ne $cur) -and
        (-not $favKeys.ContainsKey($k)) -and (-not $favKeys.ContainsKey([string]$_.Name))
      } | Sort-Object -Property Name | Select-Object -First $want)
    $n = 0
    foreach ($f in $cand) { if (Move-BwToRecycle $f.FullName) { $n++ } }
    return $n
  } catch { return 0 }
}

# 库超上限就裁。2026-10-10 晚起**两个库都裁**: 聚焦按 lib_cap、必应按 bing_cap,
# 两个上限各自可以设 0 = 不限(菜单 [S] → [8] 与 [b])。
function Trim-BwLibrary($s) {
  $c = Get-BwConfig
  $n = 0
  $n += (Trim-BwOneDir $s ([string]$c.spotlight_save_dir) (Get-BwLibCap) '图库')
  $n += (Trim-BwOneDir $s ([string]$c.bing_save_dir) (Get-BwBingCap) '必应库')
  return $n
}

# 从 wallpaper.log 把"以前换过哪些图"捞回来填进「看过」名单。
# 名单是 v1.5.4 才有的, 老用户升级上来时名单是空的 —— 不回填的话,
# 那批以前看过的图重洗队列时照样排回来, 换了个版本照样重复。
function Import-BwHistFromLog($s) {
  $n = 0
  if (-not $s) { return 0 }
  if (-not (Test-Path -LiteralPath $global:BWLog)) { return 0 }
  try {
    foreach ($line in @(Get-Content -LiteralPath $global:BWLog -Encoding UTF8 -ErrorAction SilentlyContinue)) {
      if ($line -match '->\s*(.+?)\s*\(ok=') {
        $nm = $matches[1].Trim()
        if ($nm) { Add-BwHist $s $nm; $n++ }
      }
    }
  } catch {}
  return $n
}

# ---- 「看过」名单 ----
# 记**图的唯一标识**, 不是文件名。原因: 聚焦图的文件名带下载日期前缀
# (2026-09-19_标题_slug.jpg), 同一张图换个日子再下载一次, 文件名就变了 ——
# 只比文件名会当成两张不同的图, 于是又下载一遍、又排进队列, 客户又看一次。
# 而文件名末尾那截 slug 是图片本身在微软那边的唯一编号, 换个日期也不变。
# 必应图没有 slug, 用完整文件名(日期+标题, 本身就唯一)。
function Get-BwNameKey([string]$name) {
  if (-not $name) { return '' }
  $n = [string]$name
  $b = [System.IO.Path]::GetFileNameWithoutExtension($n)
  $i = $b.LastIndexOf('_')
  if ($i -gt 0) {
    $tail = $b.Substring($i + 1)
    # 聚焦的 slug 是纯小写英文数字(如 lakemisurinaitaly), 长度至少 6
    if ($tail -match '^[a-z0-9]{6,}$') { return $tail }
  }
  return $b
}
function Get-BwHist($s) {
  if (-not $s) { return @() }
  return @(@($s.history | Where-Object { $_ }) | ForEach-Object { [string]$_ })
}
# 记一张"看过了"。名单有上限(400), 老的自然淘汰, 免得 state.json 越攒越大。
function Add-BwHist($s, [string]$name) {
  $k = Get-BwNameKey $name
  if (-not $k) { return }
  $h = @(Get-BwHist $s)
  if (-not ($h -contains $k)) {
    $h = @(@($h) + @($k))
    if ($h.Count -gt 50000) { $h = @($h | Select-Object -Last 50000) }
    $s.history = $h
  }
  # 2026-10-09: 顺手记下"这张图是什么时候换到桌面的"。老图回收(间隔 >= recycle_min_days 天)
  # 全靠它; 名单本身只有名字, 没有时间。重复看到同一张时更新这个时间(等于把它的间隔重新计时)。
  $at = Get-BwHistAt $s
  $at[[string]$k] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  # 名单裁到 400 条, 时间戳表跟着裁 —— 不然 state.json 会越攒越大
  $keep = @{}
  foreach ($x in $h) {
    $kk = [string]$x
    if ($at.ContainsKey($kk)) { $keep[$kk] = $at[$kk] }
  }
  Set-BwHistAt $s $keep
}
function Save-BwState($s) {
  $s.queue = @($s.queue | Where-Object { $_ })
  # dl_total 是显示缓存, 真账在流水文件里。写回前按流水同步一次:
  # 这样菜单进程哪怕握着旧快照整份覆盖, 带出去的也是当前真值,
  # 不会再把后台刚 +1 的数打回去 (v1.6.2 丢计数就是这个路子)。
  try { $s.dl_total = Get-BwDlTotal $s } catch {}
  # 2026-10-09 (审查 H-7): 原子写。这里是换图进度、队列、收藏名单唯一的总出口,
  # 一次半截写就是"用户收藏夹被清空"那种投诉的来源。
  [void](Save-BwJsonAtomic $global:BWState $s)
}
# 后台巡检 / 补漏写回 state 时必须走这里, 不能直接 Save-BwState 整份覆盖。
#
# 为什么: 后台是"开头读一次 state, 跑几分钟(下载、补漏)之后整份写回"。
# 这期间用户很可能正在菜单里操作 —— 按 [F] 收藏、手动挑一张设为壁纸,
# 改的是同一份文件。后台手里是几分钟前的旧快照, 一覆盖就把用户刚做的事
# 无声吞掉: 不报错、不写日志, 用户只会觉得"这软件有毛病", 根本查不出原因。
#
# 三条原则(每一条都对应一个上面互通不了的字段):
#   收藏夹   —— 后台从不主动改它, 写回时一律以磁盘为准(否则刚取消的收藏会被还原)
#   当前壁纸 —— 谁最后动过听谁的(比 last_swap), 菜单挑的那张不会被旧值顶回去
#   看过名单 —— 两边都可能往里加(后台换图 + 用户手动挑图), 取并集而不是覆盖
function Save-BwStateKeepFav($s) {
  $disk = Get-BwState
  if (-not $disk) { Save-BwState $s; return }
  $s.favorites = @(@($disk.favorites) | Where-Object { $_ })
  $dT = Get-BwTime ([string]$disk.last_swap)
  $sT = Get-BwTime ([string]$s.last_swap)
  if ($dT -and $sT -and ($dT -gt $sT)) {
    if ($disk.last_wall) { $s.last_wall = [string]$disk.last_wall }
    $s.last_swap = [string]$disk.last_swap
  }
  # 累计显示数不许倒退: 两边都可能在对方跑长任务时自增过, 取大的那个
  if ([int]$disk.shown -gt [int]$s.shown) { $s.shown = [int]$disk.shown }
  # 累计下载数: 真账在流水文件里, 这里只把显示缓存刷成当前真值
  # (旧的"取大的那个"是在救 state 字段, 现在真账不怕覆盖, 直接同步)
  try { $s.dl_total = Get-BwDlTotal $s } catch {}
  $dh = @(@($disk.history) | Where-Object { $_ })
  $sh = @(@($s.history) | Where-Object { $_ })
  if ($dh.Count -gt 0) {
    $u = @(@($sh) + @($dh | Where-Object { $sh -notcontains $_ })) | Select-Object -Unique
    $s.history = @($u | Select-Object -Last 400)
  }
  # 每张图的最近换图时间: 两边的并集, 同一张取**更近**的那个(更近 = 间隔更保守)
  $da = Get-BwHistAt $disk
  $sa = Get-BwHistAt $s
  foreach ($k in @($da.Keys)) {
    if (-not $sa.ContainsKey($k)) { $sa[$k] = $da[$k]; continue }
    $t1 = Get-BwTime ([string]$sa[$k])
    $t2 = Get-BwTime ([string]$da[$k])
    if ($t2 -and ((-not $t1) -or ($t2 -gt $t1))) { $sa[$k] = $da[$k] }
  }
  $keepAt = @{}
  foreach ($x in @($s.history)) {
    $kk = [string]$x
    if ($sa.ContainsKey($kk)) { $keepAt[$kk] = $sa[$kk] }
  }
  Set-BwHistAt $s $keepAt
  Save-BwState $s
}
function Get-BwTime([string]$t) {
  try { return [DateTime]::ParseExact($t, 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
}
# ============ 不放大显示: 1:1 居中 + 同图放大模糊作底 (2026-10-09 用户要求) ============
# 用户原话:「**任何情况下都不放大小图** —— 那是"糊"的唯一来源」。
# 于是定成三条:
#   ① 图宽 >= 满屏线 -> 老样子 fill(按比例"缩小"到铺满, 只缩不放, 最锐);
#   ② 图宽 不到满屏线 -> **不放大、不裁剪**: 原图 1:1(或等比缩小到放得下)居中,
#      四周用**同一张图放大 + 模糊**铺底 —— 比黑边自然, 比拉伸清楚;
#   ③ 真比屏幕还小的图(正常不会进库, 门槛挡着)也走 ②, 绝不拉大。
# 合成用 PowerShell + .NET System.Drawing 直接画, 不需要任何第三方库;
# 结果落成一张 **JPEG**(质量 95) **缓存**在数据目录的「合成」下, 同一张图再次轮到直接命中, 不重算。
$global:BWArtFitVer      = 2      # 合成算法版本: 改了画法/格式就 +1, 缓存键跟着变(旧缓存自动失效)
$global:BWArtFitQuality  = 95     # JPEG 质量(用户 2026-10-09 定: 合成图存 JPEG 省盘; 95 肉眼无损)
# 合成结果是一张 2560x1440 的 JPEG(质量 95), 一张约 1MB(用户 2026-10-09 定, 省盘且肉眼无损)。
# 所以缓存既不许多、也不许胖: 张数封顶 + 总字节封顶(实测 5.9MB/张, 48MB 约 8 张)。
# 比屏幕窄的图才会用到合成, 平时命中几张就够轮换, 不会一直重算。
$global:BWArtFitCacheMax = 12     # 合成结果最多留几张(超出按最老淘汰)
$global:BWArtFitCacheMB  = 48     # 合成缓存目录的总字节上限(MB)
$global:BWArtFullDefault = 2560   # 必应/聚焦没有各自的满屏线配置, 用这个默认值
$global:BWSrcSlowMinutes = 30     # 一个源连续超时后的退避分钟数

# 屏幕的**物理**像素。必须用物理值: 本机 125% 缩放, WinForms 报的是 2048x1152(逻辑值),
# 拿它当画布合成, Windows 再铺到 2560x1440 上 —— 等于又被放大一次, 白忙。
# 顺序: 桌面 DC 的 DESKTOPHORZRES/VERTRES(不受进程 DPI 虚拟化影响) -> 显卡当前模式 -> WinForms -> 默认 2560x1440。
function Get-BwScreenSize {
  if ($global:BWScreenSize) { return $global:BWScreenSize }
  $w = 0; $h = 0
  try {
    if (-not ('BwScreenCaps' -as [type])) {
      Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices; public class BwScreenCaps { [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h); [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr hdc); [DllImport("gdi32.dll")] public static extern int GetDeviceCaps(IntPtr hdc, int i); }'
    }
    $hdc = [BwScreenCaps]::GetDC([IntPtr]::Zero)
    if ($hdc -ne [IntPtr]::Zero) {
      $w = [int][BwScreenCaps]::GetDeviceCaps($hdc, 118)   # DESKTOPHORZRES
      $h = [int][BwScreenCaps]::GetDeviceCaps($hdc, 117)   # DESKTOPVERTRES
      [void][BwScreenCaps]::ReleaseDC([IntPtr]::Zero, $hdc)
    }
  } catch { }
  if (($w -le 0) -or ($h -le 0)) {
    # 退一步用程序里现成的那个(GDI+ 那条路走不通时它也在用): 逻辑分辨率 x 系统 DPI 比例
    try {
      $ph = @(Get-BwScreenPhysical)
      if ($ph.Count -ge 2) { $w = [int]$ph[0]; $h = [int]$ph[1] }
    } catch { }
  }
  if (($w -le 0) -or ($h -le 0)) {
    try {
      Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
      $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
      $w = [int]$b.Width; $h = [int]$b.Height
    } catch { }
  }
  if (($w -le 0) -or ($h -le 0)) { $w = 2560; $h = 1440 }
  $global:BWScreenSize = @{ W = $w; H = $h }
  return $global:BWScreenSize
}
function Test-BwArtFitOn([psobject]$c) {
  if (-not $c) { return $true }
  try {
    if (-not $c.PSObject.Properties['art_fit_mode']) { return $true }
    $v = $c.PSObject.Properties['art_fit_mode'].Value
    if ($v -is [bool]) { return [bool]$v }
    $s = ([string]$v).Trim().ToLower()
    if (($s -eq 'off') -or ($s -eq 'false') -or ($s -eq '0') -or ($s -eq 'no') -or ($s -eq '关')) { return $false }
    return $true
  } catch { return $true }
}
# 这张图属于哪个源 -> 用哪个源的"满屏线"。必应/聚焦用默认的 2560。
function Get-BwSrcFullOfPath([psobject]$c, [string]$path) {
  try {
    $d = ([string](Split-Path $path -Parent)).TrimEnd('\').ToLower()
    if ($d) {
      foreach ($def in @(Get-BwSourceDefs)) {
        $sd = Get-BwSrcDir $c $def.Key
        if (-not $sd) { continue }
        if (([string]$sd).TrimEnd('\').ToLower() -eq $d) { return (Get-BwSrcFullWidth $c $def.Key) }
      }
    }
  } catch { }
  return $global:BWArtFullDefault
}
# 合成图的缓存路径。键 = 原图路径 + 大小 + 修改时刻 + 屏幕尺寸 + 算法版本,
# 文件名里另外带上"原图字节数": 万一路径哈希撞了(32 位哈希, 几百张时概率极低但不为零),
# 字节数不同就还是两个文件, 不会出现"两张图共用一张合成图"。
# 原图换了、屏幕换了、画法改了, 都会自然落到另一个文件, 不会拿旧图糊弄。
function Get-BwArtFitPath([string]$path, [int]$w, [int]$h) {
  $stamp = ''
  $len = 0
  try {
    $fi = Get-Item -LiteralPath $path -ErrorAction Stop
    $len = [int64]$fi.Length
    $stamp = ([string]$fi.Length + '_' + [string]$fi.LastWriteTimeUtc.Ticks)
  } catch { $stamp = '' }
  $key = (Get-BwHash ($path + '|' + $stamp)) + '_' + $w + 'x' + $h + '_' + $len + 'b_v' + $global:BWArtFitVer
  return (Join-Path (Join-Path $global:BWRoot '合成') ($key + '.jpg'))
}
# 小图上的盒式模糊(就地改)。用 C# 干这段是为了速度: 纯 PowerShell 逐像素要几秒,
# 编译一次之后只要几毫秒。**编译不出来就跳过**(前面的缩放本身已经糊了, 只是没那么绵)。
# 注意两个坑(2026-10-09 自测踩到):
#   ① 必须 -ReferencedAssemblies System.Drawing —— 少了它 Add-Type 报"找不到 Imaging 命名空间",
#      于是这段模糊**一次都没真正跑过**(画面靠 1/8 缩放撑着, 看着也还行, 所以很难发现);
#   ② 必须 -ErrorAction Stop —— 否则编译失败的报错会被打到控制台/日志里, 每次合成一条噪音。
function Optimize-BwBlurBitmap($bmp, [int]$r) {
  if (-not $bmp) { return $false }
  try {
    if (-not ('BwBlur' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public class BwBlur {
  public static void Box(Bitmap b, int r) {
    int w = b.Width, h = b.Height;
    BitmapData d = b.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadWrite, PixelFormat.Format24bppRgb);
    try {
      int stride = d.Stride;
      byte[] buf = new byte[stride * h];
      byte[] tmp = new byte[buf.Length];
      Marshal.Copy(d.Scan0, buf, 0, buf.Length);
      for (int p = 0; p < 3; p++) {
        for (int y = 0; y < h; y++) {
          int row = y * stride;
          for (int x = 0; x < w; x++) {
            int s0 = 0, s1 = 0, s2 = 0, n = 0;
            for (int k = -r; k <= r; k++) {
              int xx = x + k; if (xx < 0 || xx >= w) continue;
              int i = row + xx * 3; s0 += buf[i]; s1 += buf[i + 1]; s2 += buf[i + 2]; n++;
            }
            int o = row + x * 3; tmp[o] = (byte)(s0 / n); tmp[o + 1] = (byte)(s1 / n); tmp[o + 2] = (byte)(s2 / n);
          }
        }
        Array.Copy(tmp, buf, buf.Length);
        for (int x = 0; x < w; x++) {
          int col = x * 3;
          for (int y = 0; y < h; y++) {
            int s0 = 0, s1 = 0, s2 = 0, n = 0;
            for (int k = -r; k <= r; k++) {
              int yy = y + k; if (yy < 0 || yy >= h) continue;
              int i = yy * stride + col; s0 += buf[i]; s1 += buf[i + 1]; s2 += buf[i + 2]; n++;
            }
            int o = y * stride + col; tmp[o] = (byte)(s0 / n); tmp[o + 1] = (byte)(s1 / n); tmp[o + 2] = (byte)(s2 / n);
          }
        }
        Array.Copy(tmp, buf, buf.Length);
      }
      Marshal.Copy(buf, 0, d.Scan0, buf.Length);
    } finally { b.UnlockBits(d); }
  }
}
'@ -ReferencedAssemblies 'System.Drawing' -ErrorAction Stop
    }
    [BwBlur]::Box($bmp, $r)
    return $true
  } catch { return $false }
}
# 真正画那张合成图。返回 $true = 已经落盘。
function New-BwArtFitImage([string]$src, [string]$dst, [int]$W, [int]$H) {
  Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
  $im = $null; $bmp = $null; $g = $null; $small = $null; $gs = $null
  # 临时文件名带本进程号: 后台守护和菜单有可能同时要给同一张图做合成,
  # 共用同一个 .tmp 的话, 一边搬走另一边还在写, 落地的图就可能是半张。
  $tmp = $dst + '.' + $PID + '.tmp'
  try {
    [void](New-BwDir (Split-Path $dst -Parent))
    Remove-BwFile $tmp
    $im = [System.Drawing.Image]::FromFile($src)
    $bmp = New-Object System.Drawing.Bitmap($W, $H, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode  = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.SmoothingMode    = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality

    # ---- ① 底: 同一张图"铺满"缩小 -> 盒式模糊 -> 放大铺回去 ----
    # 缩到 1/8(2560x1440 -> 320x180)再模糊再放大: 这一步是"廉价高斯"。
    # 早先试过 1/20(128x72): 放大 20 倍之后能看出方块台阶(实测截图里一条条的),
    # 1/8 + 半径 4 的三遍盒式模糊才够绵, 又不会把画面糊成一团色块。
    $sw = [int]($W / 8); if ($sw -lt 32) { $sw = 32 }
    $sh = [int]($H / 8); if ($sh -lt 32) { $sh = 32 }
    $small = New-Object System.Drawing.Bitmap($sw, $sh, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $gs = [System.Drawing.Graphics]::FromImage($small)
    $gs.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $gs.PixelOffsetMode  = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $r = [Math]::Max(($sw * 1.0) / [double]$im.Width, ($sh * 1.0) / [double]$im.Height)   # cover
    $dw = [int][Math]::Ceiling([double]$im.Width * $r)
    $dh = [int][Math]::Ceiling([double]$im.Height * $r)
    $gs.DrawImage($im, [int](($sw - $dw) / 2), [int](($sh - $dh) / 2), $dw, $dh)
    $gs.Dispose(); $gs = $null
    [void](Optimize-BwBlurBitmap $small 4)
    $g.DrawImage($small, (New-Object System.Drawing.Rectangle(0, 0, $W, $H)))
    $small.Dispose(); $small = $null
    # 压暗三成: 中间那张原图才跳得出来, 不然同色底 + 同色图看不出边界
    $br = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(77, 0, 0, 0))
    $g.FillRectangle($br, 0, 0, $W, $H)
    $br.Dispose()

    # ---- ② 中间: 原图等比放进去(只有比屏幕还大时才缩, 绝不放大) ----
    $scale = [Math]::Min(1.0, [Math]::Min(($W * 1.0) / [double]$im.Width, ($H * 1.0) / [double]$im.Height))
    $dw2 = [int][Math]::Round([double]$im.Width * $scale)
    $dh2 = [int][Math]::Round([double]$im.Height * $scale)
    if ($dw2 -lt 1) { $dw2 = 1 }
    if ($dh2 -lt 1) { $dh2 = 1 }
    if ($dw2 -gt $W) { $dw2 = $W }
    if ($dh2 -gt $H) { $dh2 = $H }
    $x = [int](($W - $dw2) / 2); $y = [int](($H - $dh2) / 2)
    if ($scale -ge 0.999) {
      # 1:1 就要是**真的 1:1**: 逐像素照搬, 不能过任何插值
      $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::NearestNeighbor
      $g.PixelOffsetMode  = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    }
    $g.DrawImage($im, (New-Object System.Drawing.Rectangle($x, $y, $dw2, $dh2)))
    $g.Dispose(); $g = $null
    # 先写 .tmp 再原子换名: 半张图被当成壁纸会直接花屏
    # 2026-10-09 用户定: 合成图存 JPEG(质量 95) —— 一张约 1MB, 比 PNG 省 4~5 倍盘;
    # 中间那块是 1:1 照搬后再过一次 q95 编码, 肉眼与原图无差别。
    $encJpg = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
                Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
    if ($encJpg) {
      $ep = New-Object System.Drawing.Imaging.EncoderParameters -ArgumentList 1
      $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter `
                       -ArgumentList ([System.Drawing.Imaging.Encoder]::Quality), ([int64]$global:BWArtFitQuality)
      $bmp.Save($tmp, $encJpg, $ep)
      $ep.Dispose()
    } else {
      # 取不到 JPEG 编码器就退回 PNG(保证功能不中断)
      $bmp.Save($tmp, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    if (Test-Path -LiteralPath $dst) { Remove-BwFile $dst }
    Move-Item -LiteralPath $tmp -Destination $dst -Force -ErrorAction Stop
    return $true
  } catch {
    Log ('合成壁纸失败(退回原图显示): ' + $_.Exception.Message) 'WARN'
    Remove-BwFile $tmp
    return $false
  } finally {
    if ($gs) { $gs.Dispose() }
    if ($small) { $small.Dispose() }
    if ($g) { $g.Dispose() }
    if ($bmp) { $bmp.Dispose() }
    if ($im) { $im.Dispose() }
  }
}
# 缓存别无限长: 张数超上限、或者总量超过 BWArtFitCacheMB, 就把最老的删掉
# (只删本程序自己生成的合成图, 不动目录里任何别的文件)。
# **正在当壁纸的那一张永远不删** —— 删了它, 桌面下次重绘就会变黑/回退, 用户莫名其妙。
# 2026-10-10: 这里原本写 -Filter *.png, 而合成缓存实际存的是 .jpg(见 Get-BwArtFitPath
# 第 1782 行的 $key + '.jpg', New-BwArtFitImage 也按 JPEG 存) —— 于是每次清理一个文件
# 都枚举不到, BWArtFitCacheMax=12 / BWArtFitCacheMB=48 两道上限**形同虚设**:
# 每碰到一张宽度不到满屏线的图, 「合成」目录里就多留一张约 1MB 的 jpg, 只增不减。
# 现在 .jpg 与 .png 都收: 前者是当前缓存, 后者是 BWArtFitVer 1 时代留下的历史缓存。
function Remove-BwArtFitOld {
  try {
    $dir = Join-Path $global:BWRoot '合成'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    $cur = ''
    try { $cur = [string](Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper } catch { $cur = '' }
    $fs = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in '.jpg', '.png' } |
            Sort-Object LastWriteTime -Descending)
    if ($fs.Count -eq 0) { return }
    $total = 0
    foreach ($f in $fs) { $total += [int64]$f.Length }
    $limitB = [int64]$global:BWArtFitCacheMB * 1MB
    $drop = @()
    for ($i = 0; $i -lt $fs.Count; $i++) {
      # 留最近的 BWArtFitCacheMax 张; 同时保证总量不超上限(从最老的开始砍)
      if (($i -ge $global:BWArtFitCacheMax) -or ($total -gt $limitB)) {
        if ($cur -and ($cur.ToLower() -eq ([string]$fs[$i].FullName).ToLower())) { continue }   # 正用着, 跳过
        $drop += $fs[$i]
        $total -= [int64]$fs[$i].Length
      }
    }
    foreach ($f in $drop) { Remove-BwFile $f.FullName }
  } catch { }
}
# 决策: 这张图该怎么显示? 只算不画、不落盘 —— 试运行与日志都用它。
# 返回 @{ Mode='fill'|'artfit'; ... }, Mode='fill' = 用原图(老样子), 'artfit' = 用合成图。
function Get-BwArtFitPlan([string]$path) {
  $plan = @{ Mode = 'fill'; Path = $path; Target = $path; W = 0; H = 0; ScreenW = 0; ScreenH = 0; Line = 0; Cache = ''; Why = '' }
  if (-not $path) { return $plan }
  $c = $null
  try { $c = Get-BwConfig } catch { $c = $null }
  # 决定走哪条路: 显式模式(fill/fit/...) 且未开"不放大显示" -> 直接原图, 不合成。
  # auto(智能): 按图比例自适应; 其余情况继承旧逻辑(开"不放大显示"时按宽合成)。
  $mode = 'fill'
  if ($c -and $c.PSObject.Properties['wallpaper_style']) { $mode = ([string]$c.wallpaper_style).ToLower() }
  if (($mode -ne 'auto') -and -not (Test-BwArtFitOn $c)) {
    $plan.Why = '非 auto 模式且未开不放大显示: 按原样走'
    return $plan
  }
  $sz = Get-BwImageSize $path
  if (-not $sz) { $plan.Why = '读不出分辨率, 按原样走'; return $plan }
  $scr = Get-BwScreenSize
  # 满屏线 = 这个源的配置线与屏幕物理宽**取大**: 两者只要有一个说"还不到满屏", 就不铺满。
  # 这样任何情况下都不会把图放大(放大 = 糊), 屏幕比配置线宽时也不会拉爆。
  $line = [Math]::Max([int](Get-BwSrcFullOfPath $c $path), [int]$scr.W)
  $plan.W = [int]$sz.W; $plan.H = [int]$sz.H
  $plan.ScreenW = [int]$scr.W; $plan.ScreenH = [int]$scr.H; $plan.Line = $line
  # ===== auto(智能): 原汁原味, 原图直出 (2026-11-08 用户宗旨) =====
  # 原创 / 不是镜像 / 不是拼接 / 不是合成: 原始文件一个像素都不动, 直接交给系统。
  if ($mode -eq 'auto') {
    $plan.Why = 'auto: 原图直出, 不镜像不拼接不合成(零新增像素)'
    return $plan
  }
  # ===== 2026-11-08 用户最终定死: 只收 16:9, 撤掉模糊底 =====
  # 不再生成任何合成图: 与屏幕同比例的原始文件直接铺满, 一个像素都不加。
  # 4:3 按用户口径视为手机片; 3:2 / 竖幅 / 超宽同理, 全部由下面两道比例闸挡在库外与桌面外:
  #   Save-BwFile (入库) + Get-BwNextWall (轮换)。
  # ===== 旧逻辑: 不放大显示开 -> 只按宽 =====
  if ([int]$sz.W -ge $line) {
    $plan.Why = ('宽 ' + $sz.W + ' >= 满屏线 ' + $line + ': 铺满(只缩不放)')
    return $plan
  }
  $plan.Mode = 'artfit'
  $plan.Cache = (Get-BwArtFitPath $path ([int]$scr.W) ([int]$scr.H))
  $plan.Target = $plan.Cache
  # 中间那块到底画多大: 宽不到屏幕线, 所以只可能 1:1 或者"高度放不下时等比缩到放得下"。
  # 绝不放大(糊的来源), 也绝不裁掉画面(画的上下缘不能切) —— 这两条比"填满"重要。
  $sc = [Math]::Min(1.0, [Math]::Min(($scr.W * 1.0) / [double]$sz.W, ($scr.H * 1.0) / [double]$sz.H))
  $plan.DrawnW = [int][Math]::Round([double]$sz.W * $sc)
  $plan.DrawnH = [int][Math]::Round([double]$sz.H * $sc)
  $plan.Why = ('宽 ' + $sz.W + ' < 满屏线 ' + $line + ': 原图居中 + 同图模糊底(不放大不裁)')
  return $plan
}
# 决策 + 需要的话现场合成(命中缓存就直接用)。返回要设为壁纸的那个路径; 出任何问题都返回原图。
function Get-BwArtFitWall([string]$path) {
  try {
    $plan = Get-BwArtFitPlan $path
    if ([string]$plan.Mode -ne 'artfit') { return $path }
    if (Test-Path -LiteralPath $plan.Cache) {
      Log ('用缓存的合成壁纸: ' + (Split-Path $plan.Cache -Leaf) + ' (' + $plan.Why + ')')
      return $plan.Cache
    }
    $t0 = Get-Date
    $ok = New-BwArtFitImage $path $plan.Cache ([int]$plan.ScreenW) ([int]$plan.ScreenH)
    $ms = [int]((Get-Date) - $t0).TotalMilliseconds
    if (-not $ok) { return $path }
    Remove-BwArtFitOld
    Log ('合成壁纸: 原图 ' + $plan.W + 'x' + $plan.H + ' 画成 ' + $plan.DrawnW + 'x' + $plan.DrawnH + ' 居中' +
         ' -> ' + $plan.ScreenW + 'x' + $plan.ScreenH + ' (同图模糊底, 不放大不裁剪), 耗时 ' + $ms + ' ms -> ' + (Split-Path $plan.Cache -Leaf))
    return $plan.Cache
  } catch {
    Log ('合成壁纸异常(按原图显示): ' + $_.Exception.Message) 'WARN'
    return $path
  }
}
# 2026-11-07 用户「我要的是整个桌面，百叶窗的切换壁纸的效果」：
# 桌面换图时给一次整屏百叶窗 —— 不用覆盖窗口（不抢焦点、不挡操作），
# 而是现场合成 N 帧"叶片逐条拉开"的画面，逐帧交给 Windows 设成壁纸；
# Windows 每帧立刻重绘桌面，连起来就是整屏 12 条横百叶自上而下拉开。
# 每帧都写成不同文件名：同一路径会被系统当成"没变"而不重绘。
# 2026-11-07 用户「要马上切换的那个动作会愣一下，没有平滑过渡」：
# 症状根因 —— 每次换图都要临时加载 WPF 程序集 + 现场编译 BwWinFx 这个 P/Invoke 类型，
# 加起来 1 秒多，动画还没开始就先愣一下。
# 解决办法：把"加载程序集 + 编译类型"提前到面板服务启动时做一次；之后每次换图直接用。
function Initialize-BwDesktopFx {
  try {
    foreach ($asm in @('PresentationFramework','PresentationCore','WindowsBase','System.Windows.Forms','System.Drawing')) {
      try { Add-Type -AssemblyName $asm -ErrorAction SilentlyContinue } catch {}
    }
    if (-not ('BwWinFx' -as [type])) {
      Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class BwWinFx {
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int idx);
  [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int idx, int value);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool SystemParametersInfo(uint a, uint p, string v, uint f);
  // 2026-11-07 用户「要马上切换的那个动作会愣一下」：设壁纸这条 API 本身要 ~0.5 秒，
  // 放在动画收尾会看到"末帧定住一下再闪"。改到后台线程去设，与动画并行，关窗时桌面已经是新图。
  static System.Threading.Thread _wallTh = null;
  // 2026-11-07 用户「会闪到上一张」「首尾有拖延」：
  // 后台线程设壁纸（那条 API 要 ~0.5 秒），动画一开始就并行跑；
  // 动画结束时 Join 等它落地（通常早就完成了），再撤窗 —— 不闪、也不空等。
  public static void SetWallAsync(string path) {
    try {
      _wallTh = new System.Threading.Thread(() => {
        try { SystemParametersInfo(0x0014, 0, path, 3); } catch {}
      });
      _wallTh.IsBackground = true;
      _wallTh.Start();
    } catch {}
  }
  // 2026-11-07 用户「收尾必须静止」：实测 Windows 的桌面在"被盖住"时不会重绘新壁纸，
  // 要等窗口撤掉才补画 —— 于是撤窗那一刻先露出旧图，再跳成新图（就是那下闪）。
  // 所以撤窗前主动让桌面子窗口立刻重绘一遍（此时还盖着，看不见），撤窗时就已经是新图。
  [DllImport("user32.dll")] static extern IntPtr GetDesktopWindow();
  [DllImport("user32.dll")] static extern bool RedrawWindow(IntPtr hWnd, IntPtr rc, IntPtr rgn, uint flags);
  public static void ForceDesktopRepaint() {
    try { RedrawWindow(GetDesktopWindow(), IntPtr.Zero, IntPtr.Zero, 0x0001 | 0x0004 | 0x0080 | 0x0100); } catch {}
  }
  public static bool SetWallWait(int ms) {
    try { if (_wallTh != null) { return _wallTh.Join(ms); } } catch {}
    return true;
  }
}
"@
    }
    # 顺手把覆盖窗也建好（不显示）：这次建窗的成本落在面板启动时，
    # 用户第一次换图就已经是"复用窗口"的快路径。
    try {
      if (-not $global:BwFxHost -and (Get-Command New-BwFxHost -ErrorAction SilentlyContinue)) {
        $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $W = [double]$scr.Width; $H = [double]$scr.Height
        if ($W -ge 320 -and $H -ge 240) {
          $global:BwFxHost = New-BwFxHost $W $H
          # 真正显示一次再藏起来：让 Windows 建好底层窗口、WPF 走完首帧渲染。
          # 用 Opacity=0 显示，肉眼看不到，但 HWND 与渲染管线都热了。
          try {
            $global:BwFxHost.Win.Opacity = 0
            $global:BwFxHost.Win.Show()
            $global:BwFxHost.Win.Hide()
            $global:BwFxHost.Win.Opacity = 1
          } catch {}
        }
      }
    } catch {}
    $global:BwDesktopFxReady = $true
    return $true
  } catch { return $false }
}
function Get-BwDesktopFx {
  try {
    $c = Get-BwConfig
    if ($c -and $c.PSObject.Properties['desktop_fx']) { return (([string]$c.desktop_fx).Trim().ToLower()) }
  } catch {}
  return 'blinds'    # 默认开；配成 off 就退回"啪一下"直接切
}
# 2026-11-07 用户「没有效果」：逐帧 SETDESKWALLPAPER 这条路走不通 ——
# 实测每帧系统重绘约 200-500ms，而且会被合并，桌面上只看到"旧图→新图"两帧。
# 改成 WPF 覆盖窗：整屏一块无边框置顶窗，旧图当底，新图用 12 条矩形裁切做"叶片"
# 向上展开（Storyboard 动画，60fps 平滑）；放完再换壁纸、再关窗，用户看不到闪。
# 窗口不抢焦点、不接收鼠标；异常一律兜底（失败就退回直接换图）。
# 覆盖窗只建一次：面板进程里留着，之后每次换图直接复用。
# 2026-11-07 用户「要马上切换的那个动作会愣一下」——实测一次建窗 + 首帧渲染要 ~0.8 秒，
# 复用之�后每次只剩"换两张图 + 跑动画"，第一帧能立刻出来。
$global:BwFxHost = $null
# 2026-11-07 (装箱修复): 换图可能被并发触发(守护轮换 + 面板手动设图撞在同一进程里),
# 而 WPF 覆盖窗是单实例复用的 —— 重入会在动画属性半更新状态下再次赋值, 触发
# "只能取消从对象或接口类型到值类型的装箱"(InvalidCastException, 日志 09:08~09:09 一分钟 5 次)。
# 加一个进程内忙标记: 已经在放百叶窗就跳过本次, 让调用方退回"直接换图", 不抢同一个窗口。
$global:BwFxBusy = $false
# 按屏宽解码（解码阶段就缩），4K 原图整张解要 ~190ms/张。
function Get-BwFxBitmap([string]$path, [int]$decW) {
  $bi = New-Object Windows.Media.Imaging.BitmapImage
  $bi.BeginInit()
  $bi.UriSource = New-Object Uri($path, [UriKind]::Absolute)
  $bi.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
  if ($decW -gt 0) {
    # 2026-11-07 (抖动修复): 按屏宽解码。以前 DecW 恒为 0, 4K 原图整张解码后每帧都要
    # 重绘 3840x2560 的大位图 —— 动画期间 GPU 填充率被压垮, 帧间隔不匀, 看起来就是抖。
    # 解到屏幕宽度就够(全屏铺满), 像素量降到约 1/3, 动画帧率就稳了。
    $bi.DecodePixelWidth = $decW
  }
  $bi.EndInit()
  $bi.Freeze()
  return $bi
}
# 2026-11-07 (式样一致): 百叶窗过渡里的旧/新图铺放方式跟 wallpaper_style 保持一致, 否则
# 过渡预览(以前固定 UniformToFill)会和桌面真实显示对不上(fill/fit/stretch/center/tile/span)。
function Get-BwFxStretchMode {
  $c = Get-BwConfig
  $k = 'fill'
  if ($c -and $c.PSObject.Properties['wallpaper_style']) { $k = ([string]$c.wallpaper_style).ToLower() }
  # keep = 跟随系统: 程序不写注册表, 系统是什么就是什么, 直接读当前值判断。
  if ($k -eq 'keep') {
    try {
      $d = Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue
      if ([string]$d.TileWallpaper -eq '1') { return @{ Stretch = [Windows.Media.Stretch]::None; Center = $true } }
      switch ([string]$d.WallpaperStyle) {
        '2'  { return @{ Stretch = [Windows.Media.Stretch]::Fill;        Center = $false } }
        '6'  { return @{ Stretch = [Windows.Media.Stretch]::Uniform;     Center = $false } }
        '0'  { return @{ Stretch = [Windows.Media.Stretch]::None;        Center = $true } }
        default { return @{ Stretch = [Windows.Media.Stretch]::UniformToFill; Center = $false } }
      }
    } catch { return @{ Stretch = [Windows.Media.Stretch]::UniformToFill; Center = $false } }
  }
  switch ($k) {
    'fit'     { return @{ Stretch = [Windows.Media.Stretch]::Uniform;     Center = $false } }
    'stretch' { return @{ Stretch = [Windows.Media.Stretch]::Fill;        Center = $false } }
    'center'  { return @{ Stretch = [Windows.Media.Stretch]::None;        Center = $true } }
    'tile'    { return @{ Stretch = [Windows.Media.Stretch]::None;        Center = $true } }  # 平铺在过渡里按 1:1 近似
    default   { return @{ Stretch = [Windows.Media.Stretch]::UniformToFill; Center = $false } }  # fill/auto/span/未知
  }
}
function Set-BwFxImageStyle($im) {
  $m = Get-BwFxStretchMode
  $im.Stretch = $m.Stretch
  if ($m.Center) {
    $im.HorizontalAlignment = [Windows.HorizontalAlignment]::Center
    $im.VerticalAlignment = [Windows.VerticalAlignment]::Center
  } else {
    $im.HorizontalAlignment = [Windows.HorizontalAlignment]::Stretch
    $im.VerticalAlignment = [Windows.VerticalAlignment]::Stretch
  }
}
function New-BwFxHost([double]$W, [double]$H) {
  $win = New-Object Windows.Window
  $win.WindowStyle = [Windows.WindowStyle]::None
  $win.ResizeMode = [Windows.ResizeMode]::NoResize
  $win.Topmost = $false
  $win.ShowInTaskbar = $false
  $win.ShowActivated = $false
  $win.WindowStartupLocation = [Windows.WindowStartupLocation]::Manual
  $win.Left = 0; $win.Top = 0; $win.Width = $W; $win.Height = $H
  $win.Background = [Windows.Media.Brushes]::Black
  $win.IsHitTestVisible = $false
  $imgOld = New-Object Windows.Controls.Image
  Set-BwFxImageStyle $imgOld
  $imgNew = New-Object Windows.Controls.Image
  Set-BwFxImageStyle $imgNew
  $bands = 12
  $bh = $H / $bands
  $gg = New-Object Windows.Media.GeometryGroup
  $rects = New-Object System.Collections.ArrayList
  for ($i = 0; $i -lt $bands; $i++) {
    $rg = New-Object Windows.Media.RectangleGeometry
    $rg.Rect = [Windows.Rect]::new([double]0, [double]($i * $bh), [double]$W, [double]0)
    [void]$gg.Children.Add($rg)
    [void]$rects.Add($rg)
  }
  $imgNew.Clip = $gg
  $grid = New-Object Windows.Controls.Grid
  [void]$grid.Children.Add($imgOld)
  [void]$grid.Children.Add($imgNew)
  $win.Content = $grid
  $fxHost = [pscustomobject]@{ Win = $win; Old = $imgOld; New = $imgNew; Rects = $rects;
                             W = $W; H = $H; Bands = $bands; BandH = $bh;
                             DecW = 0; Shown = $false }
  return $fxHost
}
function Invoke-BwDesktopBlindsWin([string]$oldPath, [string]$newPath) {
  # 2026-11-07 (装箱修复): 换图可能在守护轮换与面板手动设图撞车时被并发重入, 而 WPF 覆盖窗
  # 是单实例复用的 —— 重入会在动画半更新状态下再次赋值, 触发"只能取消从对象或接口类型到
  # 值类型的装箱"。已经在放百叶窗就跳过本次, 让调用方退回"直接换图", 不抢同一个窗口。
  if ($global:BwFxBusy) { return $false }
  $global:BwFxBusy = $true
  try {
    if (-not $oldPath -or -not $newPath -or $oldPath -eq $newPath) { return $false }
    if (-not (Test-Path -LiteralPath $oldPath)) { return $false }
    if (-not (Test-Path -LiteralPath $newPath)) { return $false }
    [void](Initialize-BwDesktopFx)
    $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $W = [double]$scr.Width; $H = [double]$scr.Height
    if ($W -lt 320 -or $H -lt 240) { return $false }
    $fh = $global:BwFxHost
    if (-not $fh -or $fh.W -ne $W -or $fh.H -ne $H) {
      $fh = New-BwFxHost $W $H
      $global:BwFxHost = $fh
    }
    # 2026-11-07 (抖动修复): 解码宽度按屏幕实际像素宽(含 DPI 缩放)。原来 DecW 恒为 0,
    # 4K 原图整张解码 -> 动画每帧重绘超大位图, 帧率被压垮。铺满全屏只需要屏幕宽度。
    if (-not $fh.DecW -or $fh.DecW -lt 640) {
      # 按物理像素宽解码(W 是屏幕像素宽); 下限 1920 保清晰度, 上限 3840 防超大屏吃显存。
      $dw = [int][Math]::Ceiling([double]$W)
      if ($dw -lt 1920) { $dw = 1920 }
      if ($dw -gt 3840) { $dw = 3840 }
      $fh.DecW = $dw
    }
    # 2026-11-07 (式样一致): 复用窗口时也按当前 wallpaper_style 刷新铺放(配置可能在面板改过)。
    Set-BwFxImageStyle $fh.Old
    Set-BwFxImageStyle $fh.New
    # 2026-11-07 (抖动修复): 两张大图缓存成位图。动画期间每帧都要合成 12 条叶片的裁剪结果,
    # 不缓存就得每帧从解码后的原图重新采样缩放 —— 那一步很贵, 帧率一掉就是不匀(抖)。
    # BitmapCache 建一次, 之后每帧只是贴图。
    try {
      $bcOld = New-Object Windows.Media.Imaging.BitmapCache
      $bcOld.RenderAtScale = [double]1
      $fh.Old.CacheMode = $bcOld
      $bcNew = New-Object Windows.Media.Imaging.BitmapCache
      $bcNew.RenderAtScale = [double]1
      $fh.New.CacheMode = $bcNew
    } catch {}
    $fh.Old.Source = (Get-BwFxBitmap $oldPath $fh.DecW)
    $fh.New.Source = (Get-BwFxBitmap $newPath $fh.DecW)
    $fh.Old.Visibility = [Windows.Visibility]::Visible
    for ($i = 0; $i -lt $fh.Bands; $i++) {
      $rg = $fh.Rects[$i]
      $rg.BeginAnimation([Windows.Media.RectangleGeometry]::RectProperty, $null)
      $rg.Rect = [Windows.Rect]::new([double]0, [double]($i * $fh.BandH), [double]$W, [double]0)
    }
    $fh.Win.Show()
    # 沉到 Z 序最底：只盖桌面，不压任务栏和普通窗口（用户要"像桌面切换"）。
    if (-not $fh.Shown) {
      try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($fh.Win)).Handle
        $GWL_EXSTYLE = -20
        $ex = [BwWinFx]::GetWindowLong($hwnd, $GWL_EXSTYLE)
        [void][BwWinFx]::SetWindowLong($hwnd, $GWL_EXSTYLE, ($ex -bor 0x20 -bor 0x08000000))
        $fh.Shown = $true
      } catch {}
    }
    try {
      $hwnd2 = (New-Object System.Windows.Interop.WindowInteropHelper($fh.Win)).Handle
      [void][BwWinFx]::SetWindowPos($hwnd2, [IntPtr]1, 0, 0, 0, 0, 0x0013)
    } catch {}
    # 壁纸设置与动画并行：动画一开始就发出去（后台线程），结尾只需要 Join。
    try { [BwWinFx]::SetWallAsync($newPath) } catch {}
    # 2026-11-07 (抖动修复): 交给 WPF 自己的动画引擎驱动 12 条叶片。
    # 关键点: RectAnimation.From/To 是 Nullable<Rect>, PowerShell 5.1 给它赋值必抛
    # "只能取消从对象或接口类型到值类型的装箱" —— 所以动画在 C# 里构造(BwWinFx.SetupBlinds),
    # PowerShell 只负责发指令。WPF 在渲染线程合成, 跟屏幕刷新同步(60fps+),
    # 不再有 PowerShell 逐帧脚本块那种帧间隔不匀导致的抖动。
    $animMs    = 640      # 单条叶片展开时长
    $staggerMs = 22       # 相邻叶片错开
    $totalMs   = $animMs + ($staggerMs * ($fh.Bands - 1))
    # 先把所有叶片收敛到高度 0(旧图可见), 再挂动画
    for ($i = 0; $i -lt $fh.Bands; $i++) {
      $fh.Rects[$i].BeginAnimation([Windows.Media.RectangleGeometry]::RectProperty, $null)
      $fh.Rects[$i].Rect = [Windows.Rect]::new([double]0, [double]($i * $fh.BandH), [double]$W, [double]0)
    }
    # 2026-11-07 (抖动修复): 用 RectAnimation 的三参构造 —— 参数直接是 Rect 值类型,
    # 完全不碰 From/To 这两个 Nullable<Rect> 属性(PS 5.1 给它们赋 boxed 值必抛"拆箱"异常)。
    # 动画本体交给 WPF 渲染线程合成(60fps+), 不再是 PowerShell 逐帧脚本块, 帧间隔均匀不抖。
    $durAnim = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($animMs))
    $easeAnim = New-Object Windows.Media.Animation.QuarticEase
    $easeAnim.EasingMode = [Windows.Media.Animation.EasingMode]::EaseInOut
    for ($i = 0; $i -lt $fh.Bands; $i++) {
      $bandsRect = $fh.Rects[$i]
      $by = [double]($i * $fh.BandH)
      $rFrom = [Windows.Rect]::new([double]0, $by, [double]$W, [double]0)
      $rTo   = [Windows.Rect]::new([double]0, $by, [double]$W, [double]$fh.BandH)
      $animBand = New-Object Windows.Media.Animation.RectAnimation($rFrom, $rTo, $durAnim)
      $animBand.EasingFunction = $easeAnim
      $animBand.BeginTime = [TimeSpan]::FromMilliseconds([int]($i * $staggerMs))
      $animBand.FillBehavior = [Windows.Media.Animation.FillBehavior]::HoldEnd
      $bandsRect.BeginAnimation([Windows.Media.RectangleGeometry]::RectProperty, $animBand)
    }
    # 等动画播完(用一次性的 DispatcherFrame, 到点就退出; 不做逐帧插值)
    # 2026-12-19 实测：这条 PushFrame 一旦 DispatcherTimer 的 Tick 不触发就永远不返回
    # （守护进程无控制台窗口拉起时偶发），调用方只能 75 秒超时。试过再加一条
    # System.Timers.Timer 做硬闸 —— 无效：PowerShell 的事件脚本块要靠 runspace 执行，
    # 而 runspace 正被 PushFrame 占着，回调根本轮不到。所以到点通道（-Quick）直接不进这段，
    # 见 Set-BwWall 里 BwQuickBudget 的分支；动画只留给面板/手动换图（交互进程，消息泵正常）。
    $frame = New-Object Windows.Threading.DispatcherFrame
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds($totalMs + 60)
    $timer.Add_Tick({ $frame.Continue = $false })
    $timer.Start()
    [Windows.Threading.Dispatcher]::PushFrame($frame)
    $timer.Stop()
    # 结束时冻结最终态：撤窗前不让 12 条叶片的动画时钟继续参与合成。
    # 直接让新图覆盖整个窗口，避免最后一条叶片/桌面重绘在撤窗瞬间交错。
    for ($i = 0; $i -lt $fh.Bands; $i++) {
      $rg = $fh.Rects[$i]
      $rg.BeginAnimation([Windows.Media.RectangleGeometry]::RectProperty, $null)
      $rg.Rect = [Windows.Rect]::new([double]0, [double]($i * $fh.BandH), [double]$W, [double]$fh.BandH)
    }
    # 保留原图层以便下次复用，但当前帧只显示已完整展开的新图。
    $fh.Old.Visibility = [Windows.Visibility]::Hidden
    # 2026-12-19 同上：这 34ms 的「让渲染走一帧」原本也靠 PushFrame，是第二个可能挂死的点。
    # 合成在 WPF 渲染线程，主线程睡一下即可，不再进消息循环。
    Start-Sleep -Milliseconds 60
    # 壁纸后台线程去设（那条 API ~0.5 秒），与动画并行；关窗时桌面已是新图。
    # 动画播完时壁纸通常已经设好（Join 立刻返回）；没设好就最多再等 1 秒。
    # 等壁纸真正落地后再撤窗；收尾保持完整不透明的新图，不让旧桌面在淡出期间透出。
    $waitOk = $true
    try { $waitOk = [BwWinFx]::SetWallWait(1000) } catch { $waitOk = $false }
    # 后台线程退出并不保证 SPI 成功；只有注册表已指向目标才允许撤窗。
    $wallNow = ''
    try { $wallNow = [string](Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction Stop).Wallpaper } catch {}
    if (-not $waitOk -or -not [string]::Equals($wallNow, $newPath, [StringComparison]::OrdinalIgnoreCase)) {
      if (-not (Set-BwDesktopWallpaper $newPath)) { throw '系统壁纸未确认设成目标图，暂不按成功记录百叶窗' }
      try { $wallNow = [string](Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction Stop).Wallpaper } catch {}
      if (-not [string]::Equals($wallNow, $newPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw '壁纸接口返回成功，但注册表尚未指向目标图'
      }
    }
    # 注册表是设置成功的证据，不是 Explorer 绘制完成信号。保持静止新图覆盖，
    # 促发重绘后给一个有界缓冲；不再做透明淡出或重置透明度。
    try { [BwWinFx]::ForceDesktopRepaint() } catch {}
    Start-Sleep -Milliseconds 500
    $fh.Win.Hide()
    Log ('桌面百叶窗(WPF): 12 条叶片已展开 -> ' + (Split-Path $newPath -Leaf))
    return $true
  } catch {
    try { if ($global:BwFxHost -and $global:BwFxHost.Win) { $global:BwFxHost.Win.Hide() } } catch {}
    # 2026-11-07 诊断: 记录异常类型与出错位置, 便于定位装箱异常的真实来源。
    try {
      $exT = $_.Exception.GetType().FullName
      $pos  = [string]$_.InvocationInfo.PositionMessage
      Log ('桌面百叶窗(WPF)失败[' + $exT + ']: ' + $_.Exception.Message + ' @@ ' + ($pos -replace "`r?`n", ' | ')) 'WARN'
    } catch {
      Log ('桌面百叶窗(WPF)失败: ' + $_.Exception.Message) 'WARN'
    }
    return $false
  } finally {
    $global:BwFxBusy = $false
  }
}
function Start-BwFxBlinds([string]$oldPath, [string]$newPath) {
  # 2026-12-19 方案A：整屏百叶窗动画交给独立进程启动（不等它），主流程只管设壁纸。
  # 那个进程自带 8 秒看门狗按 PID 自杀：WPF 帧循环卡住也挡不住桌面、拖不慢换图。
  try {
    if (-not $script:BwQuickBudget) { return $false }
    if (-not $oldPath -or -not $newPath) { return $false }
    if ($oldPath -ieq $newPath) { return $false }
    $fx = Join-Path $global:BWRoot 'fx-blinds.ps1'
    if (-not (Test-Path -LiteralPath $fx)) { return $false }
    $ps5 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $ps5)) { $ps5 = 'powershell.exe' }
    Start-Process -FilePath $ps5 -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $fx, '-Old', $oldPath, '-New', $newPath) | Out-Null
    Log '准时换图: 百叶窗动画已交给独立进程(不等待, 自带看门狗)'
    return $true
  } catch {
    return $false
  }
}
function Set-BwWall([string]$path) {
  # 已经是这张就不重复调 API, 少一次桌面重绘
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  # MWA_NO_SETWALL=1: 只给自检/演练用 —— 只写日志, 不真的改桌面壁纸。
  # 起因(2026-10-23): 自检里点了"必应模式", 把用户桌面壁纸切成了测试目录里的图;
  # 数据目录能隔离, "改系统壁纸"这个动作隔离不了, 所以给一个显式的闸。
  if ($env:MWA_NO_SETWALL -eq '1') {
    Log ('自检: 本应设为壁纸 -> ' + $path + ' (MWA_NO_SETWALL=1, 未动桌面)')
    return $true
  }
  if ($global:BWDry) {
    # 试运行: 连"要不要合成"都只算不画 —— 不然试运行也会往数据目录写 PNG。
    $why = ''
    try { $why = [string](Get-BwArtFitPlan $path).Why } catch { $why = '' }
    Log ('试运行: 本应设为壁纸 -> ' + $path + ' [' + $why + ']')
    return $true
  }
  # 2026-10-09: 小图不放大 —— 需要的话现场合成一张"1:1 居中 + 模糊底"(有缓存就用缓存)。
  # 2026-12-25：到点通道剩不到 12 秒时绝不现场合成 —— 超宽 4K 图 + 慢盘 + 杀软时一次合成
  # 几十秒，外面 75 秒一等就报「准时换图异常」。这时候直接把原图设上，合成交给后台那趟。
  $target = $null
  if ($script:BwQuickBudget -and ($null -ne $script:BwQuickDeadline) -and ((Get-BwQuickLeftSec) -lt 12)) {
    $target = $path
    Log ('准时换图: 剩 ' + (Get-BwQuickLeftSec) + ' 秒，跳过小图合成直接设原图（合成交给后台）') 'WARN'
  } else {
    $target = Get-BwArtFitWall $path
    if (-not $target) { $target = $path }
  }
  $cur = (Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper
  # 2026-12-03 别的机器上到点换图卡到 175 秒：这一段里最贵的是「百叶窗动画」和「小图合成」，
  # 都是观感上的事、不该让步进（feed）去卡住换图。给 -Quick 一条总预算：超过 25 秒就跳过动画，
  # 直接把桌面设成目标图，并在日志里留一行，免得下次又猜。
  $spentQ = -1
  if ($script:BwQuickBudget -and $script:BwSwapT0) {
    try { $spentQ = [int]((Get-Date) - $script:BwSwapT0).TotalSeconds } catch { $spentQ = -1 }
  }
  $skipFx = ($spentQ -ge 25)
  # 2026-12-19 到点通道（-Quick）一律不播百叶窗动画：守护进程是无窗口拉起的，那套 WPF
  # 帧循环（PushFrame）偶发永远不返回，云端一天 5 次 75 秒超时全是这个。动画留给面板/手动。
  if ($script:BwQuickBudget) { $skipFx = $true }
  # 2026-12-19 方案A：到点通道干脆不进 WPF 帧循环 —— 先把桌面换好，再把动画甩给独立进程。
  if ($script:BwQuickBudget) {
    $rQuick = $true
    if ($cur -and ($cur -eq $target)) {
      # 图没变也要顺手校对填充方式（开机常被系统重置成居中），但不放动画。
      if (-not (Test-BwStyleOk)) { $rQuick = (Set-BwDesktopWallpaper $target) }
    } else {
      $rQuick = (Set-BwDesktopWallpaper $target)
    }
    if ($rQuick -and ((Get-BwDesktopFx) -eq 'blinds')) { [void](Start-BwFxBlinds $cur $target) }
    return $rQuick
  }
  # 2026-11-07 用户「我要的是整个桌面」：换图前先放一遍整屏百叶窗（桌面真的在动，不是面板）。
  if (($cur -ne $target) -and ((Get-BwDesktopFx) -eq 'blinds') -and (-not $skipFx)) {
    try { [void](Invoke-BwDesktopBlindsWin $cur $target) } catch {}
    # 2026-11-07 用户「首尾有拖延」：动画结束时壁纸已经设好了，
    # 这里再读一次注册表确认；已经是目标就跳过下面那次重复的 SPI（它要 ~0.5 秒）。
    try { $cur = (Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper } catch {}
  } elseif ($skipFx) {
    if ($script:BwQuickBudget) {
      Log '准时换图: 到点通道不播百叶窗动画(避开隐藏窗口里 WPF 帧循环卡死), 直接设桌面'
    } else {
      Log ('准时换图: 已用 ' + $spentQ + ' 秒，跳过百叶窗动画直接设桌面(不让动画拖住换图)') 'WARN'
    }
  }
  if ($cur -and ($cur -eq $target)) {
    # 2026-10-17: 图没变, 但“填充方式”可能在开机/重启后被系统重置成居中 ——
    # 必须顺手校对一遍, 否则开机第一张壁纸会一直显示成居中(桌面没铺满)。
    # 老代码直接 return, 漏了这一步(用户反馈“每天开机第一张是居中”)。
    if (-not (Test-BwStyleOk)) { return (Set-BwDesktopWallpaper $target) }
    return $true
  }
  return (Set-BwDesktopWallpaper $target)
}

# 2026-10-17: 系统里的填充方式 == 程序该设的值? (开机后被系统重置时, 用它判断要不要重设)
function Test-BwStyleOk {
  try {
    $w = Get-BwWallStyle
    $c = Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue
    return [bool](((-not $w.Style) -or ([string]$c.WallpaperStyle -eq $w.Style)) -and ((-not $w.Tile) -or ([string]$c.TileWallpaper -eq $w.Tile)))
  } catch { return $false }
}
# ---- 聚焦库 ----
# 一律返回"普通数组"。不要写 `return ,@(...)` —— 它在 @(f).Count / f | Where-Object
# 下会把整个数组当成一个元素, 导致"库里有 60 张"被看成"1 张"、过滤整个失效。
# 只认库根目录下这一层的 .jpg, 不往子目录里钻。
# 用户会自己整理图片 (建子目录、挪地方、删掉), 程序得给一个稳定可预期的口径:
# 「库里有几张」== 「能轮换到几张」。递归的话这两个数会对不上 ——
# 菜单显示 124 张, 队列里却只有 100 张能用, 看着像程序漏了图。
function Get-BwSpotlightAll {
  $c = Get-BwConfig
  return @(Get-ChildItem -LiteralPath $c.spotlight_save_dir -File -Filter *.jpg -ErrorAction SilentlyContinue)
}
function Get-BwSpotlightWant {
  $c = Get-BwConfig
  if ($c.spotlight_per_cycle) { return [int]$c.spotlight_per_cycle }
  return 6
}
# ==================== 聚焦源池: 预算 / 退避 / 老图回收 (2026-10-09, 用户要求) ====================
# 背景(用户反馈的真问题): 微软聚焦的源池总共 800+ 张, 官方每天只新增有限几张; 而程序的
# 去重是**永久**的(「看过」名单 + dl_ledger.log 下载流水)。几百张被一次抽干之后, 它就再也
# 拿不到"新图"了 —— 用户视角就是"这软件没图可换了"。三条对策:
#   ① 抓取预算 : 单轮 <= fetch_round_cap 张、单日 <= fetch_day_cap 张; 库满了就不再补
#                (只在库低于阈值时补), 让 800+ 张成为"储备", 按消耗速度慢慢放;
#   ② 耗尽退避 : 连续 3 轮"新增 0" -> 低频模式, 每 24 小时只在官方更新时间点(早 8 点)附近
#                试一轮; 哪一轮新增 >0 就立刻恢复正常频率;
#   ③ 老图回收 : 未看过的剩量不足 20 张时, 允许把"至少 recycle_min_days 天没出现过"的老图
#                重新排进轮换 —— 本地还在(「已看过」文件夹)就直接移回库(零网络开销), 不在就
#                重新下载(流水账给这类"过期重下"放行, 但仍然拦住近期看过的)。
# 这样永久运行也不会枯竭: 新图优先, 老图按间隔循环, 官方每天新增的照样插队。
# 节流账本落在 fetch_stats.json, 独立于 state.json —— 它记的是"抓取节奏", 不该被换图进度覆盖。
$global:BWFetchStats = Join-Path $global:BWRoot 'fetch_stats.json'
$global:BWRecycleBelow = 20      # 未看过的剩量低于这个数, 就允许回收老图
# 2026-11-05 用户定死: 桌面轮换的图片不能重复。$true = 只轮「从没用过」的图,
# 关掉老图循环 / 回收站搬回 / 历史清零重来; 想退回老行为把它改成 $false 即可。
$global:BWNoRepeat = $true
$global:BWZeroRoundsToLow = 3    # 连续几轮"新增 0"进入低频模式

function Get-BwFetchStats {
  $o = $null
  if (Test-Path -LiteralPath $global:BWFetchStats) {
    try { $o = Get-Content -LiteralPath $global:BWFetchStats -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $o = $null }
  }
  if (-not $o) { $o = New-Object PSObject }
  if (-not $o.PSObject.Properties['day'])          { Add-Member -InputObject $o NoteProperty day '' -Force }
  if (-not $o.PSObject.Properties['day_used'])     { Add-Member -InputObject $o NoteProperty day_used 0 -Force }
  if (-not $o.PSObject.Properties['zero_rounds'])  { Add-Member -InputObject $o NoteProperty zero_rounds 0 -Force }
  if (-not $o.PSObject.Properties['last_try'])     { Add-Member -InputObject $o NoteProperty last_try '' -Force }
  if (-not $o.PSObject.Properties['last_new'])     { Add-Member -InputObject $o NoteProperty last_new '' -Force }
  if (-not $o.PSObject.Properties['next_try'])     { Add-Member -InputObject $o NoteProperty next_try '' -Force }
  if (-not $o.PSObject.Properties['mode'])         { Add-Member -InputObject $o NoteProperty mode 'normal' -Force }
  if (-not $o.PSObject.Properties['low_log_day'])  { Add-Member -InputObject $o NoteProperty low_log_day '' -Force }
  if (-not $o.PSObject.Properties['recycled'])     { Add-Member -InputObject $o NoteProperty recycled 0 -Force }
  return $o
}
function Save-BwFetchStats($o) {
  # 试运行: 连节流账本都不写 (与 H-8 的口径一致: -DryRun 不许有任何副作用)
  if ($global:BWDry) { return }
  [void](Save-BwJsonAtomic $global:BWFetchStats $o)
}
function Get-BwRecycleMinDays($c) {
  $v = 30
  try { if ($c -and $c.PSObject.Properties['recycle_min_days']) { $v = [int]$c.recycle_min_days } } catch { $v = 30 }
  $r = $global:BwLimit['recycle_min_days']
  if ($r) {
    if ($v -lt $r.Min) { $v = $r.Min }
    if ($v -gt $r.Max) { $v = $r.Max }
  }
  if ($v -lt 1) { $v = 30 }
  return $v
}
# 今天还能抓几张(单日额度, 换天自动归零)。
function Get-BwFetchBudget([psobject]$c, $st) {
  # 2026-11-16: 默认 20 -> 80。30 分钟一张 = 48 张/天，20 张只够换 10 小时，中午后就断供；
  # 一个模式的库全用过、又只能靠新图续命时，日额度就是"能不能继续换"的生死线。
  # 80 = 48 张/天 + 约 60% 余量（后台补货/救急重试都要吃额度）；上限仍受 $global:BwLimit 的 Max 200 约束。
  $dayCap = 80
  try { if ($c -and $c.PSObject.Properties['fetch_day_cap']) { $dayCap = [int]$c.fetch_day_cap } } catch { $dayCap = 80 }
  if ($dayCap -le 0) { $dayCap = 80 }
  $used = 0
  if ($st -and ([string]$st.day -eq (Get-Date).ToString('yyyy-MM-dd'))) {
    try { $used = [int]$st.day_used } catch { $used = 0 }
  }
  return [Math]::Max(0, $dayCap - $used)
}
# 这一轮实际允许抓几张 = min(想抓的张数, 单轮上限, 剩余单日额度)。
function Get-BwFetchAllow([psobject]$c, $st, [int]$want, [switch]$IgnoreDailyCap) {
  $roundCap = 6
  try { if ($c -and $c.PSObject.Properties['fetch_round_cap']) { $roundCap = [int]$c.fetch_round_cap } } catch { $roundCap = 6 }
  if ($roundCap -le 0) { $roundCap = 6 }
  $dayLeft = 999999
  if (-not $IgnoreDailyCap) { $dayLeft = Get-BwFetchBudget $c $st }
  $n = [Math]::Min([Math]::Min($want, $roundCap), $dayLeft)
  if ($n -lt 0) { $n = 0 }
  return $n
}
# 低频模式下"下一次值得试"的时刻: 下一个早 8 点(官方一般上午更新), 且至少 6 小时之后、
# 最多 24 小时之后 —— 用户要求"每 24 小时只在官方更新时间点附近试一轮(或至少间隔 >=6 小时)"。
function Get-BwNextTryTime([DateTime]$now) {
  $t = $now.Date.AddHours(8)
  while ($t -le $now.AddHours(6)) { $t = $t.AddDays(1) }
  if ((($t) - $now).TotalHours -gt 24) { $t = $now.AddHours(24) }
  return $t
}
function Test-BwFetchDue($st, [DateTime]$now) {
  if (-not $st) { return $true }
  if ([string]$st.mode -ne 'pool_end') { return $true }
  $nx = Get-BwTime ([string]$st.next_try)
  if (-not $nx) { return $true }
  return ($now -ge $nx)
}
function Format-BwTryTime([string]$t) {
  $d = Get-BwTime $t
  if ($d) { return $d.ToString('yyyy-MM-dd HH:mm') }
  return '稍后'
}
# 一轮抓取结束后记账。**纯函数**(只改传进来的 $st, 不碰磁盘), 所以好测。
#   $ran = 这一轮真的跑了吗(被预算或低频模式拦下的不算, 不能记成"空轮")
# 空轮的判定: 跑过、而且"见到了图但全被去重跳过"才算 —— 那是源池到头的信号;
# 一次都没拿到图(断网)不算, 不能因为网络抖动就把池子判成抓干了。
function Update-BwFetchStats($st, [int]$ok, [int]$skip, [int]$fail, [int]$tries, [bool]$ran, [DateTime]$now) {
  if (-not $st) { return $st }
  if (-not $ran) { return $st }
  $st.last_try = $now.ToString('yyyy-MM-dd HH:mm:ss')
  $today = $now.ToString('yyyy-MM-dd')
  if ([string]$st.day -ne $today) { $st.day = $today; $st.day_used = 0 }
  $st.day_used = [int]$st.day_used + [int]$ok
  if ($ok -gt 0) {
    # 有新图 -> 立刻退出低频模式, 回到正常频率
    $st.last_new = $st.last_try
    $st.zero_rounds = 0
    $st.mode = 'normal'
    $st.next_try = ''
    return $st
  }
  if ($skip -gt 0) {
    $st.zero_rounds = [int]$st.zero_rounds + 1
    if ([int]$st.zero_rounds -ge $global:BWZeroRoundsToLow) {
      if ([string]$st.mode -ne 'pool_end') {
        $st.mode = 'pool_end'
        $st.next_try = (Get-BwNextTryTime $now).ToString('yyyy-MM-dd HH:mm:ss')
      }
    }
  }
  return $st
}
# 源池抓到尽头时的聚合日志(每天最多一行)。用户要求: 进低频后别再每轮写"新增0 跳过N"。
function Write-BwPoolEndLine($st, [bool]$Quiet) {
  $today = (Get-Date).ToString('yyyy-MM-dd')
  if ([string]$st.low_log_day -eq $today) { return }
  $st.low_log_day = $today
  Save-BwFetchStats $st
  $line = '聚焦库已全部看过（库里 ' + @(Get-BwSpotlightAll).Count + ' 张），新图靠补货下；常规下次尝试 ' + (Format-BwTryTime ([string]$st.next_try))
  Log $line
  if (-not $Quiet) { Write-Host ('  ' + $line) -ForegroundColor DarkGray }
}
# ---- 「看过」的时间戳: 老图回收要靠它判断"多少天没出现了" ----
# state.json 里 history 只有名字、没有时间; 这里另存一份 名字 -> 最后一次换到桌面的时刻。
# 老版本升上来时这份是空的, 那时按 history 的位置当年龄(见 Test-BwOldImageReusable)。
function Get-BwHistAt($s) {
  $h = @{}
  if (-not $s) { return $h }
  $p = $s.PSObject.Properties['hist_at']
  if (-not $p -or -not $p.Value) { return $h }
  $v = $p.Value
  if ($v -is [System.Collections.IDictionary]) {
    foreach ($k in @($v.Keys)) { $h[[string]$k] = [string]$v[$k] }
  } else {
    foreach ($pp in @($v.PSObject.Properties)) { $h[[string]$pp.Name] = [string]$pp.Value }
  }
  return $h
}
function Set-BwHistAt($s, $map) {
  if (-not $s) { return }
  Add-Member -InputObject $s NoteProperty hist_at $map -Force
}
# 距这张图上次被换到桌面过了几天; -1 = 不知道(没在名单里 / 没有时间戳)
function Get-BwSeenDays($s, [string]$key, [DateTime]$now) {
  if (-not $key) { return -1 }
  $at = Get-BwHistAt $s
  if (-not $at.ContainsKey([string]$key)) { return -1 }
  $t = Get-BwTime ([string]$at[[string]$key])
  if (-not $t) { return -1 }
  $d = [Math]::Floor(($now - $t).TotalDays)
  if ($d -lt 0) { return 0 }
  return [int]$d
}
# 这张**以前看过**的老图, 现在允许再排进来 / 重新下载吗?
#   约束: 距上次看到至少 $minDays 天; 时间戳不明的用「看过」名单的位置当年龄
#   (只在最近 20 条之外才算老); -AnyAge 用于"库整个空了"的补救(那时有图最重要)。
# 2026-10-09: 判定逻辑抽成"名单 + 时间戳表"的通用版本 —— 聚焦用 state.json 的
# history/hist_at, 其它图源用 sources.json 的 rot 表(键 -> 最近一次换到桌面的时刻),
# 两边走的是**同一段代码**, 口径不会跑偏。外层那个 Test-BwOldImageReusable 保持原签名不变。
function Test-BwOldKeyReusable($seenList, $seenAt, [string]$key, [DateTime]$now, [int]$minDays, [switch]$AnyAge) {
  if (-not $key) { return $false }
  $d = -1
  if ($seenAt -and $seenAt.ContainsKey([string]$key)) {
    $t = Get-BwTime ([string]$seenAt[[string]$key])
    if ($t) {
      $d = [int][Math]::Floor(($now - $t).TotalDays)
      if ($d -lt 0) { $d = 0 }
    }
  }
  if ($d -ge 0) {
    if ($AnyAge) { return ($d -ge 1) }
    return ($d -ge $minDays)
  }
  $h = @($seenList)
  $idx = -1
  for ($i = 0; $i -lt $h.Count; $i++) { if ([string]$h[$i] -eq [string]$key) { $idx = $i; break } }
  if ($idx -ge 0) {
    if ($AnyAge) { return $true }
    return ($idx -lt ([Math]::Max(0, $h.Count - 20)))
  }
  # 名单里也没有 -> 只可能在下载流水里(下过但一次都没轮到看)。库空的时候放行, 平时不放 ——
  # 流水里上千条, 不能凭位置猜年龄。
  return [bool]$AnyAge
}
function Test-BwOldImageReusable($s, [string]$key, [DateTime]$now, [int]$minDays, [switch]$AnyAge) {
  return (Test-BwOldKeyReusable (Get-BwHist $s) (Get-BwHistAt $s) $key $now $minDays -AnyAge:$AnyAge)
}
# 未看过的还剩几张(库里不在「看过」名单里的)。
function Get-BwFreshLeft($s) {
  $seen = @{}
  foreach ($h in @(Get-BwHist $s)) { if ($h) { $seen[[string]$h] = $true } }
  $n = 0
  foreach ($f in @(Get-BwSpotlightAll)) {
    $k = Get-BwNameKey $f.Name
    if ($k -and -not $seen.ContainsKey($k)) { $n++ }
  }
  return $n
}
# 「已看过」文件夹(库上限淘汰时的兜底去处)在哪。系统回收站那部分程序不去翻 ——
# 那要动 Shell COM 的本地化动词, 容易出岔子; 那部分交给"过期重下"兜底。
function Get-BwSeenFolder {
  $c = Get-BwConfig
  $par = Split-Path ([string]$c.spotlight_save_dir) -Parent
  if (-not $par) { return '' }
  return (Join-Path $par '已看过')
}
# 老图回收(本地那条路): 把「已看过」文件夹里够久没出现的老图**直接移回库**, 零网络开销。
# 返回移回来的完整路径数组。不动别人放进去的文件 —— 只认够老的那些(规则见上)。
function Restore-BwRecycledFiles($s, [int]$max, [switch]$AnyAge) {
  $out = @()
  if ($max -le 0) { return $out }
  $d = Get-BwSeenFolder
  if (-not $d -or -not (Test-Path -LiteralPath $d)) { return $out }
  $c = Get-BwConfig
  $now = Get-Date
  $minDays = Get-BwRecycleMinDays $c
  $dir = [string]$c.spotlight_save_dir
  foreach ($f in @(Get-ChildItem -LiteralPath $d -File -Filter *.jpg -ErrorAction SilentlyContinue)) {
    if ($out.Count -ge $max) { break }
    $k = Get-BwNameKey $f.Name
    if (-not $k) { continue }
    if (-not (Test-BwOldImageReusable $s $k $now $minDays -AnyAge:$AnyAge)) { continue }
    $dst = Join-Path $dir $f.Name
    if (Test-Path -LiteralPath $dst) { continue }
    if ($global:BWDry) { Log ('试运行: 本应把「已看过」里的老图移回库 -> ' + $f.Name); continue }
    try {
      Move-Item -LiteralPath $f.FullName -Destination $dst -ErrorAction Stop
      $out += $dst
    } catch { Log ('老图回收: 移回库失败 ' + $f.Name + ' - ' + $_.Exception.Message) }
  }
  if ($out.Count -gt 0) { Log ('老图回收(本地): 从「已看过」移回库里 ' + $out.Count + ' 张 (零下载)') }
  return @($out)
}
# 源池状态(菜单/心跳共用): 三种模式让用户一眼看明白, 别以为程序坏了。
#   还有新图 / 进入老图循环 / 源池已抓到尽头
function Get-BwSourcePoolStatus($s) {
  $c = Get-BwConfig
  $st = Get-BwFetchStats
  $lib = @(Get-BwSpotlightAll).Count
  $fresh = Get-BwFreshLeft $s
  $minDays = Get-BwRecycleMinDays $c
  $mode = 'new'
  $line = ''
  if ([string]$st.mode -eq 'pool_end') {
    $mode = 'pool_end'
    # 2026-11-16 口径修正: 这句原来写「源池已抓到尽头（本地区 29 张…）」，看着像"微软那边没图了"，
    # 实际是**本地库这 29 张全看过了**，远程接口还在正常出图。措辞必须分得清，
    # 否则下次又照"源池/网络"去查，方向全错（issue #1 同一个教训）。
    $line = '本地库已全部看过（库里 ' + $lib + ' 张 / 未看过 ' + $fresh + ' 张），新图靠补货下'
    $nx = Get-BwTime ([string]$st.next_try)
    if ($nx) { $line += '；常规下一次尝试 ' + $nx.ToString('MM-dd HH:mm') + '（库全用过时会救急穿透）' }
  } elseif ($fresh -lt $global:BWRecycleBelow) {
    $mode = 'recycle'
    $oldest = 0
    $now = Get-Date
    foreach ($f in @(Get-BwSpotlightAll)) {
      $d = Get-BwSeenDays $s (Get-BwNameKey $f.Name) $now
      if ($d -gt $oldest) { $oldest = $d }
    }
    $line = '进入老图循环（未看过只剩 ' + $fresh + ' 张'
    if ($oldest -gt 0) { $line += '；最早 ' + $oldest + ' 天前看过' }
    $line += '；间隔 ≥' + $minDays + ' 天）'
  } else {
    $line = '还有新图（未看过 ' + $fresh + ' 张）'
  }
  return [PSCustomObject]@{ Mode = $mode; Line = $line; Lib = $lib; Fresh = $fresh; ZeroRounds = [int]$st.zero_rounds; NextTry = [string]$st.next_try }
}
# 清空"下过哪些图"的记录(下载流水 + 看过名单 + 时间戳 + 节流账本), 让源池重新可抓。
# 用户 2026-10-09 要求: 默认不执行、执行前二次确认(菜单负责问); **只清记录, 不动图片文件**。
# 用在"我把库清空了/从回收站还原了, 想重新收一遍图"这种场景。
function Reset-BwSourceRecords {
  if ($global:BWDry) { Log '试运行: 本应清空下载记录(重新抓取源池), 本次不执行'; return '' }
  $moved = ''
  if (Test-Path -LiteralPath $global:BWDlLedger) {
    $moved = $global:BWDlLedger + '.cleared-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    try {
      Move-Item -LiteralPath $global:BWDlLedger -Destination $moved -Force -ErrorAction Stop
    } catch {
      Log ('清空下载记录: 流水账改名失败 - ' + $_.Exception.Message)
      return ''
    }
  }
  $s = Get-BwState
  if ($s) {
    $s.history = @()
    Set-BwHistAt $s @{}
    # 这里**故意**用整份写: 目的就是把记录清干净, 不能走 KeepFav(它会跟磁盘上的旧名单取并集)
    Save-BwState $s
  }
  $st = Get-BwFetchStats
  $st.zero_rounds = 0
  $st.mode = 'normal'
  $st.next_try = ''
  $st.day_used = 0
  $st.low_log_day = ''
  Save-BwFetchStats $st
  $lib = @(Get-BwSpotlightAll).Count
  Log ('清空下载记录(重新抓取源池): 下载流水/看过名单已清空(流水留档为 ' + (Split-Path $moved -Leaf) + '), 图片文件一张没动; 库里现有 ' + $lib + ' 张')
  return ('记录已清空（流水留档 ' + (Split-Path $moved -Leaf) + '）；库里现有 ' + $lib + ' 张图一张没动，下次补货会重新从源池里抓。')
}
# ==================== 可插拔图源框架: 与「必应」「聚焦」平级的独立图源 ====================
# 2026-10-09 用户决定: 两个试过的图源出的图不适合当壁纸(多为方形图或超宽长卷, 铺到 16:9 屏上
# 不是裁掉主体就是留两条空), **从产品里摘掉**, 等找到合适的图源再说。
# 但这一整套框架**原样保留** —— 它就是"将来换合适的图源"要用的东西: 加一个源只需在
# Get-BwSourceDefs 里加一条定义, 再补上它的"搜索 / 取图"两个函数(见 Get-BwSrcCandidates /
# Get-BwSrcAsset 的写法), 后面的抓取闸门、记账、菜单、心跳全自动跟上。
# 目前 Get-BwSourceDefs 返回空表, 所以下面这些函数处于"暂未启用"状态(没有任何调用者);
# 代码留着、注释写明, 等合适的图源接上就能用。
#
# 与「必应」「聚焦」**平级**: 各自的抓取函数、各自的库目录(<壁纸根>\<源名>)、
# 各自的去重键与「看过」记录(sources.json)、各自的容量上限。抓取纪律则**完全复用**上面聚焦那一套:
#   · 单轮 <= fetch_round_cap 张、单日 <= fetch_day_cap 张 —— 每个源各记一份账(换天自动归零);
#   · 库到了该源自己的上限就不再补货(补回来也只会挤掉别的图);
#   · 连续 3 轮"新增 0" -> 低频模式: 一天只试一轮, 日志每天一行聚合(不再每轮刷屏);
#   · 老图 >= recycle_min_days 天没参与过轮换 -> 放回轮换(本地零网络); 文件已经不在库里的
#     才允许"过期重下";
#   · -DryRun: 一个请求都不发、一个字节都不写(连 sources.json 都不碰)。
# 记账字段(day / day_used / zero_rounds / mode / next_try / low_log_day)与 fetch_stats.json
# **同名同口径**, 所以 Get-BwFetchBudget / Get-BwFetchAllow / Test-BwFetchDue / Update-BwFetchStats
# 这些现成的纯函数直接拿来用 —— 这就是"复用一套"而不是"另起一套"。
#
# 去重键: 各源自己的 id(用户实测口径), 小写化成"文件名最后一段"(带本源的短前缀),
# 于是与程序原有的 Get-BwNameKey(取最后一段当编号)天然对齐 ——
# 队列、收藏、去重、库容统计这些既有机制对新源的图**自动生效**, 不需要另开一套。
#
# 授权(README / 使用说明里也写了): 图只**下载到用户本机**, 不随发行版打包分发;
# 公版库**逐张校验公版标记**, 非公域的一眼都不看; 图片版权归**原提供方**。
$global:BWSources     = Join-Path $global:BWRoot 'sources.json'
$global:BWSrcSeenMax  = 50000    # 用户要求"下过/用过"永久去重, 不再按时刻淘汰
$global:BWSrcRotMax   = 50000
$global:BWSrcMaxBytes = 40MB   # 2026-11-08 原图直出: 原图常 15~30 MB, 12 MB 会把好图全挡掉     # 单张图大小上限: 超过就跳过(有的源条目挂着几十 MB 的原图)
# 2026-11-09 修: 库低于这个水位线(张数)时, 这一轮绕过「每日抓取额度」紧急补货。
# 否则像随拍那样历史上 day_used 已超过上限、或库被掏空后, 会被每日额度卡在 0、永远补不回来。
$global:BWSrcLowWater = 24       # 万象/随拍库低于这个数就绕过日额度紧急补货(2026-11-16 由 12 提到 24: 半天缓冲)
# 图源下载用的 UA。必须带版本 + 可公开联系的仓库地址: Wikimedia 等图床对"无标识/伪装成浏览器的 UA"
# 直接返回 429(图床反爬)。早期写的伪 Chrome UA 让万象图片下载 100% 被限流; 改成下面这个合规 UA
# 之后才正常。不含任何私人邮箱/令牌(仓库红线)。
$global:BWSrcUa        = 'MSWallpaperAssistant/2.4.3 (https://github.com/kele551/ms-wallpaper-assistant)'
# 独立模式(万象/随拍)后台常备的"还没轮到过"的张数。这些源单张 8~30 秒,
# 但只要库里始终有几张备用, 换图就只从本地拿, 用户完全等不到下载。
$global:BWSrcPrefetch  = 4

# [暂未启用 —— 等合适的图源] 新图源的静态定义表: **目前是空的**。
# 2026-10-09 用户决定摘除两个试过的图源(出的图不适合当壁纸)之后, 这里不再有任何源;
# 将来找到合适的图源, 只在这里加一条就够: 抓取闸门 / 记账 / 菜单 / 心跳全自动跟上。
# 一条定义要给的字段:
#   Key / Name / DirName : 内部键 / 显示名 / 库目录名(库在 <壁纸根>\<DirName>)
#   EnableKey / KwKey / CapKey / DirKey : 这一源在 config.json 里的开关/关键词/库容上限/库目录键名
#   MinKey / FullKey / MinDef / FullDef : 这个源自己的两道画质线(见 Get-BwSrcWidthCfg)
#   LandscapeOnly / LandscapeAr       : 只收横图(宽高比 >= LandscapeAr)
#   Doc / DefaultKw                   : 界面上的来源说明 / 默认关键词
# 定义照着上面这几行填, 再把这一源的"搜索 / 取图"两个函数接到 Get-BwSrcCandidates /
# Get-BwSrcAsset 上, 即可直接用下面整套抓取与轮换机制。
function Get-BwSourceDefs {
  # 两个免 Key 的备用图源, 与必应 / 聚焦 并列喂轮换池。
  # 默认关闭(EnableKey 不在 config 里 = 关), 在设置里打开即可; 关着时本表内容不会被任何流水线走到。
  return @(
    [PSCustomObject]@{
      Key          = 'commons'
      Name         = '万象'            # 界面/日志/面板统一显示的中文名
      EnableKey    = 'src_commons_on'
      DirKey       = 'src_commons_dir'
      CapKey       = 'src_commons_cap'
      KwKey        = 'src_commons_kw'
      DefaultKw    = '雪豹,冰岛瀑布,撒哈拉沙漠,极光,喜马拉雅,雾林,峡谷,野生动物,山景,大堡礁,银河,火山,星空,冰川'
      MinKey       = 'src_commons_min_w'
      # 2026-11-07 用户拍板 2.5K 档: 裁成 16:9 后有效宽 >= 2560(与满屏线一致)。
      # 实测 POTY 995 张里 2.5K 694 张 / 4K 508 张, 多 186 张。
      # 2026-11-07 晚: 用户「两个图源就按照…2.5K裁剪」-> 随拍同步抬到 2560, 两源同口径。
      MinDef       = 3840
      FullKey      = 'src_commons_full_w'
      FullDef      = 2560
      LandscapeOnly = $false
    },
    [PSCustomObject]@{
      Key          = 'picsum'
      Name         = '随拍'            # Wikimedia Commons 城市人文摄影(2026-11-06 起不再用 Picsum)
      EnableKey    = 'src_picsum_on'
      DirKey       = 'src_picsum_dir'
      CapKey       = 'src_picsum_cap'
      KwKey        = 'src_picsum_kw'
      DefaultKw    = '城市夜景,城市日落,老街,街景,建筑,桥梁,港口,市集,咖啡,自行车,霓虹夜色,广场,夜市,菜市场,电车,码头'
      MinKey       = 'src_picsum_min_w'
      # 2026-11-07 晚: 随拍废止「精确 16:9」硬标准, 与万象统一按裁成 16:9 后的
      # 有效宽 >= 2560 判。实测荣誉池 359 张里精确 16:9 只过 12 张(3.3%),
      # 改裁后口径能过 285 张(79.4%); 3:2 / 4:3 高分获奖图不再被整批错杀。
      MinDef       = 3840
      FullKey      = 'src_picsum_full_w'
      FullDef      = 2560
      LandscapeOnly = $false
    },
    [PSCustomObject]@{
      # 2026-12-18 用户「加上第五个图源」: Pixabay 实测不可用(CDN 只公开 1280 宽,
      # _1920/_2560/_3840 与无后缀全 403; 4K 原图字段要 approved full API access, 注册还被 CF 挡),
      # 改接 Wallhaven —— SFW 搜索免 Key, 实测 atleast=3840x2160 + ratios=16x9 命中 5145 张,
      # 实下 5469x3075 / 3840x2160 / 5120x2880 三张全成(2-3 MB), 内容是真实地理实拍。
      # 命名不用它的英文 tag 直接当名字: tags 走离线词典认地名+主体(tags 常带 japan/castle),
      # 认不出再退到关键词的中文主题词; 拍摄日没有 EXIF, 退到上传日(created_at)。
      Key          = 'wallhaven'
      Name         = '精选壁纸'
      EnableKey    = 'src_wallhaven_on'
      DirKey       = 'src_wallhaven_dir'
      CapKey       = 'src_wallhaven_cap'
      KwKey        = 'src_wallhaven_kw'
      # 2026-12-18 实测: 光搜 landscape 会大量落到 CG/合成壁纸(赛博朋克城市、拼接山景、插画庭园),
      # 那是用户明确不要的。带 photography 的标签命中量仍有 400~1200, 出来的基本是实拍。
      DefaultKw    = 'landscape photography,nature photography,mountain photography,ocean photography,forest photography,desert photography,waterfall photography,sunrise photography'
      MinKey       = 'src_wallhaven_min_w'
      # API 侧已用 atleast=3840x2160 + ratios=16x9 预筛, 这里与另两源同按 2.5K 满屏线收。
      MinDef       = 3840
      FullKey      = 'src_wallhaven_full_w'
      FullDef      = 2560
      LandscapeOnly = $false
    }
  )
}
function Get-BwSrcDef([string]$key) {
  if (-not $key) { return $null }
  foreach ($d in @(Get-BwSourceDefs)) { if ([string]$d.Key -eq [string]$key) { return $d } }
  return $null
}
# 当前轮换模式。优先级: 显式的 wallpaper_mode > 老字段 bing_only(向后兼容)。
# 取值: focus(混合池) / bing(必应每日一张) / commons(只轮万象) / picsum(只轮随拍)。
# commons / picsum 是"独立模式": 轮换池、队列、背景补货都只认那一个源的库, 不与聚焦/必应混。
function Get-BwMode {
  try {
    $c = Get-BwConfig
    if ($c -and $c.PSObject.Properties['wallpaper_mode']) {
      $m = ([string]$c.wallpaper_mode).Trim().ToLower()
      if ($m -eq 'bing' -or $m -eq 'commons' -or $m -eq 'picsum' -or $m -eq 'wallhaven' -or $m -eq 'focus') { return $m }
    }
    if ($c -and $c.bing_only) { return 'bing' }
  } catch {}
  return 'focus'
}
# 当前模式对应的"独立图源键"(commons/picsum 模式返回各自键, 其余返回 $null)。
function Get-BwModeSrcKey {
  $m = Get-BwMode
  if ($m -eq 'commons') { return 'commons' }
  if ($m -eq 'picsum')  { return 'picsum' }
  if ($m -eq 'wallhaven') { return 'wallhaven' }
  return $null
}
# 这个源的"最低线 / 满屏线"(像素宽)。0 = 不限。
# 读的是 config 里那两项, 再走一遍数值护栏 —— 手改 config.json 写成离谱的值也一样按夹回后的算。
function Get-BwSrcWidthCfg([psobject]$c, [string]$key, [string]$which) {
  $def = Get-BwSrcDef $key
  if (-not $def) { return 0 }
  if ($which -eq 'full') { $k = [string]$def.FullKey; $dv = [int]$def.FullDef }
  else { $k = [string]$def.MinKey; $dv = [int]$def.MinDef }
  $v = $dv
  try { if ($c -and $c.PSObject.Properties[$k]) { $v = [int]$c.PSObject.Properties[$k].Value } } catch { $v = $dv }
  $r = $global:BwLimit[$k]
  if ($r) {
    if ($v -lt 0) { $v = $r.Def }
    elseif ($v -eq 0) { return 0 }        # 0 = 不限, 明确放行
    elseif ($v -lt $r.Min) { $v = $r.Min }
    elseif ($v -gt $r.Max) { $v = $r.Max }
  }
  if ($v -lt 0) { $v = $dv }
  return $v
}
function Get-BwSrcMinWidth([psobject]$c, [string]$key)  { return (Get-BwSrcWidthCfg $c $key 'min') }
function Get-BwSrcFullWidth([psobject]$c, [string]$key) { return (Get-BwSrcWidthCfg $c $key 'full') }
# 图源抓图的目标宽度: 与聚焦同一口径 —— resolution_mode=auto 时按屏幕物理像素(封顶 3840, 兜底 1920),
# 否则一律 3840。万象据此向接口要缩略图宽度。注意: 图床对"请求宽度接近原图"的图常直接甩未缩放
# 原图(更大更慢), 所以这里只决定"我们想下多大", 最终真实尺寸由 Save-BwFile 量完复核 + 门槛过滤。
function Get-BwSrcTargetWidth([psobject]$c, [string]$key) {
  if (-not $c) { return 3840 }
  $mode = 'auto'
  try { if ($c.PSObject.Properties['resolution_mode']) { $mode = [string]$c.resolution_mode } } catch {}
  if ($mode -ne 'auto') { return 3840 }
  $w = 0
  try {
    $ph = @(Get-BwScreenPhysical)
    if ($ph.Count -ge 2) { $w = [int]$ph[0] }
  } catch { $w = 0 }
  if ($w -le 0) {
    try { $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds; $w = $b.Width } catch { $w = 0 }
  }
  if ($w -le 0) { return 3840 }
  if ($w -gt 3840) { $w = 3840 }
  if ($w -lt 1920) { $w = 1920 }
  return $w
}
# 某个源要不要"只收横图"(宽高比 >= 该源定义里的 LandscapeAr)。默认开: 字段不存在 = 开。
# [暂未启用 —— 等合适的图源] 由 Invoke-BwSrcFetch 调用; 表里没有源时不会被走到。
function Get-BwSrcLandscapeOnly([psobject]$c, [string]$key) {
  $def = Get-BwSrcDef $key
  if (-not ($def -and $def.LandscapeOnly)) { return $false }
  if (-not $c) { return $true }
  try {
    $lk = [string]$def.LandscapeKey
    if (-not $lk) { return $true }
    if (-not $c.PSObject.Properties[$lk]) { return $true }
    $v = $c.PSObject.Properties[$lk].Value
    if ($v -is [bool]) { return [bool]$v }
    $s = ([string]$v).Trim().ToLower()
    if (($s -eq 'off') -or ($s -eq 'false') -or ($s -eq '0') -or ($s -eq 'no') -or ($s -eq '关')) { return $false }
    return $true
  } catch { return $true }
}
# 单张下载超时(秒)。必应/聚焦不受影响 —— 它们走的还是写死的 300 秒。
# 0 = 用默认的 20 秒: **不允许"不限"** —— 这里一旦不限, 一张慢图就能把整轮补货卡死,
# 那正是这一批要解决的问题。填 1~4 抬到 5 秒。
# [暂未启用 —— 等合适的图源] 由 Invoke-BwSrcFetch 调用; 值仍在设置里的 [t] 一项里可改。
function Get-BwSrcTimeoutSec([psobject]$c) {
  $v = 20
  try { if ($c -and $c.PSObject.Properties['src_timeout_sec']) { $v = [int]$c.src_timeout_sec } } catch { $v = 20 }
  if ($v -le 0) { return 20 }
  $r = $global:BwLimit['src_timeout_sec']
  if ($r) {
    if ($v -lt $r.Min) { $v = $r.Min }
    if ($v -gt $r.Max) { $v = $r.Max }
  }
  if ($v -lt 5) { $v = 5 }
  return $v
}
# 2026-11-07: 桌面壁纸是「填充铺屏」, 原图比例不必正好 16:9。
# 真正该卡的是**裁成 16:9 之后还剩多少有效像素**:
#   * 比 16:9 高/方的图(ar < 1.7778) -> 上下裁, 全宽保留, 有效宽 = W
#   * 比 16:9 宽的图  (ar > 1.7778) -> 左右裁, 全高保留, 有效宽 = H * 16/9
# 所以有效宽 = min(W, H*16/9)。这一条同时替掉原来的「比例窗口 1.4~1.9」:
# 旧的写法把 6000x4000 的 3:2 风光、5125x5125 的方图、5760x8640 的竖幅野生动物
# 一律错杀, 而它们裁完仍有 4000~5760 宽的可用画面; 反过来 10000x1000 的长卷
# 裁完只剩 1778 宽, 新口径照样挡掉。实测 POTY 995 张里因此救回 194 张高分图。
# 2026-11-07 晚: 用户「两个图源就按照…2.5K裁剪」-> 万象 / 随拍两个 Commons 源
# 统一走这一口径, 随拍原来的「精确 16:9(1.70~1.85)」硬标准废止。
function Get-BwCrop169Width([int]$w, [int]$h) {
  if (($w -le 0) -or ($h -le 0)) { return 0 }
  $byH = [int][math]::Floor([double]$h * 16.0 / 9.0)
  if ($w -lt $byH) { return $w }
  return $byH
}
# 2026-11-14 修用户反馈「2.4.6 / 2.4.7 都不会换壁纸」的根因:
# 11-08 把「只收 16:9」写成了「图比例必须等于屏幕比例(±1%)」,
# 16:10 屏(1.600)对必应 16:9(1.778)差 11%, 候选预筛 / 落盘 / 轮换 / 准时换图四道闸同时全灭,
# 库里图一张都上不了桌面(用户日志: 聚焦库 0 张 / 必应库 6 张 / 队列剩 0 张 / 换不成)。
# 桌面是**填充铺满(cover)**, 比例不完全相同只会裁掉边上一条, 不是缺陷;
# 该卡的只是「铺满后裁得太多」和「裁错方向」(竖幅 / 方图 / 长卷)。
# 口径按裁切幅度算:
#   * 图比屏幕宽 -> 左右裁, 允许 ≤25%(横裁留得住主体, 带鱼屏 / 21:9 也能用)
#   * 图比屏幕高 -> 上下裁, 常规屏 ≤12%(4:3 要裁 17%、竖幅更多, 仍挡掉); 超宽屏放宽到 25%
# 11-08「不要方形 / 竖幅 / 超宽」的本意保留, 只是不再把同一档次的 16:9 / 16:10 自残成 0 张。
function Test-BwAspectFit([double]$imgAr, [double]$screenAr) {
  if (($imgAr -le 0) -or ($screenAr -le 0)) { return $false }
  # 2026-11-18 用户「构图和分辨率都要数一数二的」+ 把万象库非 16:9 的图全清掉之后定下的口径：
  #   16:9 / 16:9 类常见屏（>=1.7）只收 12% 容差 —— 3:2 要裁 15.6%、4:3 要裁 25%、21:9 要裁 23.7%，
  #   一律不收，入库阶段就不再塞"铺满要裁掉构图"的图。
  #   但**不能一刀切**：16:10(1.6) 屏收 16:9 图只裁左右 10%，4:3 / 5:4 老屏收 16:9 图要裁 25%~29.7%，
  #   按 12% 卡会把这些屏一张图都进不来 —— 那正是 issue #1（16:10 用户反馈"不会换壁纸"）的老坑。
  #   所以容差按屏幕自身比例放宽：窄屏照样有图，宽屏只要最接近的 16:9。
  $tol = 0.20
  if ($screenAr -ge 1.70) { $tol = 0.12 }
  if ($screenAr -lt 1.50) { $tol = 0.30 }
  if ($imgAr -ge $screenAr) {
    $trimW = ($imgAr - $screenAr) / $imgAr
    return ($trimW -le $tol)
  }
  $trimH = ($screenAr - $imgAr) / $screenAr
  return ($trimH -le $tol)
}
# 2026-12-15 多屏适配: Windows 对每块显示器都用同一张图按"填充"铺满, 所以只按主屏比例合闸的图,
# 在副屏上可能被裁掉一大截(副屏 16:9、主屏 21:9 这类组合最明显)。
# 口径: **每块屏都要合闸**才把它放到桌面上; 单屏机器(绝大多数)结果与 Test-BwAspectFit 完全一致。
# 注意只加在"上桌面"这一侧(选图 / 换图 / 兜底), 不动"入库"侧 —— 入库按主屏宽进,
# 免得副屏比例怪一点就把整批候选全挡在库外(那正是 issue #1「库里有图却一张都不合闸」的老坑)。
function Get-BwScreenAspects([double]$sar) {
  $out = @()
  try {
    if (-not $global:BWScreenAspects) {
      $list = @()
      try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        foreach ($m in @([System.Windows.Forms.Screen]::AllScreens)) {
          $b = $m.Bounds
          if (($b.Width -gt 0) -and ($b.Height -gt 0)) { $list += ([double]$b.Width / [double]$b.Height) }
        }
      } catch { $list = @() }
      if ($list.Count -eq 0) { $list = @($sar) }
      $global:BWScreenAspects = $list
    }
    $out = @($global:BWScreenAspects)
  } catch { $out = @() }
  if ($out.Count -eq 0) { $out = @($sar) }
  if ($sar -gt 0) { $out += [double]$sar }
  $uniq = @()
  foreach ($a in $out) {
    if ($a -le 0) { continue }
    $dup = $false
    foreach ($x in $uniq) { if ([math]::Abs([double]$x - [double]$a) -lt 0.001) { $dup = $true } }
    if (-not $dup) { $uniq += [double]$a }
  }
  if ($uniq.Count -eq 0) { $uniq = @(16.0 / 9.0) }
  return $uniq
}
function Test-BwAspectFitMulti([double]$imgAr, [double]$sar) {
  if (-not (Test-BwAspectFit $imgAr $sar)) { return $false }
  foreach ($a in @(Get-BwScreenAspects $sar)) {
    if (-not (Test-BwAspectFit $imgAr ([double]$a))) { return $false }
  }
  return $true
}
function Get-BwTrimRatioMulti([double]$imgAr, [double]$sar) {
  $mx = Get-BwTrimRatio $imgAr $sar
  foreach ($a in @(Get-BwScreenAspects $sar)) {
    $t = Get-BwTrimRatio $imgAr ([double]$a)
    if ($t -gt $mx) { $mx = $t }
  }
  return $mx
}
# 2026-11-16: 兜底口径用的「铺满要裁掉多少」。
# 严格闸（Test-BwAspectFit）全灭时（怪比例屏、或库里只剩不合闸的图），
# 与其让桌面一动不动，不如挑一张裁得最少的横图换上 —— 用户反馈 issue #1 里
# 那台机器就是「库里有图但一张都不合闸」，结果壁纸卡住不换。
# 兜底上限 40%：方图铺 16:9 要裁 43.75%、竖幅更多，仍然排除；4:3 图铺 16:9 裁 25% 可以上。
function Get-BwTrimRatio([double]$imgAr, [double]$screenAr) {
  if (($imgAr -le 0) -or ($screenAr -le 0)) { return 1.0 }
  if ($imgAr -ge $screenAr) { return (($imgAr - $screenAr) / $imgAr) }
  return (($screenAr - $imgAr) / $screenAr)
}
# 一个源的"画质门槛"打包成一次调用要用的几个数(抓取处只取一次, 循环里直接用)。
# 宽高比窗口: @{Min=下限; Max=上限}, 0 = 那一边不限。
# [暂未启用 —— 等合适的图源] 这里是"接近 16:9 的横构图"这一口径的默认窗口;
# 实测教训(2026-10-09): 方形图(1.0~1.4)铺 16:9 必裁主体、长卷(2.6~2.9)铺满会留两条空,
# 所以将来接新图源时, 建议把窗口设在 1.5~2.1 附近, 再按那个源的实际出图调。
function Get-BwSrcAspectWindow([psobject]$c) {
  $lo = 1.5; $hi = 2.1
  if ($lo -lt 0) { $lo = 0 }
  if ($hi -lt 0) { $hi = 0 }
  if (($hi -gt 0) -and ($lo -gt $hi)) { $lo = $hi }
  return @{ Min = $lo; Max = $hi }
}
function Get-BwSrcGate([psobject]$c, [string]$key) {
  $minW = Get-BwSrcMinWidth $c $key
  $ar = 0.0
  $def = Get-BwSrcDef $key
  if ($def -and (Get-BwSrcLandscapeOnly $c $key)) { $ar = [double]$def.LandscapeAr }
  # 2026-10-09: 再加一道**比例窗口**(用户要求"只收适合当壁纸的横构图"): 比下限窄的(方图/竖图)
  # 和比上限宽的(长卷)都不要。
  $w = Get-BwSrcAspectWindow $c
  if ($w.Min -gt $ar) { $ar = $w.Min }
  # 2026-11-07 晚: 两个 Commons 源统一按「裁成 16:9 后的有效宽」判。
  # Crop169MinWidth > 0 时 Save-BwFile 会跳过原图比例窗口(1.5~2.1), 不再二次拒图 ——
  # 这一项必须和候选预筛、Get-BwSourceDefs 的 MinDef 三处一致, 缺一处就等于白接。
  $cropW = 0
  if (@('commons','picsum') -contains [string]$key) { $cropW = [int]$minW }
  return @{ MinWidth = $minW; MinAspect = $ar; MaxAspect = $w.Max; FullWidth = (Get-BwSrcFullWidth $c $key); Crop169MinWidth = $cropW }
}
# 源开着没有。2026-10-09 用户要求**默认关**(保持必应+聚焦的原始体验), 字段不存在 = 关;
# 想开就在菜单里对应的那一项打开。
# [暂未启用 —— 等合适的图源] 由轮换 / 浏览 / 库目录那几处调用; 表里没有源时不会被走到。
function Get-BwSrcEnabled([psobject]$c, [string]$key) {
  $def = Get-BwSrcDef $key
  if (-not $def) { return $false }
  # 独立模式(commons/picsum): 模式本身就是那个源的开关 —— 只认当前模式对应的那一个源,
  # 与 src_*_on 勾没勾无关。否则用户切到万象模式却没勾过开关, 补货/记账/建目录
  # 会全被这道闸挡住, 模式等于空转。直接从传入的 $c 读, 不回调 Get-BwMode 避免重复读盘。
  $m = ''
  if ($c -and $c.PSObject.Properties['wallpaper_mode']) {
    $m = ([string]$c.wallpaper_mode).Trim().ToLower()
  } elseif ($c -and $c.bing_only) { $m = 'bing' }
  if ($m -eq 'commons') { return ($key -eq 'commons') }
  if ($m -eq 'picsum')  { return ($key -eq 'picsum') }
  if ($m -eq 'wallhaven') { return ($key -eq 'wallhaven') }
  if (-not $c) { return $true }
  try {
    if (-not $c.PSObject.Properties[$def.EnableKey]) { return $false }
    $v = $c.PSObject.Properties[$def.EnableKey].Value
    if ($v -is [bool]) { return [bool]$v }
    $s = ([string]$v).Trim().ToLower()
    if (($s -eq 'off') -or ($s -eq 'false') -or ($s -eq '0') -or ($s -eq 'no') -or ($s -eq '关')) { return $false }
    return $true
  } catch { return $true }
}
function Get-BwSrcDir([psobject]$c, [string]$key) {
  $def = Get-BwSrcDef $key
  if (-not ($def -and $c)) { return '' }
  $v = ''
  try { if ($c.PSObject.Properties[$def.DirKey]) { $v = [string]$c.PSObject.Properties[$def.DirKey].Value } } catch { $v = '' }
  $v = ($v -split '[#?]')[0].Trim()
  if (-not $v) {
    # 没配目录时退到基础目录下的「源中文名」文件夹, 开箱即用(与必应/聚焦同处一层)
    $base = Get-BwDefaultBase
    if ($base) { $v = Join-Path -Path $base -ChildPath ([string]$def.Name) }
  }
  return $v
}
# 这个源的库容上限(0 = 不限)。
# 2026-11-06 用户「统一」: 两个新源不再各设 100, 一律跟随面板上的「图库上限」(lib_cap),
#   与聚焦同口径 —— 改一处, 聚焦 / 万象 / 随拍 三个库一起变; 必应仍用自己的 bing_cap。
#   显示值(面板 srcCaps)和实际「库满不补」判定都走这里, 不会出现两边不一致。
# config.json 里若手工写了 src_commons_cap / src_picsum_cap, 仍优先用它单独覆盖(向后兼容)。
function Get-BwSrcCap([psobject]$c, [string]$key) {
  $fallback = Get-BwLibCap
  $def = Get-BwSrcDef $key
  if (-not $def) { return $fallback }
  $v = $fallback
  try { if ($c -and $c.PSObject.Properties[$def.CapKey]) { $v = [int]$c.PSObject.Properties[$def.CapKey].Value } } catch { $v = $fallback }
  $r = $global:BwLimit[$def.CapKey]
  if ($r) {
    if ($v -lt 0) { $v = $r.Def }
    elseif ($v -eq 0) { return 0 }
    elseif ($v -lt $r.Min) { $v = $r.Min }
    elseif ($v -gt $r.Max) { $v = $r.Max }
  }
  if ($v -lt 0) { $v = $fallback }
  return $v
}
# 关键词: 逗号(中英文都认)分隔的一行。解析与清洗都在这里, 菜单和抓取共用同一个口径:
# 最多 12 个、每个最长 40 字、去重、去空白。
# [暂未启用 —— 等合适的图源] 与关键词相关的这几个函数都留给将来的图源。
function Format-BwSrcKeywords([string]$raw) {
  $out = @()
  $txt = [string]$raw
  if (-not $txt) { return '' }
  foreach ($x in @($txt -split '[,，;；]')) {
    $t = ([string]$x).Trim()
    if (-not $t) { continue }
    if ($t.Length -gt 40) { $t = $t.Substring(0, 40) }
    if (-not ($out -contains $t)) { $out += $t }
    if ($out.Count -ge 12) { break }
  }
  return ($out -join ',')
}
function Get-BwSrcKeywords([psobject]$c, [string]$key) {
  $def = Get-BwSrcDef $key
  if (-not $def) { return @() }
  $raw = ''
  try { if ($c -and $c.PSObject.Properties[$def.KwKey]) { $raw = [string]$c.PSObject.Properties[$def.KwKey].Value } } catch { $raw = '' }
  $txt = Format-BwSrcKeywords $raw
  if (-not $txt) { $txt = Format-BwSrcKeywords ([string]$def.DefaultKw) }
  if (-not $txt) { return @() }
  # 2026-12-18 用户「只是万象和随拍的选图规则需要变, 认可度高质量的图片」:
  # 这两个源**只从社群评审池选图**(Featured / Quality / 获奖), 普通关键词整个不参与 ——
  # 以前是"评审池排前面、关键词兜底", 兜底一上场就会把随手拍混进去, 等于规则没生效。
  # 评审池是 deepcategory 递归大池(实测个位千到几万), 不存在翻完没图的问题;
  # 真的翻到头, 下层的「用过的图轮回」会接手, 不需要关键词救命。
  $aliases = @(Get-BwHonorAliases $c $key)
  if ($aliases.Count -gt 0) {
    $only = @()
    foreach ($x in $aliases) {
      $s = ([string]$x).Trim()
      if ($s -and -not ($only -contains $s)) { $only += $s }
    }
    if ($only.Count -gt 0) { return @($only) }
  }
  # 走不到这里(只有没挂评审池的源才会到): 沿用老的关键词池。
  $base = @($txt -split ',')
  $all = @()
  foreach ($x in $base) {
    $s = ([string]$x).Trim()
    if ($s -and -not ($all -contains $s)) { $all += $s }
    if ($all.Count -ge 24) { break }
  }
  return @($all)
}

# ---- 荣誉池(获奖 / 年度图片) ---- 2026-11-07 晚
# 关键词框里只放**短中文别名**(<=40 字, 面板可读、配置可手改); 抓图前在这里展开成
# 完整 Commons 检索式, 绕过 Format-BwSrcKeywords 的 40 字截断(实测一条可用检索式 68 字)。
# 检索式全部联网实测过命中量(都带 filew:>2560), 绝不凭分类名猜:
#   deepcategory:"Pictures of the Year"                              -> 2135
#   deepcategory:"Winners of Wiki Loves Earth"                        -> 1461
#   deepcategory:"Winners of Wiki Loves Monuments in Germany by year" -> 1344
#   deepcategory:"Winners of Wiki Loves Earth in Germany by year"     ->  671
#   WLM 2013/2014/2015/2016 by country                                -> 423/374/325/328
# 实测反证: `deepcategory:"Winners of Wiki Loves Monuments"` 返回 0(这个根分类不存在);
# `incategory:A OR incategory:B` 三种写法全部 0 —— 所以不做 OR, 靠多条别名轮转。
function Get-BwHonorQueries {
  return @{
    '年度图片'      = 'deepcategory:"Pictures of the Year"'
    'WLE获奖'       = 'deepcategory:"Winners of Wiki Loves Earth"'
    'WLE德国获奖'   = 'deepcategory:"Winners of Wiki Loves Earth in Germany by year"'
    'WLM德国获奖'   = 'deepcategory:"Winners of Wiki Loves Monuments in Germany by year"'
    'WLM2013获奖'   = 'deepcategory:"Winners of Wiki Loves Monuments 2013 by country"'
    'WLM2014获奖'   = 'deepcategory:"Winners of Wiki Loves Monuments 2014 by country"'
    'WLM2015获奖'   = 'deepcategory:"Winners of Wiki Loves Monuments 2015 by country"'
    'WLM2016获奖'   = 'deepcategory:"Winners of Wiki Loves Monuments 2016 by country"'
    'WLM俄罗斯获奖' = 'deepcategory:"Winners of Wiki Loves Monuments in Russia by year"'
    'WLM西班牙获奖' = 'deepcategory:"Winners of Wiki Loves Monuments in Spain by year"'
    'WLE决赛'       = 'incategory:"Finalists of Wiki Loves Earth in Spain 2015"'
    '精选自然'      = 'deepcategory:"Featured pictures of nature"'
    '精选建筑'      = 'deepcategory:"Featured pictures of architecture"'
    # 2026-12-18: 用户「维基的图片效果还是不太理想」。原池只吃「精选自然」，里面混着
    # 大量动植物特写，风景类命中面窄。下面两条是当天联网实测的**风景专池**：
    #   deepcategory:"Featured pictures of landscapes" -> 4187
    #   deepcategory:"Quality images of landscapes"   -> 11259
    # Quality images 是社群逐张评审通过的「高质量图」，构图、光线、分辨率都有门槛，
    # 正好补上"精选自然里没有好风景"这个缺口；数量足够，不会翻到头就只剩老图。
    # 反证（实测命中 0，别加）：Featured pictures of places / of Earth /
    #   Wiki Loves Earth winners / of places in Asia —— 这几个根分类都不存在。
    '精选风景'      = 'deepcategory:"Featured pictures of landscapes"'
    '优质风景'      = 'deepcategory:"Quality images of landscapes"'
    # 2026-12-18 晚 用户「维基要选认可度高的图片 / Picsum 同样是认可度要高的图片」:
    # 下面这批**全部是 Commons 社群评审过的池子**, 一个普通上传都不进 ——
    #   Featured pictures  = 每天只在全站挑出几张的"精选图片", 认可度最高;
    #   Quality images     = 社群逐张评审通过的"优质图片", 构图/光线/分辨率都有门槛;
    #   Winners / Finalists = Wiki Loves Earth / Monuments 获奖与决赛(原有别名)。
    # 风景子类按主题拆开, 轮换时能换到不同地貌, 不再全挤在 landscapes 一个大池里。
    # 括号里是 2026-12-18 实测的分类自身文件数(deepcategory 会再递归子类, 实际命中更多)。
    '精选山脉'      = 'deepcategory:"Featured pictures of mountains"'      # 177
    '精选湖泊'      = 'deepcategory:"Featured pictures of lakes"'         # 152
    '精选日落'      = 'deepcategory:"Featured pictures of sunsets"'       # 130
    '精选日出'      = 'deepcategory:"Featured pictures of sunrises"'      # 100
    '精选海岸'      = 'deepcategory:"Featured pictures of coasts"'        # 52
    '精选森林'      = 'deepcategory:"Featured pictures of forests"'       # 66
    '优质山脉'      = 'deepcategory:"Quality images of mountains"'        # 226
    '优质湖泊'      = 'deepcategory:"Quality images of lakes"'            # 356
    '优质日落'      = 'deepcategory:"Quality images of sunsets"'          # 505
    '优质山谷'      = 'deepcategory:"Quality images of valleys"'          # 572
    '优质瀑布'      = 'deepcategory:"Quality images of waterfalls"'       # 192
    '优质海岸'      = 'deepcategory:"Quality images of coasts"'           # 131
    '优质海滩'      = 'deepcategory:"Quality images of beaches"'          # 201
    '优质雪景'      = 'deepcategory:"Quality images of snow"'             # 1288
    # 人文/城市这条线给「随拍」: 同样是评审过的建筑与桥, 不掺随手拍。
    '优质楼宇'      = 'deepcategory:"Quality images of buildings"'        # 686
    '优质城堡'      = 'deepcategory:"Quality images of castles"'          # 253
    '精选桥梁'      = 'deepcategory:"Featured pictures of bridges"'       # 157
  }
}
function Get-BwHonorQuery([string]$kw) {
  $k = ([string]$kw).Trim()
  $m = Get-BwHonorQueries
  if ($m.ContainsKey($k)) { return [string]$m[$k] }
  return ''
}
# 题材分工(实测抽样 359 张: WLE 42/85 判为自然, WLM 54/66 判为人文):
# 万象吃自然/地理, 随拍吃城市/人文; POTY 混合, 两源共享。
# config 里写 src_honor_on=false 可整池关掉, 回到纯关键词检索。
function Get-BwHonorAliases([psobject]$c, [string]$key) {
  if ($c -and $c.PSObject.Properties['src_honor_on']) {
    $v = $c.PSObject.Properties['src_honor_on'].Value
    if (($v -is [bool]) -and (-not $v)) { return @() }
    $s = ([string]$v).Trim().ToLower()
    if (@('off','false','0','no','关') -contains $s) { return @() }
  }
  # 2026-12-18 晚 用户「维基要选认可度高的图片」: 别名池按认可度排满(上限 24 条, 见 Get-BwSrcKeywords),
  # 只留 6 条普通关键词兜底 —— 宁可池子小, 也不让随手拍混进来。
  if ([string]$key -eq 'commons') { return @('精选风景','精选山脉','精选湖泊','精选日落','精选海岸','精选森林','优质风景','优质山脉','优质湖泊','优质日落','优质山谷','优质瀑布','优质海岸','优质雪景','精选自然','WLE获奖','年度图片','WLE德国获奖') }
  if ([string]$key -eq 'picsum')  { return @('精选建筑','优质楼宇','优质城堡','精选桥梁','WLM德国获奖','年度图片','WLM2013获奖','WLM2014获奖','WLM2015获奖','WLM2016获奖','WLM俄罗斯获奖') }
  return @()
}
# 荣誉标识只认**图片自己 Categories 里的真实分类名**, 绝不因为"这次是从荣誉检索式
# 抓到的"就盖章 —— 同一个 deepcategory 池里也会混进参赛图(实测 359 张抽样里
# 132 张分类带获奖/决赛字样)。认不出的国名就不写, 绝不编一个。
# 用户「凡是年度最佳照片要注明, 以来源出处的标识体现」: POTY 冠军写「年度最佳」,
# 决赛入围如实写「决赛入围」, 不把 finalist 抬成冠军。
function Get-BwHonorLabel([string]$cats) {
  $t = [string]$cats
  if (-not $t) { return '' }
  $cc = @{
    'Germany'='德国'; 'France'='法国'; 'Poland'='波兰'; 'Ukraine'='乌克兰';
    'Italy'='意大利'; 'Spain'='西班牙'; 'Russia'='俄罗斯'; 'Portugal'='葡萄牙';
    'Austria'='奥地利'; 'Switzerland'='瑞士'; 'Netherlands'='荷兰'; 'Sweden'='瑞典';
    'Norway'='挪威'; 'Finland'='芬兰'; 'Czech Republic'='捷克'; 'Romania'='罗马尼亚';
    'Hungary'='匈牙利'; 'Greece'='希腊'; 'Serbia'='塞尔维亚'; 'Croatia'='克罗地亚';
    'Belgium'='比利时'; 'Denmark'='丹麦'; 'Ireland'='爱尔兰'; 'Slovakia'='斯洛伐克';
    'Latvia'='拉脱维亚'; 'Estonia'='爱沙尼亚'; 'Lithuania'='立陶宛'; 'Bulgaria'='保加利亚';
    'United Kingdom'='英国'; 'United States'='美国'; 'India'='印度'; 'Nepal'='尼泊尔';
    'Iceland'='冰岛'; 'Japan'='日本'; 'China'='中国'; 'Brazil'='巴西'; 'Mexico'='墨西哥'
  }
  # ① 年度图片: Pictures of the Year/2024 (finalist) / (winner)
  $m = [regex]::Match($t, '(?i)Pictures?\s+of\s+the\s+Year\s*/\s*(\d{4})\s*\((finalist|winner)\)')
  if ($m.Success) {
    $y = [string]$m.Groups[1].Value
    if ([string]$m.Groups[2].Value -match '(?i)winner') { return ('POTY ' + $y + ' 年度最佳') }
    return ('POTY ' + $y + ' 决赛入围')
  }
  if ($t -match '(?i)Picture of the Year.{0,40}finalist') { return 'POTY 决赛入围' }
  # ② 各赛事获奖分类, 按「Winners of Wiki Loves X <年> in <国>」取年份与国名
  $m = [regex]::Match($t, '(?i)Winners of Wiki Loves (Earth|Monuments|Africa|Folklore|Folk)\s+(\d{4})(?:\s+in\s+([^/]{2,32}))?')
  if ($m.Success) {
    $code = @{ 'Earth'='WLE'; 'Monuments'='WLM'; 'Africa'='WLA'; 'Folklore'='WLF'; 'Folk'='WLF' }[[string]$m.Groups[1].Value]
    $y = [string]$m.Groups[2].Value
    $where = ([string]$m.Groups[3].Value).Trim()
    $zh = ''
    foreach ($en in $cc.Keys) {
      if ($where -match ('(?i)\b' + [regex]::Escape($en) + '\b')) { $zh = [string]$cc[$en]; break }
    }
    return ($code + ' ' + $y + ' ' + $(if ($zh) { $zh } else { '' }) + '获奖').Replace('  ', ' ')
  }
  # ③ 其它决赛入围(写法不统一, 只给不带年份的诚实标识)
  if ($t -match '(?i)Finalists? (?:of|from) (?:Wiki|Kulturarv)') { return '赛事决赛入围' }
  return ''
}
function Get-BwSrcFiles([string]$dir) {
  if (-not $dir) { return @() }
  if (-not (Test-Path -LiteralPath $dir)) { return @() }
  return @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue)
}
# ---- 每个源的记录(sources.json) ---- [暂未启用 —— 等合适的图源]
# 这套记录(seen / rot 与各源的单轮单日记账)是给将来的图源用的: 目前 Get-BwSourceDefs
# 是空表, sources.json 不会被创建, 下面这些函数也不会被走到。
# seen = { 键: 下载时刻 }            永久去重: 下过的不再下(与聚焦"下过就不再下"一个口径)
# rot  = { 键: 最近换到桌面的时刻 }   参与过轮换的记录, 老图回收靠它算间隔
# day/day_used/zero_rounds/mode/next_try/low_log_day: 与 fetch_stats.json 同名字同口径
function Get-BwSrcRecs {
  $o = $null
  if (Test-Path -LiteralPath $global:BWSources) {
    try { $o = Get-Content -LiteralPath $global:BWSources -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $o = $null }
  }
  if (-not $o) { $o = New-Object PSObject }
  return $o
}
function Get-BwSrcRec($o, [string]$key) {
  $def = Get-BwSrcDef $key
  if (-not ($o -and $def)) { return $null }
  $p = $o.PSObject.Properties[$key]
  $isNew = $false
  $r = $null
  if ($p -and $p.Value) { $r = $p.Value } else { $r = New-Object PSObject; $isNew = $true }
  foreach ($pair in @(
      @('seen', @{}), @('rot', @{}), @('day', ''), @('day_used', 0), @('zero_rounds', 0),
      @('last_try', ''), @('last_new', ''), @('next_try', ''), @('mode', 'normal'),
      @('low_log_day', ''), @('recycled', 0), @('kw_i', 0), @('last_err', ''),
      @('slow_until', ''), @('to_streak', 0))) {
    if (-not $r.PSObject.Properties[$pair[0]]) { Add-Member -InputObject $r NoteProperty $pair[0] $pair[1] -Force }
  }
  if ($isNew) { Add-Member -InputObject $o NoteProperty $key $r -Force }
  return $r
}
# JSON 里的对象读回来是 PSCustomObject, 内存里写的是 hashtable —— 统一转成 hashtable 再动。
function Get-BwSrcMap($v) {
  $h = @{}
  if (-not $v) { return $h }
  if ($v -is [System.Collections.IDictionary]) {
    foreach ($k in @($v.Keys)) { $h[[string]$k] = [string]$v[$k] }
  } else {
    try { foreach ($pp in @($v.PSObject.Properties)) { $h[[string]$pp.Name] = [string]$pp.Value } } catch {}
  }
  return $h
}
# 回写一张表 + 按上限裁剪(读不出时刻的当最老, 先淘汰)
function Set-BwSrcMap($rec, [string]$name, $map, [int]$max) {
  if (-not $rec) { return }
  if (-not $map) { $map = @{} }
  if (($max -gt 0) -and ($map.Count -gt $max)) {
    $keys = @($map.Keys | Sort-Object -Property { $t = Get-BwTime ([string]$map[$_]); if ($t) { $t } else { [datetime]'2000-01-01' } })
    $drop = $map.Count - $max
    for ($i = 0; $i -lt $drop; $i++) { [void]$map.Remove([string]$keys[$i]) }
  }
  Add-Member -InputObject $rec NoteProperty $name $map -Force
}
function Save-BwSrcRecs($o) {
  # -DryRun: 连记录都不写(与既有口径一致: 试运行不许有任何副作用)
  if ($global:BWDry) { return }
  if (-not $o) { return }
  [void](Save-BwJsonAtomic $global:BWSources $o)
}
# 这张"以前下过"的老图, 现在允许重新下吗: 距它上次换到桌面 >= minDays 天。
# 从没轮换过的键由调用方先按"库里还有没有文件"筛过, 到这里只剩 -AnyAge(库空了)才放行。
function Test-BwSrcKeyReusable($rec, [string]$key, [DateTime]$now, [int]$minDays, [switch]$AnyAge) {
  if (-not ($rec -and $key)) { return $false }
  $rot = Get-BwSrcMap $rec.rot
  if (-not $rot.ContainsKey([string]$key)) { return [bool]$AnyAge }
  $t = Get-BwTime ([string]$rot[[string]$key])
  if (-not $t) { return [bool]$AnyAge }
  $d = [Math]::Floor(($now - $t).TotalDays)
  if ($d -lt 0) { $d = 0 }
  if ($AnyAge) { return ($d -ge 1) }
  return ($d -ge $minDays)
}
# 老图回收(本地那条路, 零网络): 某个源"还没轮到过"的图不足 20 张时, 把 >= minDays 天
# 没轮换过的键从 rot 里摘掉 —— 它们立刻回到队列里。文件本来就在库里, 不需要下载任何东西。
function Update-BwSrcRotRecycle($rec, $haveKeys, [DateTime]$now, [int]$minDays, $def) {
  if (-not $rec) { return 0 }
  $rot = Get-BwSrcMap $rec.rot
  $fresh = 0
  if ($haveKeys) { foreach ($k in @($haveKeys.Keys)) { if (-not $rot.ContainsKey([string]$k)) { $fresh++ } } }
  if ($fresh -ge $global:BWRecycleBelow) { return 0 }
  $drop = @()
  foreach ($k in @($rot.Keys)) {
    $t = Get-BwTime ([string]$rot[$k])
    if (-not $t) { $drop += $k; continue }
    if ((($now - $t).TotalDays) -ge $minDays) { $drop += $k }
  }
  if ($drop.Count -eq 0) { return 0 }
  foreach ($k in $drop) { [void]$rot.Remove([string]$k) }
  Set-BwSrcMap $rec 'rot' $rot $global:BWSrcRotMax
  $nm = '图源'
  if ($def) { $nm = [string]$def.Name }
  Log ($nm + ' 老图回收: 没轮到过的只剩 ' + $fresh + ' 张(<' + $global:BWRecycleBelow + '), 把 ' + $drop.Count + ' 张 >= ' + $minDays + ' 天没出现过的老图放回轮换(零下载)')
  return $drop.Count
}
# 源池抓到尽头时的聚合日志(每天最多一行) —— 与聚焦那条 Write-BwPoolEndLine 一个口径。
# 注意: 本函数只改传进来的记录, 落盘由调用方负责(它同时也负责整份记录的写回)。
function Write-BwSrcPoolEndLine($def, $rec, [string]$dir, [bool]$Quiet) {
  if (-not ($def -and $rec)) { return }
  $today = (Get-Date).ToString('yyyy-MM-dd')
  if ([string]$rec.low_log_day -eq $today) { return }
  $rec.low_log_day = $today
  $line = [string]$def.Name + ' 源池已抓到尽头（本地 ' + @(Get-BwSrcFiles $dir).Count + ' 张），等官方更新；下次尝试 ' + (Format-BwTryTime ([string]$rec.next_try))
  Log $line
  if (-not $Quiet) { Write-Host ('  ' + $line) -ForegroundColor DarkGray }
}
# ---- 文件名与去重键 ----
# 文件名: 日期_标题(<=28字)_哈希_键.jpg。最后一段就是去重键 —— Get-BwNameKey 取的就是它,
# 所以队列、收藏、「看过」名单、库容统计这些既有机制对新源的图自动生效。
function Get-BwSrcKeyToken([string]$key, [string]$id) {
  $s = ([string]$id).ToLower() -replace '[^a-z0-9]', ''
  if ($s.Length -lt 4) { $s = $s + (Get-BwHash ([string]$id)).Substring(0, 6) }
  $tk = ([string]$key) + $s
  if ($tk.Length -lt 8) { $tk = $tk + (Get-BwHash ($key + '|' + $id)).Substring(0, 8) }
  return $tk
}
# 2026-11-06 防重复抓取: 从候选里抽出 Wikimedia Commons 的"源文件号"(数字 file/page id)。
# 一张图不管被哪个关键词命中、标题前缀怎么变, 只要源文件号相同就是同一张。据此查重比单纯比
# $token(由 $cd.id 派生) 更稳: 不同查询偶尔会返回不同 $cd.id, 但源文件号不变, 仍能拦住重复。
# 取不到(非 Commons 源 / id 里没有 5 位以上数字)就返回空串, 调用方照常走原有 token 去重。
function Get-BwCommonsFileId([string]$id, [string]$url, [string]$link) {
  foreach ($s in @([string]$id, [string]$url, [string]$link)) {
    $m = [regex]::Match($s, '\d{5,}')
    if ($m.Success) { return $m.Value }
  }
  return ''
}
# 2026-11-06 用户「这些图片的原始信息有采用什么设备拍摄的信息吗」:
# Commons 的 extmetadata 里没有机型, 但 metadata(完整 EXIF) 段里有 "Model"。
# 候选查询带上 iiprop=metadata 后, 这里从元数据数组里取机型(取不到就空, 不编)。
function Get-BwCameraModel($md) {
  if (-not $md) { return '' }
  foreach ($it in @($md)) {
    try {
      $nm = [string]$it.name
      if ($nm -eq 'Model' -or $nm -eq 'Camera model') {
        $v = ([string]$it.value).Trim()
        if ($v) { return $v }
      }
    } catch {}
  }
  return ''
}
# 2026-11-08 用户「凡是摄影器材是手机品牌的照片不能入池」+「严格按照荣誉池的规定选图片」。
# 只认两处硬证据: ① EXIF 的相机型号(camera 字段); ② Commons 页面里 "Taken with ..." 分类。
# 绝不拿整段 Categories 直接匹配 —— 实测 "User:Poco a poco" / "Milky Way Galaxy" /
# "Apple" 这类词会把 Canon EOS 5DS R、NIKON D610 的好图误杀成手机图。
# 型号码也认: M2102J20SG(小米/POCO)、SM-A556B(三星 Galaxy)、CPH/ROG 等。
function Test-BwPhoneGear([string]$camera, [string]$cats) {
  # 2026-11-08: Lumia / Moto / XT#### / Mi A# / LG-H### / Sony Xperia L##h-t-u-w / Elephone P8_Mini 均为手机。
  # 只扩手机线与型号码, 不碰 E-M1MarkII / ILCE-7M2 / DMC-G7 / Canon EOS 等专业机型。
  $brand = '(?i)\b(xiaomi|redmi|poco|iphone|apple|samsung|galaxy|huawei|honor|oneplus|oppo|vivo|pixel|motorola|moto|nokia|lumia|realme|htc|meizu|blackberry|xperia|elephone|lenovo|zte|microsoft\s+lumia|mi\s*a\d+|lg-?h\d{3}[a-z]?|rog\s*phone)\b'
  $code  = '(?i)(\bM\d{4}J\d+[A-Z]*\b|\bSM-[A-Z]\d{2,4}[A-Z]*\b|\bCPH\d{4}\b|\bRMX\d{4}\b|\bXT\d{4}[A-Z]*\b|\bLumia\s*\d+\b|\bMoto\s*G\d+\b|\bL\d{2}[htuw]\b|\bP8[_-]?Mini\b)'
  $cam = [string]$camera
  if ($cam) {
    if (($cam -match $brand) -or ($cam -match $code)) { return $true }
  }
  $t = [string]$cats
  if ($t) {
    foreach ($seg in ($t -split '[/|]')) {
      if ($seg -match '(?i)taken\s+with|photographs\s+taken\s+with|smartphone|mobile\s+phone') {
        # "Taken with Xiaomi Poco X3 Pro" 才算; "Taken with Canon EOS 400D" 不算。
        if ($seg -match $brand) { return $true }
      }
    }
  }
  return $false
}
# 2026-11-29 用户「这张图片看着就不清晰」：底片/幻灯片扫描件（器材是扫描仪）原生就不锐 ——
# 老胶片扫出来颗粒满屏、边缘发虚，像素再大也是糊的（实测 1987 年 Epson V500 扫描件
# 拉普拉斯方差 1140 甚至比真清晰的雪山图(380)还高，靠粒度指标拦不住，必须认器材）。
# 只认硬证据：EXIF 器材或页面 "Taken with ..." 分类里出现扫描仪品牌/扫描字样。
function Test-BwScanGear([string]$camera, [string]$cats) {
  $sc = '(?i)(\bepson\b|canoscan|coolscan|filmscan|film\s*scanner|slide\s*scanner|\bscanner\b|扫描仪|底片|负片|scanned\s+(negative|film|slide|print))'
  $cam = [string]$camera
  # Epson 也做相机(R-D1)，但器材串里带 R-D1 的是数码旁轴，不算扫描件。
  if ($cam -and $cam -notmatch '(?i)R-D1' -and ($cam -match $sc)) { return $true }
  $t = [string]$cats
  if ($t) {
    foreach ($seg in ($t -split '[/|]')) {
      if ($seg -match '(?i)taken\s+with|photographs\s+taken\s+with|scanned') {
        if ($seg -notmatch '(?i)R-D1' -and ($seg -match $sc)) { return $true }
      }
    }
  }
  return $false
}
function Get-BwExifValue($md, [string]$name) {
  if (-not $md) { return '' }
  foreach ($it in @($md)) {
    try { if ([string]$it.name -eq $name) { return ([string]$it.value).Trim() } } catch {}
  }
  return ''
}
# 2026-11-06 用户「图片的原始信息还包含什么内容没有展示」：曝光三要素 + 焦距排成一行。
function Format-BwExposure($md) {
  $bits = @()
  $et = Get-BwExifValue $md 'ExposureTime'
  if ($et -match '^(\d+)/(\d+)$') {
    $n = [double]$Matches[1]; $d = [double]$Matches[2]
    if ($d -gt 0 -and $n -gt 0) {
      # 曝光时间就是 n/d 秒。1/1283 要写成「1/1283 s」，不能算成 1283 秒。
      if ($n -eq 1) { $bits += ('1/{0:0} s' -f $d) }
      else {
        $v = $n / $d
        if ($v -ge 1) { $bits += ('{0:0.#} s' -f $v) } else { $bits += ('1/{0:0} s' -f (1 / $v)) }
      }
    }
  }
  $fn = Get-BwExifValue $md 'FNumber'
  if ($fn -match '^(\d+)/(\d+)$') { $d = [double]$Matches[2]; if ($d -gt 0) { $bits += ('f/{0:0.#}' -f ([double]$Matches[1] / $d)) } }
  $iso = Get-BwExifValue $md 'ISOSpeedRatings'
  if ($iso) { $bits += ('ISO ' + $iso) }
  $fl = Get-BwExifValue $md 'FocalLength'
  if ($fl -match '^(\d+)/(\d+)$') { $d = [double]$Matches[2]; if ($d -gt 0) { $bits += ('{0:0.#} mm' -f ([double]$Matches[1] / $d)) } }
  return ($bits -join ' · ')
}
# 原始作品名 / 描述 / 分类 / GPS / 上传时间 —— 面板悬停提示要用, 落盘时一并存进注释段。
function Get-BwMetaExtra($ii, $em) {
  $o = @{ origname = ''; desc = ''; cats = ''; gps = ''; expo = ''; uploaded = '' }
  try {
    if ($em) {
      $pr = $em.PSObject.Properties['ObjectName']
      if ($pr -and $pr.Value) { $o.origname = (([string]$pr.Value.value) -replace '<[^>]+>', '').Trim() }
      $pr = $em.PSObject.Properties['ImageDescription']
      if ($pr -and $pr.Value) {
        $t = (([string]$pr.Value.value) -replace '<[^>]+>', ' ').Trim()
        # 保留完整句子；原先220字截断会把句尾国家/地名截掉。
        if ($t.Length -gt 6000) {
          $sentences = [regex]::Matches($t, '[^。!?]+[。!?]|[^.]+\.(?=\s|$)')
          $kept = ''
          foreach ($sentence in $sentences) { if (($kept.Length + $sentence.Value.Length) -gt 6000) { break }; $kept += $sentence.Value }
          $t = $kept.Trim()
        }
        $o.desc = [System.Net.WebUtility]::HtmlDecode($t)
      }
      $pr = $em.PSObject.Properties['Categories']
      if ($pr -and $pr.Value) {
        $arr = @((([string]$pr.Value.value) -split '\|') | Where-Object { $_ -and ($_ -notmatch '^Files with|^Self-published|^Taken with|^CC-|^GFDL|^License migration|^Uploads by|^Uploaded with|^Flickr images') })
        $kept = @(); $size = 0
        foreach ($cat in $arr) { if (($size + $cat.Length + 3) -gt 6000) { continue }; $kept += $cat; $size += $cat.Length + 3 }
        $o.cats = [System.Net.WebUtility]::HtmlDecode(($kept -join ' / '))
      }
      $la = $em.PSObject.Properties['GPSLatitude']; $lo = $em.PSObject.Properties['GPSLongitude']
      if ($la -and $lo -and $la.Value -and $lo.Value) {
        try {
          $lat = [double](([string]$la.Value.value) -replace '[^0-9\.\-]', '')
          $lon = [double](([string]$lo.Value.value) -replace '[^0-9\.\-]', '')
          $ns = 'N'; if ($lat -lt 0) { $ns = 'S' }
          $ew = 'E'; if ($lon -lt 0) { $ew = 'W' }
          $o.gps = ('{0:0.####}°{1}, {2:0.####}°{3}' -f [math]::Abs($lat), $ns, [math]::Abs($lon), $ew)
        } catch {}
      }
      $pr = $em.PSObject.Properties['DateTime']
      if ($pr -and $pr.Value) {
        $t = ([string]$pr.Value.value).Trim()
        if ($t.Length -ge 16) { $o.uploaded = $t.Substring(0, 16) } elseif ($t) { $o.uploaded = $t }
      }
    }
  } catch {}
  try { $o.expo = Format-BwExposure $ii.metadata } catch {}
  return $o
}
# 2026-11-06 用户「补词典你根本补不全！以后还有海量级图片，最直观的做法就是直接看
# 页面介绍，根本不会错」+「要全中文的名字，如果翻译不到位，换一个翻译的接口」：
# 名字不再由词典拼词（词典永远补不完，还会拼出错名：一张雾中的木栈桥被叫成「瑞典的雾林」），
# 而是把**这张照片自己页面上的作品名/介绍原文**交给翻译，译文就是名字。
# 引擎顺序：腾讯交互翻译（地名转写最准，Brofjorden→布罗峡湾、Donaghadee→多纳哈迪）
#   → 有道（腾讯抽风时退）→ 整句里残留的英文专名再逐个词问一次。
# 三家都不用 Key。全都翻不出来就返回空串，由上游退回英文原名 —— 宁可英文，绝不编造。
$global:BwZhCache = @{}
$global:BwZhEngine = 'tencent'
function Invoke-BwHttpPostJson([string]$url, [string]$json, [int]$timeoutSec = 12) {
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    # 2026-11-29: 到点换图期间按剩余时间收手(翻译接口原来固定 12 秒, 两次翻译叠起来几十秒)
    if ((Get-BwDeadlineLeft) -ge 0) {
      $timeoutSec = Get-BwLeftCap $timeoutSec
      if ($timeoutSec -le 0) { return '' }
    }
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = 'POST'
    $req.Proxy = $null
    $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120 Safari/537.36'
    $req.ContentType = 'application/json'
    $req.Timeout = $timeoutSec * 1000
    $req.ReadWriteTimeout = $timeoutSec * 1000
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $req.ContentLength = $bytes.Length
    $s = $req.GetRequestStream()
    $s.Write($bytes, 0, $bytes.Length)
    $s.Dispose()
    $resp = $req.GetResponse()
    try {
      $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
      return $sr.ReadToEnd()
    } finally { try { $resp.Close() } catch {} }
  } catch { return '' }
}
function Get-BwZhTencent([string]$text) {
  if (-not $text) { return '' }
  $o = [ordered]@{
    header = [ordered]@{ fn = 'auto_translation'; client_key = 'browser-chrome-120' }
    type = 'plain'; model_category = 'normal'
    source = [ordered]@{ lang = 'en'; text_list = @($text) }
    target = [ordered]@{ lang = 'zh' }
  }
  $body = ($o | ConvertTo-Json -Depth 6 -Compress)
  for ($i = 0; $i -lt 2; $i++) {
    $r = Invoke-BwHttpPostJson 'https://transmart.qq.com/api/imt' $body 12
    if ($r) {
      try {
        $j = $r | ConvertFrom-Json
        if ($j.auto_translation -and $j.auto_translation.Count -gt 0) { return [string]$j.auto_translation[0] }
      } catch {}
    }
    Start-Sleep -Milliseconds 900
  }
  return ''
}
function Get-BwZhYoudao([string]$text) {
  if (-not $text) { return '' }
  $q = [uri]::EscapeDataString($text)
  for ($i = 0; $i -lt 3; $i++) {
    # 2026-11-29: 到点换图硬截止到了就别再调翻译(3 次 × 10 秒叠加会把换图拖死)
    if ((Get-BwLeftCap 10) -le 0) { return '' }
    $r = Get-BwText ('https://aidemo.youdao.com/trans?q=' + $q + '&from=en&to=zh-CHS') 10
    if ($r) {
      try {
        $j = $r | ConvertFrom-Json
        if ([string]$j.errorCode -eq '411' -or [string]$j.msg -eq '请求频率过快') { Start-Sleep -Milliseconds 1800; continue }
        if ($j.translation -and $j.translation.Count -gt 0) { return [string]$j.translation[0] }
        return ''
      } catch {}
    }
    Start-Sleep -Milliseconds 800
  }
  return ''
}
# 2026-11-06 用户「给翻译加一道语序整理」：机器直译常把状语甩在句尾
#（"…在晚上从千禧桥"），读着像外文。这里给两个引擎的译文打分，取更通顺的一份。
# 打分只做粗排：中文越多信息越全；"在"和"的"堆太多、连环状语、残留外文，都要扣分。
# 【2026-12-21 issue #13】聚焦图补中文名的兜底翻译通道。
# 实测（本机 2026-12-21）：transmart.qq.com / translate.googleapis.com 连不上（HTTP 000 超时），
# aidemo.youdao.com 已经改成要登录（{"code":401,"msg":"not login"}），两家老通道全挂。
# MyMemory 免 Key、直连可用（"Remains of Atlantis" -> 亚特兰蒂斯的遗迹），拿来给聚焦图补名。
# 只走聚焦命名这一条路，不动万象/随拍既有的命名口径。
function Get-BwZhMyMemory([string]$text) {
  if (-not $text) { return '' }
  $q = [uri]::EscapeDataString($text)
  for ($i = 0; $i -lt 2; $i++) {
    if ((Get-BwLeftCap 10) -le 0) { return '' }
    $r = Get-BwText ('https://api.mymemory.translated.net/get?q=' + $q + '&langpair=en%7Czh-CN') 10
    if ($r) {
      try {
        $j = $r | ConvertFrom-Json
        $t = [string]$j.responseData.translatedText
        if ($t -and ([string]$j.responseStatus -eq '200')) { return $t }
      } catch {}
    }
    Start-Sleep -Milliseconds 700
  }
  return ''
}
function Get-BwZhScore([string]$s) {
  if (-not $s) { return -999.0 }
  $p = 100.0 * (Get-BwZhRatio $s)
  $zai = ([regex]::Matches($s, '在')).Count
  if ($zai -gt 2) { $p = $p - (($zai - 2) * 6) }
  $de = ([regex]::Matches($s, '的')).Count
  if ($de -gt 3) { $p = $p - (($de - 3) * 3) }
  if ($s -match '[\u4e00-\u9fa5]{1,6}在[^，。]{0,10}在') { $p = $p - 8 }
  # 英文的 "…at the park" 直译成中文会把地点甩到句尾（"…在林姆尼港野生动物园。"）。
  # 中文习惯先说地方，所以句尾悬着一个「在+地名」的译文要扣分。
  if ($s -match '[^在]在[^，。]{2,}[。.]?$') { $p = $p - 4 }
  if ($s -match '(的[^，。的]{0,4}){3,}') { $p = $p - 6 }
  $p = $p - (([regex]::Matches($s, '[A-Za-z]')).Count * 0.8)
  if ($s -match '，.{0,6}。$') { $p = $p - 2 }
  return $p
}
# 译文里的机械痕迹逐条修：英文逗号→中文逗号、连环"在"断句、悬空的"位于…的"、
# 句首多余的"一个/这是"、句尾多余的"的"。只做保守替换，不重写句子。
function Format-BwZhOrder([string]$s) {
  if (-not $s) { return $s }
  $t = [string]$s
  $t = [regex]::Replace($t, ',\s*', '，')
  $t = $t.Replace(';', '；')
  $t = [regex]::Replace($t, '在([^在，。]{1,20})在([^在，。]{1,20})', '在$1，$2')
  $t = [regex]::Replace($t, '位于([^，。]{2,50})的[。]?$', '$1')
  # 2026-11-08 修复回归：机翻把 "in the Presidio" 直译成「位于旧金山要塞的…」，
  # 「位于」是机器判断句残留，不是地名的一部分，整词摘掉，名字才是一句通顺的话。
  $t = $t.Replace('位于', '')
  $t = [regex]::Replace($t, '的的+', '的')
  $t = [regex]::Replace($t, '^(一个|一张|一幅|一座|一处)(?=[\u4e00-\u9fa5])', '')
  $t = [regex]::Replace($t, '^这(是|为)(一张|一幅|一个|座)?', '')
  $t = [regex]::Replace($t, '的[。\.]?$', '')
  $t = [regex]::Replace($t, '\s+', ' ')
  return $t.Trim()
}
function Get-BwZhRatio([string]$s) {
  if (-not $s) { return 0.0 }
  $cn = ([regex]::Matches($s, '[\u4e00-\u9fa5]')).Count
  $all = ($s -replace '\s', '').Length
  if ($all -le 0) { return 0.0 }
  return ([double]$cn / [double]$all)
}
# 整句里剩下的英文专名（Abisko / Torneträsk 之类）逐个转写；转不出中文就保留原文，不删信息。
function Get-BwZhText([string]$text, [string]$startZh) {
  # 翻译一段英文（结果带缓存；同一句不会重复联网）。空串 = 翻不出来。
  # 2026-11-06 用户「给翻译加一道语序整理」：腾讯直译常把状语甩在句尾，
  # 有道语序更接近中文但会把地名留在外文。两个都翻，再按通顺度取优。
  # $startZh：已知国家时优先选「国家开头」的那份，正好是用户要的语序，
  # 不靠拆句子硬拼。留空则纯比分数。
  $t = ([string]$text).Trim()
  if (-not $t) { return '' }
  # 2026-11-29 实测: 13:17:47 读完来源页到 13:19:17 才开始下载, 中间 90 秒全耗在联网翻译
  # (腾讯 2 次 + 有道 3 次, 每次 10~12 秒再加退避)。到点换图的硬截止期间**不联网翻译**,
  # 只用离线词典命名; 翻不出来就跳过这张候选、去借库/轮回 —— 到点优先把图换掉,
  # 翻译与入库交给后台补货(它没有截止, 慢慢翻)。
  if ((Get-BwDeadlineLeft) -ge 0) { return '' }
  $pref = ''
  if ($startZh) { $pref = ([string]$startZh).Trim() }
  $cacheKey = 'caption2|' + $pref + '|' + $t
  if ($global:BwZhCache.ContainsKey($cacheKey)) { return [string]$global:BwZhCache[$cacheKey] }
  if ($t -notmatch '[A-Za-z]' -and (Get-BwZhRatio $t) -ge 0.6) { return $t }
  $a = Get-BwZhTencent $t
  $b = Get-BwZhYoudao $t
  # 不再逐词硬译拉丁字母：学名、缩写、地名离开上下文会变成别的事物。
  # 不完整的标题由名称校验退回，原文仍保存在出处里。
  $sa = Get-BwZhScore $a
  $sb = Get-BwZhScore $b
  if ($pref) {
    if ($a -and $a.StartsWith($pref)) { $sa = $sa + 6 }
    if ($b -and $b.StartsWith($pref)) { $sb = $sb + 6 }
  }
  if (-not $a -and -not $b) { $out = '' }
  elseif (-not $b) { $out = $a }
  elseif (-not $a) { $out = $b }
  elseif ($sa -ge $sb) { $out = $a }
  else { $out = $b }
  if ($out) { $out = Format-BwZhOrder $out }
  if ($out) { $global:BwZhCache[$cacheKey] = $out }
  return $out
}
# 翻译前整理原文，地理事实只取照片自己的作品名、描述和分类。
# 拉丁学名的括注只有在别的原始字段里也出现时才从短标题里移走（信息不丢，原名仍完整保存）；
# 孤零零出现的括注一律保留，宁可不入库也不删掉可能带意义的字。
function Get-BwCaptionSource([string]$text, [string]$corpus) {
  $t = [System.Net.WebUtility]::HtmlDecode(($text -replace '<[^>]+>', ' '))
  $t = $t -replace '^File:', '' -replace '\.(jpe?g|png)$', ''
  $t = [regex]::Replace($t, '[（(]\s*([A-Z][a-z]+\s+[a-z]{3,}(?:\s+(?:subsp\.|var\.)\s+[a-z]+)?)\s*[）)]', {
    param($m)
    $taxon = ($m.Groups[1].Value -replace '\s+', ' ').Trim()
    if ($corpus -and ($corpus -match ('(?i)(?:^|[|/()\s]|[a-z]\s)' + [regex]::Escape($taxon) + '(?:$|[)|.,\s/])'))) { return ' ' }
    return $m.Value
  })
  $t = $t -replace '(?i)\s*-\s*geograph\.org\.uk\s*-\s*\d+\s*$', ''
  $t = $t -replace '\s*\(\d{6,}\)\s*$', ''
  # 文件名尾巴上的连拍编号不是画面内容：单个 1~3 位、以及 "20240716 0832 1077"
  # 这种连续两三串纯数字(日期/时刻/序号)都去掉；单独一个 4 位年份留着。
  $t = $t -replace '\s+\d{1,3}$', ''
  $t = $t -replace '(?:\s+\d{2,8}){2,}\s*[.,]?\s*$', ''
  $t = $t -replace '[\s,;:]+$', ''
  return (($t -replace '\s+', ' ').Trim())
}
# 逗号地址里的地名段：每个词都大写开头、不超过 4 个词、不带数字。
# 这样 "Finikas" / "Crete" / "Bryce Canyon National Park" 收进来，
# "Trees are Pseudotsuga menziesii and Pinus ponderosa" 这种句子被挡在外面。
function Get-BwCaptionPlaces([string]$text) {
  $out = @()
  if (-not $text) { return $out }
  $segs = @([string]$text -split ',')
  for ($i = 1; $i -lt $segs.Count; $i++) {
    $s = ($segs[$i] -replace '^[\s\.]+', '' -replace '[\s\.]+$', '')
    if (-not $s) { continue }
    if ($s -match '\d') { continue }
    if ($s -notmatch '^[A-Z][A-Za-zÀ-ž]*(?:\s+[A-Z][A-Za-zÀ-ž]*){0,3}$') { continue }
    $out += $s
  }
  return $out
}
function Get-BwCaptionCountry([string]$title, [string]$desc, [string]$cats) {
  # 系统的国家名称表仅用于确认原文中显式出现的国家，不从城市名/物种名推断国家。
  if (-not $script:BwCountryNames) {
    $script:BwCountryNames = @{}
    foreach ($culture in [Globalization.CultureInfo]::GetCultures([Globalization.CultureTypes]::SpecificCultures)) {
      try { $r = [Globalization.RegionInfo]::new($culture.Name); $script:BwCountryNames[$r.EnglishName] = $r.EnglishName } catch {}
    }
    foreach ($pair in @(@('USA','United States'), @('U.S.A.','United States'), @('UK','United Kingdom'))) {
      $script:BwCountryNames[$pair[0]] = $pair[1]
    }
    # 2026-11-06: 英国的照片页上常只写 England / Scotland / Wales，系统表里没有这几个词，
    # 认不出国家 → 名字就缺国家。这里并到 United Kingdom（英国的一部分，事实成立）。
    foreach ($uk in @('England','Scotland','Wales','Northern Ireland')) {
      $script:BwCountryNames[$uk] = 'United Kingdom'
    }
    # 形容词形 -> 系统里的国家名；只配上面那张表里有的写法，认不出的国家词直接跳过。
    $script:BwDemonyms = @(
      @('moroccan','Morocco'), @('algerian','Algeria'), @('tunisian','Tunisia'),
      @('libyan','Libya'), @('egyptian','Egypt'), @('kenyan','Kenya'),
      @('ethiopian','Ethiopia'), @('nigerian','Nigeria'), @('ghanaian','Ghana'),
      @('senegalese','Senegal'), @('south african','South Africa'), @('namibian','Namibia'),
      @('tanzanian','Tanzania'), @('mauritanian','Mauritania'), @('madagascan','Madagascar'),
      @('spanish','Spain'), @('portuguese','Portugal'), @('italian','Italy'),
      @('french','France'), @('german','Germany'), @('dutch','Netherlands'),
      @('belgian','Belgium'), @('swiss','Switzerland'), @('austrian','Austria'),
      @('czech','Czech Republic'), @('polish','Poland'), @('hungarian','Hungary'),
      @('greek','Greece'), @('turkish','Turkey'), @('russian','Russia'),
      @('ukrainian','Ukraine'), @('norwegian','Norway'), @('swedish','Sweden'),
      @('finnish','Finland'), @('danish','Denmark'), @('icelandic','Iceland'),
      @('irish','Ireland'), @('british','United Kingdom'), @('english','United Kingdom'),
      @('scottish','Scotland'), @('american','United States'), @('canadian','Canada'),
      @('mexican','Mexico'), @('brazilian','Brazil'), @('argentine','Argentina'),
      @('chilean','Chile'), @('peruvian','Peru'), @('colombian','Colombia'),
      @('japanese','Japan'), @('chinese','China'), @('korean','South Korea'),
      @('indian','India'), @('pakistani','Pakistan'), @('thai','Thailand'),
      @('vietnamese','Vietnam'), @('indonesian','Indonesia'), @('malaysian','Malaysia'),
      @('filipino','Philippines'), @('singaporean','Singapore'), @('australian','Australia'),
      @('new zealand','New Zealand'), @('israeli','Israel'), @('iranian','Iran'),
      @('iraqi','Iraq'), @('saudi','Saudi Arabia'), @('emirati','United Arab Emirates'),
      @('nepali','Nepal'), @('mongolian','Mongolia'), @('georgian','Georgia'),
      @('armenian','Armenia'), @('azerbaijani','Azerbaijan'), @('kazakh','Kazakhstan'),
      @('uzbek','Uzbekistan')
    )
    # 特别行政区 / 知名城市 -> 国家：页面常只写城市（香港、长岛市）不写国名，
    # 但国家是确定的。用户定死「命名全部以页面内容为准」，国家也应从页面地点推断，
    # 不能因认不出国名就退化成泛泛的「城市天际线」。只收地点无歧义的大城市/地区。
    $script:BwRegionCountry = @(
      @(@('hong kong','hongkong','香港','荃灣','荃湾','澳門','澳门','macau','taiwan','台湾','臺灣'), 'China'),
      @(@('new york','nyc','纽约','曼哈頓','曼哈顿','布鲁克林','布鲁克林','皇后区','bronx','staten island','长岛市','long island city','queens'), 'United States'),
      @(@('los angeles','洛杉矶','san francisco','旧金山','chicago','芝加哥','seattle','西雅图','boston','波士顿','washington','华盛顿','miami','迈阿密','las vegas','拉斯维加斯','houston','休斯顿'), 'United States'),
      @(@('london','伦敦'), 'United Kingdom'),
      @(@('paris','巴黎'), 'France'),
      @(@('tokyo','東京','东京','osaka','大阪','kyoto','京都'), 'Japan'),
      @(@('berlin','柏林','munich','慕尼黑','münchen','hamburg','汉堡','frankfurt','法兰克福','cologne','科隆','stuttgart','斯图加特'), 'Germany'),
      @(@('moscow','莫斯科'), 'Russia'),
      @(@('singapore','新加坡'), 'Singapore'),
      @(@('sydney','悉尼','melbourne','墨尔本','brisbane','布里斯班'), 'Australia'),
      @(@('toronto','多伦多','vancouver','温哥华','montreal','蒙特利尔'), 'Canada'),
      @(@('dubai','迪拜','abu dhabi','阿布扎比'), 'United Arab Emirates'),
      @(@('istanbul','伊斯坦布尔'), 'Turkey'),
      @(@('bangkok','曼谷'), 'Thailand'),
      @(@('seoul','首尔','서울','busan','釜山'), 'South Korea'),
      @(@('mumbai','孟买','delhi','德里','new delhi','新德里','bangalore','班加罗尔'), 'India'),
      @(@('cairo','开罗'), 'Egypt'),
      @(@('rome','罗马','milan','米兰','florence','佛罗伦萨'), 'Italy'),
      @(@('madrid','马德里','barcelona','巴塞罗那'), 'Spain'),
      @(@('amsterdam','阿姆斯特丹'), 'Netherlands'),
      @(@('vienna','维也纳'), 'Austria'),
      @(@('lisbon','里斯本'), 'Portugal'),
      @(@('athens','雅典'), 'Greece'),
      @(@('dublin','都柏林'), 'Ireland'),
      @(@('stockholm','斯德哥尔摩'), 'Sweden'),
      @(@('oslo','奥斯陆'), 'Norway'),
      @(@('copenhagen','哥本哈根'), 'Denmark'),
      @(@('helsinki','赫尔辛基'), 'Finland'),
      @(@('zurich','苏黎世','geneva','日内瓦','bern','伯尔尼'), 'Switzerland'),
      @(@('brussels','布鲁塞尔'), 'Belgium'),
      @(@('kuala lumpur','吉隆坡'), 'Malaysia'),
      @(@('jakarta','雅加达'), 'Indonesia'),
      @(@('manila','马尼拉'), 'Philippines'),
      @(@('auckland','奥克兰'), 'New Zealand')
    )
  }
  $found = @{}
  foreach ($name in $script:BwCountryNames.Keys) {
    $n = [regex]::Escape($name)
    # 逗号地址、独立地理句，以及 in/of 分类；不能把 Guinea baboon 判为摄于几内亚。
    # 尾巴上允许破折号："Kisumu City, Kenya - Night Skyline" 这类写法国家后面接的是分隔线。
    $pat = '(?i)(?:^|[,;.!?]\s*|\bin\s+)' + $n + '(?=\s*(?:[,;.!?]|[-–—]|\s*$))'
    $catPat = '(?i)(?:^|[|/]\s*|\b(?:in|of)\s+)' + $n + '(?=\s*(?:[|/]|[-–—]|\s+photographs\b)|\s*$)'
    if ($title -match $pat -or $desc -match $pat -or $cats -match $catPat) { $found[$script:BwCountryNames[$name]] = $true }
  }
  if ($found.Count -eq 1) { return [string]@($found.Keys)[0] }
  if ($found.Count -eq 0) {
    # 介绍里常写形容词形而不是国名："Picture taken near the Moroccan city of Merzouga"。
    # 这种句子原来认不出国家，闸门就没法要求名字里带「摩洛哥」，于是把西班牙语作品名
    # Desierto 译成「撒哈拉沙漠的欲望」也照样放行。形容词必须紧跟地理名词才算，
    # 免得 "Spanish dance steps""Turkish delight" 这类被当成国家。
    foreach ($pair in $script:BwDemonyms) {
      $cn = $pair[1]
      if (-not $script:BwCountryNames.ContainsKey($cn)) { continue }
      $pat = '(?i)\b' + $pair[0] + '\s+(?:city|town|village|province|region|district|coast|desert|valley|island|islands|mountains|harbour|port|capital|lakes|shore)\b'
      if ($title -match $pat -or $desc -match $pat) { $found[$cn] = $true }
    }
    if ($found.Count -eq 1) { return [string]@($found.Keys)[0] }
    # 页面只写城市/地区（香港、长岛市）不写国名时，按已知大城市/地区补出国家；
    # 国家是确定的，不补就会退化成「城市天际线」这类泛名。
    $scan = (([string]$title) + ' ' + [string]$desc + ' ' + [string]$cats).ToLower()
    foreach ($r in $script:BwRegionCountry) {
      $hit = $false
      foreach ($tok in $r[0]) { if ($scan -match [regex]::Escape($tok)) { $hit = $true; break } }
      if ($hit) { return $r[1] }
    }
  }
  return '' # 多国/跨境画面保留原句，不能擅选一个国家。
}
# 2026-11-12 用户「图片文件名不用读取，直接读取页面的说明」:
# 作品名(文件名)常是艺术化标题(The Green Excitement / The Blues)，拿它当翻译源就翻出
# 「绿色的兴奋」。页面说明才是命名的真源 —— 描述为空/只有个维基链接时，分类里往往写着
# 真正的主体和地点(Aurora in Stockholm County / Volcanic degassing in Kamchatka)。
# 这里从分类里挑「内容分类」(主体+地点)，剔掉授权/上传者/设备/评选/日期等噪声，
# 拼成一句英文描述，供 Get-BwCaptionInput 在描述不可用时当命名正文。全程本地、零积分。
function Get-BwCatContent([string]$cats) {
  if (-not $cats) { return '' }
  $noise = '(?i)^(?:cc0|cc-by|public domain|self-published|uploaded|files? (?:uploaded|with)|images? by|photographs? by|pictures? by|featured|quality|valued|winners?|finalists?|pictures? of (?:the )?year|pictures? of the day|images? from wiki loves|wiki loves|images? used in|published photographs|media supported|taken with|photographs? taken on|photographs? taken in|\d{4} in |files with coordinates|information field template|images? of \w+ by |featured pictures|images? missing sdc|images? with annotations|special areas|protected areas with known|pictures? of week|picture of week)'
  $parts = @()
  foreach ($seg in ([string]$cats -split '/')) {
    $c = ($seg -replace '^\s+', '' -replace '\s+$', '')
    if (-not $c -or $c.Length -lt 5) { continue }
    if ($c -match $noise) { continue }
    # 纯地名/纯年份/noise 尾巴都不要；保留 "主体 in 地点" 这类有内容的短语
    if ($c -match '^\d') { continue }
    if ($c -match '(?i)\b(?:in|over|of|at)\b') { $parts += $c }
  }
  if (-not $parts.Count) { return '' }
  # 去重并按长度排，短的(常是主体)在前，长的(常是主体+地点)在后，最多 4 条防长串
  $uniq = @()
  foreach ($p in ($parts | Sort-Object { $_.Length })) {
    $dup = $false
    foreach ($u in $uniq) { if ($u.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $dup = $true; break } }
    if (-not $dup) { $uniq += $p }
    if ($uniq.Count -ge 4) { break }
  }
  return (($uniq -join ', ') + '.')
}
# 2026-11-12 防闸门误杀: 描述整段很长时, 机翻后必然超过 Format-BwZhName 的 48 字上限,
# 被整句清空 -> 退回词典泛名(赛狗场 Walthamstow Stadium 译对了的句子被丢, 结果写成「英国伦敦的森林」)。
# 这里取信息最集中的第一句来翻译。只在原描述偏长时才截; 第一句过短(可能是 "United Kingdom." 这种
# 国家单独成句)或就是整句时不动, 避免误伤本来就短的正文。英文句号切分, 避开缩写误切。
function Get-BwFirstSentence([string]$text) {
  $t = ([string]$text).Trim()
  if ($t.Length -le 90) { return $t }
  $m = [regex]::Match($t, '^.*?\.(?=\s+[A-Z]|\s*$)')
  if ($m.Success -and $m.Value.Length -ge 20 -and $m.Value.Length -lt $t.Length) {
    return $m.Value.Trim()
  }
  return $t
}
function Get-BwCaptionInput([string]$origname, [string]$desc, [string]$cats) {
  $title  = Get-BwCaptionSource $origname ($cats + ' ' + $desc)
  $detail = Get-BwCaptionSource $desc ($cats + ' ' + $origname)
  # 描述是空/纯链接/模板套话时，用分类里的内容分类当命名正文，而不是退回艺术化作品名。
  # 只在描述确实不可用时才启用，避免覆盖正常的完整描述。
  $catText = Get-BwCatContent $cats
  if ($catText -and (-not $detail -or $detail -match '^https?://' -or $detail.Length -lt 12)) {
    $detail = $catText
  }
  # 去掉开头的目录/地点代码（如 "HK TWD " "NYC " "LA "），它们不是描述正文，
  # 机翻会原样留下拉丁字母（"香港TWD荃湾…"），名字因含外文被闸门作废。
  # 只剥「连续全大写 2~4 字母、空格分隔」的前缀——"HK TWD" 命中、"New York" 这类
  # 首字母大写地名不误伤（New 含小写，不会被削成 "York"）。
  # 用户死规矩：命名以页面内容为准；去掉的是无意义的编目号，荃湾/大河道等实质内容保留。
  $title  = [regex]::Replace($title,  '^\s*(?:[A-Z]{2,4}\s+)+', '')
  $detail = [regex]::Replace($detail, '^\s*(?:[A-Z]{2,4}\s+)+', '')
  # 只展开在原作品名中能逐字核对的缩写，如原名的 National Wildlife Refuge 对应 NWR。
  $detail = [regex]::Replace($detail, '\b([A-Z][a-z]+(?:\s+[A-Z][a-z]+)*)\s+([A-Z]{2,6})\b', {
    param($m)
    $prefix = $m.Groups[1].Value; $abbr = $m.Groups[2].Value
    $match = [regex]::Match($title, '\b' + [regex]::Escape($prefix) + '\s+((?:[A-Z][a-z]+\s*)+)')
    if ($match.Success) {
      $words = @($match.Groups[1].Value.Trim() -split '\s+')
      if ($words.Count -ge $abbr.Length) {
        $words = @($words | Select-Object -First $abbr.Length)
        if (($words | ForEach-Object { $_.Substring(0,1) }) -join '' -ceq $abbr) { return ($prefix + ' ' + ($words -join ' ')) }
      }
    }
    return $m.Value
  })
  $country = Get-BwCaptionCountry $title $detail $cats
  # 2026-11-12 用户「不要我审核」: 描述是「X is situated on/in Y」时, 原来整句被当套话拒绝,
  # 退回诗意标题(如 "ALMA's snowy mountains")导致主体和具体地名全丢。
  # 现在改为: 提取 X 当主体, 提取 Y 当地名, 不拒绝。
  $subjectFromLocated = ''
  $locatedPlace = ''
  if ($detail -match '(?i)^(.+?)\s+(?:is|are|was|were|has been)\s+(?:located|situated|found|based)\s+.*?\b(?:in|on|at)\s+the\s+(.+?)(?:\.|\()') {
    $subjectFromLocated = $Matches[1].Trim()
    $locatedPlace = $Matches[2].Trim()
  }
  # 介绍有动作/构图时优先用完整句子；只有地名或模板提示时仍用作品名。
  $useDetail = $detail -and $detail.Length -le 800 -and $detail -notmatch '…|\.\.\.|(?i)this is a photo of|scheduled monument number|^Taken by|^Image ID:' -and
    # 2026-11-08 修复回归：描述是「X is a … located…」「This picture was taken…」
    # 「A wide-angle landscape photograph of…」这类套话时，作品名反而更准、更短。
    # 套话整句机翻会变差（Gopelafoss 是位于…），这里退回用作品名。
    # 2026-11-12: 但如果已提取到主语(X is situated)，就用提取的主语，不拒绝。
    (-not $subjectFromLocated) -and
    $detail -notmatch '(?i)^[A-Z].{0,60}?\b(is|are|was|were|has been)\b' -and
    $detail -notmatch '(?i)^(this|the)\s+(picture|photo|image|photograph)\b' -and
    $detail -notmatch '(?i)^(a|an)\s+(?:[a-z0-9-]+\s+){0,4}(photograph|picture|image|photo|landscape)\s+(of|showing|depicting|taken)\b' -and
    ($detail -match '(?i)\b(calling|singing|perched|standing|sitting|flying|swimming|walking|running|with|view|seen|sunset|sunrise|over|under|along|from)\b' -or
     $detail -match '(?i)\b(in|near|at|of|on|by|from|over|under|along)\s+[A-Z][a-z]{2,}')
  $text = $title
  if ($subjectFromLocated) {
    # 用提取的主语当正文, 地点稍后加进 $allPlaces
    $text = $subjectFromLocated
  } elseif ($useDetail) {
    # 长描述只取第一句翻译, 避免译句超长被 Format 整句清空(见 Get-BwFirstSentence 注释)。
    $text = Get-BwFirstSentence $detail
    # 作品名明确写了性别、介绍却只写物种时，保留这个事实，不自行判断画面。
    if ($title -match '^(Male|Female)\s+(.+)$') {
      $sex = $Matches[1].ToLower(); $rest = $Matches[2]
      $m = [regex]::Match($text, '(?i)^(?:A|An)\s+(.+?)(?=\s+(?:calling|singing|perched|standing|sitting|flying|with)\b)')
      if ($m.Success -and $rest.StartsWith($m.Groups[1].Value, [StringComparison]::OrdinalIgnoreCase)) {
        $text = [regex]::Replace($text, '^(?i)(A|An)\s+', ('A ' + $sex + ' '))
      }
    }
  }
  # 两段原文里数出来的地名段(城市/州/公园/国家)一起并进标题，已出现的不重复；
  # 只调顺序、不猜：原文没写的地方一个字都不加。
  # $allPlaces 另存一份「原文里确实出现过的地名段」（含标题里已有的），
  # 后面判断译文语序时要拿它核对：中文名字先说地方，地方必须出现在开头那一段。
  $extra = @()
  $allPlaces = @()
  foreach ($seg in (@(Get-BwCaptionPlaces $title) + @(Get-BwCaptionPlaces $detail))) {
    $s = ($seg -replace '^[\s\.]+', '' -replace '[\s\.]+$', '')
    if (-not $s) { continue }
    if ($allPlaces.Count -lt 6) {
      $seen = $false
      foreach ($p in $allPlaces) {
        if ($p.IndexOf($s, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $s.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $seen = $true; break }
      }
      if (-not $seen) { $allPlaces += $s }
    }
    if ($text.IndexOf($s, [StringComparison]::OrdinalIgnoreCase) -ge 0) { continue }
    $dup = $false
    foreach ($e in $extra) {
      if ($e.IndexOf($s, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $s.IndexOf($e, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $dup = $true; break }
    }
    if ($dup) { continue }
    $extra += $s
    if ($extra.Count -ge 4) { break }
  }
  # 2026-11-12: "X is situated on the Chajnantor plateau" 里的具体地名
  # 原来 Get-BwCaptionPlaces 只抓逗号后大写开头的段, "on the Chajnantor plateau"
  # 以小写 on 开头被漏掉。这里手动补进去。
  if ($locatedPlace) {
    foreach ($seg in @($locatedPlace -split ',')) {
      $s = ($seg -replace '^[\s\.]+', '' -replace '[\s\.]+$', '')
      $s = $s -replace '(?i)^(?:on|in|at|near)\s+the\s+', ''
      $s = $s -replace '(?i)^the\s+', ''
      if (-not $s -or $s -match '\d') { continue }
      if ($s -notmatch '^[A-Z]') { continue }
      $dup = $false
      foreach ($e in $extra) {
        if ($e.IndexOf($s, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $s.IndexOf($e, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $dup = $true; break }
      }
      if (-not $dup -and $extra.Count -lt 4) {
        $extra += $s
        if ($allPlaces.Count -lt 6) { $allPlaces += $s }
      }
    }
  }
  if ($extra.Count) { $text = $text.TrimEnd(' ', '.') + ', ' + ($extra -join ', ') }
  # 国家放到句首而非句尾：机翻对句尾 ", China." 常直译成「在中国」，被通顺闸门以含「在」作废；
  # 放句首则译作「中国，…」的干净前缀，配合 Repair 把国家挪到最前刚好对齐三要素「国家开头」。
  if ($country -and $text -notmatch ('(?i)\b' + [regex]::Escape($country) + '\b')) { $text = $country + ', ' + $text.TrimEnd(' ', '.') }
  $text = $text.TrimEnd(' ', '.') + '.'
  return @{ text = $text; country = $country; detail = $detail; places = $allPlaces }
}
function Test-BwZhNameBody([string]$name, [string]$countryZh) {
  # 去掉国家、日期、标点后还剩几个汉字。只剩「2014年7月，冰岛」这种
  # 时间+地点、没有画面主体的，不算名字（词典那条线还有更完整的写法）。
  if (-not $name) { return $false }
  $t = [string]$name
  if ($countryZh) { $t = $t.Replace($countryZh, '') }
  $t = [regex]::Replace($t, '\d{4}\s*[-/年.]\s*\d{1,2}\s*[-/月.]\s*(?:\d{1,2}\s*日?)?', '')
  $t = $t -replace '[\s，,。．、；;：:（）()\-~]', ''
  return (([regex]::Matches($t, '[\u4e00-\u9fa5]')).Count -ge 4)
}
function Get-BwZhCommonRun([string]$a, [string]$b) {
  # 两段中文里最长的公共连续片段。只用来认「是不是同一个地名」：写法差一个字
  #（基苏穆市 / 基苏木市）不该判成两处地方，所以够 3 个字就算认出来；不足 3 个字报 0。
  $a = [string]$a; $b = [string]$b
  if (-not $a -or -not $b) { return 0 }
  for ($L = $a.Length; $L -ge 3; $L--) {
    for ($i = 0; ($i + $L) -le $a.Length; $i++) {
      if ($b.IndexOf($a.Substring($i, $L), [StringComparison]::Ordinal) -ge 0) { return $L }
    }
  }
  return 0
}
function Test-BwZhNameFluent([string]$name, [string]$countryZh, $placesEn) {
  # 2026-11-06 用户「名字要通顺，包括国家、地理元素」。整句机翻最容易露出两种
  # 英文语序：把 in/at 直译成句中一个「在」，以及用逗号把地点甩在后面。
  # 中文的名字先说地方，所以这种译文不当名字用——词典那条线给的是
  # 「国家+城市+地点+主体」的写法，语序本来就是对的，宁可用它。
  if (-not $name) { return $false }
  $t = [string]$name
  # 2026-11-08 修复回归：名字必须「单段成句」。两处及以上逗号 = 地名标签列表
  # （"希腊，库尔塔廖蒂科峡谷，菲尼卡斯，克里特岛"），不是一句通顺的话 —— 交给词典线兜底。
  # 只一处逗号是「句子 + 句尾地点」（"…浓雾，布赖恩特山脉"），留给三要素/词典去判，不误杀。
  if (([regex]::Matches($t, '[，,]')).Count -ge 2) { return $false }
  $head = ($t -split '[，,。．；;、]')[0]
  # "船在旧金山湾雾" / "日落在小岛" —— 主语后面紧跟「在+地点」是英语语序。
  if ($head -match '在') { return $false }
  # 名字里不需要判断句（"这幅插图是透镜竞赛中…的一部分"）。
  if ($t -match '是|位于') { return $false }
  # 逗号或破折号后面接英语连词/介词，是没整理干净的直译（"市场圣弗朗西斯科，酒店，和，沿着"、
  # "奥奇桥-从西南"、"肯尼亚基苏木市-夜间天际线"、"…的天际线与滨海大桥和富勒顿酒店，在晚上"）。
  # 破折号、空格这些先抹掉再判开头，否则 "-从西南" 这种正好从标点后开始的一段会漏网。
  # 分段本身也要在破折号上切：译文里的「-从西南」前面还有名字，不按逗号那样的段首来判就躲过去了。
  foreach ($seg in ($t -split '[，,\-–—]')) {
    $s = ($seg -replace '^[\s\-–—、:：;；。\.]+', '')
    if ($s -match '^(从|对|和|以及|沿着|关于|透过|在|与)') { return $false }
  }
  # 名字里一律不留破折号：Commons 标题常写成「Kisumu City, Kenya - Night Skyline」，
  # 机翻照搬就是「肯尼亚基苏木市-夜间天际线」这种带横杠的半截话。中文名字不该有这种尾巴，
  # 词典那条线会给成「肯尼亚基苏木夜色中的城市天际线」。
  if ($t -match '[\-–—]') { return $false }
  # 同一个地名被译了两套写法拼在一起（Commons 页上作品名写 Lake Altaussee、分类里又写
  # Altausseer See，机翻就成了「阿尔陶塞湖阿尔陶塞塞湖上空的浓雾」）。短窗口里同一个
  # 3~5 字片段再出现一次，就判定是这种叠字，退回词典/介绍那条线。
  for ($L = 3; $L -le 5; $L++) {
    for ($i = 0; ($i + $L) -le $t.Length; $i++) {
      $seg = $t.Substring($i, $L)
      $next = $t.IndexOf($seg, $i + $L, [StringComparison]::Ordinal)
      if ($next -ge 0 -and ($next - $i) -le ($L + 3)) { return $false }
    }
  }
  # 开头那一段必须真放地方：先认国家，认不出国家再认原文里数出来的地名段。
  $lead = [regex]::Replace($t, '^\s*\d{4}\s*[-/年.]\s*\d{1,2}\s*[-/月.]\s*(?:\d{1,2}\s*日?)?[，,]?\s*', '')
  $lead = ($lead -split '[，,。．；;、]')[0]
  if ($countryZh) {
    if ($lead.IndexOf($countryZh, [StringComparison]::Ordinal) -lt 0) { return $false }
    return $true
  }
  $segs = @($placesEn)
  if ($segs.Count -eq 0) { return $true }   # 原文压根没写地方，不拿这条尺子量
  foreach ($p in $segs) {
    if (-not $p) { continue }
    $pz = Get-BwZhText ([string]$p)
    if ($pz -and (Get-BwZhCommonRun $lead $pz) -ge 3) { return $true }
  }
  return $false
}
# 2026-11-07 用户「命名三要素：国家，地理，主题」——名字落盘前的最后一把尺。
# 一个合格的名字 = ① 开头是中文国名（只认页面元数据或地理表核过的，绝不猜）；
# ② 国名后面跟着具体地点（城市 / 地标 / 地貌），不许一开口就是「动物园」「码头」
#    这类泛主体；③ 明确写出画面主体（拍的是什么），不许拿「场景 / 风景 / 景象」
#    这类空词充数，也不许只有「国家 + 地名」没有主体。
# 通顺是前提、不是第四要素：全中文、语序、外文、破折号照旧由
# Test-BwZhNameFluent / Get-BwZhRatio 那几把尺把关。
# 像素不是命名要素：分辨率只用在下载门槛（裁成 16:9 后的有效宽），不写进名字。
# 表放在函数体内并用 script: 缓存，是为了让离线回归能整段摘走函数直接跑。
function Test-BwNameTriad([string]$name, [string]$countryZh, [string]$geo) {
  if (-not $name) { return $false }
  if (-not $script:BwTriadCountries) {
    # 只用来「认」名字开头有没有国家，不拿来补名字、更不拿来猜地点；长国名排前面。
    $script:BwTriadCountries = @(
      '巴布亚新几内亚','阿拉伯联合酋长国','波斯尼亚和黑塞哥维那','多米尼加共和国',
      '布基纳法索','赤道几内亚','哥斯达黎加','沙特阿拉伯','印度尼西亚','马达加斯加',
      '危地马拉','洪都拉斯','尼加拉瓜','巴拿马','古巴','牙买加','苏里南','圭亚那',
      '委内瑞拉','哥伦比亚','厄瓜多尔','玻利维亚','坦桑尼亚','埃塞俄比亚','莫桑比克',
      '纳米比亚','毛里塔尼亚','阿尔及利亚','哈萨克斯坦','乌兹别克斯坦','土库曼斯坦',
      '吉尔吉斯斯坦','塔吉克斯坦','阿塞拜疆','斯洛文尼亚','斯洛伐克','克罗地亚',
      '格鲁吉亚','亚美尼亚','塞尔维亚','罗马尼亚','保加利亚','匈牙利','奥地利',
      '巴勒斯坦','以色列','黎巴嫩','叙利亚','约旦','伊拉克','伊朗','土耳其',
      '葡萄牙','西班牙','意大利','希腊','乌克兰','俄罗斯','波兰','捷克',
      '瑞士','瑞典','挪威','芬兰','丹麦','冰岛','爱尔兰','荷兰',
      '比利时','卢森堡','德国','法国','英国','美国','加拿大','墨西哥',
      '巴西','阿根廷','智利','秘鲁','乌拉圭','巴拉圭','日本','韩国',
      '朝鲜','蒙古','印度','巴基斯坦','尼泊尔','不丹','孟加拉国','泰国',
      '越南','老挝','柬埔寨','缅甸','马来西亚','新加坡','菲律宾','印尼',
      '澳大利亚','新西兰','摩洛哥','突尼斯','利比亚','埃及','肯尼亚',
      '尼日利亚','加纳','塞内加尔','南非','中国','南极',
      '爱沙尼亚','拉脱维亚','立陶宛',
      '苏格兰','英格兰','威尔士','北爱尔兰','阿联酋','刚果'
    )
    # 这些是「画面主体 / 泛地貌」，不是具体地点。国名后头直接接它们 = 缺地理。
    $script:BwTriadGeneric = @(
      '动物园','建筑立面','城市天际线','火山熔岩','极光全景','野生动物','国家公园',
      '山峦','山脉','山峰','湖泊','河流','河岸','海岸','海滩','沙漠','高原',
      '森林','草原','瀑布','冰川','火山','群岛','半岛','码头','港口','船只',
      '建筑','老城','城区','城市','街景','街道','广场','公园','桥梁','教堂',
      '城堡','运河','星空','银河','夜景','落日','日出','夕阳','极光','云',
      '雾','场景','风景','航拍','全景','天际线','山','湖','河','谷','湾'
    )
    # ③ 主题词表：只收 2 字以上的实词。单字（山 / 桥 / 街）不放进来，
    # 否则「英国南街的场景」会靠一个「街」蒙过主题这道关。
    $script:BwTriadSubjects = @(
      '雪豹','蜘蛛','渔船','船只','火山','熔岩','极光','群山','山峰','瀑布',
      '冰川','湖泊','河流','海岸','海滩','沙漠','森林','草原','落日','日出',
      '夕阳','星空','银河','航拍','全景','天际线','山峦','山脉','高原','群岛',
      '半岛','码头','港口','运河','水磨坊','桥梁','塔桥','教堂','大教堂','城堡',
      '建筑','外立面','立面','铭文','街景','街道','老城','城区','广场','公园',
      '动物园','城市','旗帜','幕旗','佛教旗','五色幕','波浪桥','拱石','双子峰',
      '渔夫','行人','雪花','浪花','山花','鸟群','鱼群','树林','新建筑','观音殿',
      '云层','夜景','倒影',
      '沼泽','湿地','荒野','丘陵','峡谷','岬','海角','林地','苔原','沙丘','绿洲',
      '鹿','熊','鹰','狼','狐','兔','雁','鹤','鲸','海豚','企鹅','海豹','虎','狮',
      '象','豹','雕','鸥','龟','珊瑚','红树林','梯田','樱花','枫叶','灯塔','风车',
      '古堡','废墟','神庙','佛塔','石窟','壁画','钟楼','雪峰','云海','竹林','椰林',
      '麦浪','流星','篝火','帐篷','大坝','吊桥','冰瀑','雾凇','枫林','火山口','盐湖',
      '草甸','灌丛','山涧','飞瀑','急流','滩涂','礁石','海蚀','溶洞','石林','梯田',
      '彩林','秋色','春色','雪景','雾景','霞光','彩虹','银河','极光带','海豚群','鲸群'
    )
    # 空词：只说「有个景」，没说拍的是什么，一律不算主题。
    $script:BwTriadVague = @(
      # 只收真正没信息量的词。描述性景观词（景观/城市/风景/景色/风光/景致）从页面描述里
      # 常作为主体出现（"城市景观""海岸风光"），用户定死"命名全部以页面内容为准"，
      # 页面这么说就该被接受，不再当空泛词杀掉——否则忠实页面的名字反被逼回词典泛名。
      '场景','画面','景象','影像','一景','照片','图片','所见','一瞥'
    )
  }
  $t = [string]$name
  if ($t.Length -gt 48) { return $false }
  # 数字不拦：页面真实地址「西43街」是通顺中文名的一部分。外文、破折号、空格一律不收。
  if ($t -match '[A-Za-z<>\\]|\u2026|[\s\-–—/·、（）()]') { return $false }
  # 通顺与全中文是前提，不是独立要素；像素一律不进名字，只卡下载门槛。
  if ($t -match '像素|分辨率|×') { return $false }
  if ((Get-BwZhRatio $t) -lt 0.6) { return $false }
  $country = ''
  if ($countryZh -and $t.StartsWith($countryZh, [StringComparison]::Ordinal)) { $country = $countryZh }
  if (-not $country) {
    $gc = Get-BwGeoCountry $geo
    if ($gc -and $t.StartsWith($gc, [StringComparison]::Ordinal)) { $country = $gc }
  }
  if (-not $country) {
    foreach ($c in $script:BwTriadCountries) {
      if ($t.StartsWith($c, [StringComparison]::Ordinal) -and $c.Length -gt $country.Length) { $country = $c }
    }
  }
  if (-not $country) { return $false }
  # 2026-12-18: 名字里的国家必须跟 GPS 反查的国家一致。实测「Town hall, Christchurch City,
  # New Zealand」的文字解析把新西兰认成德国, 名字「德国的市政厅」靠"德国"自己也能过闸,
  # 于是错国家的图照样落盘。坐标说哪儿就是哪儿, 对不上就退回候选池。
  $gcChk = ''
  try { $gcChk = [string](Get-BwGeoCountry $geo) } catch {}
  if ($gcChk -and ($country -ne $gcChk)) { return $false }
  if (-not (Test-BwZhNameBody $t $country)) { return $false }
  if (-not (Test-BwZhNameFluent $t $country @())) { return $false }
  # ② 地理：国名之后那一截必须是具体地点，不许一开口就是泛主体。
  $rest = [regex]::Replace($t.Substring($country.Length), '^的', '')
  if (-not $rest) { return $false }
  $city = Get-BwGeoCity $geo
  # 2026-12-18: 只有「城市级」的中文地名才强制「名字里必须带上」。两条例外:
  #   ① 拉丁地名(Mallnitz / Curry Village)写不进中文名, 强制等于锁死闸门;
  #   ② 州/省/县这类大区名(加利福尼亚州、克恩顿州)比作品名里的具体地点粗,
  #      强制它反而把「美国优胜美地的冰川浮冰」硬改成啰嗦长名。
  $cityZhOnly = [bool]($city -and ($city -match '^[\u4e00-\u9fa5]{2,6}$') -and
                        ($city -notmatch '(州|省|县|郡|地区|大区|自治区)$'))
  $geoOk = [bool]($city -and $city.Length -ge 2 -and
                  ($t.IndexOf($city, [StringComparison]::Ordinal) -ge 0))
  if (-not $geoOk) {
    # 2026-11-12 用户「不要每张让我指正」: 页面明写出了具体地点(国家·城市), 名字却没带上,
    # 就是吞掉地名——这是「俄罗斯的火山熔岩」「瑞典绿色的兴奋」的共同病灶。
    # 现在只对中文地名保留这条硬要求; 拉丁地名不强制(见上), 但仍不许拿泛词当开头。
    if ($cityZhOnly) { return $false }
    foreach ($g in $script:BwTriadGeneric) {
      if ($rest.StartsWith($g, [StringComparison]::Ordinal)) { return $false }
    }
  }
  # ③ 主题：必须写出画面里拍的是什么。空词一律不算；只有「国家 + 地名」、
  # 没有任何主体词的也不算。词表没收的新主体，走「国家+地理+的+具体主体」兜底。
  foreach ($v in $script:BwTriadVague) {
    if ($t.IndexOf($v, [StringComparison]::Ordinal) -ge 0) { return $false }
  }
  foreach ($s in $script:BwTriadSubjects) {
    if ($t.IndexOf($s, [StringComparison]::Ordinal) -ge 0) { return $true }
  }
  $di = $t.LastIndexOf('的')
  if ($di -ge 0 -and ($t.Length - $di - 1) -ge 2) { return $true }
  return $false
}
# 2026-11-08 防复发：机翻会把页面里的专有地名当普通名词意译，导致「国家+地理」不准。
# Long Island City→「岛城」、Worms→「蠕虫」、Vänern→「维能湖」、Minato City→「美娜多市」。
# 用户定死「国家和地理必须准确、全部以页面内容为准」：只有页面原文确实写着这个专名、
# 译文里也确实出现对应意译错词时才还原成规范中文；绝不猜地名、绝不替换别的词。
# 「长岛岛城」先整体替换，避免逐词替换叠成「长岛长岛市」。
function Repair-BwGeoMistranslation([string]$zh, [string]$srcText) {
  if (-not $zh -or -not $srcText) { return $zh }
  $pairs = @(
    @{ en = '(?i)Long\s+Island\s+City'; bad = '长岛岛城'; good = '长岛市' },
    @{ en = '(?i)Long\s+Island\s+City'; bad = '岛城';     good = '长岛市' },
    @{ en = '(?i)\bWorms\b';           bad = '蠕虫';     good = '沃尔姆斯' },
    @{ en = '(?i)V.nern';              bad = '维能湖';   good = '维纳恩湖' },
    @{ en = '(?i)Minato\s+City';       bad = '美娜多市'; good = '港区' },
    # 2026-11-08 用户「表述要准确」：机翻把专名译成另一套音译时，按词典人工核过的写法还原。
    @{ en = '(?i)Bryant';             bad = '布莱恩特'; good = '布赖恩特' },
    @{ en = '(?i)San\s+Francisco';    bad = '旧金山弗朗西斯科'; good = '旧金山' },
    @{ en = '(?i)Presidio';           bad = '的普雷西迪奥'; good = '要塞' }
  )
  foreach ($p in $pairs) {
    if (($srcText -match $p.en) -and ($zh.IndexOf($p.bad, [StringComparison]::Ordinal) -ge 0)) {
      $zh = $zh.Replace($p.bad, $p.good)
    }
  }
  return $zh
}
# 2026-11-08 用户「明明页面里有内容非要杜撰名字」:
# 机翻常把页面专名原样留下(Kiirunavaara / Luossavaara), 旧闸一见拉丁字母就把整句译文清空,
# 页面说明因此全丢, 只剩原题的「瑞典九月」。这里把译文里残留的专名逐个音译,
# 但只处理「这张图自己页面上确实出现过」的词, 一个字都不凭空造。
function Convert-BwPageProperNames([string]$zh, [string]$pageText) {
  $t = [string]$zh
  if (-not $t) { return '' }
  $ms = @([regex]::Matches($t, '[A-Za-z][A-Za-z0-9''\-]{2,}') | Sort-Object { $_.Length } -Descending)
  $done = @{}
  foreach ($m in $ms) {
    $w = $m.Value
    $k = $w.ToLowerInvariant()
    if ($done.ContainsKey($k)) { continue }
    $done[$k] = $true
    if ($pageText.IndexOf($w, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
    $z = ''
    try { $z = [string](Get-BwZhText $w) } catch {}
    $z = [regex]::Replace($z, '[^\u4e00-\u9fa5]', '')
    if ($z.Length -lt 2 -or $z.Length -gt 12) { continue }
    $t = $t.Replace($w, $z)
  }
  return $t
}
function Get-BwPageCaption([string]$origname, [string]$desc, [string]$cats) {
  $inputText = Get-BwCaptionInput $origname $desc $cats
  # 国家先翻：译文选优时要用它认「国家开头」的语序，也要核对译文有没有把国家丢掉。
  $countryZh = ''
  if ($inputText.country) { $countryZh = Get-BwZhText $inputText.country }
  # 2026-11-12 防闸门误杀: 机翻把规范国名直译成另一套说法(United Kingdom->联合王国、
  # United States->美利坚合众国), 与 geo 表/三要素表的「英国/美国」对不上, 4473 行
  # 「译文里找不到 countryZh 就清空」会把本来写对了国家的译句误杀。统一成项目规范国名。
  if ($inputText.country) {
    $canon = @{
      'United Kingdom'='英国'; 'United States'='美国'; 'United Arab Emirates'='阿联酋';
      'Czech Republic'='捷克'; 'South Korea'='韩国'; 'North Korea'='朝鲜';
      'Russia'='俄罗斯'; 'Vietnam'='越南'; 'Laos'='老挝'; 'Syria'='叙利亚';
      'Tanzania'='坦桑尼亚'; 'Bolivia'='玻利维亚'; 'Venezuela'='委内瑞拉'
    }
    if ($canon.ContainsKey($inputText.country)) { $countryZh = [string]$canon[$inputText.country] }
  }
  $zh = Get-BwZhText $inputText.text $countryZh
  # 页面专名被机翻意译掉时还原（岛城→长岛市 等），先修再过闸门，保证地理准确。
  $zh = Repair-BwGeoMistranslation $zh (($inputText.text) + ' ' + $origname + ' ' + $desc + ' ' + $cats)
  # 页面专名音译后再过闸, 否则整句页面说明会被「含拉丁字母」误杀。
  $zh = Convert-BwPageProperNames $zh (($inputText.text) + ' ' + $origname + ' ' + $desc + ' ' + $cats)
  $name = Format-BwZhName $zh
  # 国家单独核对：译文漏掉国家时不把这个译名当成功；不拿词典猜地点来补。
  if ($inputText.country -and (-not $countryZh -or $name.IndexOf($countryZh, [StringComparison]::Ordinal) -lt 0)) { $name = '' }
  if ($name -match '[A-Za-z<>\\]|…' -or (Get-BwZhRatio $name) -lt 0.6) { $name = '' }
  if ($name -and -not (Test-BwZhNameBody $name $countryZh)) { $name = '' }
  # 2026-11-06 用户「两个新图源的图片，带国家地理元素」：名字里必须有国家，且要「国家开头」。
  # 机翻常把国家甩到逗号后（"荃湾…之夜，中国"），三要素要求国家在最前；这里先把国家挪到最前
  # （Repair-BwNameHead 只挪一次、不重排、不臆造），再去过通顺闸门。这道必须在 Test-BwZhNameFluent
  # 之前，否则国家在尾部时会被通顺闸门直接作废、白白丢掉一条可用的页面派生名。
  # 国家能来自页面明写的，也能来自离线地名表（美国·纽约）。挪不出合规开头的译名直接作废，
  # 交给词典线兜底，绝不硬凑半句地名。
  if ($name) {
    $geoZh = ''
    try { $geoZh = Get-BwGeoLabel ((([string]$origname) + ' ' + ([string]$desc) + ' ' + ([string]$cats))) } catch {}
    $need = $countryZh
    if (-not $need) { $need = Get-BwGeoCountry $geoZh }
    if ($need) {
      $geoForFix = if ($geoZh) { $geoZh } else { $need }
      $fx = Repair-BwNameHead $name $geoForFix
      if ($fx -and $fx.StartsWith($need, [StringComparison]::Ordinal) -and (Test-BwZhNameFluent $fx $need @())) {
        $name = $fx
      } elseif ($name.IndexOf($need, [StringComparison]::Ordinal) -ge 0) {
        $name = ''
      }
    }
  }
  if ($name -and -not (Test-BwZhNameFluent $name $countryZh $inputText.places)) { $name = '' }
  # 三要素终检（2026-11-07）：译文线要先过「国家 + 地理 + 主题」才采用；不过再交给词典整句兜底。
  # 用户定死「命名全部以页面内容为准」——译文已是页面描述，能过终检就优先用，不轻易被词典覆盖。
  $geoAll = ''
  try { $geoAll = Get-BwGeoLabel ((([string]$origname) + ' ' + ([string]$desc) + ' ' + ([string]$cats))) } catch {}
  if ($name -and -not (Test-BwNameTriad $name $countryZh $geoAll)) {
    # 译文没过终检：多半是机翻把地名译错（Goðafoss→戈阿福斯岛、Minato City→美娜多市）。
    # 仅当作品名里本来写着这条地名、而译文跟词典三个字都对不上时，才改用词典整句（人工核过的写法）；
    # 地名只出现在介绍里（作品名没写）时不动译文，免得把页面原名的整句描述换成笼统的词典句。
    $allText = (([string]$desc) + ' ' + [string]$origname)
    $labAll = Get-BwGeoLabel $allText
    $labTtl = Get-BwGeoLabel ([string]$origname)
    if ($labAll -and $labTtl -and ($labTtl -eq $labAll)) {
      $tail = (@($labAll -split '·') | Where-Object { $_ })[-1]
      # 尾缀是通名(山脉/峡谷/港…)时，重合的三个字往往是通名而不是专名：先把通名摘掉，只比专名那一截。
      $core = [regex]::Replace([string]$tail, '(山脉|峡谷|峡湾|高原|沙漠|群岛|河谷|海滩|港口|城市)$', '')
      if ($core.Length -lt 3) { $core = [string]$tail }
      if ($tail -and $tail.Length -ge 3 -and (Get-BwZhCommonRun $name ([string]$core)) -lt 3) {
        $alt = ''
        try { $alt = Get-BwSubjectName $allText 'urban' } catch {}
        # 词典整句也必须过三要素终检才采用，否则宁可退回空名，交给页面介绍/地理表那条线重算。
        if ($alt -and $alt -notmatch '[A-Za-z<>\\]|…' -and (Get-BwZhRatio $alt) -ge 0.6 -and
            (Test-BwZhNameBody $alt $countryZh) -and (Test-BwNameTriad $alt $countryZh $geoAll)) { $name = $alt }
      }
    }
  }
  # 介绍只收「基本是中文」的那份：夹一串外文标签的长句宁可空着，也不糊在界面上。
  $detailZh = ''
  if ($inputText.detail) {
    if ($inputText.text -eq $inputText.detail) { $detailZh = $zh }
    else { $detailZh = Get-BwZhText $inputText.detail $countryZh }
    $detailZh = Repair-BwGeoMistranslation $detailZh (($inputText.detail) + ' ' + $origname + ' ' + $desc + ' ' + $cats)
    $detailZh = Convert-BwPageProperNames $detailZh (($inputText.detail) + ' ' + $origname + ' ' + $desc + ' ' + $cats)
    if ($detailZh -match '[A-Za-z<>\\]|…' -or (Get-BwZhRatio $detailZh) -lt 0.6 -or
        -not (Test-BwZhNameBody $detailZh $countryZh)) { $detailZh = '' }
  }
  # 终检兜底：仍不过三要素就退回空名，绝不硬凑半句地名落盘。
  if ($name -and -not (Test-BwNameTriad $name $countryZh $geoAll)) { $name = '' }
  # 相机品牌是页面内容（Category: Taken with …）的一部分，用户要求写明：从分类里取机型，
  # 译中文后并入描述；页面标了却没写出，正是被点名的问题之一。
  $cam = ''
  if ($cats) {
    foreach ($c in @([string]$cats -split '/')) {
      $c = $c.Trim()
      if ($c -match '(?i)^Taken with\s+(.+?)\s+in\s') { $cam = $Matches[1].Trim(); break }
      if ($c -match '(?i)^Photograph taken with\s+(.+?)$') { $cam = $Matches[1].Trim(); break }
    }
  }
  if ($cam) {
    # 用户点名：页面标了相机品牌就一定要写出。型号常带拉丁字母（Poco X3 Pro / EOS R5），
    # 整句判拉丁会把整句废掉；首词即品牌，单独译出、是纯中文就写「（小米 拍摄）」，型号丢卒保车。
    $brand = ($cam -split '\s+')[0]
    $brandZh = Get-BwZhText $brand
    $camZh = Get-BwZhText $cam
    $camStr = ''
    if ($camZh -and $camZh -notmatch '[A-Za-z<>\\]|…' -and (Get-BwZhRatio $camZh) -ge 0.6) { $camStr = $camZh }
    elseif ($brandZh -and $brandZh -notmatch '[A-Za-z<>\\]|…' -and (Get-BwZhRatio $brandZh) -ge 0.6) { $camStr = $brandZh }
    if ($camStr) {
      if ($detailZh) { $detailZh = ($detailZh + '（' + $camStr + ' 拍摄）') }
      else { $detailZh = ($camStr + ' 拍摄') }
    }
  }
  return @{ zhname = $name; zhdesc = $detailZh; caption_version = '2' }
}
# 2026-11-08 一句话规则: 池子里的图片名字只能是中文。
# 页面是外文的, 就忠实译成中文; 译不出中文就返回空, 由调用方判为不入池。
# 绝不把拉丁原题塞进文件名, 也不为凑名字去编词。原名始终完整保存在图片出处里。
function Get-BwLiteralPageName([string]$origname, [string]$desc, [string]$cats) {
  $all = ([string]$origname) + ' ' + ([string]$desc) + ' ' + ([string]$cats)
  # 唯一真源是这张图自己的页面说明(desc/字幕); 原题只在页面完全没有说明时才用。
  # 原题常是「专名 + 年月 + 编目号」, 只翻它会得到「瑞典九月」这种把全页信息丢光的空壳名。
  $src = ([string]$desc).Trim()
  if (-not $src -or $src.Length -lt 12 -or $src -match '(?i)add a one-line|no description|^description$') {
    $src = ([string]$origname).Trim()
  }
  $src = [regex]::Replace($src, '<[^>]+>', ' ')
  $src = [regex]::Replace($src, '(?i)\([^)]*(?:geograph|\d{5,})[^)]*\)', ' ')
  $mm = [regex]::Match($src, '^(.{10,200}?[。\.!?！？])')
  if ($mm.Success) { $src = $mm.Groups[1].Value }
  if ($src.Length -gt 200) { $src = $src.Substring(0, 200) }
  $src = ([regex]::Replace($src, '\s+', ' ')).Trim()
  if (-not $src) { return '' }
  $zh = ''
  try { $zh = [string](Get-BwZhText $src) } catch {}
  if (-not $zh) { return '' }
  $zh = Convert-BwPageProperNames $zh $all
  # 先删带数字的完整日期从句, 再删孤立数字; 否则只剩「年月日」「年月至年」骨架。
  $zh = [regex]::Replace($zh, '于?\s*\d{1,4}\s*年\s*\d{1,2}\s*月(?:\s*\d{1,2}\s*日?)?(?:\s*(?:至|到|-|~)\s*\d{1,4}\s*年\s*\d{1,2}\s*月)?', '')
  $zh = [regex]::Replace($zh, '\b(?:19|20)\d{2}\b', '')
  $zh = [regex]::Replace($zh, '\b\d{1,6}\b', '')
  $zh = [regex]::Replace($zh, '由于\s*年\s*月(?:\s*日)?\s*(?:拍摄|摄)?', '')
  $zh = [regex]::Replace($zh, '年\s*月\s*至\s*年', '')
  $zh = [regex]::Replace($zh, '年\s*月(?:\s*日)?\s*(?:拍摄|摄)?', '')
  # 机翻模板套话不是页面描述的画面内容, 不进名字。
  $zh = [regex]::Replace($zh, '^(这张照片|本照片|该图像|此图像|照片)(是|为)?(在|于)?', '')
  $keep = [regex]::Replace($zh, '[^\u4e00-\u9fa5]', '')
  if ($keep.Length -lt 4) { return '' }
  $country = ''
  try { $country = [string](Get-BwGeoCountry (Get-BwGeoLabel $all)) } catch {}
  if (-not $country) { return $keep }
  $suffix = $country
  if ($country.Length -gt 2 -and $country.StartsWith('中国', [StringComparison]::Ordinal)) { $suffix = $country.Substring(2) }
  $name = $keep
  if ($keep.StartsWith($country, [StringComparison]::Ordinal)) { $name = $keep }
  elseif ($keep.EndsWith($country, [StringComparison]::Ordinal) -and $keep.Length -gt $country.Length) {
    $name = $country + $keep.Substring(0, $keep.Length - $country.Length)
  }
  elseif ($suffix -and $keep.IndexOf($suffix, [StringComparison]::Ordinal) -ge 0) { $name = $keep }
  else { $name = $country + $keep }
  if ($name.Length -gt 48) { $name = $name.Substring(0, 48) }
  return $name
}
# ===== 2026-11-08 用户定死: 名字只许来自这张图自己的页面, 且必须「国家+地理+主题」 =====
# 唯一真源: origname / ImageDescription / 字幕 / Categories。搜索关键词、主题池、文艺词表、
# 色调词、GPS 反查、通用地理词典一律不得进名字。三要素不齐 -> 返回空, 由调用方译成中文名,
# 绝不编造、绝不把拉丁原题塞进池子。
# 关键教训: 不能让多个函数各译一遍再拼(同一个 Burgkhammer 会译出 布格/伯克/布尔克 三种),
# 必须以页面描述的译文($body)为唯一音译基准, 补国家/地理前先查重。
function New-BwPageTriadName([string]$origname, [string]$desc, [string]$cats, [string]$body, [string]$gps = '') {
  $all = ([string]$origname) + ' ' + ([string]$desc) + ' ' + ([string]$cats)
  $country = ''
  $geo = ''
  # 2026-11-12 用户「地理位置依靠页面里的坐标来判断」: 有GPS坐标时Nominatim反查优先,
  # 直接得到中文国家+具体地名, 不从描述文字硬抠。反查失败再退回文字词典。
  if ($gps) {
    try { $ng = [string](Get-BwNominatimReverse $gps) } catch { $ng = '' }
    if ($ng) {
      $country = Get-BwGeoCountry $ng
      $geo = Get-BwGeoCity $ng
    }
  }
  if (-not $country) {
    try { $country = [string](Get-BwGeoCountry (Get-BwGeoLabel $all)) } catch {}
  }
  if (-not $country) { return '' }
  $b = ([string]$body).Trim()
  # 相机品牌只属于 zhdesc, 不进名字
  $b = [regex]::Replace($b, '（[^）]*拍摄）', '')
  # 2026-11-12 用户「名字要通顺」: 去掉描述里的废话前缀, 不进名字
  # 例: "拍摄的洛杉矶动物园中的美洲豹" -> "洛杉矶动物园中的美洲豹"
  $b = [regex]::Replace($b, '^(拍摄的|拍摄于|拍摄|照片显示|照片中|这张照片|图像显示|图片显示|一张|这是一张|在.*?拍摄的)', '')
  $b = $b.TrimStart(' ', '，', ',', '的', '了')
  if ($b.StartsWith($country, [StringComparison]::Ordinal)) {
    $b = $b.Substring($country.Length).TrimStart(' ', '，', ',', '、')
  }
  if (-not $b) { return '' }
  # 地理: 坐标反查已有具体地名时直接用; 否则从页面分类里「Images of <Place>」提取。
  if (-not $geo) {
    foreach ($seg in @([string]$cats -split '/')) {
      $m = [regex]::Match($seg.Trim(), '(?i)^Images of ([A-Za-zÄÖÜäöüß .\-]+?)(?:\s+by\s+|$)')
      if (-not $m.Success) { continue }
      $zh = ''
      try { $zh = [string](Get-BwZhText $m.Groups[1].Value.Trim()) } catch {}
      $zh = [regex]::Replace($zh, '[^\u4e00-\u9fa5]', '')
      if ($zh.Length -ge 2 -and $b.IndexOf($zh, [StringComparison]::Ordinal) -lt 0) { $geo = $zh; break }
    }
  }
  $name = $country + $geo + $b
  $name = [regex]::Replace($name, '[，,]\s*[，,]', '，').Trim(' ', '，', ',', '、')
  # 三要素终检只用来判这个名字合不合格, 不合格就降级, 绝不用词典硬凑。
  if (-not (Test-BwNameTriad $name $country $geo)) { return '' }
  return $name
}
# 2026-11-08 一句话规则: 名字只能是中文, 不能夹任何拉丁字母; 译不出中文的图不进池子。
# 判据只有这一条, 不再叠三要素词表/打分/通顺闸 —— 那些会把「冰岛的瀑布」「香港庙街夜市」
# 这种能看懂的中文名也挡掉。名字是否忠实页面由上面的生成链负责, 这里只管能不能看懂。
# 2026-11-08 用户「逐张核定后入池」: 自动链只产候选名, 未经逐张核定一律不落盘。
# approved_names.tsv : <页面原题> TAB <核定中文名>  —— 人工按页面原文核定后写入
# pending_names.tsv  : 自动链遇到的候选(原题/候选名/描述/分类/来源页/器材), 供逐张核定
function Get-BwApprovedName([string]$origname) {
  $root = [string]$global:BWRoot
  if (-not $root) { return '' }
  $p = Join-Path $root 'approved_names.tsv'
  if (-not (Test-Path -LiteralPath $p)) { return '' }
  $enc = New-Object System.Text.UTF8Encoding($false)
  try {
    foreach ($ln in [System.IO.File]::ReadAllLines($p, $enc)) {
      if (-not $ln -or $ln.StartsWith('#')) { continue }
      $c = $ln -split "`t"
      if ($c.Count -ge 2 -and $c[0].Trim() -eq ([string]$origname).Trim()) { return $c[1].Trim() }
    }
  } catch {}
  return ''
}
# 名字版本号: approved_names.tsv 的改动时刻。面板四条显示路径都吃这份白名单,
# 前端拿它判断「名字改过了没」, 好把一次性加载的图库快照标成过期并重新拉取。
function Get-BwNameVersion {
  # 2026-11-12 用户「都变成我审核了 / 老毛病」真正闭环 bug:
  # 原来 nameVer 只看 approved_names.tsv 的 mtime。改 core.ps1 的命名逻辑(词典/闸门/派生)
  # 时核定表没动 -> nameVer 不变 -> 已打开的面板 12 秒探针认为「没变化」不重拉,
  # 一直挂缓存的旧名(如「安吉利斯港码头」), 只能靠关窗重开。这就是反复发作的
  # 「逻辑改了、后端对了、界面还是旧名」。把 core.ps1 指纹并入 nameVer 后,
  # 逻辑一变探针即感知 -> 前端 refresh -> 拿到新名, 形成闭环。多一个 Get-Item, 探针依旧很轻。
  $parts = @()
  try {
    $p = Join-Path ([string]$global:BWRoot) 'approved_names.tsv'
    if (Test-Path -LiteralPath $p) { $parts += [string]((Get-Item -LiteralPath $p).LastWriteTimeUtc.Ticks) }
  } catch {}
  try {
    $cp = Join-Path ([string]$global:BWRoot) 'core.ps1'
    if (Test-Path -LiteralPath $cp) { $parts += [string]((Get-Item -LiteralPath $cp).LastWriteTimeUtc.Ticks) }
  } catch {}
  if (-not $parts) { return '0' }
  return ($parts -join '|')
}
function Add-BwPendingName([string]$origname, [string]$cand, [string]$desc, [string]$cats, [string]$link, [string]$camera) {
  $root = [string]$global:BWRoot
  if (-not $root) { return }
  $p = Join-Path $root 'pending_names.tsv'
  $enc = New-Object System.Text.UTF8Encoding($false)
  $clean = @()
  foreach ($v in @($origname, $cand, $desc, $cats, $link, $camera)) {
    $clean += (([string]$v) -replace "[\t\r\n]", ' ')
  }
  $line = ($clean -join "`t")
  try {
    # 同一候选每轮补货都会遇到, 只记一次; 否则 pending 清单会被重复行撑爆。
    $exists = $false
    if (Test-Path -LiteralPath $p) {
      foreach ($ln in [System.IO.File]::ReadAllLines($p, $enc)) {
        if (-not $ln) { continue }
        if (($ln -split "`t")[0] -eq $clean[0]) { $exists = $true; break }
      }
    }
    if (-not $exists) { [System.IO.File]::AppendAllText($p, ($line + "`r`n"), $enc) }
  } catch {}
}
function Test-BwPoolChineseName([string]$name, [string]$origname, [string]$desc, [string]$cats, [ref]$FixedName, [string]$gps = '') {
  if (-not $name) { return $false }
  if ($name -match '[A-Za-z]') { return $false }
  $cn = ([regex]::Matches($name, '[\u4e00-\u9fa5]')).Count
  if ($cn -lt 2) { return $false }
  # 2026-11-12 用户「两个图源新进的图都要按规则执行」: 入库这道闸原来只查「有俩汉字、
  # 没英文字母」，比补名/显示层的三要素闸弱一大截 —— 翻译管线吐出「俄罗斯的火山熔岩」
  # 这种把具体地名吞掉的泛称也能落盘 (实测 commons149461873 / 69582937)。
  # 这里把入库闸接到同一条三要素规则上：名字必须国家开头 + 含具体地点 + 有画面主体。
  # 两道兜底：
  #   ① 页面地理能认出(国家·地点)但名字没带上时，先用 Repair-BwNameHead 补国家/地点再判；
  #   ② 页面压根认不出地理(词典无词、坐标也无词)：2026-11-12 用户「三要素怎么又守不住」
  #      实测根因就在这里——旧代码此时只查「有俩汉字、没英文字母」就无条件放行，
  #      「松山自行车赛」这种没国家、没具体地名、主体还机翻错的烂名因此落盘。
  #      现在改成：认不出地理也照过三要素终检(国家开头+具体地点+主体)，过不了就不落盘，
  #      交 pending_names.tsv 等人工核定；地理识别本身已用坐标表覆盖补强，不会误杀大批图。
  $geo = ''
  # 2026-11-12 用户「地理位置依靠页面里的坐标来判断」: 有GPS坐标时, Nominatim在线反查优先,
  # 不从英文描述文字里硬抠地名。反查失败再退回文字解析, 最后才用离线坐标表兜底。
  if ($gps) { try { $geo = [string](Get-BwNominatimReverse $gps) } catch {} }
  # 2026-12-18 用户「用页面 GPS 反查具体地名」: 有坐标时, 离线坐标表要排在英文文字解析之前 ——
  # 实测文字解析把新西兰基督城认成"德国"、把智利丘基卡马塔认成"美国犹他州", 错国家比只到国家更糟。
  if (-not $geo -and $gps) { try { $geo = [string](Get-BwGeoFromCoord $gps) } catch {} }
  if (-not $geo) { try { $geo = [string](Get-BwGeoLabel ((([string]$origname) + ' ' + ([string]$desc) + ' ' + ([string]$cats)))) } catch {} }
  $check = [string]$name
  if ($geo) {
    $country = ''
    try { $country = [string](Get-BwGeoCountry $geo) } catch {}
    if ($country -and (-not $check.StartsWith($country, [StringComparison]::Ordinal))) {
      try { $repaired = [string](Repair-BwNameHead $check $geo); if ($repaired.Length -ge $check.Length) { $check = $repaired } } catch {}
    }
    # 有地理，就按三要素硬判：国家开头 + 具体地点 + 主体，缺一不进池。
    $ok = [bool](Test-BwNameTriad $check '' $geo)
    if (-not $ok) {
      # 2026-11-29 用户「队列没有图片」实测根因: 坐标反查/离线表**只认到国家**、给不出城市时,
      # 「德国」后面就只能接主体(德国的广场/德国的教堂), 三要素里的"具体地点"根本无从可写,
      # 于是抓多少拒多少 —— 14:48 一轮连抓 5 张全被这套闸门挡在池外, 队列长期 0、库全看过就一直轮回老图。
      # 口径: geo 只有国家时降级按两要素判(国家开头 + 有画面主体), 有城市时仍走原三要素, 一个字不放松。
      $cityG = ''
      try { $cityG = [string](Get-BwGeoCity $geo) } catch { Log ('坐标反查城市失败, 降级按国家+主体判: ' + $_.Exception.Message) 'WARN' }
      if ((-not $cityG) -or ($cityG.Length -lt 2)) {
        $cOnly = [bool]($country -and $check.StartsWith($country, [StringComparison]::Ordinal))
        if ($cOnly) {
          $hasSubj = $false
          foreach ($s in $script:BwTriadSubjects) {
            if ($check.IndexOf($s, [StringComparison]::Ordinal) -ge 0) { $hasSubj = $true; break }
          }
          if (-not $hasSubj) {
            $di = $check.LastIndexOf('的')
            if ($di -ge 0 -and ($check.Length - $di - 1) -ge 2) { $hasSubj = $true }
          }
          if ($hasSubj) {
            $ok = $true
            # 自证: 让用户和日志一眼看出这名字只到国家级, 不是漏了地名
            Log ('命名闸门: 坐标只到国家(无城市), 按「国家+主体」放行 -> ' + $check)
          }
        }
      }
    }
    if (-not $ok) {
      # 2026-12-18 用户「用页面 GPS 反查具体地名」: 判不过就用 GPS 反查出的中文地名把名字补具体,
      # 再按同一套三要素复判。补出来仍不过才拒。标准一个字没降, 只是让名字有据可写。
      try {
        $fixed2 = Repair-BwNameWithGeo $check $geo
        if ($fixed2 -and (Test-BwNameTriad $fixed2 '' $geo)) {
          $check = $fixed2; $ok = $true
          Log ('命名按 GPS 地名补全: ' + $fixed2)
        }
      } catch {}
    }
    if ($ok -and $FixedName) { $FixedName.Value = $check }   # 把补过地名/国家的名字回传，落盘与判定同源
    return $ok
  }
  # 认不出地理：随拍关键词搜图经常遇到这种情况（Nominatim 国内不通、离线表覆盖不到小地方）。
  # 此时不强求"具体地名"，只要名字是通顺中文短句（>=4字、无英文字母）就放行；
  # 有国家开头更好，没有也不卡——随拍图本来就是"国家+主体"级别的命名。
  # 万象模式仍走完整三要素（有 GPS 坐标可反查）。
  $cnCount = ([regex]::Matches($check, '[\u4e00-\u9fa5]')).Count
  if ($cnCount -ge 4 -and $check -notmatch '[A-Za-z]') {
    $ok = $true
  } else {
    $ok = $false
  }
  if ($ok -and $FixedName) { $FixedName.Value = $check }
  return $ok
}
# 名称是完整中文短句，不按字符硬截；文件名和显示名均保留完整地名与数字。
function Format-BwZhName([string]$s) {
  if (-not $s) { return '' }
  $t = [string]$s
  # 翻译引擎偶尔吐出 ⟨z\<e:1\>⟩ 这类占位符/控制符，一律剔除，别让它进文件名
  $t = [regex]::Replace($t, '</?[a-z][^>]*>|\\<[^>]*\\>', '')
  $t = [regex]::Replace($t, '[\u0000-\u001f]', '')
  # 机翻常把「中文原名 + 其英文罗马化」（如 "大河道 Tai Ho Road"）当成两处各译一次，
  # 叠成「大河道大河道」「荃湾荃湾」这类。连续重复的 2~4 字中文片段塌缩成一份，名字才通顺；
  # 真实地名不会紧挨着自己重复，塌缩不会误伤合法命名。
  $t = [regex]::Replace($t, '([\u4e00-\u9fa5]{2,4})\1+', '$1')
  # 拍摄日界面已单独显示，名字里删掉「(于)YYYY年MM月」这类日期状语（页面描述常夹一句时间，
  # 留在名字里既冗余又挡通顺闸门）；删完顺手归一被挤出的多余逗号。
  $t = [regex]::Replace($t, '于?\s*\d{1,4}\s*年\s*\d{1,2}\s*月(?:\s*\d{1,2}\s*日?)?', '')
  $t = [regex]::Replace($t, '[，,]\s*[，,]', '，')
  $t = [regex]::Replace($t, '^[，,]\s*', '')
  $t = [regex]::Replace($t, '[，,]\s*$', '')
  # 拍摄时刻/时段（"清晨，""日落，"）不是地名的一部分，挪国家到开头后更不能让它吊在前面；
  # 只在句首、后接逗号/顿号时剥掉，避免误伤「日出中的山峰」这类以主体开头的名字。
  $t = [regex]::Replace($t, '^(清晨|早晨|早上|上午|中午|下午|傍晚|夜晚|夜里|深夜|凌晨|日出|日落|正午|黄昏|子夜|拂晓|黎明|破晓)[，,、]?\s*', '')
  $t = [regex]::Replace($t, '[（(][^）)]*[）)]', {
    param($m)
    $in = $m.Value.Substring(1, $m.Value.Length - 2)
    # 括号里只是拍摄时间（"（2015年12月）"、"(December 2015)"）的删掉：
    # 文件名和界面都单独显示拍摄日，名字里不该再占一段。
    if ($in -match '^[\s\d年月日.\-/]*(?:Jan\w*|Feb\w*|Mar\w*|Apr\w*|May|Jun\w*|Jul\w*|Aug\w*|Sep\w*|Oct\w*|Nov\w*|Dec\w*)?[\s\d年月日.\-/]*$') { return '' }
    if ($m.Value -match '[\u4e00-\u9fa5]') { return $m.Value }
    return ''
  })
  $t = [regex]::Replace($t, '[。．\.]+$', '')
  $t = [regex]::Replace($t, '\s+', ' ')
  $t = $t.Trim(' ', '，', ',', '、', '；', ';', '：', ':')
  # 2026-11-06 用户「图片名字……通顺」：页面介绍常以拍摄时间开头，机翻照抄成
  # 「2019年4月，加拿大不列颠哥伦比亚省罗布森山谷的山景」。拍摄日在署名行已经写着，
  # 名字开头这段日期状语去掉；剩下的必须还是个成句的名字（>=4 个汉字）才动。
  $m = [regex]::Match($t, '^\d{4}\s*[-/年.]\s*\d{1,2}\s*[-/月.]?(?:\s*\d{1,2}\s*日?)?\s*(?:到|至|~|-)?\s*(?:\d{1,2}\s*月)?\s*[，,、]?\s*')
  if ($m.Success) {
    $rest = $t.Substring($m.Length).Trim(' ', '，', ',', '、', '；', ';', '：', ':')
    if ($rest -and (([regex]::Matches($rest, '[\u4e00-\u9fa5]')).Count -ge 4)) { $t = $rest }
  }
  # 只调整可确定主语与地点的动作句，其余译文保留原句，不靠删标点拼词。
  $t = [regex]::Replace($t, '^(?:一只)([^，。]+?)在([^，。]+?)(鸣叫|歌唱|栖息|飞翔|游泳|行走)$', '$2$3的$1')
  # 太长的译文留作介绍，绝不产生半个地名/半句话的标题。
  if ($t.Length -gt 48) { return '' }
  return $t
}
# 2026-11-12 用户「没有地名，就参考坐标分析国家地理名称」：
# 页面文字/离线词典都认不出地名时，用图片自己的 GPS 坐标离线反查国家（+主要城市）。
# 纯本地、零联网、零积分，内置精简经纬度表。原则：宁可漏、不可错——
# 只有坐标明确落入某国核心范围才返回；边界/小国/认不出返回空串，交 approved_names.tsv 兜底。
# 输入 gps 形如 "≈13.817°N, 100.56°E" 或 "33.37°N, 75.52°E"；输出 "国家" 或 "国家·城市"。
function Get-BwGeoFromCoord([string]$gps) {
  if (-not $gps) { return '' }
  $mLat = [regex]::Match([string]$gps, '(-?\d+(?:\.\d+)?)\s*°\s*([NS])')
  $mLon = [regex]::Match([string]$gps, '(-?\d+(?:\.\d+)?)\s*°\s*([EW])')
  if (-not ($mLat.Success -and $mLon.Success)) { return '' }
  $lat = [double]$mLat.Groups[1].Value
  # 2026-12-18: 只在数值为正时才按方向取反。原来无条件取反, 遇到 "-43.5°S" 这种双负写法
  # 会翻成北纬 43.5(奥克兰以北海面), 反查必然空 -> 掉到英文文字猜地名(基督城被判成德国)。
  if ($mLat.Groups[2].Value -eq 'S' -and $lat -gt 0) { $lat = -$lat }
  elseif ($mLat.Groups[2].Value -eq 'N' -and $lat -lt 0) { $lat = -$lat }
  $lon = [double]$mLon.Groups[1].Value
  if ($mLon.Groups[2].Value -eq 'W' -and $lon -gt 0) { $lon = -$lon }
  elseif ($mLon.Groups[2].Value -eq 'E' -and $lon -lt 0) { $lon = -$lon }
  if ([math]::Abs($lat) -gt 90 -or [math]::Abs($lon) -gt 180) { return '' }
  # 主要城市代表点：坐标在半径内返回「国家·城市」。半径按城市尺度给，宁小勿大。
  # (lat, lon, 半径度, "国家·城市")
  $cities = @(
    @(13.756, 100.502, 0.35, '泰国·曼谷'),
    @(33.684, 73.047, 0.45, '巴基斯坦·伊斯兰堡'),
    @(34.020, 71.580, 0.45, '巴基斯坦·白沙瓦'),
    @(32.627, 74.874, 0.35, '巴基斯坦·卡图亚'),
    @(40.713, -73.996, 0.30, '美国·纽约'),
    @(40.760, -73.979, 0.30, '美国·纽约'),
    @(47.606, -122.332, 0.30, '美国·西雅图'),
    @(51.507, -0.128, 0.30, '英国·伦敦'),
    @(52.520, 13.405, 0.30, '德国·柏林'),
    @(48.857, 2.352, 0.30, '法国·巴黎'),
    @(41.903, 12.496, 0.30, '意大利·罗马'),
    @(35.690, 51.389, 0.35, '伊朗·德黑兰'),
    @(29.592, 52.583, 0.35, '伊朗·设拉子'),
    @(49.283, -122.935, 0.30, '加拿大·温哥华'),
    @(43.653, -79.384, 0.30, '加拿大·多伦多'),
    @(53.350, -6.260, 0.25, '爱尔兰·都柏林'),
    # 2026-11-12 用户「三要素守不住」实测: 松山竞轮场(33.8088N,132.7415E)在日本四国岛,
    # 落在旧日本矩形(34~38N,135~140E)外、城市表也无日本点, 两路全空 -> 闸门退回弱兜底放行
    # 「松山自行车赛」。补日本主要城市代表点(半径保守, 认不出不写错), 覆盖四国/九州/本州。
    @(33.839, 132.766, 0.28, '日本·松山'),
    @(33.590, 130.401, 0.28, '日本·福冈'),
    @(34.385, 132.455, 0.28, '日本·广岛'),
    @(34.693, 135.502, 0.30, '日本·大阪'),
    @(35.011, 135.768, 0.30, '日本·京都'),
    @(35.181, 136.907, 0.30, '日本·名古屋'),
    @(35.676, 139.650, 0.35, '日本·东京'),
    @(43.062, 141.354, 0.35, '日本·札幌'),
    @(26.212, 127.681, 0.25, '日本·冲绳那霸')
  )
  foreach ($c in $cities) {
    $d = [math]::Sqrt([math]::Pow($lat - [double]$c[0], 2) + [math]::Pow(($lon - [double]$c[1]) * [math]::Cos($lat * [math]::PI / 180), 2))
    if ($d -le [double]$c[2]) { return [string]$c[3] }
  }
  # 国家级核心范围：保守矩形（minLat,maxLat,minLon,maxLon,国家）。
  # 2026-11-12 实测教训：粗矩形会把邻国误判成另一国（黑山→意大利、老挝→泰国、
  # 爱尔兰→英国、加拿大→美国），写错国家比认不出更糟。故只保留「腹地矩形」——
  # 各国经纬度核心区、与邻国不重叠的部分；边界/小国/跨洲地带一律不收，宁可认不出。
  # 只在「页面文字 + 离线词典 + 核定表」都没有国家时才会走到这里，不会覆盖已正确的图。
  $countries = @(
    @(22, 32, 68, 88, '印度'),          # 印度北部腹地（避开与巴基斯坦/尼泊尔交界）
    @(30, 40, 48, 60, '伊朗'),          # 伊朗腹地
    @(48, 54, 7, 14, '德国'),           # 德国中西部腹地
    @(47, 53, 2, 8, '法国'),            # 法国北部腹地
    @(51, 55, -3, 1, '英国'),           # 英格兰腹地（避开爱尔兰/苏格兰）
    @(37, 43, -6, 2, '西班牙'),         # 西班牙腹地
    @(40, 45.4, 10, 18, '意大利'),      # 意大利本土腹地（北界收到45.4，避开克罗地亚/斯洛文尼亚）
    @(37, 42, 21, 27, '希腊'),          # 希腊本土腹地
    @(9, 35, 45, 57, '沙特阿拉伯'),
    @(9, 20, 99, 105, '泰国'),          # 泰国中南部腹地（避开老挝/缅甸）
    # 2026-11-12 日本补四国/九州: 旧矩形(34~38N,135~140E)只覆盖本州东部, 四国岛松山
    # (33.8N,132.7E)整块漏掉。按经度分三段保守覆盖, 与韩国(36~39N,127~129E)不重叠。
    @(34, 38, 135, 141, '日本'),        # 本州东中部腹地
    @(33, 35.5, 132, 135, '日本'),      # 四国岛腹地（松山/高知/德岛/香川）
    @(31.5, 34, 130, 132, '日本'),      # 九州腹地（福冈/熊本/鹿儿岛）
    @(33, 36, 130, 132, '日本'),        # 本州西部（广岛/冈山/山口）
    @(36, 39, 127, 129, '韩国'),
    @(-35, -12, 116, 145, '澳大利亚'),
    # 2026-11-12 实测: 巴西粗矩形把玻利维亚 El Torno(17.86S,63.51W)误判成巴西,
    # 而页面原题写 Bolivia、显示名也是「玻利维亚的峡谷航拍」。南美各国边界犬牙交错,
    # 矩形无法安全区分, 删掉南美矩形——认不出交核定表, 绝不错写国家。
    @(19, 32, -103, -87, '墨西哥'),
    @(52, 60, 20, 30, '白俄罗斯')
  )
  foreach ($n in $countries) {
    if ($lat -ge [double]$n[0] -and $lat -le [double]$n[1] -and $lon -ge [double]$n[2] -and $lon -le [double]$n[3]) {
      return [string]$n[4]
    }
  }
  return ''
}
# 2026-11-12 用户「图片的地理位置依靠页面里的坐标来判断」: 接 OpenStreetMap Nominatim
# 在线反查。坐标直接得到中文国家+具体地名(城市/公园/湖/山), 不从描述文字硬抠。
# 免费无密钥, 限速1次/秒(与Commons 1.5s间隔兼容), 结果缓存到本地JSON不重复请求。
# 返回格式与 Get-BwGeoFromCoord 一致: "国家" 或 "国家·具体地名"。
# 2026-12-18 用户「用页面 GPS 反查具体地名」: Nominatim 的 accept-language=zh 会把简体+繁体
# 两份一起返回, 实测缓存里出现 "荷兰 / 荷蘭·Joure"、"英国;英國·Argyllshire" 这种值 ——
# 名字里带斜杠, 三要素闸门按国名开头一比就永远对不上, 图全被挡在池外。
# 这里把一坨并列写法收敛成「国家·地点」两段纯中文, 读缓存和写缓存两边都过一遍。
function Format-BwGeoName([string]$v) {
  if (-not $v) { return '' }
  # 繁体字一级简表(只收会出现在国名/常见地名里的字), 检测与替换共用一份。
  # 2026-12-18: accept-language=zh 会直接回繁体(实测 Mallnitz -> "奧地利"、基督城 -> "紐西蘭/新西兰"),
  # 名字必须跟库里的简体国名对得上, 否则三要素闸门按「奥地利」开头一比就不过。只做字级替换。
  $trad = @{ '奧'='奥'; '國'='国'; '蘭'='兰'; '爾'='尔'; '馬'='马'; '維'='维'; '亞'='亚'; '時'='时';
    '島'='岛'; '灣'='湾'; '鎮'='镇'; '縣'='县'; '區'='区'; '臺'='台'; '義'='义'; '納'='纳';
    '羅'='罗'; '門'='门'; '開'='开'; '東'='东'; '豐'='丰'; '陽'='阳'; '陰'='阴'; '聖'='圣';
    '節'='节'; '點'='点'; '約'='约'; '紅'='红'; '黃'='黄'; '倫'='伦'; '頓'='顿'; '蘇'='苏';
    '薩'='萨'; '萊'='莱'; '麥'='麦'; '魯'='鲁'; '賓'='宾'; '濟'='济'; '內'='内'; '兩'='两';
    '韓'='韩'; '華'='华'; '廣'='广'; '寧'='宁'; '紐'='纽'; '鄉'='乡'; '莊'='庄'; '澤'='泽';
    '壩'='坝'; '灘'='滩'; '嶺'='岭'; '巖'='岩'; '澗'='涧'; '溝'='沟'; '橋'='桥'; '樹'='树';
    '慶'='庆'; '興'='兴'; '樂'='乐'; '龍'='龙'; '鳳'='凤'; '鷹'='鹰'; '鶴'='鹤'; '龜'='龟';
    '鐵'='铁'; '銀'='银'; '銅'='铜'; '鋼'='钢'; '舊'='旧'; '萬'='万'; '億'='亿'; '壽'='寿';
    '寶'='宝'; '崗'='岗'; '廟'='庙'; '觀'='观'; '廳'='厅'; '園'='园'; '圓'='圆'; '圖'='图';
    '團'='团'; '廠'='厂'; '張'='张'; '強'='强'; '氣'='气'; '漢'='汉'; '滿'='满'; '漁'='渔';
    '潔'='洁'; '濃'='浓'; '無'='无'; '煙'='烟'; '熱'='热'; '燈'='灯'; '爭'='争'; '牆'='墙';
    '獎'='奖'; '獸'='兽'; '畫'='画'; '異'='异'; '當'='当'; '監'='监'; '盤'='盘'; '盧'='卢';
    '眾'='众'; '稅'='税'; '穩'='稳'; '窮'='穷'; '競'='竞'; '筆'='笔'; '築'='筑'; '簡'='简';
    '織'='织'; '繼'='继'; '續'='续'; '網'='网'; '聲'='声'; '聽'='听'; '肅'='肃'; '腦'='脑';
    '臉'='脸'; '臨'='临'; '艙'='舱'; '藝'='艺'; '藥'='药'; '處'='处'; '號'='号'; '蟲'='虫';
    '衛'='卫'; '裝'='装'; '規'='规'; '視'='视'; '親'='亲'; '覺'='觉'; '計'='计'; '訂'='订';
    '認'='认'; '讓'='让'; '議'='议'; '護'='护'; '變'='变'; '豬'='猪'; '貓'='猫'; '貝'='贝';
    '負'='负'; '財'='财'; '貨'='货'; '質'='质'; '購'='购'; '費'='费'; '資'='资'; '賞'='赏';
    '賴'='赖'; '贊'='赞'; '車'='车'; '軍'='军'; '軟'='软'; '較'='较'; '載'='载'; '輪'='轮';
    '輸'='输'; '轉'='转'; '辦'='办'; '農'='农'; '邊'='边'; '郵'='邮'; '醫'='医'; '針'='针';
    '鈴'='铃'; '鉛'='铅'; '錄'='录'; '錢'='钱'; '錦'='锦'; '鍵'='键'; '鐘'='钟'; '長'='长';
    '閃'='闪'; '閉'='闭'; '閱'='阅'; '關'='关'; '陣'='阵'; '階'='阶'; '陸'='陆'; '隊'='队';
    '隨'='随'; '險'='险'; '隱'='隐'; '雙'='双'; '雜'='杂'; '雞'='鸡'; '離'='离'; '難'='难';
    '雲'='云'; '電'='电'; '霧'='雾'; '靈'='灵'; '頁'='页'; '項'='项'; '順'='顺'; '須'='须';
    '預'='预'; '領'='领'; '頭'='头'; '頻'='频'; '顆'='颗'; '題'='题'; '類'='类'; '顯'='显';
    '風'='风'; '飛'='飞'; '飯'='饭'; '飲'='饮'; '館'='馆'; '駕'='驾'; '駐'='驻'; '騎'='骑';
    '驗'='验'; '驚'='惊'; '體'='体'; '魚'='鱼'; '鳥'='鸟'; '鳴'='鸣'; '麗'='丽'; '黨'='党';
    '齊'='齐'; '齒'='齿'
  }
  $tradPat = '[' + ([string]::Join('', @($trad.Keys | ForEach-Object { [string]$_ }))) + ']'
  $out = @()
  foreach ($p in @(([string]$v) -split '·')) {
    $s = ([string]$p).Trim()
    if (-not $s) { continue }
    $sub = @((($s -split '\s*[/;；|]\s*') | ForEach-Object { ([string]$_).Trim() }) | Where-Object { $_ })
    if ($sub.Count -gt 1) {
      # "紐西蘭/新西兰" 这种简繁并列: 优先取不含繁体字的段, 没有简体段才退回第一段
      $pick = [string]$sub[0]
      foreach ($x in $sub) { if ([string]$x -notmatch $tradPat) { $pick = [string]$x; break } }
      $s = $pick
    }
    $s = $s.Trim(' ', '，', ',', '、')
    if ($s) { $out += $s }
    if ($out.Count -ge 2) { break }
  }
  $s = (@($out) -join '·')
  foreach ($k2 in @($trad.Keys)) { $s = $s.Replace([string]$k2, [string]$trad[$k2]) }
  return $s
}
# 国家码 -> 中文: Nominatim 在某些点上只回 country_code、不回 country(实测新西兰基督城那一点
# 直接给空), 旧代码于是 return '' -> 落到英文描述文字猜地名, 把新西兰认成德国。
$script:BwCcZh = @{
  'nz'='新西兰'; 'au'='澳大利亚'; 'us'='美国'; 'ca'='加拿大'; 'gb'='英国'; 'ie'='爱尔兰';
  'fr'='法国'; 'de'='德国'; 'at'='奥地利'; 'ch'='瑞士'; 'it'='意大利'; 'es'='西班牙';
  'pt'='葡萄牙'; 'nl'='荷兰'; 'be'='比利时'; 'dk'='丹麦'; 'se'='瑞典'; 'no'='挪威';
  'fi'='芬兰'; 'is'='冰岛'; 'pl'='波兰'; 'cz'='捷克'; 'sk'='斯洛伐克'; 'hu'='匈牙利';
  'ro'='罗马尼亚'; 'bg'='保加利亚'; 'gr'='希腊'; 'hr'='克罗地亚'; 'si'='斯洛文尼亚';
  'rs'='塞尔维亚'; 'ua'='乌克兰'; 'ru'='俄罗斯'; 'tr'='土耳其'; 'ma'='摩洛哥';
  'eg'='埃及'; 'za'='南非'; 'ke'='肯尼亚'; 'tz'='坦桑尼亚'; 'et'='埃塞俄比亚';
  'cn'='中国'; 'jp'='日本'; 'kr'='韩国'; 'in'='印度'; 'np'='尼泊尔'; 'bt'='不丹';
  'lk'='斯里兰卡'; 'th'='泰国'; 'vn'='越南'; 'la'='老挝'; 'kh'='柬埔寨'; 'mm'='缅甸';
  'my'='马来西亚'; 'id'='印度尼西亚'; 'ph'='菲律宾'; 'sg'='新加坡'; 'mv'='马尔代夫';
  'br'='巴西'; 'ar'='阿根廷'; 'cl'='智利'; 'pe'='秘鲁'; 'bo'='玻利维亚'; 'ec'='厄瓜多尔';
  'co'='哥伦比亚'; 've'='委内瑞拉'; 'mx'='墨西哥'; 'cr'='哥斯达黎加'; 'pa'='巴拿马';
  'cu'='古巴'; 'gt'='危地马拉'; 'uy'='乌拉圭'; 'py'='巴拉圭'
}
function Get-BwNominatimReverse([string]$gps) {
  if (-not $gps) { return '' }
  $mLat = [regex]::Match([string]$gps, '(-?\d+(?:\.\d+)?)\s*°\s*([NS])')
  $mLon = [regex]::Match([string]$gps, '(-?\d+(?:\.\d+)?)\s*°\s*([EW])')
  if (-not ($mLat.Success -and $mLon.Success)) { return '' }
  $lat = [double]$mLat.Groups[1].Value
  # 2026-12-18: 只在数值为正时才按方向取反。原来无条件取反, 遇到 "-43.5°S" 这种双负写法
  # 会翻成北纬 43.5(奥克兰以北海面), 反查必然空 -> 掉到英文文字猜地名(基督城被判成德国)。
  if ($mLat.Groups[2].Value -eq 'S' -and $lat -gt 0) { $lat = -$lat }
  elseif ($mLat.Groups[2].Value -eq 'N' -and $lat -lt 0) { $lat = -$lat }
  $lon = [double]$mLon.Groups[1].Value
  if ($mLon.Groups[2].Value -eq 'W' -and $lon -gt 0) { $lon = -$lon }
  elseif ($mLon.Groups[2].Value -eq 'E' -and $lon -lt 0) { $lon = -$lon }
  if ([math]::Abs($lat) -gt 90 -or [math]::Abs($lon) -gt 180) { return '' }
  # 缓存键: 精确到小数点后3位(约100米半径), 同一位置不重复请求
  $key = ('{0:F3},{1:F3}' -f $lat, $lon)
  $cachePath = Join-Path ([string]$global:BWRoot) 'nominatim_cache.json'
  # 读缓存(PS 5.1 兼容: ConvertFrom-Json 返回 PSCustomObject, 转成 hashtable)
  if (Test-Path -LiteralPath $cachePath) {
    try {
      $raw = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8
      if ($raw) {
        $cached = $raw | ConvertFrom-Json
        if ($cached -and $cached.PSObject.Properties.Name -contains $key) {
          # 旧缓存里有 "荷兰 / 荷蘭·Joure" 这种毒值, 读出来先规整再用
          $cv = Format-BwGeoName ([string]$cached.$key)
          # 2026-12-18: 旧缓存里的拉丁地名(Mallnitz / Curry Village)拼不进中文名, 一律丢弃重查,
          # 重查时中文地名优先(州/县), 才能给出「奥地利·克恩顿州」这种写得进名字的地点。
          if ($cv -and ($cv -notmatch '[A-Za-z]')) { return $cv }
        }
      }
    } catch {}
  }
  # 调 Nominatim (zoom=14 给出街区/自然特征级精度, accept-language=zh 返回中文名)
  $ua = 'MSWallpaperAssistant/2.4.7 (https://github.com/kele551/ms-wallpaper-assistant)'
  $url = "https://nominatim.openstreetmap.org/reverse?lat=$lat&lon=$lon&format=json&accept-language=zh&zoom=14"
  $resp = $null
  # 2026-11-29: 到点换图期间按剩余时间收手(Nominatim 原来固定 10 秒、每个候选都调一次)
  $nmTo = Get-BwLeftCap 5
  if ($nmTo -le 0) { return '' }
  try {
    Start-Sleep -Milliseconds 1100
    $resp = Invoke-RestMethod -Uri $url -UserAgent $ua -TimeoutSec $nmTo -UseBasicParsing
  } catch { $resp = $null }
  $addr = $null
  if ($resp -and $resp.address) { $addr = $resp.address }
  # 2026-12-18: z14 会偶发断连(实测新西兰基督城那一点直接报「基础连接已经关闭」), 旧代码在这里
  # return '' -> 掉到英文文字猜地名, 把新西兰认成德国。放大到 zoom=10 再试一次。
  if (-not $addr) {
    try {
      $nmTo2 = Get-BwLeftCap 5
      if ($nmTo2 -gt 0) {
        Start-Sleep -Milliseconds 1100
        $url2 = "https://nominatim.openstreetmap.org/reverse?lat=$lat&lon=$lon&format=json&accept-language=zh&zoom=10"
        $r2 = Invoke-RestMethod -Uri $url2 -UserAgent $ua -TimeoutSec $nmTo2 -UseBasicParsing
        if ($r2 -and $r2.address) { $addr = $r2.address }
      }
    } catch {}
  }
  if (-not $addr) { return '' }
  $country = Format-BwGeoName ([string]$addr.country)
  # 有些点只回 country_code(基督城放大后 country 是 "紐西蘭/新西兰", 经清洗已是简体; 个别点两样都缺)。
  if (-not $country) {
    $cc = ([string]$addr.country_code).Trim().ToLower()
    if ($cc -and $script:BwCcZh.ContainsKey($cc)) { $country = [string]$script:BwCcZh[$cc] }
  }
  if (-not $country) { return '' }
  # 具体地名优先级: 找最能代表画面位置的专名(公园/湖/山/城市/镇), 排除国家名本身。
  # 2026-12-18 补 hamlet/locality/island/region: 山区小村、孤岛这类点原来一个都不命中,
  # 只剩国家名, 三要素里"具体地点"无从可写。
  $place = ''
  $placeLatin = ''
  foreach ($field in @('national_park','park','nature_reserve','lake','mountain','city','town','village','hamlet','island','locality','county','state_district','state','region','suburb')) {
    $v = Format-BwGeoName ([string]$addr.$field)
    if (-not $v -or $v -eq $country) { continue }
    # 2026-12-18: 中文地名优先 —— 只有中文地名能进中文名(Mallnitz 这种拉丁名拼进去就是中英混排,
    # 闸门直接拒), 所以宁可用州/县的中文名, 也不拿更精确但写不进名字的拉丁村名。
    if ($v -match '^[\u4e00-\u9fa5]{2,10}$') { $place = $v; break }
    if (-not $placeLatin) { $placeLatin = $v }
  }
  if (-not $place) { $place = $placeLatin }
  $result = if ($place) { "$country·$place" } else { $country }
  $result = Format-BwGeoName $result
  # 写缓存(追加而非全量重写, 小文件直接覆盖)
  try {
    $obj = @{}
    if (Test-Path -LiteralPath $cachePath) {
      $raw2 = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8
      if ($raw2) {
        $old = $raw2 | ConvertFrom-Json
        foreach ($p in $old.PSObject.Properties) { $obj[$p.Name] = [string]$p.Value }
      }
    }
    $obj[$key] = $result
    ($obj | ConvertTo-Json -Compress) | Set-Content -LiteralPath $cachePath -Encoding UTF8
  } catch {}
  return $result
}
# 2026-11-06 用户「两个新图源的图片，带国家地理元素，图片内容的通顺描述」：
# 名字一律要带国家。国家只从两处来 —— Commons 元数据里写明的国家（Get-BwCaptionCountry），
# 或离线地名表里的「国家·城市」（Get-BwGeoLabel）。两处都没有就不编国家，只留地名与内容。
function Get-BwGeoCountry([string]$geo) {
  if (-not $geo) { return '' }
  $segs = @(([string]$geo -split '·') | Where-Object { $_ })
  if ($segs.Count -ge 1) { return [string]$segs[0] }
  return ''
}
function Get-BwGeoCity([string]$geo) {
  if (-not $geo) { return '' }
  $segs = @(([string]$geo -split '·') | Where-Object { $_ })
  if ($segs.Count -ge 2) { return [string]$segs[1] }
  return ''
}
# 把「描述画面、但开头没写国家」的中文短句补成带国家的名字，只补前面、不改句子：
#   雾中的老克里西菲尔德海岸警卫队站 -> 美国旧金山雾中的老克里西菲尔德海岸警卫队站
#   纽约市西43街时代广场附近的布鲁克林餐厅 -> 美国纽约市西43街时代广场附近的布鲁克林餐厅
# 带逗号的不动（"城市风景，伯明翰市中心" 是英文语序），交给 Test-BwZhNameFluent 退掉。
function Repair-BwNameHead([string]$name, [string]$geo) {
  if (-not $name) { return '' }
  $country = Get-BwGeoCountry $geo
  if (-not $country) { return $name }
  if ($name.StartsWith($country, [StringComparison]::Ordinal)) {
    # 2026-11-08 修复回归：国家已在前，但译文常在国名后带个逗号（"泰国，曼谷市中心的日落"）。
    # 单段成句不许留这个逗号，剥掉它，让国名直接接正文。
    $tail = $name.Substring($country.Length).TrimStart(' ', '，', ',', '、', '；', ';', '：', ':')
    if ($tail) { return ($country + $tail) }
    return $name
  }
  # 国家出现在中后段：挪到最前，满足三要素「国家开头」要求（"清晨，爱沙尼亚…" → "爱沙尼亚…"）。
  # 只挪一次、仍保留原句其余内容，不重排、不臆造地点。
  $idx = $name.IndexOf($country, [StringComparison]::Ordinal)
  if ($idx -ge 0) {
    $rest = ($name.Substring(0, $idx) + $name.Substring($idx + $country.Length))
    $rest = $rest.Trim(' ', '，', ',', '、', '；', ';', '：', ':', '。', '．', '.')
    if ($rest.Length -gt 0 -and ($country.Length + $rest.Length) -le 48) { return ($country + $rest) }
    return $name
  }
  if ($name -match '[，,]') { return $name }
  # 2026-12-18: 名字开头已经是别的国家(「德国的市政厅」而坐标在新西兰)时, 不要再往前叠国家 ——
  # 否则拼出「新西兰德国的市政厅」这种怪物, 还能一路混过闸门(实测真出现了)。
  # 国家冲突原样返回, 交给三要素闸门按坐标国家判掉, 这张图退回候选池。
  try {
    if (-not $script:BwTriadCountries) { [void](Test-BwNameTriad '__init__' '' '') }
    foreach ($cc in $script:BwTriadCountries) {
      if (([string]$cc -ne $country) -and $name.StartsWith([string]$cc, [StringComparison]::Ordinal)) { return $name }
    }
  } catch {}
  $city = Get-BwGeoCity $geo
  # 2026-12-18: GPS 反查回来的地名常常是拉丁字母(Mallnitz / Curry Village / Linwood-Central-...),
  # 拼进名字就成了中英混排, 直接被闸门按「含英文字母」拒掉。只有纯中文地名才参与拼名。
  $cityZh = [bool]($city -and ($city -match '^[\u4e00-\u9fa5]{2,10}$'))
  # 名字自己以城市开头（"纽约市西43街…"）：只在前面补国家，别再叠一遍城市。
  if ($cityZh -and $name.StartsWith($city, [StringComparison]::Ordinal)) {
    if (($country.Length + $name.Length) -le 48) { return ($country + $name) }
    return $name
  }
  # 名字里没提城市：补「国家+城市」，比只补国家更像人话（美国旧金山雾中的…站）。
  if ($cityZh -and $name.IndexOf($city, [StringComparison]::Ordinal) -lt 0) {
    $head = $country + $city
    if (($head.Length + $name.Length) -le 48) { return ($head + $name) }
  }
  if (($country.Length + $name.Length) -le 48) { return ($country + $name) }
  return $name
}
# 2026-12-18 用户「用页面 GPS 反查具体地名」: 闸门判不过时, 拿 GPS 反查出来的中文地名
# 把名字补具体(「奥地利的山峦」-> 「奥地利克恩顿州的山峦」), 再按同一套三要素复判。
# 只在反查给出中文地名时动手; 拉丁地名(Mallnitz/Curry Village)不进中文名, 直接放弃。
function Repair-BwNameWithGeo([string]$name, [string]$geo) {
  if (-not $name -or -not $geo) { return '' }
  $country = [string](Get-BwGeoCountry $geo)
  $city = [string](Get-BwGeoCity $geo)
  if (-not $country) { return '' }
  if (-not ($city -and ($city -match '^[\u4e00-\u9fa5]{2,10}$'))) { return '' }
  if ($name.IndexOf($city, [StringComparison]::Ordinal) -ge 0) { return '' }
  $rest = $name
  $strip = ''
  if ($rest.StartsWith($country, [StringComparison]::Ordinal)) { $strip = $country }
  else {
    try {
      foreach ($cc in $script:BwTriadCountries) {
        if ($rest.StartsWith([string]$cc, [StringComparison]::Ordinal) -and ([string]$cc).Length -gt $strip.Length) { $strip = [string]$cc }
      }
    } catch {}
  }
  if ($strip) { $rest = $rest.Substring($strip.Length) }
  $rest = $rest.TrimStart('的', '，', ',', '、', '；', ';', '：', ':', ' ')
  if (-not $rest) { return '' }
  $out = $country + $city + '的' + $rest
  if ($out.Length -gt 46) { return '' }
  if ($out -match '[A-Za-z<>\\]|…') { return '' }
  if ($out -eq $name) { return '' }
  return $out
}
# 老图的内嵌介绍（zhdesc）就是页面自己那句话，比离线词典更具体。这里把它整理成名字：
# 去掉开头/句末的日期与时刻（拍摄日已经在底部署名行写着），补上国家，过同一套闸门。
# 整理不出通顺短句就返回空串，由词典那条线兜底 —— 宁可名字笼统，也不硬拼半句话。
function Get-BwDescName([string]$zhdesc, [string]$geo) {
  if (-not $zhdesc) { return '' }
  $t = ([string]$zhdesc) -replace '\s+', ' '
  $t = [regex]::Replace($t, '^\s*\d{4}\s*[-/年.]\s*\d{1,2}\s*[-/月.]\s*(?:\d{1,2}\s*日?)?\s*(?:的)?\s*(?:晚上|傍晚|清晨|早上|上午|中午|下午|夜里|夜晚|深夜|凌晨)?\s*[，,、;；:：]?\s*', '')
  $t = [regex]::Replace($t, '[，,、]\s*\d{4}\s*[-/年.]\s*\d{1,2}\s*[-/月.]\s*(?:\d{1,2}\s*日?)?\s*$', '')
  $t = $t.Trim(' ', '，', ',', '、', '；', ';', '：', ':', '。', '．', '.')
  if (-not $t) { return '' }
  if ($t -match '[A-Za-z<>\\]|…') { return '' }
  if ((Get-BwZhRatio $t) -lt 0.6) { return '' }
  $name = Format-BwZhName $t
  if (-not $name) { return '' }
  $name = Repair-BwNameHead $name $geo
  if (-not $name) { return '' }
  if (-not (Test-BwZhNameFluent $name (Get-BwGeoCountry $geo) @())) { return '' }
  if (-not (Test-BwZhNameBody $name '')) { return '' }
  if ($name.Length -gt 48) { return '' }
  return $name
}
function Get-BwPageName([string]$origname, [string]$desc, [string]$cats) {
  return [string](Get-BwPageCaption $origname $desc $cats).zhname
}
# 2026-11-06 用户「我们应该尊重作者的拍摄时间」: 文件名前缀 / 图片元数据 / 面板上的
# 日期, 一律用 Commons 的 extmetadata.DateTimeOriginal(作者实际拍摄那天), 不再用下载当天。
# 实测本机 30/30 张都带这个值, 但格式有四类: 2009-09-10 / 2014-07-23 17:31:09 /
# Taken on 16 July 2024, 08:32:39 / 4 December 2023, 16:08:46 (还有 NBSP 与前导空格)。
# 统一归一成 yyyy-MM-dd; 认不出来就返回空串 —— 绝不拿下载日冒充拍摄日。
function Get-BwShotDate([string]$raw) {
  $s = ([string]$raw) -replace '<[^>]+>', ' '
  if (-not $s) { return '' }
  $s = ($s -replace '[\u00A0\u202F]', ' ') -replace '\s+', ' '
  $s = $s.Trim()
  $y = 0; $mo = 0; $dd = 0
  $m = [regex]::Match($s, '(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})')
  if ($m.Success) {
    $y = [int]$m.Groups[1].Value; $mo = [int]$m.Groups[2].Value; $dd = [int]$m.Groups[3].Value
  } else {
    $months = 'january,february,march,april,may,june,july,august,september,october,november,december'.Split(',')
    $m = [regex]::Match($s, '(?i)(\d{1,2})\s+(January|February|March|April|May|June|July|August|September|October|November|December)\s+(\d{4})')
    if ($m.Success) {
      $dd = [int]$m.Groups[1].Value; $mo = [Array]::IndexOf($months, $m.Groups[2].Value.ToLower()) + 1; $y = [int]$m.Groups[3].Value
    } else {
      $m = [regex]::Match($s, '(?i)(January|February|March|April|May|June|July|August|September|October|November|December)\s+(\d{1,2}),?\s+(\d{4})')
      if ($m.Success) {
        $mo = [Array]::IndexOf($months, $m.Groups[1].Value.ToLower()) + 1; $dd = [int]$m.Groups[2].Value; $y = [int]$m.Groups[3].Value
      }
    }
  }
  $nowY = (Get-Date).Year
  if ($y -lt 1839 -or $y -gt ($nowY + 1) -or $mo -lt 1 -or $mo -gt 12 -or $dd -lt 1 -or $dd -gt 31) { return '' }
  try { return ([datetime]::new($y, $mo, $dd)).ToString('yyyy-MM-dd') } catch { return '' }
}
# 2026-11-06 用户「三件事一起做」之一：连拍 / 同场景去重。
# 判据 = 作者拍摄日 + 地点。地点优先用离线地名表认得的「国家·城市」，认不出退到作品名前缀
#（去掉数字与连拍编号）。同一天、同一处的图，库里有一张就不再下第二张 ——
# 现状是冰岛 Goðafoss 同一天进了 4 张、埃及撒哈拉进了 2 张。
function Get-BwSceneKey([string]$shot, [string]$geo, [string]$title) {
  $day = ([string]$shot) -replace '[^\d\-]', ''
  $g = (([string]$geo) -replace '·', '').Trim()
  if ($g.Length -ge 2) { return ($day + '|' + $g) }
  $t = ([string]$title) -replace '^File:', ''
  $t = $t -replace '\.(jpe?g|png|tiff?)$', ''
  $t = ($t -replace '[\d\s_\-–—()\[\]]+', ' ').Trim().ToLower()
  if ($t.Length -gt 24) { $t = $t.Substring(0, 24) }
  if ($t.Length -lt 4) { return '' }
  return ($day + '|t:' + $t)
}
# 一个库里已有的「场景键」，按目录缓存；文件数量/首尾文件名变了就重扫。
function Get-BwDirSceneKeys([string]$dir) {
  if (-not $global:BwSceneKeys) { $global:BwSceneKeys = @{} }
  if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return @{} }
  $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue | Where-Object { Test-BwImgFile $_.Name } | Sort-Object Name)
  $sig = ([string]$files.Count) + '|' + $(if ($files.Count) { [string]$files[0].Name + '|' + [string]$files[-1].Name } else { '' })
  if ($global:BwSceneKeys.ContainsKey($dir) -and ([string]$global:BwSceneKeys[$dir].Sig -eq $sig)) { return $global:BwSceneKeys[$dir].Keys }
  $keys = @{}
  foreach ($f in $files) {
    try {
      $m = Read-BwImageMeta $f.FullName
      if (-not $m) { continue }
      $geo = ''
      try { $geo = Get-BwGeoLabel ((([string]$m.desc) + ' ' + ([string]$m.origname))) } catch {}
      $k = Get-BwSceneKey ([string]$m.shot_date) $geo ([string]$m.origname)
      if ($k) { $keys[$k] = $f.Name }
    } catch {}
  }
  $global:BwSceneKeys[$dir] = [PSCustomObject]@{ Sig = $sig; Keys = $keys }
  return $keys
}
# 2026-11-06 用户「三件事一起做」之二：给没有 EXIF GPS 的照片补坐标。
# Commons 的文件页多数没有 coordinates，但**页面分类**（Category:某地）往往带坐标。
# 这里按分类查一次，取到就写成「≈37.427°N, 122.085°W」—— 带「≈」表示是地点级近似，
# 不是相机当时的精确位置，绝不冒充精确值。查不到就返回空串，宁可不写。
function Get-BwCatCoord([string]$cats) {
  if (-not $cats) { return '' }
  if (-not $global:BwCatCoordCache) { $global:BwCatCoordCache = @{} }
  $names = @(([string]$cats) -split '\s*/\s*' | Where-Object {
    $_ -and ($_ -notmatch '^(Taken with|Files with|CC-|Self-published|Uploads by|Uploaded with|Flickr|Images from|Pictures by|Featured pictures|Quality images|Retouched|Created with|Plot|Media contributed)') })
  $n = 0
  foreach ($c in $names) {
    $n++; if ($n -gt 4) { break }
    $k = 'cat|' + $c
    if ($global:BwCatCoordCache.ContainsKey($k)) { $v = [string]$global:BwCatCoordCache[$k]; if ($v) { return $v }; continue }
    $eq = [uri]::EscapeDataString('Category:' + $c)
    $api = 'https://commons.wikimedia.org/w/api.php?action=query&titles=' + $eq + '&prop=coordinates&format=json'
    $txt = ''
    try { $txt = Get-BwText $api 12 } catch {}
    $v = ''
    if ($txt) {
      try {
        $j = $txt | ConvertFrom-Json
        $pg = ($j.query.pages.PSObject.Properties | ForEach-Object { $_.Value } | Select-Object -First 1)
        if ($pg -and $pg.PSObject.Properties['coordinates'] -and $pg.coordinates) {
          $c0 = @($pg.coordinates)[0]
          $lat = [double]$c0.lat; $lon = [double]$c0.lon
          $ns = 'N'; if ($lat -lt 0) { $ns = 'S' }
          $ew = 'E'; if ($lon -lt 0) { $ew = 'W' }
          $v = ('≈{0}°{1}, {2}°{3}' -f [math]::Round([math]::Abs($lat), 3), $ns, [math]::Round([math]::Abs($lon), 3), $ew)
        }
      } catch {}
    }
    $global:BwCatCoordCache[$k] = $v
    if ($v) { return $v }
  }
  return ''
}
function Get-BwSrcName([string]$key, [string]$token, [string]$title, [string]$url, [string]$subject, [string]$shot) {
  # 2026-11-05 用户要求文件名用中文: 用本轮抓取的中文主题词(关键词池里的词)当名字主体,
  # 不再直接搬 Commons 的英文/冰岛语作品名(Goðafoss 里的 ð 之类在资源管理器里很难读)。
  # 不接翻译接口 —— 关键词池本来就是中文, 零成本、离线可用。
  # 末尾的哈希与 token 是去重键(Get-BwNameKey 靠它, 队列/收藏/已看过全按它记账), 不能删;
  # 面板 parseName 显示时会把这两段隐藏, 用户看到的就是纯中文名。
  $t = ([string]$subject) -replace '[\\/:*?"<>|\s？：＊＜＞｜，,;；]', ''
  # 2026-11-06 用户「名字要按照片在网站上的介绍」：认不出中文主体时，先用照片**自己的作品名**
  # （英文原名，含真实地名/主体），再退到源名（随拍/万象）—— 绝不能拿搜索关键词顶替。
  if ($t -notmatch '[\u4e00-\u9fa5]') {
    $orig = ([string]$title) -replace '[^a-zA-Z0-9]', ''
    if ($orig.Length -ge 4) { $t = $orig }
    else {
      $d = Get-BwSrcDef $key
      if ($d) { $t = [string]$d.Name } else { $t = '' }
    }
  }
  if (-not $t) { $t = ([string]$title) -replace '[^a-zA-Z0-9]', '' }
  # 显示名与文件名不再硬截24/28字，完整中文地理句由上游长度校验保证。
  if (-not $t) { $t = 'wallpaper' }
  # 2026-11-06: 前缀是作者的拍摄日, 不是入库日。调用方已保证 $shot 合法;
  # 这里万一为空仍给一个可用的名字, 但下载处会先拦住, 不会真的落盘冒充。
  $day = ([string]$shot).Trim()
  if ($day -notmatch '^\d{4}-\d{2}-\d{2}$') { $day = Get-Date -Format 'yyyy-MM-dd' }
  return ('{0}_{1}_{2}_{3}.jpg' -f $day, $t, (Get-BwHash ($key + '|' + $url)), $token)
}
# 2026-11-05 用户「图片全部是描述图片内容的中文名字」:
# 新图落盘后, 用真实像素算一个画面色调词, 追加到中文主题词后面 —— 每张名字都不重样,
# 而且描述的是这张图自己的画面。全程本地、零成本、不联网; 取不到就保留原中文名。
function Get-BwToneWord([string]$path) {
  try {
    [void](Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue)
    $img = [System.Drawing.Image]::FromFile($path)
    $bmp = [System.Drawing.Bitmap]::new(24, 14)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.DrawImage($img, 0, 0, 24, 14)
    $g.Dispose(); $img.Dispose()
    $r = 0.0; $gn = 0.0; $bl = 0.0; $n = 0
    for ($y = 0; $y -lt 14; $y++) {
      for ($x = 0; $x -lt 24; $x++) {
        $c = $bmp.GetPixel($x, $y)
        $r += $c.R; $gn += $c.G; $bl += $c.B; $n++
      }
    }
    $bmp.Dispose()
    if ($n -le 0) { return '' }
    $r = $r / $n; $gn = $gn / $n; $bl = $bl / $n
    $lum = 0.299 * $r + 0.587 * $gn + 0.114 * $bl
    $mx = [Math]::Max($r, [Math]::Max($gn, $bl)); $mn = [Math]::Min($r, [Math]::Min($gn, $bl))
    $sat = $mx - $mn
    if ($lum -lt 55) { return '夜色暗调' }
    if ($sat -lt 16) { if ($lum -gt 185) { return '素白明调' }; return '灰调光影' }
    if (($r -gt $gn) -and ($r -gt $bl)) {
      if ($lum -gt 165) { return '暖金晴光' }
      if ($bl -gt $gn) { return '暮紫霞光' }
      return '橙红暖调'
    }
    if (($bl -gt $r) -and ($bl -gt $gn)) {
      if ($lum -gt 150) { return '蔚蓝晴空' }
      return '深蓝静调'
    }
    if ($lum -gt 165) { return '青绿明调' }
    return '青绿深调'
  } catch { return '' }
}
# 2026-11-06 用户补的例外: 「如果文件名字没有国家地理元素，只能看图编文件名」。
# 只有当 Commons 原始元数据里连国家/地理/画面主体都认不出时(例如只有 DSC_1234 / Sunset),
# 才允许「看图编」—— 读落盘后的真实像素, 给一个描述画面光景的中文词。
# 全程本地 System.Drawing, 零成本、不联网; 绝不猜地名、绝不编造画面主体。
function Get-BwVisualCaption([string]$path) {
  try {
    [void](Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue)
    $img = [System.Drawing.Image]::FromFile($path)
    $bmp = [System.Drawing.Bitmap]::new(24, 14)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.DrawImage($img, 0, 0, 24, 14)
    $g.Dispose(); $img.Dispose()
    $r = 0.0; $gn = 0.0; $bl = 0.0; $topLum = 0.0; $botLum = 0.0; $nT = 0; $nB = 0
    for ($y = 0; $y -lt 14; $y++) {
      for ($x = 0; $x -lt 24; $x++) {
        $c = $bmp.GetPixel($x, $y)
        $r += $c.R; $gn += $c.G; $bl += $c.B
        $l = 0.299 * $c.R + 0.587 * $c.G + 0.114 * $c.B
        if ($y -lt 7) { $topLum += $l; $nT++ } else { $botLum += $l; $nB++ }
      }
    }
    $bmp.Dispose()
    $n = 24 * 14
    $r = $r / $n; $gn = $gn / $n; $bl = $bl / $n
    $lum = 0.299 * $r + 0.587 * $gn + 0.114 * $bl
    $mx = [Math]::Max($r, [Math]::Max($gn, $bl)); $mn = [Math]::Min($r, [Math]::Min($gn, $bl))
    $sat = $mx - $mn
    $topLum = $topLum / [Math]::Max(1, $nT); $botLum = $botLum / [Math]::Max(1, $nB)
    if ($lum -lt 55) {
      if ($topLum -lt ($botLum - 18)) { return '夜色灯火' }
      return '深蓝夜幕'
    }
    if ($sat -lt 16) {
      if ($lum -gt 185) { return '雪原素白' }
      return '雾白灰调'
    }
    if (($r -gt $gn) -and ($r -gt $bl)) {
      if ($lum -gt 165) { return '暖阳金辉' }
      if ($bl -gt $gn) { return '暮紫霞光' }
      return '暮霞暖金'
    }
    if (($bl -gt $r) -and ($bl -gt $gn)) {
      if ($lum -gt 150) { return '碧水晴空' }
      return '深蓝静调'
    }
    if ($lum -gt 165) { return '青绿明野' }
    return '林野深绿'
  } catch { return '' }
}
# 面板和后台共用的「词典当场成句」：整句译文要联网，面板的请求线程里不能翻，
# 但地理词典这条线是纯本地字符串 —— 读一次文件头就能算出后台迟早要写进元数据的那一句，
# 于是没补到的老图也不用顶着文件名里的英文残渣显示（「BrooklynDinerNewYorkCity2024」
# 被前端剥掉字母就只剩「2024」当标题）。
# 判据和 Set-BwSrcDescriptiveName 完全一条：老名自己通顺、不夹外文标点、且和新名指着
# 同一处地方（最长公共片段够 3 个字）时沿用老名，两边不会给出两个名字。
function Get-BwPendingSrcName($m) {
  if (-not $m) { return '' }
  $original = [string]$m.origname
  if (-not $original) { $original = [string]$m.title }
  $txt = ([string]$m.desc) + ' ' + $original
  $geo = ''
  try { $geo = Get-BwGeoLabel ($txt + ' ' + ([string]$m.cats)) } catch {}
  # 2026-11-12 用户「没有地名就参考坐标分析国家地理名称」：文本/离线词典认不出地名时，
  # 用图片自己的 GPS 离线反查国家（+主要城市）兜底。认不出仍返回空，交 approved_names.tsv 核定。
  # 2026-11-12 修正: 实际调用传入的 $m 是 hashtable, 其 .PSObject.Properties['gps'] 恒为 False,
  # 用属性存在性判断会让坐标兜底永不触发(自测用 pscustomobject 才过, 是假象)。改判 $m.gps 真值,
  # hashtable / pscustomobject 都兼容; 无 gps 或空串时自然跳过。
  if (-not $geo -and $m.gps) {
    try { $geo = [string](Get-BwGeoFromCoord ([string]$m.gps)) } catch {}
  }
  $dict = ''
  # Get-BwSubjectName 自己就是「地名+主体」整句，不再拿 Get-BwFlowName 套第二层
  #（套过会写成「英国的英国伯明翰的街景」）。
  try { $dict = Get-BwSubjectName $txt 'urban' } catch {}
  $dictOk = [bool]($dict -and $dict -notmatch '[A-Za-z<>\\]|…' -and (Get-BwZhRatio $dict) -ge 0.6 -and
                   (Test-BwZhNameBody $dict ''))
  # 2026-11-06 用户「图片名字和原图介绍不贴切」「带国家地理元素」：
  # 页面自己的那句介绍比离线词典具体得多（词典只认得出「街道/野生动物」这类大类），
  # 所以先把介绍整理成名字；只有当词典名的主体就是个笼统大类时，才改用介绍派生出来的那句。
  $descName = ''
  try { $descName = Get-BwDescName ([string]$m.zhdesc) $geo } catch {}
  $generic = @('街道','城市街景','城市景观','街景','野生动物','建筑立面','广场','窗','树木','花','船只','城市','城市天际线','老城')
  $isGeneric = $false
  foreach ($g in $generic) { if ($dictOk -and $dict.EndsWith($g, [StringComparison]::Ordinal)) { $isGeneric = $true; break } }
  # 词典只走到地名就停了（「奥地利阿尔陶塞湖」，画面内容一个字没有）时，介绍派生那句更有内容。
  $placeOnly = ([string]$geo) -replace '·', ''
  if ($dictOk -and $placeOnly -and ($dict -eq $placeOnly)) { $isGeneric = $true }
  $pick = ''
  if ($descName -and (-not $dictOk -or $isGeneric)) { $pick = $descName }
  elseif ($dictOk) { $pick = $dict }
  elseif ($descName) { $pick = $descName }
  $old = [string]$m.zhname
  # 2026-11-07 三要素：老名要沿用，也得是「国家 + 地理 + 主题」的整句，
  # 不许把「动物园」「火山熔岩」「老城」这种只有泛主体的老名继续留在界面上，
  # 也不许「场景 / 风景」这类没写出画面主体的名字混过去。
  $oldOk = [bool]($old -and $old -notmatch '[A-Za-z0-9<>…]' -and $old -notmatch '[\s（）()\-–—/·、]' -and
                  (Test-BwZhNameBody $old '') -and (Test-BwZhNameFluent $old '' @()) -and
                  (Test-BwNameTriad $old '' $geo))
  # 用户 2026-11-06「名字要带国家」：老名里没有国家、新名有，就别沿用老名
  #（「银河星空」换成「智利帕拉纳尔山的银河星空」）。
  $geoCountry = Get-BwGeoCountry $geo
  if ($oldOk -and $geoCountry -and ($old.IndexOf($geoCountry, [StringComparison]::Ordinal) -lt 0)) { $oldOk = $false }
  if ($oldOk) {
    # 2026-11-06: 两条线都给不出新名字（介绍里没内容、词典也认不出）时，库里原来那句
    # 通顺的名字照样算数 —— 只要把它标成新版(caption_version 2)，面板就不会退回去看文件名。
    if (-not $pick) { return $old }
    # 老名更短时不再沿用（「奥地利阿尔陶塞湖」→「奥地利阿尔陶塞湖上空的雾气消退」）：
    # 同样指着这处地方，长的那句才是「画面内容的通顺描述」。
    if (($old.Length -ge $pick.Length) -and ((Get-BwZhCommonRun $old $pick) -ge 3)) { return $old }
  }
  return $pick
}
# 2026-11-07 用户「命名三要素：去维基页面通篇读取，替换原仅靠本地残值元数据的命名路径」。
# 本地存的 desc 常有非英文原文(波斯/德/葡/俄)或被截断，cats 也被截断，翻译管线对之失效、
# 名字退化成乱码；而图片自己的 Commons 详情页里有完整的英文描述与未截断的分类。
# 这里改走「抓页面本体」：用 source_link 反查 File: 页，取 wikitext 里的英文描述 + 全量分类，
# 再交给已有的 Get-BwPageCaption 管线（它的翻译 / 国家 / 三要素闸门都已成熟）。
# 带进程内 + 落盘双缓存、User-Agent(复用 Get-BwText)、退避重试、限流间隔；离线 / 被限都安全退回 $null。
function Get-BwLinkText([string]$s) {
  $s = $s -replace '^\[\[', '' -replace '\]\]$', ''
  if ($s -match '\|') { return ($s -split '\|', 2)[1] }
  return $s
}
function Get-BwEnDescriptionFromWikitext([string]$wt) {
  if (-not $wt) { return '' }
  $t = [regex]::Replace($wt, '<!--.*?-->', '')
  $t = [regex]::Replace($t, '(?is)<ref[^>]*>.*?</ref>', '')
  $t = [regex]::Replace($t, '<[^>]+>', ' ')
  # 页面内部分类 / 文件 / 授权链接不是"描述正文"，抓取前整段剔除，
  # 否则会混进 "Category:October 2022 in Tsuen Wan" 这类噪声污染译名
  # —— 这正是之前把具体地点（荃湾/大河道）冲掉、退化成泛泛"城市天际线"的根因。
  $t = [regex]::Replace($t, '\[\[Category:[^\]]*\]\]', ' ')
  $t = [regex]::Replace($t, '\[\[(File|Image):[^\]]*\]\]', ' ')
  # 用户死规矩：命名一律以图片页面内容为准。描述块可能是 {{en}} / {{zh}} / {{mul}} /
  # {{de}} 等任一词条的"语言模板"，逐个抽取、清洗后择优（英文/中文/mul 最可靠优先）。
  # 波斯/阿拉伯等 RTL 语种机翻不可靠，直接跳过，改走结构化分类那一条线（分类也是页面内容）。
  $langs = @('en','zh','zh-hans','zh-cn','zh-tw','zh-hant','mul','de','fr','es','it','nl','pt','ru','pl','cs','sv','ja','ko','da','no','fi','hu','ro','tr','uk','ca','gl','el','bg','hr','sk','sl','lt','lv','et','vi','id','th','hi')
  $skip  = @('fa','ar','he','ur')
  $best = ''; $bestScore = -1
  $i = 0
  while ($true) {
    $i = $t.IndexOf('{{', $i)
    if ($i -lt 0) { break }
    $m = [regex]::Match($t.Substring($i + 2), '^(?<l>[a-z][a-z\-]{1,8})\b')
    if (-not $m.Success) { $i += 2; continue }
    $lang = $m.Groups['l'].Value
    if (($skip -contains $lang) -or ($langs -notcontains $lang)) { $i += 2; continue }
    $depth = 0; $j = $i; $end = -1
    while ($j -lt ($t.Length - 1)) {
      $two = $t.Substring($j, 2)
      if ($two -eq '{{') { $depth++; $j += 2; continue }
      if ($two -eq '}}') { $depth--; if ($depth -eq 0) { $end = $j + 2; break }; $j += 2; continue }
      $j++
    }
    if ($end -lt 0) { break }
    $block = $t.Substring($i, $end - $i)   # 形如 {{en|...}} / {{en|1=...}}，首尾含花括号
    $i = $end
    $body = $block.Substring(2, $block.Length - 4)   # 去掉外层 {{ }}
    $body = [regex]::Replace($body, '^(?i)(en|zh|zh-hans|zh-cn|zh-tw|zh-hant|mul|de|fr|es|it|nl|pt|ru|pl|cs|sv|ja|ko|da|no|fi|hu|ro|tr|uk|ca|gl|el|bg|hr|sk|sl|lt|lv|et|vi|id|th|hi)(-[A-Za-z]+)?(\|1=|\|)?', '')
    # Commons 的英文首句可能在嵌套的 {{Potd description|1=...|2=en}} 内。
    # 按成对花括号取模板，再只保留第一个顶层参数；wiki 链接里的竖线不算参数边界。
    $at = $body.IndexOf('{{Potd description', [StringComparison]::OrdinalIgnoreCase)
    while ($at -ge 0) {
      $depth = 0; $linkDepth = 0; $finish = -1; $paramEnd = -1; $p = $at
      while ($p -lt ($body.Length - 1)) {
        $pair = $body.Substring($p, 2)
        if ($pair -eq '{{') { $depth++; $p += 2; continue }
        if ($pair -eq '}}') { $depth--; $p += 2; if ($depth -eq 0) { $finish = $p; break }; continue }
        if ($pair -eq '[[') { $linkDepth++; $p += 2; continue }
        if ($pair -eq ']]') { if ($linkDepth -gt 0) { $linkDepth-- }; $p += 2; continue }
        if ($body[$p] -eq '|' -and $depth -eq 1 -and $linkDepth -eq 0 -and $paramEnd -lt 0 -and
            $p -gt ($at + 18) -and $body.Substring($p + 1) -match '^\d+=') { $paramEnd = $p }
        $p++
      }
      if ($finish -lt 0) { break }
      $firstBar = $body.IndexOf('|', $at)
      $descPart = ''
      if ($firstBar -ge 0 -and $firstBar -lt $finish) {
        $stop = if ($paramEnd -ge 0) { $paramEnd } else { $finish - 2 }
        $descPart = $body.Substring($firstBar + 1, $stop - $firstBar - 1) -replace '^1=', ''
      }
      $body = $body.Substring(0, $at) + $descPart + $body.Substring($finish)
      $at = $body.IndexOf('{{Potd description', [StringComparison]::OrdinalIgnoreCase)
    }
    $body = [regex]::Replace($body, '\{\{[^}]*\}\}', ' ')
    $body = [regex]::Replace($body, '\[\[[^\]]*\]\]', { param($mm) (Get-BwLinkText $mm.Value) })
    $body = [regex]::Replace($body, "'''?", '')
    $body = [regex]::Replace($body, '\[https?://\S+\s+([^\]]*)\]?', '$1')
    # 去掉开头的目录编号/地点代码（如 "HK TWD " "NYC "），它们不是描述正文，
    # 机翻会原样留下拉丁字母，导致名字因含外文被闸门作废。只剥「连续全大写 2~4
    # 字母 + 空格」前缀，不误伤 "New York" 这类首字母大写地名。
    $body = [regex]::Replace($body, '^\s*(?:[A-Z]{2,4}\s+)+', '')
    $body = [regex]::Replace($body, '\s+', ' ').Trim()
    if (-not $body) { continue }
    # 评分：中文(zh*) 已是目标语言、无需二次机翻、最不易出冗余，优先 +400；mul/en +200；
    # 越长（信息越全）越高；带地点线索再加分。双语页面（同时有 {{en}}/{{zh}}）取中文块，
    # 避免英文机翻成"岛城"这类重复词。
    $score = $body.Length
    if (@('zh','zh-hans','zh-cn','zh-tw','zh-hant') -contains $lang) { $score += 400 }
    elseif (@('en','mul') -contains $lang) { $score += 200 }
    if ($body -match '(?i)\b(in|near|at|of|on|by|from|over|under|along|through)\s+[A-Z][a-z]{2,}') { $score += 50 }
    if ($score -gt $bestScore) { $bestScore = $score; $best = $body }
  }
  if ($best) { return $best }
  # 没有可识别的语言描述块时交回空串，由 Fetch-BwCommonsPage 改从结构化分类归纳
  # （分类同样是页面内容，比离线词典可靠）。
  return ''
}
function Get-BwDescFromCats([string]$cats) {
  # 没有 {{en}} 英文块时，从全英文、结构化的 Commons 分类归纳一句可用的英文描述。
  # 分类形如「主体 / 地点 / 质量标签 / 作者 / 拍摄日」，其中质量标签、作者、拍摄日
  # 对「国家+地理+主题」三要素没有贡献，先滤掉，只留主体与地点类目。
  if (-not $cats) { return '' }
  $prefixNoise = @(
    'Featured pictures', 'Quality images', 'Valued images', 'Images from',
    'Wiki Loves Monuments', 'Wiki Loves', 'Photographs by', 'Photographs taken on',
    'Files ', 'CC-', 'Self-published', 'Own work', 'Uploaded', 'Derived',
    'Extracted', 'Cropped', 'Panorama', 'Validated', 'Picture of the year',
    'Media contributed', 'Geograph', 'Flickr', 'Requested', 'Recognition',
    'Images by', 'Diagrams', 'Maps', 'Icons', 'SVG', 'Logos', 'Symbols',
    'Templates', 'Pages with', 'Category:', 'Winners of', 'Winners',
    'Quality', 'Valued', 'Media', 'Files'
  )
  $containsNoise = @('User:', 'commons', 'SDC location', 'SDC', 'missing', 'of creation',
    'uploaded', 'cropped', 'extracted', 'Flickr', 'Wiki Loves', 'Wikipedia', 'Commons')
  $keep = @()
  foreach ($c in ($cats -split '/')) {
    $c = $c.Trim()
    if (-not $c) { continue }
    $drop = $false
    foreach ($n in $prefixNoise) { if ($c.StartsWith($n, [StringComparison]::OrdinalIgnoreCase)) { $drop = $true; break } }
    if (-not $drop) { foreach ($n in $containsNoise) { if ($c -match ([regex]::Escape($n))) { $drop = $true; break } } }
    if ($drop) { continue }
    $keep += $c
    if ($keep.Count -ge 5) { break }
  }
  if ($keep.Count -eq 0) { return '' }
  return ($keep -join ', ')
}
function Fetch-BwCommonsPage([string]$sourceLink) {
  if (-not $sourceLink -or $sourceLink -notmatch 'commons\.wikimedia\.org/wiki/File:') { return $null }
  if (-not ($sourceLink -match '(File:[^?#]+)')) { return $null }
  $title = [uri]::UnescapeDataString($Matches[1])
  if (-not $script:BwPageCache) {
    $script:BwPageCache = @{}
    $pcf = Join-Path $global:BWRoot 'bw_pagecache.json'
    if (Test-Path -LiteralPath $pcf) {
      try {
        $obj = [IO.File]::ReadAllText($pcf, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
        # 缓存带版本号：解析逻辑一旦变动就整体作废、重新抓页，避免旧版毒数据
        # （如"文件名 + Category 垃圾"）被永久复用、让命名永远偏离页面描述。
        # 版本号不匹配直接丢弃整个缓存文件，重新抓。
        if ($obj -and $obj.PSObject.Properties['__version'] -and [int]$obj.__version -ge 3) {
          foreach ($pr in $obj.PSObject.Properties) {
            if ($pr.Name -ne '__version') { $script:BwPageCache[$pr.Name] = $pr.Value }
          }
        }
      } catch {}
    }
  }
  # 整文件已按 __version 过滤，命中即复用（旧版毒数据在加载时已被剔除）。
  if ($script:BwPageCache.ContainsKey($title)) {
    $cached = $script:BwPageCache[$title]
    if ($cached) { return $cached }
  }
  # 限流：两次抓页之间至少间隔 1500ms（Commons 匿名限流约 1 次/秒）。
  if ($script:BwPageLast) {
    $gap = ([datetime]::UtcNow - $script:BwPageLast).TotalMilliseconds
    if ($gap -lt 1500) { Start-Sleep -Milliseconds (1500 - [int]$gap) }
  }
  $script:BwPageLast = [datetime]::UtcNow
  $eq = [uri]::EscapeDataString($title)
  $api = ('https://commons.wikimedia.org/w/api.php?action=query&titles=' + $eq +
          '&prop=revisions%7Ccategories&rvprop=content&rvslots=main&cllimit=max&format=json')
  $raw = ''
  for ($try = 0; $try -lt 4; $try++) {
    if ((Get-BwLeftCap 20) -le 0) { break }
    $raw = Get-BwText $api 20
    if ($raw) { break }
    if ((Get-BwDeadlineLeft) -ge 0) { if ((Get-BwDeadlineLeft) -le 4) { break } }
    Start-Sleep -Seconds (2 + $try * 3)
  }
  $res = $null
  if ($raw) {
    try {
      $j = $raw | ConvertFrom-Json
      $pg = $null
      if ($j -and $j.query -and $j.query.pages) { $pg = @($j.query.pages.PSObject.Properties.Value)[0] }
      if ($pg) {
        $wt = ''
        try { $wt = [string]$pg.revisions[0].slots.main.'*' } catch {}
        if (-not $wt) { try { $wt = [string]$pg.revisions[0].slots.main.content } catch {} }
        if (-not $wt) { try { $wt = [string]$pg.revisions[0].content } catch {} }
        if (-not $wt) { try { $wt = [string]$pg.revisions[0]['*'] } catch {} }
        $cats = @()
        if ($pg.categories) { foreach ($c in $pg.categories) { $cn = [string]$c.title; $cn = $cn -replace '^Category:', ''; if ($cn) { $cats += $cn } } }
        $en = Get-BwEnDescriptionFromWikitext $wt
        if (-not $en) { $en = Get-BwDescFromCats ($cats -join ' / ') }
        $res = [PSCustomObject]@{ desc = $en; cats = ($cats -join ' / '); ok = $true; parser_version = 2 }
      }
    } catch {}
  }
  if (-not $res) { $res = [PSCustomObject]@{ desc = ''; cats = ''; ok = $false } }
  # 只持久化「抓到了内容」的结果；空结果(页面无英文/分类)与抓取失败都不落盘，
  # 避免一次瞬时空响应毒化缓存、让后续命名永远拿不到数据。
  if ($res.ok -and (($res.desc) -or ($res.cats))) {
    $script:BwPageCache[$title] = $res
    try {
      $outObj = New-Object PSObject
      $outObj | Add-Member -MemberType NoteProperty -Name '__version' -Value 3
      foreach ($k in @($script:BwPageCache.Keys)) { $outObj | Add-Member -MemberType NoteProperty -Name $k -Value $script:BwPageCache[$k] }
      [IO.File]::WriteAllText((Join-Path $global:BWRoot 'bw_pagecache.json'),
        ($outObj | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
    } catch {}
  }
  return $res
}
# 抓页面本体 -> 喂给已有管线。返回 @{ zhname, zhdesc, caption_version }（与 Get-BwPageCaption 同形）；失败返回 $null。
function Get-BwPageCaptionFromLink([string]$sourceLink, [string]$origname) {
  $pg = Fetch-BwCommonsPage $sourceLink
  if (-not $pg -or $pg.ok -ne $true) { return $null }
  if (-not $pg.desc -and -not $pg.cats) { return $null }
  try { return Get-BwPageCaption $origname ([string]$pg.desc) ([string]$pg.cats) } catch { return $null }
}
function Set-BwSrcDescriptiveName([string]$path, [switch]$VisualFallback, [switch]$Force) {
  if (-not $path) { return $path }
  # 旧图只更新内嵌译名，不重命名；收藏、轮换账本和当前壁纸路径不受影响。
  # 此函数仅在后台补货调用，面板GET只读文件头，不能在请求线程中翻译。
  try {
    $m = Read-BwImageMeta $path
    # 「维基共享 / 真实摄影」是这两个图源改名前的旧标签，库里老图内嵌的还是它，
    # 只认新词的话这 7 张永远轮不到补名，所以两个词都算。
    if (-not $m -or $m.source_type -notin @('万象','随拍','维基共享','真实摄影')) { return $path }
    $metaGeo = ''
    try { $metaGeo = Get-BwGeoLabel ((([string]$m.origname) + ' ' + ([string]$m.desc) + ' ' + ([string]$m.cats))) } catch {}
    # 2026-11-09 用户「命名要读图片的页面意思」: 人工核定名优先写回文件头,
    # 之后这张图在哪读(面板/拷走)都是这一句; 改 approved_names.tsv 即可换回, 可逆零积分。
    if (-not $Force) {
      $appr = Get-BwApprovedDisplayName $m
      if ($appr) {
        if ([string]$m.zhname -ne $appr) {
          $capA = @{ zhname = $appr; zhdesc = [string]$m.zhdesc; caption_version = '2' }
          if (Write-BwImageMeta $path $capA -ReplaceCaption) { $global:BwCreditCache = @{}; $global:BwDisplayCache = @{} }
        }
        return $path
      }
    }
    # 已按三要素命名（cv=2 且通过终检）的图默认不改，避免回归；
    # 用户定死「命名全部以页面内容为准」后，可用 -Force 强制按页面重算、覆盖旧名。
    # 2026-11-09 追加: 存量只要已是「干净短名」就一律不动 —— 实测后台重算会把
    # 「德国北莱茵-威斯特法伦明斯特圣保罗大教堂」改成「德国的广场」这类更差的名字。
    if (-not $Force -and $m.caption_version -eq '2' -and (Test-BwCleanZhName ([string]$m.zhname))) { return $path }
    if (-not $Force -and $m.caption_version -eq '2' -and (Test-BwNameTriad ([string]$m.zhname) '' $metaGeo)) { return $path }
    $original = [string]$m.origname
    if (-not $original) { $original = [string]$m.title }
    # 命名优先级：① 抓图片自己的 Commons 详情页（完整英文描述 + 未截断分类）喂给已有管线；
    # ② 抓不到/算不出再退回本地 desc/cats；③ 都没有才走地理词典那条线。
    # 这样凡带 Commons 链接的图都「去页面通篇读取」，不再只靠下载时残值的本地元数据。
    $caption = $null; $name = ''
    if ([string]$m.source_link -match 'commons\.wikimedia\.org/wiki/File:') {
      $live = Get-BwPageCaptionFromLink ([string]$m.source_link) $original
      if ($live -and [string]$live.zhname) { $caption = $live; $name = [string]$live.zhname }
    }
    if (-not $name) {
      $caption = Get-BwPageCaption $original ([string]$m.desc) ([string]$m.cats)
      $name = [string]$caption.zhname
    }
    if (-not $name) {
      # 整句译文被闸门挡下，不等于可以继续顶着老名字：老代码把国家截掉、把学名逐字硬译，
      # 界面上就是「银河娱乐城」「约翰海因茨国」这一类。这里改用与新图入库同一套地理词典成句
      #（判据见 Get-BwPendingSrcName，面板当场显示走的也是它），
      # 词典也认不出（或认出来的还夹着外文）才原样不动。
      $name = Get-BwPendingSrcName $m
    }
    if ($name) {
      $nameGeo = ''
      try { $nameGeo = Get-BwGeoLabel ((([string]$original) + ' ' + ([string]$m.desc) + ' ' + ([string]$m.cats))) } catch {}
      # 补名不允许绕过下载时的三要素闸门；信息不够就保持待补状态，不能标为 v2。
      if (-not (Test-BwNameTriad $name '' $nameGeo)) {
        Log ('补名三要素未齐，保留待补: ' + (Split-Path $path -Leaf)) 'WARN'
        return $path
      }
      # 名字沿用库里原来那一句时，默认说明也配原来那一份；但若页面标了相机品牌、旧说明却没写，
      # 仍补上品牌（用户点名「标着小米却没写出」）——不覆盖已写好的旧说明。
      if ($name -eq [string]$m.zhname) {
        if (([string]$m.zhdesc -match '拍摄') -or -not ($caption.zhdesc -match '拍摄')) {
          $caption.zhdesc = [string]$m.zhdesc
        }
      }
      # 只传译文三个字段；原始署名、拍摄时间、参数和未知字段原样保留。
      $cap2 = @{ zhname = $name; zhdesc = [string]$caption.zhdesc; caption_version = '2' }
      if (Write-BwImageMeta $path $cap2 -ReplaceCaption) { $global:BwCreditCache = @{}; $global:BwDisplayCache = @{} }
    }
  } catch {}
  return $path
}
# 2026-11-05: 已经躺在库里的"光写源名、不写画面"的旧图也自动补成中文描述名。
# 只认「随拍 / 真实摄影 / 维基共享 / 万象」这几个通用词; 已经是中文描述名的一律不动。
# 每个源目录在每个进程里只扫一次, 不拖慢换图, 也不动必应/聚焦两个老库。
function Invoke-BwSrcGenericNameFix([string]$dir) {
  if (-not $script:BWNameFixDone) { $script:BWNameFixDone = @{} }
  if ($script:BWNameFixDone.ContainsKey($dir)) { return }
  $script:BWNameFixDone[$dir] = $true
  if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return }
  try {
    # 每轮后台最多修两张，游标留在应用数据目录；失败也向后走，避免卡住后面的旧图。
    $cursor = Join-Path $global:BWRoot ('caption_cursor_' + (Get-BwHash $dir) + '.txt')
    $after = ''
    if (Test-Path -LiteralPath $cursor) { $after = [IO.File]::ReadAllText($cursor) }
    $files = @(Get-BwSrcFiles $dir | Sort-Object Name)
    $files = @($files | Where-Object { $_.Name -gt $after }) + @($files | Where-Object { $_.Name -le $after })
    $tried = 0
    foreach ($f in $files) {
      $m = Get-BwFileCredit $f.FullName
      if (-not $m -or $m.source_type -notin @('万象','随拍','维基共享','真实摄影')) { continue }
      $metaGeo = ''
      try { $metaGeo = Get-BwGeoLabel ((([string]$m.origname) + ' ' + ([string]$m.desc) + ' ' + ([string]$m.cats))) } catch {}
      # 2026-11-09: 干净短名(含三要素合格名)一律跳过, 游标不空转、也不把好名交给重算改坏。
      if ($m.caption_version -eq '2' -and
          ((Test-BwCleanZhName ([string]$m.zhname)) -or (Test-BwNameTriad ([string]$m.zhname) '' $metaGeo))) { continue }
      [void](Set-BwSrcDescriptiveName $f.FullName)
      [IO.File]::WriteAllText($cursor, $f.Name, [Text.UTF8Encoding]::new($false))
      $tried++
      if ($tried -ge 2) { break }
    }
  } catch {}
}
# ---- 图源的"搜索 / 取图"两个钩子 (新图源要接的两个函数) ----
# [暂未启用 —— 等合适的图源] 目前 Get-BwSourceDefs 是空表, 这两个函数不会被调用。
# 加新图源时照下面这个形状写:
#   Get-BwSrcCandidates $key $kw -> 返回候选数组, 每条至少要有 id(去重键) 与 title; 需要再取一次
#                                  接口才拿得到图片地址的源, 可以在这里顺手带上 href 之类的中间信息。
#   取图那一侧 -> 由候选返回 @{ url = 图片直链; title = 标题; link = 详情页; copy = 版权说明 }
#                 (挑不到图就返回 $null, 抓取循环会当成"这一条跳过"继续下一条)。
# 下面两个函数就是这两个钩子的分发点: 一个源一个分支即可。
function Get-BwSrcCandidates([string]$key, [string]$kw) {
  if ($key -eq 'commons') { return Get-BwCommonsCandidates $kw }
  if ($key -eq 'picsum')  { return Get-BwPicsumCandidates $kw }
  return @()
}
function Get-BwSrcAsset([string]$key, $item) {
  if ($key -eq 'commons') {
    # 署名从简: 授权 + 作者 + 来源, 不啰嗦(规避版权投诉); 与必应/聚焦同一套 metadata 写法
    $copy = [string]$item.lic
    if ($item.artist) { $copy = $copy + ' · ' + $item.artist }
    $copy = $copy + ' · 万象'
    return [PSCustomObject]@{ url = [string]$item.thumb; title = [string]$item.title; link = [string]$item.link; copy = $copy; shot = [string]$item.shot; author = ([string]$item.artist).Trim(); camera = ([string]$item.camera).Trim();
      origname = [string]$item.origname; desc = [string]$item.desc; cats = [string]$item.cats; gps = [string]$item.gps; expo = [string]$item.expo; uploaded = [string]$item.uploaded; honor = [string]$item.honor }
  }
  if ($key -eq 'picsum') {
    # 2026-11-06: 随拍已换成 Commons 摄影图, 署名按合规四项写(作品名/作者/许可/来源)。
    $cp = [string]$item.lic
    if (-not $cp) { $cp = 'Wikimedia Commons' }
    if ($item.artist) { $cp = $cp + ' · ' + ([string]$item.artist).Trim() }
    $cp = $cp + ' · 随拍'
    return [PSCustomObject]@{ url = [string]$item.thumb; title = [string]$item.title; link = [string]$item.link; copy = $cp; shot = [string]$item.shot; author = ([string]$item.artist).Trim(); camera = ([string]$item.camera).Trim();
      origname = [string]$item.origname; desc = [string]$item.desc; cats = [string]$item.cats; gps = [string]$item.gps; expo = [string]$item.expo; uploaded = [string]$item.uploaded; honor = [string]$item.honor }
  }
  return $null
}
# ---- 万象 (Wikimedia Commons) 图源 ----
# 免 Key、国内可达、自由授权(CC0 / CC BY / CC BY-SA)。国家地理风格主题池见 Get-BwSourceDefs 的 DefaultKw。
# 候选阶段就按"裁成 16:9 后有效宽 >= 2560(2.5K 档)、仅自由授权"过滤; 下载阶段再由流水线量真实像素复核。
# 2026-11-05: 万象(Commons) 的 extmetadata 里本来就有作品名 / 描述 / 分类,
# 用一张离线英中主体词典把它翻成"描述画面内容"的中文名 —— 零成本、零联网、不拖慢下载。
# 匹配不到主体词就返回空串, 由调用方回退到中文搜索关键词, 绝不硬编一个错名字。
# 2026-11-06 用户「你编的名字只能靠图片说内容, 不像必应/聚焦把国家、地理名称都标出来」
# + 「把原始文件名翻译成中文」。Commons 作品名里本来就写着 Aarhus / Kraków / Laos / Quebec
# 这类国家与地名, 旧词典只认 18 个大区词, 大部分图被压成「老城·灰调光影」这种空名。
# 这里做一张离线「国家·城市/地标」两级表: 具体地名优先, 认不到再退到国家, 再认不到返回空,
# 由 Get-BwSubjectName 保留原主体名 —— 绝不硬编一个错地名。全程本地, 不联网、零成本。
# 词典键的整词匹配。2026-11-06 实测「Llyn Ogwen Milky Way」被写成「英国奥格温湖的街道」：
# 介绍里的 valley 撞上了主体词 alley。旧写法 `$t -match $k` 是纯子串匹配，
# 表里所有短词都有这个风险(erg 撞 organic、zoo 撞 zoology)。
# 这里只在整条键的两端加「前后不能是字母数字」的断言，键内部该有的 .? \. \b 一律不动。
function Get-BwWordRe([string]$k) {
  if (-not $k) { return '(?!)' }
  return '(?<!\w)(?:' + $k + ')(?!\w)'
}
function Get-BwGeoLabel([string]$text) {
  if (-not $text) { return '' }
  $t = ([string]$text).ToLower()
  # 具体地名 -> 「国家·城市/地标」, 越长越具体的排越前
  $places = @(
    # 万象(自然/地理)常见地标: 原始作品名里通常直接写着 Goðafoss / Abisko / Ladakh,
    # 优先认这些, 才能让「冰岛·戈达福斯」「瑞典·阿比斯库」这种国家+地标进到名字里。
    @{ 'goðafoss|godafoss' = '冰岛·戈达福斯' },
    @{ 'abisko|torneträsk|tornetrask' = '瑞典·阿比斯库' },
    @{ 'ladakh' = '印度·拉达克' },
    @{ 'merzouga' = '摩洛哥·梅尔祖卡' },
    @{ 'douz|houidhat' = '突尼斯·杜兹' }, @{ 'toujane' = '突尼斯·图雅内' },
    @{ 'tasmania|tasman sea|southwest national park' = '澳大利亚·塔斯马尼亚' },
    @{ 'brisbane|manly boat harbour' = '澳大利亚·布里斯班' },
    @{ 'bryce canyon|navajo trail' = '美国·布莱斯峡谷' },
    @{ 'þingvellir|thingvellir' = '冰岛·辛格维利尔' },
    @{ 'neuenbürg|neuenburg' = '德国·诺伊恩堡' },
    @{ 'donaghadee' = '英国·多纳哈迪' },
    # 2026-11-06 库里实测：这几张的页面原文写着地名、表里却没有，名字就缺了国家。
    # 只收能对着页面原文核实的地方：帕拉纳尔山是 ESO 甚大望远镜所在地（智利），
    # 林姆尼港野生动物园在英格兰肯特郡（英国）。
    @{ 'cerro paranal|paranal' = '智利·帕拉纳尔山' },
    @{ 'port lympne' = '英国·林姆尼港' },
    @{ 'bangkok' = '泰国·曼谷' },
    # Commons 原名 "Ayuntamiento, La Coruña, España"，介绍写明市政厅位于 María Pita Square。
    @{ 'la coruña|a coruña|coru[ñn]a' = '西班牙·拉科鲁尼亚' },
    @{ 'köln|cologne' = '德国·科隆' },
    @{ 'norderney' = '德国·诺德奈岛' },
    @{ 'zürizoo|zurizoo|zoo zürich|zurich zoo' = '瑞士·苏黎世' },
    @{ 'aurora australis|antarctic' = '南极' },
    @{ 'lofoten' = '挪威·罗弗敦' }, @{ 'svalbard' = '挪威·斯瓦尔巴' },
    @{ 'faroe|føroyar' = '丹麦·法罗群岛' }, @{ 'greenland' = '丹麦·格陵兰' },
    @{ 'dolomites|dolomiti' = '意大利·多洛米蒂' }, @{ 'matterhorn' = '瑞士·马特洪峰' },
    @{ 'yosemite' = '美国·优胜美地' }, @{ 'yellowstone' = '美国·黄石' },
    @{ 'grand canyon' = '美国·大峡谷' }, @{ 'banff|jasper' = '加拿大·落基山' },
    @{ 'torres del paine' = '智利·百内国家公园' }, @{ 'atacama' = '智利·阿塔卡马' },
    @{ 'serengeti' = '坦桑尼亚·塞伦盖蒂' }, @{ 'kruger' = '南非·克鲁格' },
    @{ 'galapagos|galápagos' = '厄瓜多尔·加拉帕戈斯' },
    @{ 'kilimanjaro' = '坦桑尼亚·乞力马扎罗' }, @{ 'mount fuji|fujisan' = '日本·富士山' },
    @{ 'everest|sagarmatha' = '尼泊尔·珠穆朗玛峰' },
    @{ 'namib|namibia' = '纳米比亚·纳米布沙漠' },
    @{ 'uluru|ayers rock' = '澳大利亚·乌鲁鲁' },
    @{ 'great barrier reef' = '澳大利亚·大堡礁' },
    @{ 'milford sound|fiordland' = '新西兰·米尔福德峡湾' },
    @{ 'liverpool street|exchange square' = '英国·伦敦' },
    @{ 'lower manhattan|jersey city|little island' = '美国·纽约' },
    @{ 'minato' = '日本·东京港区' },
    # 2026-11-12 安吉利斯港图: 页面说明 "Port Angeles Wharf"(美国华盛顿州安吉利斯港), 分类
    # "Pt Angeles Wharf"。旧词典一条不认 -> 显示层派生为空 -> 回吐旧名「安吉利斯港码头」(无国家)。
    # 浏览器机翻会把 Port Angeles 误作「洛杉矶」, 绝不用浏览器译文, 只认页面原文罗马字。
    @{ 'port angeles|pt angeles' = '美国·安吉利斯港' },
    # 2026-11-12 松山竞轮场图: Commons 分类写 "Yodo, Matsuyama", 作品名 "Matsuyama Bicycle Race",
    # 全是罗马字, 旧词典一条都不认。补这两条让文本线先认出, 不必等到坐标兜底。
    @{ 'matsuyama' = '日本·松山' }, @{ 'yodo' = '日本·松山淀区' },
    @{ 'tokyo' = '日本·东京' }, @{ 'kyoto' = '日本·京都' }, @{ 'osaka' = '日本·大阪' },
    @{ 'aarhus|århus' = '丹麦·奥胡斯' },
    @{ 'quebec city|quebec' = '加拿大·魁北克城' },
    @{ 'kraków|krakow' = '波兰·克拉科夫' },
    @{ 'champasak' = '老挝·占巴塞' },
    @{ 'corfu' = '希腊·科孚' },
    @{ 'birmingham' = '英国·伯明翰' },
    @{ 'london' = '英国·伦敦' },
    @{ 'new york city|new york|manhattan|brooklyn' = '美国·纽约' },
    @{ 'san francisco' = '美国·旧金山' }, @{ 'los angeles' = '美国·洛杉矶' },
    @{ 'chicago' = '美国·芝加哥' }, @{ 'toronto' = '加拿大·多伦多' },
    @{ 'vancouver' = '加拿大·温哥华' },
    @{ 'paris' = '法国·巴黎' }, @{ 'amsterdam' = '荷兰·阿姆斯特丹' },
    @{ 'venice|venezia' = '意大利·威尼斯' }, @{ 'florence|firenze' = '意大利·佛罗伦萨' },
    @{ 'rome|roma' = '意大利·罗马' }, @{ 'barcelona' = '西班牙·巴塞罗那' },
    @{ 'lisbon|lisboa' = '葡萄牙·里斯本' }, @{ 'prague|praha' = '捷克·布拉格' },
    @{ 'vienna|wien' = '奥地利·维也纳' }, @{ 'budapest' = '匈牙利·布达佩斯' },
    @{ 'berlin' = '德国·柏林' }, @{ 'munich|münchen' = '德国·慕尼黑' },
    @{ 'zurich|zürich' = '瑞士·苏黎世' }, @{ 'copenhagen|københavn' = '丹麦·哥本哈根' },
    @{ 'stockholm' = '瑞典·斯德哥尔摩' }, @{ 'oslo' = '挪威·奥斯陆' },
    @{ 'helsinki' = '芬兰·赫尔辛基' }, @{ 'reykjavik|reykjavík' = '冰岛·雷克雅未克' },
    @{ 'edinburgh' = '英国·爱丁堡' }, @{ 'dublin' = '爱尔兰·都柏林' },
    @{ 'moscow' = '俄罗斯·莫斯科' }, @{ 'istanbul' = '土耳其·伊斯坦布尔' },
    @{ 'hong kong' = '中国香港' }, @{ 'shanghai' = '中国·上海' },
    @{ 'beijing' = '中国·北京' }, @{ 'seoul' = '韩国·首尔' },
    @{ 'singapore' = '新加坡·新加坡' }, @{ 'sydney' = '澳大利亚·悉尼' },
    @{ 'melbourne' = '澳大利亚·墨尔本' }, @{ 'marrakech|marrakesh' = '摩洛哥·马拉喀什' },
    @{ 'cairo' = '埃及·开罗' }, @{ 'dubai' = '阿联酋·迪拜' },
    @{ 'rio de janeiro' = '巴西·里约热内卢' }, @{ 'buenos aires' = '阿根廷·布宜诺斯艾利斯' },
    # 2026-11-06 用户「所有的照片都要按照页面真实描述改名字」：库里的图一个个对着
    # 页面原文核过，这些地名原来一个都没进表，于是被别的国家/区域词抢走了
    # （克里特岛的峡谷被认成「德国·诺伊恩堡」、新西兰的雾林被认成「德国」）。
    # 具体地名一律排在通用词前面，认到就停。
    @{ 'lysekil' = '瑞典·吕塞基尔' },
    @{ 'holländaröd|hollandarod|brofjorden' = '瑞典·吕塞基尔' },
    @{ 'kourtaliotiko|finikas' = '希腊·克里特岛' },
    @{ 'crete|κρήτη' = '希腊·克里特岛' },
    @{ 'bridge of oich|oich' = '英国·苏格兰奥伊赫桥' },
    @{ 'upper silesia|prószków|proskau|pruszkow' = '波兰·上西里西亚' },
    @{ 'bryant range' = '新西兰·布赖恩特山脉' },
    @{ 'garni canyon|azat' = '亚美尼亚·加尼峡谷' },
    @{ 'armenia' = '亚美尼亚' },
    @{ 'south yuba|nevada city' = '美国·加州内华达城' },
    @{ 'måbødalen|mabodalen|eidfjord' = '挪威·埃德峡湾' },
    @{ 'altaussee' = '奥地利·阿尔陶塞湖' },
    @{ 'boat harbour' = '澳大利亚·塔斯马尼亚' },
    # 2026-11-06 66 张实测里最后几张没进表的地名。漏一个就是一张坏名字:
    # Llyn Ogwen 认不出湖, 旧代码把它连同 Milky Way 写成「银河娱乐城」;
    # Shoreline Park 认不出, 就退成「山峦」; Kisumu 认不出, 名字里连国家都没了。
    @{ 'llyn ogwen|ogwen valley' = '英国·奥格温湖' },
    @{ 'shoreline park' = '美国·加州山景市' },
    @{ 'kisumu' = '肯尼亚·基苏木' },
    @{ 'crissy field' = '美国·旧金山克里西菲尔德' },
    @{ 'robson valley|mount robson' = '加拿大·罗布森山谷' },
    @{ 'esplanade bridge|marine bay' = '新加坡·滨海湾' },
    @{ 'flinders lane|russell street' = '澳大利亚·墨尔本' },
    # 2026-11-12 用户截图核对 Commons 原页：Kamchatka / Avachinsky 必须进具体地名表，
    # 否则只认到 Russia 一只国家，名字退成「俄罗斯的火山熔岩」，具体火山口丢了。
    @{ 'kamchatka|堪察加' = '俄罗斯·堪察加半岛' }
  )
  # 只写了国家没写城市时的兜底
  $countries = @(
    @{ 'denmark' = '丹麦' }, @{ 'laos' = '老挝' }, @{ 'poland' = '波兰' },
    @{ 'greece' = '希腊' }, @{ 'japan' = '日本' }, @{ 'canada' = '加拿大' },
    @{ 'united kingdom|england|britain' = '英国' }, @{ 'scotland' = '苏格兰' },
    @{ 'wales' = '威尔士' }, @{ 'united states|u\.s\.a\.|usa' = '美国' },
    @{ 'france' = '法国' }, @{ 'germany' = '德国' }, @{ 'italy' = '意大利' },
    @{ 'spain' = '西班牙' }, @{ 'portugal' = '葡萄牙' },
    @{ 'netherlands|holland' = '荷兰' }, @{ 'czech' = '捷克' },
    @{ 'austria' = '奥地利' }, @{ 'switzerland' = '瑞士' },
    @{ 'sweden' = '瑞典' }, @{ 'norway' = '挪威' }, @{ 'finland' = '芬兰' },
    @{ 'iceland' = '冰岛' }, @{ 'ireland' = '爱尔兰' }, @{ 'russia' = '俄罗斯' },
    @{ 'turkey' = '土耳其' }, @{ 'china' = '中国' }, @{ 'korea' = '韩国' },
    @{ 'india' = '印度' }, @{ 'australia' = '澳大利亚' }, @{ 'brazil' = '巴西' },
    @{ 'argentina' = '阿根廷' }, @{ 'mexico' = '墨西哥' }, @{ 'egypt' = '埃及' },
    @{ 'morocco' = '摩洛哥' }, @{ 'uae|emirates' = '阿联酋' },
    @{ 'thailand' = '泰国' }, @{ 'vietnam' = '越南' }, @{ 'indonesia' = '印尼' },
    @{ 'new zealand' = '新西兰' }, @{ 'antarctica' = '南极' }, @{ 'singapore' = '新加坡' },
    @{ 'mauritania' = '毛里塔尼亚' }, @{ 'mali' = '马里' }, @{ 'tunisia' = '突尼斯' },
    @{ 'tanzania' = '坦桑尼亚' }, @{ 'chile' = '智利' }, @{ 'peru' = '秘鲁' },
    @{ 'nepal' = '尼泊尔' }, @{ 'ecuador' = '厄瓜多尔' }, @{ 'south africa' = '南非' },
    @{ 'namibia' = '纳米比亚' }, @{ 'greenland' = '格陵兰' },
    # 2026-11-06 66 张实测补: 这批国家页面里写得很直白, 表里却没有,
    # 于是「Kisumu City, Kenya」只剩「城市天际线」, 国家地理整个丢了。
    @{ 'kenya' = '肯尼亚' }, @{ 'ethiopia' = '埃塞俄比亚' }, @{ 'nigeria' = '尼日利亚' },
    @{ 'ghana' = '加纳' }, @{ 'senegal' = '塞内加尔' }, @{ 'algeria' = '阿尔及利亚' },
    @{ 'libya' = '利比亚' }, @{ 'sudan' = '苏丹' }, @{ 'mozambique' = '莫桑比克' },
    @{ 'zimbabwe' = '津巴布韦' }, @{ 'zambia' = '赞比亚' }, @{ 'botswana' = '博茨瓦纳' },
    @{ 'madagascar' = '马达加斯加' }, @{ 'uganda' = '乌干达' }, @{ 'rwanda' = '卢旺达' },
    @{ 'pakistan' = '巴基斯坦' }, @{ 'srilanka|sri lanka' = '斯里兰卡' },
    @{ 'myanmar' = '缅甸' }, @{ 'cambodia' = '柬埔寨' }, @{ 'malaysia' = '马来西亚' },
    @{ 'philippines' = '菲律宾' }, @{ 'mongolia' = '蒙古' },
    @{ 'kazakhstan' = '哈萨克斯坦' }, @{ 'uzbekistan' = '乌兹别克斯坦' },
    @{ 'georgia' = '格鲁吉亚' }, @{ 'azerbaijan' = '阿塞拜疆' },
    @{ 'israel' = '以色列' }, @{ 'jordan' = '约旦' }, @{ 'lebanon' = '黎巴嫩' },
    @{ 'saudi arabia' = '沙特阿拉伯' }, @{ 'iran' = '伊朗' }, @{ 'iraq' = '伊拉克' },
    @{ 'colombia' = '哥伦比亚' }, @{ 'venezuela' = '委内瑞拉' }, @{ 'bolivia' = '玻利维亚' },
    @{ 'uruguay' = '乌拉圭' }, @{ 'costa rica' = '哥斯达黎加' }, @{ 'panama' = '巴拿马' },
    @{ 'cuba' = '古巴' }, @{ 'jamaica' = '牙买加' },
    @{ 'croatia' = '克罗地亚' }, @{ 'serbia' = '塞尔维亚' }, @{ 'bosnia' = '波黑' },
    @{ 'albania' = '阿尔巴尼亚' }, @{ 'bulgaria' = '保加利亚' }, @{ 'romania' = '罗马尼亚' },
    @{ 'hungary' = '匈牙利' }, @{ 'slovakia' = '斯洛伐克' }, @{ 'slovenia' = '斯洛文尼亚' },
    @{ 'estonia' = '爱沙尼亚' }, @{ 'latvia' = '拉脱维亚' }, @{ 'lithuania' = '立陶宛' },
    @{ 'ukraine' = '乌克兰' }, @{ 'belarus' = '白俄罗斯' }, @{ 'belgium' = '比利时' },
    @{ 'luxembourg' = '卢森堡' }, @{ 'malta' = '马耳他' }, @{ 'cyprus' = '塞浦路斯' }
  )
  # 连国家都没写、只写了大地理区时也留一个地名, 不硬编画面内容
  $regions = @(
    @{ 'sahara' = '撒哈拉' }, @{ 'himalaya' = '喜马拉雅' }, @{ 'alps' = '阿尔卑斯' },
    @{ 'amazon' = '亚马孙' }, @{ 'patagonia' = '巴塔哥尼亚' }, @{ 'arctic' = '北极' },
    @{ 'andes' = '安第斯' }, @{ 'gobi' = '戈壁' }, @{ 'tibet' = '青藏高原' }
  )
  foreach ($h in $places) {
    foreach ($k in @($h.Keys)) { if ($t -match (Get-BwWordRe $k)) { return [string]$h[$k] } }
  }
  # 美国/加拿大的页面经常只写州和省、不写国家，而州名在系统的国家表里认不出来，
  # 结果名字里一个国家地理都没有。州名一律连着国家一起写，不凭空造地名。
  # 只收页面上出现频率高、又不会跟别的词撞车的：内华达山脉(Sierra Nevada)、
  # 华盛顿特区(Washington, D.C.)这种歧义写法这里不认，交给上面那张具体地名表。
  $states = @(
    @{ 'california' = '美国·加州' }, @{ 'oregon' = '美国·俄勒冈州' },
    @{ 'utah' = '美国·犹他州' }, @{ 'arizona' = '美国·亚利桑那州' },
    @{ 'colorado' = '美国·科罗拉多州' }, @{ 'texas' = '美国·得克萨斯州' },
    @{ 'florida' = '美国·佛罗里达州' }, @{ 'pennsylvania' = '美国·宾夕法尼亚州' },
    @{ 'massachusetts' = '美国·马萨诸塞州' }, @{ 'vermont' = '美国·佛蒙特州' },
    @{ 'minnesota' = '美国·明尼苏达州' }, @{ 'michigan' = '美国·密歇根州' },
    @{ 'wisconsin' = '美国·威斯康星州' }, @{ 'alaska' = '美国·阿拉斯加' },
    @{ 'hawaii' = '美国·夏威夷' }, @{ 'yosemite|sierra nevada' = '美国·加州' },
    @{ 'british columbia' = '加拿大·不列颠哥伦比亚省' }, @{ 'alberta' = '加拿大·阿尔伯塔省' },
    @{ 'ontario' = '加拿大·安大略省' }, @{ 'nova scotia' = '加拿大·新斯科舍省' },
    @{ 'newfoundland' = '加拿大·纽芬兰' }
  )
  foreach ($h in $states) {
    foreach ($k in @($h.Keys)) { if ($t -match (Get-BwWordRe $k)) { return [string]$h[$k] } }
  }
  foreach ($h in $countries) {
    foreach ($k in @($h.Keys)) {
      if ($t -match (Get-BwWordRe $k)) {
        $c = [string]$h[$k]
        # 2026-11-06: 只写国家会让「摩洛哥的沙漠」看不出是哪片沙漠。
        # 原题里同时写了大地理区(撒哈拉/喜马拉雅/阿尔卑斯…)时一起带出来,
        # 变成「摩洛哥撒哈拉」「毛里塔尼亚撒哈拉」—— 用户要的就是地理元素尽量全。
        foreach ($rh in $regions) {
          foreach ($rk in @($rh.Keys)) { if ($t -match (Get-BwWordRe $rk)) { return ($c + [string]$rh[$rk]) } }
        }
        return $c
      }
    }
  }
  foreach ($h in $regions) {
    foreach ($k in @($h.Keys)) { if ($t -match (Get-BwWordRe $k)) { return [string]$h[$k] } }
  }
  return ''
}

# 2026-11-06 用户「没必要非要按必应的方式命名，只要通顺、说明内容就行，可以发挥想象力」
# + 「要比必应的命名更好」+「图片太海量了，不标注国家地理根本不知道是哪里」。
# 必应/聚焦的毛病: 150/200 张里只有 11% / 6% 带地名, 大量是「渴了吗」这种谜语;
# 必应新版多段式又在面板上只显示第一段, 地名全被吞掉。这里改成一句连贯中文短句:
# 国家 + 具体地名 + 时间光景 + 画面主体, 单段成句, 面板能整句显示。
# 信息仍全部来自 Commons 原始元数据(经 Get-BwGeoLabel / 主体词典), 不编造地名与主体;
# 「想象力」只用于措辞与句式, 不用于编事实。
function Get-BwFlowName([string]$geo, [string]$sub, [string]$mod) {
  $place = ([string]$geo) -replace '·', ''
  # 2026-11-06: 地名表里「国家·城市」两截写成同一个词时(新加坡·新加坡), 去掉「·」就连着读两遍。
  $segs = @(([string]$geo) -split '·' | Where-Object { $_ })
  $uniq = @()
  foreach ($s in $segs) { if (-not $uniq -or [string]$uniq[-1] -ne [string]$s) { $uniq += $s } }
  $place = ($uniq -join '')
  # 2026-11-06 用户「你不要看词典补充名字，你要每张照片在网站上的介绍」：
  # 以前认不出主体就填一个「风景」顶上，等于凭空给照片起了个空名。
  # 现在认不出就返回空串，让上游退回照片自己的作品名 —— 宁可英文原名，也不编。
  if (-not $sub) { return '' }
  if (-not $place) { return $sub }
  # 主体里已经写了这个城市时, 别把地名重复一遍
  $city = ''
  if ($uniq.Count -gt 0) { $city = [string]$uniq[$uniq.Count - 1] }
  if ($city -and ($sub -like ('*' + $city + '*'))) {
    if ($uniq.Count -ge 2) { $place = (($uniq[0..($uniq.Count - 2)] -join '')) } else { $place = '' }
  }
  # 反方向也要挡: 地名末段自己就以主体词收尾时(美国·布莱斯峡谷 + 峡谷、
  # 英国·苏格兰奥伊赫桥 + 桥梁), 再缀一次「的+主体」就写成「美国布莱斯峡谷的峡谷」。
  # 地名已经把画面说完了, 名字就到地名为止。
  # 另外认一下「通名那一个字」：词典里地标常直接把桥/湖/港写进地名(奥伊赫桥、阿尔陶塞湖)，
  # 主体词却是双音节的「桥梁」「湖泊」，整词收尾对不上，照样会写成「奥伊赫桥的桥梁」。
  # 中文这类词的通名不一定在末尾(桥梁=桥+梁、湖泊=湖+泊)，所以给常见的几个另列一张表。
  $head = @{ '桥梁'='桥'; '湖泊'='湖'; '港口'='港'; '山峦'='山'; '海岛'='岛'; '海岸'='岸';
             '峡谷'='峡'; '河流'='河'; '教堂'='堂'; '古堡'='堡'; '灯塔'='塔'; '寺庙'='寺';
             '广场'='场'; '阶梯'='阶'; '街道'='街'; '步道'='道' }
  if ($city -and $sub) {
    $dup = $city.EndsWith($sub)
    if (-not $dup) {
      $h = [string]$head[[string]$sub]
      if ($h) { $dup = $city.EndsWith($h) }
    }
    if ($dup -and $city.Length -gt 1) { return $place }
  }
  $scene = [string]$sub
  if ($mod) {
    # 时间/光线类写成「…时分的」「…里的」, 视角/构图类直接缀在后面 —— 比标签串联顺口
    $tm = @{ '落日'='落日时分'; '晨光'='晨光里'; '夜色'='夜色中';
             '晨雾'='晨雾里'; '雾中'='雾中'; '雪后'='雪后'; '秋色'='秋色里' }
    $phrase = $tm[[string]$mod]
    if ($phrase) {
      if ($scene -notlike ('*' + $mod + '*')) { $r = $place + $phrase + '的' + $scene }
      else { $r = $place + '的' + $scene }
    } else {
      if ($scene -notlike ('*' + $mod + '*')) { $scene = $scene + $mod }
      $r = $place + '的' + $scene
    }
  } else {
    $r = $place + '的' + $scene
  }
  if ($r.Length -gt 48) { return '' }   # 宁可不叫，也不砍掉半个地名（28 字硬截切坏过国家/州名）
  return $r
}

function Get-BwSubjectName([string]$text, [string]$Prefer) {
  if (-not $text) { return '' }
  $t = ([string]$text).ToLower()
  # Geograph 那类页面的介绍是模板句：「This is a photo of scheduled monument number GD12345」
  # 「This is a photo of a listed building」。它是遗产编号说明，不是画面主体，
  # 留着会让「英国苏格兰奥伊赫桥」被认成「奥伊赫桥的纪念碑」。整句先洗掉。
  $t = [regex]::Replace($t, 'this is a photo of [^.]*?(?:monument|listed building|building of?\s?\w*\s?number)[^.]*', '')
  # 2026-11-06: 随拍换到 Commons 城市人文池, 新补一组人文主体词。
  # 两路分开排: 万象走自然优先, 随拍走人文优先 —— 否则城市图里的 "street"
  # 会把自然图抢成「街道」, 自然图里的 "coast" 又会把港口抢成「海岸」。
  $urban = @(
    # 2026-11-06: 具体地标 / 城市泛称排最前, 免得 "Little Island" 被自然词典的 island 抢成「海岛」,
    # 也免得 "City scene / Minato City" 这类整句作品名一个主体都认不出、地名跟着一起丢掉。
    @{ 'little island' = '小岛公园' },
    @{ 'lower manhattan|manhattan' = '城市天际线' },
    @{ 'city scene|inner city|city centre|city center|downtown' = '城市街景' },
    @{ 'neon' = '霓虹夜景' },
    @{ 'crab spider|spider|thomisidae' = '蜘蛛' },
    @{ 'bicycle lane|bike lane|cycleway|fahrradstraße|fahrradstrasse' = '自行车道' },
    @{ 'schlossgarten|palace garden|castle garden' = '宫殿花园' },
    @{ 'harbour|harbor|marina' = '港口' },
    @{ 'sailboat|yacht|ferry|boat|ship' = '船只' },
    @{ 'old town|historic centre|historic center' = '老城' },
    @{ 'market|bazaar|souq' = '市集' },
    @{ 'coffee|cafe|espresso' = '咖啡' },
    @{ 'bicycle|bike|cycling' = '自行车' },
    @{ 'subway|metro station|train station' = '车站' },
    @{ 'square|plaza' = '广场' },
    @{ 'facade|building exterior' = '建筑立面' },
    @{ 'skyline|cityscape|skyscraper' = '城市天际线' },
    @{ 'street|alley|lane|avenue' = '街道' },
    @{ 'staircase|stairs' = '阶梯' },
    @{ 'window' = '窗' },
    @{ 'city|urban|metropolis' = '城市景观' }
  )
  # hashtable 数组: 键是英文正则, 值是中文主体词。越具体的排越前。
  $nature = @(
    @{ 'snow leopard|panthera uncia' = '雪豹' },
    @{ 'aurora|northern light' = '极光' },
    @{ 'great barrier reef|coral reef' = '大堡礁珊瑚' },
    @{ 'milky way|galaxy|starry sky' = '银河星空' },
    @{ 'glacier|iceberg|ice cave' = '冰川浮冰' },
    @{ 'volcano|lava|eruption' = '火山熔岩' },
    @{ 'sand dune|dune' = '沙丘' },
    @{ 'canyon|gorge|ravine' = '峡谷' },
    @{ 'himalaya|everest' = '喜马拉雅雪山' },
    @{ 'waterfall|foss|cascade' = '瀑布' },
    @{ 'snow.?covered mountain|snowy peak|alps' = '雪山群峰' },
    @{ 'rainforest|forest|woodland|jungle' = '森林' },
    @{ 'lake|loch|reservoir' = '湖泊' },
    @{ 'coast|beach|seashore|ocean' = '海岸' },
    @{ 'island|isle' = '海岛' },
    @{ 'mountain|peak|cliff' = '山峦' },
    @{ 'river|stream' = '河流' },
    @{ 'tiger' = '猛虎' }, @{ 'lion' = '雄狮' }, @{ 'leopard' = '花豹' },
    @{ 'elephant' = '大象' }, @{ 'wolf|wolves' = '野狼' }, @{ 'bear' = '熊' },
    @{ 'fox' = '狐狸' }, @{ 'deer|stag|elk' = '鹿' }, @{ 'camel' = '骆驼' },
    @{ 'eagle|hawk|falcon' = '雄鹰' }, @{ 'penguin' = '企鹅' }, @{ 'whale' = '鲸' },
    @{ 'flamingo' = '火烈鸟' }, @{ 'butterfly' = '蝴蝶' }, @{ 'bird' = '飞鸟' },
    @{ 'wildlife|wild animal' = '野生动物' },
    @{ 'temple|pagoda|shrine' = '寺庙' }, @{ 'castle|fortress' = '古堡' },
    @{ 'cathedral|church|abbey' = '教堂' }, @{ 'lighthouse' = '灯塔' },
    @{ 'bridge|viaduct' = '桥梁' }, @{ 'skyline|cityscape|skyscraper' = '城市天际线' },
    @{ 'flower|blossom|bloom' = '花' }, @{ 'tree|pine|oak' = '树木' },
    @{ 'desert' = '沙漠' }
  )
  # 2026-11-06 用户「所有的照片都要按照页面真实描述改名字，包括以后的所有照片」：
  # 通用词典只认得出「峡谷/港口/街道」这种大类，页面原文里更具体的那个名词它抓不到，
  # 于是名字要么笼统要么被别的词抢走。这里单列一张「具体事物」表，排在最前面，
  # 只收页面介绍里真出现过的词，一条一条对得上中文，不猜。
  $specific = @(
    # 2026-11-12 用户截图核对 Commons 原页：页面写的是 Avachinsky Volcano / volcanic crater，
    # 不能退化成 nature 表里的「火山熔岩」；具体火山名优先于泛主体。
    @{ 'avachinsky|avacha volcano' = '阿瓦钦斯基火山口' },
    # 页面描述明确为 A Coruña 的 city hall / Municipal Palace；具体主体优先于 facade 泛称。
    @{ 'city hall|town hall|municipal palace|ayuntamiento' = '市政厅' },
    @{ 'wooden jetty|jetty|breakwater|groyne' = '防波堤' },
    @{ 'surf life saving|slsc' = '冲浪救生俱乐部' },
    @{ 'bicycle parking|bike parking|bicycle corral' = '自行车停放区' },
    @{ 'pedestrian and bicycle|bicycle route|bicycle path|bicycle lane|bike lane|cycleway|fahrradstraße|fahrradstrasse' = '自行车道' },
    @{ 'nordstrom|department store' = '商铺' },
    @{ 'scheduled monument|monument|memorial' = '纪念碑' },
    @{ 'old fortress|fortress|citadel' = '古堡' },
    @{ 'igloo' = '冰屋' },
    @{ 'caravan|camel train' = '骆驼队' },
    @{ 'flood|flooded' = '洪水' },
    @{ 'zoo|zoological' = '动物园' },
    @{ 'cafe|café' = '咖啡馆' },
    @{ 'snow leopard|panthera uncia' = '雪豹' },
    @{ 'himalaya' = '喜马拉雅群山' },
    @{ 'waterfall|foss|cascade' = '瀑布' },
    @{ 'gorge|ravine' = '峡谷' },
    @{ 'canyon' = '峡谷' },
    @{ 'dune|dunes|sand desert' = '沙丘' },
    @{ 'desert|desierto|erg\b' = '沙漠' },
    @{ 'new zealand bush|bush|rainforest|forest|woodland' = '森林' },
    @{ 'lake|loch|reservoir' = '湖泊' },
    @{ 'jetty|pier|quay|wharf' = '码头' },
    @{ 'harbour|harbor|marina' = '港口' },
    @{ 'crab spider|spider|thomisidae' = '蜘蛛' },
    @{ 'schlossgarten|palace garden|castle garden' = '宫殿花园' },
    @{ 'skyline|cityscape' = '城市天际线' },
    @{ 'facade|façade' = '建筑立面' },
    @{ 'station' = '车站' },
    @{ 'sailboat|yacht|ferry|boat|ship' = '船只' },
    @{ 'old town|historic centre|historic center' = '老城' },
    @{ 'street|alley|lane|avenue' = '街道' },
    @{ 'city scene|inner city|city centre|city center|downtown' = '街景' }
  )
  $subjects = @()
  if ($Prefer -eq 'urban') { $subjects = @($specific + $urban + $nature) } else { $subjects = @($specific + $nature + $urban) }
  $mods = @(
    @{ 'aerial|drone|bird.?s.?eye' = '航拍' },
    @{ 'sunset|dusk|golden hour|evening' = '落日' },
    @{ 'sunrise|dawn|morning' = '晨光' },
    @{ 'night|midnight|dark sky' = '夜色' },
    @{ 'fog|mist|misty|haze' = '雾中' },
    @{ 'winter|snowy|snowfall|snow.?covered' = '雪后' },
    @{ 'panorama|panoramic|wide view' = '全景' },
    @{ 'close.?up|portrait|head shot' = '特写' },
    @{ 'reflection|reflected|mirror' = '倒影' },
    @{ 'autumn|fall color' = '秋色' }
  )
  $geos = @(
    @{ 'iceland' = '冰岛' }, @{ 'sahara' = '撒哈拉' }, @{ 'himalaya|nepal|tibet' = '喜马拉雅' },
    @{ 'norway' = '挪威' }, @{ 'alps|switzerland' = '阿尔卑斯' }, @{ 'japan' = '日本' },
    @{ 'australia' = '澳洲' }, @{ 'antarctica' = '南极' }, @{ 'patagonia' = '巴塔哥尼亚' },
    @{ 'yellowstone' = '黄石' }, @{ 'china' = '中国' }, @{ 'scotland' = '苏格兰' },
    @{ 'new york|manhattan' = '纽约' }, @{ 'paris' = '巴黎' }, @{ 'london' = '伦敦' },
    @{ 'quebec' = '魁北克' }, @{ 'denmark|aarhus' = '丹麦' }, @{ 'brazil|porto alegre' = '巴西' },
    @{ 'tokyo' = '东京' }, @{ 'shanghai|beijing' = '中国' }
  )
  $sub = ''
  foreach ($h in $subjects) {
    foreach ($k in @($h.Keys)) { if ($t -match (Get-BwWordRe $k)) { $sub = [string]$h[$k]; break } }
    if ($sub) { break }
  }
  if (-not $sub) { return '' }
  # 先认原始作品名里的「国家·城市/地标」, 认不到再用上面那张老地名表兜底
  $geo = Get-BwGeoLabel $t
  if (-not $geo) {
    foreach ($h in $geos) {
      foreach ($k in @($h.Keys)) { if ($t -match (Get-BwWordRe $k)) { $geo = [string]$h[$k]; break } }
      if ($geo) { break }
    }
  }
  $mod = ''
  foreach ($h in $mods) {
    foreach ($k in @($h.Keys)) { if ($t -match (Get-BwWordRe $k)) { $mod = [string]$h[$k]; break } }
    if ($mod) { break }
  }
  # 不再用「国家·城市·主体」标签串联, 交给 Get-BwFlowName 写成一句通顺中文短句
  return (Get-BwFlowName $geo $sub $mod)
}
# 2026-11-07 2.5K 档: 超宽原图(W/H > 16/9)的缩略图裁成 16:9 后可能不到门槛, 白抓一张。
# 实测教训(2026-11-07): Commons 现在只放行预设宽度档, 把 thumburl 里的宽度改成
# 3507px 这类任意值会直接 400("Use thumbnail sizes listed on ..."); 而且请求 2560 档
# 实际可能给 3840px 的缩略图。所以不猜、不改 URL —— 直接读 thumburl 里的真实档位,
# 按它算出裁后有效宽: 够门槛就用这张已缓存的缩略图, 不够就走原图(12MB 上限),
# 太大的宁可不收, 由流水线自动换下一张。落盘时还会再量一次真实像素复核。
function Get-BwCommonsThumbUrl([psobject]$ii, [int]$iw, [int]$ih, [int]$minW) {
  if (-not $ii -or $iw -le 0 -or $ih -le 0) { return '' }
  if ($minW -le 0) { $minW = 2560 }
  $tu = ''
  if ($ii.thumburl) { $tu = [string]$ii.thumburl }
  if (-not $tu) { if ($ii.url) { return [string]$ii.url }; return '' }
  $tw = 0
  $m = [regex]::Match($tu, '/(\d+)px-')
  if ($m.Success) { $tw = [int]$m.Groups[1].Value }
  if ($tw -le 0) { $tw = $minW }
  $thumbH = [int][math]::Round([double]$tw * [double]$ih / [double]$iw)
  $thumbCrop = Get-BwCrop169Width $tw $thumbH
  if ($thumbCrop -ge $minW) { return $tu }
  $sz = 0
  try { $sz = [int]$ii.size } catch { $sz = 0 }
  if ($sz -gt 0 -and $sz -le 12582912 -and $ii.url) { return [string]$ii.url }
  return ''
}
function Get-BwCommonsCandidates([string]$kw) {
  $c = Get-BwConfig
  # 2026-11-08: 候选阶段就用屏幕比例算一次, 供下面的 16:9 提前闸复用。
  $scrSize = Get-BwScreenSize
  $srcAr = if ([int]$scrSize.H -gt 0) { [double]$scrSize.W / [double]$scrSize.H } else { 16.0 / 9.0 }
  $arSkip = 0
  $minW = Get-BwSrcMinWidth $c 'commons'
  $w = Get-BwSrcTargetWidth $c 'commons'
  # 万象图床对"请求宽度接近原图"的图会直接甩未缩放原图, 对大原图请求 3840 又会触发图床即时渲染,
  # 实测 6~7 千像素的原图 3840 档经常卡到连接中断(80s+)。封顶 2560: 既能拿到稳定的缓存缩略图
  # (2~3 MB, 20s 上下下完, 不挡后台补货), 又刚好等于 2.5K 档的满屏线。
  # 2026-11-07: 超宽原图靠下面按 1440*W/H 反推宽度另取, 不靠抬这个封顶。
  # 真要 4K 得连这里一起改, 并接受"个别大图会慢/失败、由流水线自动跳过换下一张"。
  if ($w -gt 2560) { $w = 2560 }
  if (($w -lt 1920) -or ($w -gt 8000)) { $w = 2560 }
  # 2026-11-07 晚: 荣誉池别名展开成完整检索式 + 持久游标(原来 generator=search 固定
  # 返回前 20 张, 配合「永不重复」账本几十轮就枯竭)。不是别名时关键词原样送检。
  $hq = Get-BwHonorQuery $kw
  if ($hq) {
    $q = $hq + ' filew:>' + [int]$minW
    $off = Get-BwSrcOffset $kw 50 'commons' 900
  } else {
    $q = [string]$kw
    $off = Get-BwSrcOffset $kw 50 'commons' 4950
  }
  $eq = [uri]::EscapeDataString($q)
  $api = ('https://commons.wikimedia.org/w/api.php?action=query&generator=search&gsrsearch=' + $eq +
          '&gsrnamespace=6&gsrlimit=50&gsroffset=' + $off + '&prop=imageinfo&iiprop=url%7Cmime%7Csize%7Cextmetadata%7Cmetadata&iiurlwidth=' + $w + '&format=json')
  $txt = Get-BwText $api 25
  if (-not $txt) { return @() }
  try { $j = $txt | ConvertFrom-Json } catch { return @() }
  $out = @()
  if (-not ($j -and $j.query -and $j.query.pages)) { return @() }
  foreach ($p in $j.query.pages.PSObject.Properties.Value) {
    if (-not $p.imageinfo) { continue }   # 2026-11-08 修: 搜索结果里偶有页面无 imageinfo(重定向/已删/NS6非图), 直接索引会抛"无法对 Null 数组进行索引"使整轮抓取中止
    $ii = $p.imageinfo[0]
    if (-not ($ii -and $ii.mime -match 'jpeg|png')) { continue }
    $iw = [int]$ii.width; $ih = [int]$ii.height
    if ($iw -lt [int]$minW -or $ih -le 0) { continue }              # 小图不要(不妥协)
    # 2026-11-07: 改成「裁成 16:9 后有效宽 >= 门槛(默认 2560)」(见 Get-BwCrop169Width)。
    # 旧的 1.4~1.9 比例窗口把 3:2 风光 / 4:3 / 方图 / 竖构图的高分原图全错杀了, 而桌面壁纸
    # 本来就是填充裁切; 新口径只看裁完还剩多少像素, 超长卷一类裁完不够宽的照样挡掉。
    # 用配置里的 $minW 而不是写死 2560: 门槛、取图决策、落盘复核三处永远是同一个数。
    if ((Get-BwCrop169Width $iw $ih) -lt [int]$minW) { continue }
    # 2026-11-08 用户「只收 16:9」: 用 Commons 返回的真实宽高在候选阶段提前筛掉非 16:9,
    # 不再「抓页面 + 翻译 + 下载完再拒」(一轮 3~4 分钟、新增 0 张的主因)。
    if (-not (Test-BwAspectFit ([double]$iw / [double]$ih) $srcAr)) { $arSkip++; continue }
    $lic = ''
    if ($ii.extmetadata -and $ii.extmetadata.LicenseShortName) { $lic = [string]$ii.extmetadata.LicenseShortName.value }
    $lu = $lic.ToUpper()
    if ($lu -notmatch 'CC0|PUBLIC DOMAIN|CC-BY|CC BY') { continue } # 仅自由授权
    # 2026-11-06 尊重作者的拍摄时间: 没有 DateTimeOriginal 的候选直接跳过, 不拿下载日冒充。
    $shot = ''
    if ($ii.extmetadata -and $ii.extmetadata.DateTimeOriginal) { $shot = Get-BwShotDate ([string]$ii.extmetadata.DateTimeOriginal.value) }
    if (-not $shot) { continue }
    # 2026-11-29 用户「没图片就去找图片」：原图几十 MB 的巨图实测连 90 秒都下不完，
    # 一张就把整次换图的预算吃光（15:14 那轮 0 新增就是被它拖死的）。口径不变（原始文件
    # 一个像素都不动），只是不当场下巨图 —— 跳过它继续往后找，命中率才上得来。
    $rawSizeB = 0
    try { $rawSizeB = [long]$ii.size } catch { $rawSizeB = 0 }
    if (($rawSizeB -gt 0) -and ($rawSizeB -gt 28000000)) {
      Log ('原图过大(' + [int]($rawSizeB / 1048576) + ' MB), 不当场下载, 换下一张: ' + ([string]$p.title -replace '^File:', ''))
      continue
    }
    # 标准缩略图 / 超宽图按高度反推的档位 / 超长卷走原图, 见 Get-BwCommonsThumbUrl。
    # 2026-11-08 用户「原汁原味, 原始图片文件一个像素都不动」: 直接取 Commons 页面原图 url,
    # 不再请求 2560/3840 缩略图。尺寸门槛按 API 返回的原始文件宽高(iw/ih)判。
    $thumb = [string]$ii.url
    if (-not $thumb) { $thumb = Get-BwCommonsThumbUrl $ii $iw $ih ([int]$minW) }
    if (-not $thumb) { continue }
    # 图床对"请求宽度接近/超过原图"的图会直接甩未缩放原图(upload.wikimedia.org),
    # 实测 4~5 MB 要 25~50 秒; 已经缩放缓存好的(thumb.wikimedia.org)只有 0.3~3 MB、8~20 秒。
    # 两者都过同一道真实像素门槛, 画质没让步 —— 只是把快的排前面, 慢的留作兜底。
    $scaled = [bool]($thumb -match 'thumb\.wikimedia\.org')
    $artist = ''
    if ($ii.extmetadata -and $ii.extmetadata.Artist) { $artist = ([string]$ii.extmetadata.Artist.value -replace '<[^>]+>', '') }
    # 2026-11-05: 作品名 / 描述 / 分类都是主体级英文描述, 离线翻成中文主体名。
    $rawDesc = ''
    try {
      $em = $ii.extmetadata
      if ($em) {
        foreach ($fnm in @('ObjectName','ImageDescription','Categories')) {
          $pr = $em.PSObject.Properties[$fnm]
          if ($pr -and $pr.Value) { $rawDesc += ' ' + (([string]$pr.Value.value) -replace '<[^>]+>', ' ') }
        }
      }
    } catch {}
    $titleTxt = $rawDesc + ' ' + ([string]$p.title -replace '^File:', '')
    $subj = Get-BwSubjectName $titleTxt
    $geoTag = Get-BwGeoLabel $titleTxt
    # 2026-11-06 用户「这些名字基本都是看图编文字的产物」：认不出主体时**绝不再拿搜索关键词当名字**
    # —— 关键词是「英国的桥梁」这种主题词，跟这张照片没有关系（库里真出现过一张蜘蛛被叫成"英国的桥梁"）。
    # 认不出就留空，由 Get-BwSrcName 退回照片自己的作品名。
    if (-not $subj) { $subj = '' }
    $extra = Get-BwMetaExtra $ii $ii.extmetadata
    # 2026-11-08 两道入库硬闸(用户「严格按照荣誉池的规定选图片」+「手机品牌不能入池」):
    #   ① EXIF 器材或页面 "Taken with ..." 分类里出现手机品牌 -> 一律不入池;
    #   ② 走的是荣誉检索式, 但页面 Categories 里没有真实获奖/决赛分类 -> 不入池
    #      (deepcategory 池里混着参赛图, 不能因为「搜到它」就当获奖图收下)。
    $camVal = Get-BwCameraModel $ii.metadata
    if (Test-BwPhoneGear $camVal ([string]$extra.cats)) {
      Log ('手机品牌器材, 不入池: ' + ([string]$p.title -replace '^File:', '') + ' [' + $camVal + ']')
      continue
    }
    if (Test-BwScanGear $camVal ([string]$extra.cats)) {
      Log ('底片/扫描仪器材(原生不锐), 不入池: ' + ([string]$p.title -replace '^File:', '') + ' [' + $camVal + ']')
      continue
    }
    $honorVal = Get-BwHonorLabel ([string]$extra.cats)
    # deepcategory 精选池: Wikimedia 搜索已保证图片在分类树里, 不再要求图片自己挂父类标签
    if (-not $honorVal -and $kw -eq '精选自然') { $honorVal = 'Commons 精选自然' }
    if (-not $honorVal -and $kw -eq '精选建筑') { $honorVal = 'Commons 精选建筑' }
    # 2026-12-18 修: 上面两条写死只认「精选自然/精选建筑」, 而这次扩到 18 条评审词后,
    # 精选风景/山脉/湖泊/日落/海岸/森林、优质风景/山脉/湖泊/日落/山谷/瀑布/海岸/雪景、
    # 优质楼宇/城堡、精选桥梁 这些检索式命中的图, 页面分类叫 "Featured pictures of mountains"
    # 而不是 "Winners of Wiki Loves X", Get-BwHonorLabel 认不出来 -> 被下一行当成
    # 「页面无真实获奖分类」挡掉。实测「精选风景」50 张过完其它闸还剩 12 张、最终候选 0 张。
    # 评审池(Featured/Quality)本身就是社群评审结果, 按检索式类型直接给标识。
    if (-not $honorVal -and $hq) {
      if ($hq -match '(?i)Featured pictures?') { $honorVal = 'Commons 精选' }
      elseif ($hq -match '(?i)Quality images?') { $honorVal = 'Commons 优质' }
      elseif ($hq -match '(?i)Pictures of the Year') { $honorVal = 'Commons 年度图片' }
      elseif ($hq -match '(?i)Winners of Wiki Loves') { $honorVal = 'Commons 获奖' }
    }
    if ($hq -and -not $honorVal) {
      Log ('荣誉池命中但页面无真实获奖分类, 不入池: ' + ([string]$p.title -replace '^File:', ''))
      continue
    }
    $out += [PSCustomObject]@{
      id     = [string]$p.pageid
      title  = ([string]$p.title) -replace '^File:', ''
      subject = $subj
      geo    = $geoTag
      thumb  = $thumb
      link   = [string]$ii.descriptionurl
      lic    = $lic
      artist = $artist.Trim()
      shot   = $shot
      camera = $camVal
      origname = [string]$extra.origname
      desc     = [string]$extra.desc
      cats     = [string]$extra.cats
      gps      = [string]$extra.gps
      expo     = [string]$extra.expo
      uploaded = [string]$extra.uploaded
      honor   = $honorVal
      scaled = $scaled
    }
    if ($out.Count -ge 12) { break }
  }
  # 用户「两个图源的图片最好都带国家、地理等元素」: 有明确地理标签的候选排前面。
  # 只调顺序、不硬性排除 —— 精确 16:9 合格率本来就只有 4~16%, 硬排除会把补货拖慢。
  # scaled(已缓存缩略图) 仍是最优先级, 下载速度不让步。
  $fast = @($out | Where-Object { $_.scaled -and $_.geo }) + @($out | Where-Object { $_.scaled -and -not $_.geo })
  $slow = @($out | Where-Object { -not $_.scaled -and $_.geo }) + @($out | Where-Object { -not $_.scaled -and -not $_.geo })
  if ($arSkip -gt 0) { Log ('候选阶段 16:9 比例闸筛掉 ' + $arSkip + ' 张(未抓页面未下载)') }
  return @($fast + $slow)
}

# ---- 随拍 (Wikimedia Commons 城市人文摄影) 图源 ----
# 2026-11-06 用户定死「不要 Picsum 原图」: 随拍整体改用 Commons 摄影图, 与万象
# (自然 / 野生动物 / 地理) 错开成「城市 / 人文 / 生活」。理由:
#   - Picsum 官方固定清单只有 993 张、静态不增长, 按"永不重复"约 20 天就轮空;
#   - Picsum 不提供任何内容描述, 新图只能起"随拍·色调"名, 到不了主体级;
#   - Commons 的 extmetadata 自带作品名/描述/分类, 可离线翻成主体级中文名, 池子可无限换词。
# 关键词表里写中文(设置里可读), 这里映射成 Commons 的英文检索式。
function Get-BwPicsumSearch([string]$kw) {
  $map = @{
    '城市夜景' = 'city skyline night';      '城市日落' = 'city skyline sunset';
    '老街'     = 'old town street';         '街景'     = 'street scene city';
    '建筑'     = 'architecture facade';     '桥梁'     = 'bridge architecture';
    '港口'     = 'harbour boats';           '市集'     = 'market street';
    '咖啡'     = 'coffee still life';       '自行车'   = 'bicycle street';
    '霓虹夜色' = 'neon night street';       '广场'     = 'city square architecture'
  }
  $k = ([string]$kw).Trim()
  if ($map.ContainsKey($k)) { return [string]$map[$k] }
  # 2026-11-07 晚: 放开引号/冒号/斜杠/括号, 用户直接往关键词框里贴
  # `incategory:"..." filew:>2560` 这类检索式时不再被拼成 `city incategory:...`。
  # 荣誉池别名另有 Get-BwHonorQuery 提前展开, 走不到这里。
  if ($k -match '^[A-Za-z0-9 :>\-_"/()\.]+$') { return $k }
  return ('city ' + $k)
}
# 2026-11-06: 主题词固定时 Commons 每次返回同一批 50 张, 配合"永不重复"去重账本,
# 几轮之后就会被全部拦掉 —— 池子照样会枯竭。实测 gsroffset 每 +50 返回几乎完全不同的
# 50 张(相邻页重叠 0~2 张), 所以给每个主题词记一个持久游标(跨后台子进程有效)。
# 2026-11-07 晚: 荣誉池是**静态精选池**, generator=search 固定返回前 20 张,
# 配合「永不重复」去重账本几十轮就会枯竭。把随拍那套持久游标抽成通用函数给两个源共用:
#   $bucket 区分来源(同一别名在万象/随拍各记各的页), $step 跟随各自的 gsrlimit,
#   $maxOff 是绕回上限 —— 荣誉 deepcategory 池实测 offset 500 还有结果、2000 已空,
#   所以荣誉用 900; 关键词池沿用原来实测过的 4950。
function Get-BwSrcOffset([string]$kw, [int]$step, [string]$bucket, [int]$maxOff) {
  $off = 0
  try {
    $f = Join-Path (Split-Path ([string]$global:BWSources) -Parent) 'picsum_pages.json'
    $map = @{}
    if (Test-Path -LiteralPath $f -PathType Leaf) {
      $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($j) { foreach ($pr in $j.PSObject.Properties) { $map[[string]$pr.Name] = [int]$pr.Value } }
    }
    $k = if ($bucket) { $bucket + '|' + $kw } else { [string]$kw }
    if ($map.ContainsKey($k)) { $off = [int]$map[$k] }
    if ($step -le 0) { $step = 20 }
    if ($maxOff -le 0) { $maxOff = 900 }
    $next = $off + $step
    if ($next -gt $maxOff) { $next = 0 }   # 到顶绕回第一批, 由去重账本拦掉已收过的
    $map[$k] = $next
    [System.IO.File]::WriteAllText($f, ($map | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
  return $off
}
# 老入口保持原签名与原来的裸 key, 存量 picsum_pages.json 里的游标不会失效。
function Get-BwPicsumOffset([string]$kw) {
  return (Get-BwSrcOffset $kw 50 '' 4950)
}
function Get-BwPicsumCandidates([string]$kw) {
  $c = Get-BwConfig
  # 2026-11-08: 候选阶段就用屏幕比例算一次, 供下面的 16:9 提前闸复用。
  $scrSize = Get-BwScreenSize
  $srcAr = if ([int]$scrSize.H -gt 0) { [double]$scrSize.W / [double]$scrSize.H } else { 16.0 / 9.0 }
  $arSkip = 0
  $minW = Get-BwSrcMinWidth $c 'picsum'
  $w = Get-BwSrcTargetWidth $c 'picsum'
  # 与万象同一道封顶: Commons 对 6000px 原图请求 3840 会触发即时渲染, 实测 80s+ 卡断。
  # 2560 拿的是已缓存缩放图(2~3 MB), 画质门槛一点没降。
  if ($w -gt 2560) { $w = 2560 }
  if (($w -lt 1920) -or ($w -gt 8000)) { $w = 2560 }
  # 2026-11-07 晚: 荣誉池别名展开成完整检索式(带引号/冒号), 绕过关键词框 40 字截断。
  # 不是别名时仍走原来的「中文主题词 -> 英文检索式」映射。
  $hq = Get-BwHonorQuery $kw
  if ($hq) {
    $q = $hq + ' filew:>' + [int]$minW
  } else {
    $q = (Get-BwPicsumSearch $kw) + ' filew:>' + [int]$minW
  }
  $eq = [uri]::EscapeDataString($q)
  # 荣誉池用较短的绕回上限(实测 deepcategory 池 offset 2000 已空), 关键词池沿用老游标。
  if ($hq) { $off = Get-BwSrcOffset $kw 50 'honor-picsum' 900 }
  else { $off = Get-BwPicsumOffset $kw }
  # 2026-11-07 晚: 废止「精确 16:9」, 改按裁成 16:9 后有效宽过滤, 合格率实测
  # 3.3% -> 79.4%。一次取 50 个候选, 不够时由 Invoke-BwSrcFetch 自动换下一个主题词。
  $api = ('https://commons.wikimedia.org/w/api.php?action=query&generator=search&gsrsearch=' + $eq +
          '&gsrnamespace=6&gsrlimit=50&gsroffset=' + $off + '&prop=imageinfo&iiprop=url%7Cmime%7Csize%7Cextmetadata%7Cmetadata&iiurlwidth=' + $w + '&format=json')
  $txt = Get-BwText $api 25
  if (-not $txt) { return @() }
  try { $j = $txt | ConvertFrom-Json } catch { return @() }
  $out = @()
  if (-not ($j -and $j.query -and $j.query.pages)) { return @() }
  # 同一摄影师的连拍组图会占满一整批结果(实测奥胡斯码头日落一次返回 5 张近似图)。
  # 按"作者 + 标题前缀"聚类, 一组只留一张; 同一作者整轮最多 2 张。
  $seriesSeen = @{}; $authorCount = @{}
  foreach ($p in $j.query.pages.PSObject.Properties.Value) {
    if (-not $p.imageinfo) { continue }   # 2026-11-08 修: 搜索结果里偶有页面无 imageinfo(重定向/已删/NS6非图), 直接索引会抛"无法对 Null 数组进行索引"使整轮抓取中止
    $ii = $p.imageinfo[0]
    if (-not ($ii -and $ii.mime -match 'jpeg|png')) { continue }
    $iw = [int]$ii.width; $ih = [int]$ii.height
    if ($iw -lt [int]$minW -or $ih -le 0) { continue }
    # 2026-11-07 晚: 与万象同一把尺 —— 只看裁成 16:9 后还剩多少有效宽。
    # 旧的 1.70~1.85 精确 16:9 窗口把 3:2 / 4:3 的高分获奖图整批错杀; 桌面铺屏本来
    # 就是填充裁切, 裁完不够宽的(长卷)照样挡掉。落盘还有一道真实像素复核。
    if ((Get-BwCrop169Width $iw $ih) -lt [int]$minW) { continue }
    # 2026-11-08 用户「只收 16:9」: 用 Commons 返回的真实宽高在候选阶段提前筛掉非 16:9,
    # 不再「抓页面 + 翻译 + 下载完再拒」(一轮 3~4 分钟、新增 0 张的主因)。
    if (-not (Test-BwAspectFit ([double]$iw / [double]$ih) $srcAr)) { $arSkip++; continue }
    $lic = ''
    if ($ii.extmetadata -and $ii.extmetadata.LicenseShortName) { $lic = [string]$ii.extmetadata.LicenseShortName.value }
    $lu = $lic.ToUpper()
    if ($lu -notmatch 'CC0|PUBLIC DOMAIN|CC-BY|CC BY') { continue }
    # 2026-11-06 尊重作者的拍摄时间: 没有 DateTimeOriginal 的候选直接跳过, 不拿下载日冒充。
    $shot = ''
    if ($ii.extmetadata -and $ii.extmetadata.DateTimeOriginal) { $shot = Get-BwShotDate ([string]$ii.extmetadata.DateTimeOriginal.value) }
    if (-not $shot) { continue }
    # 2026-11-29 同万象: 原图几十 MB 的巨图 90 秒都下不完, 一张吃掉整次换图预算。
    # 口径不变（原始文件一个像素都不动），只是不当场下巨图, 跳过继续找下一张。
    $rawSizeB = 0
    try { $rawSizeB = [long]$ii.size } catch { $rawSizeB = 0 }
    if (($rawSizeB -gt 0) -and ($rawSizeB -gt 28000000)) {
      Log ('原图过大(' + [int]($rawSizeB / 1048576) + ' MB), 不当场下载, 换下一张: ' + ([string]$p.title -replace '^File:', ''))
      continue
    }
    # 与万象同款取图决策: 读 thumburl 里的真实宽度档算裁后有效宽, 不够就走原图。
    # 随拍放宽比例后也会遇到超宽长卷, 不能直接用 2560 宽缩略图(裁完会掉到门槛以下)。
    # 2026-11-08 用户「原汁原味, 原始图片文件一个像素都不动」: 直接取 Commons 页面原图 url,
    # 不再请求 2560/3840 缩略图。尺寸门槛按 API 返回的原始文件宽高(iw/ih)判。
    $thumb = [string]$ii.url
    if (-not $thumb) { $thumb = Get-BwCommonsThumbUrl $ii $iw $ih ([int]$minW) }
    if (-not $thumb) { continue }
    $artist = ''
    if ($ii.extmetadata -and $ii.extmetadata.Artist) { $artist = ([string]$ii.extmetadata.Artist.value -replace '<[^>]+>', '') }
    $at = (([string]$artist) -replace '\s+', ' ').Trim().ToLower()
    if ($at.Length -gt 20) { $at = $at.Substring(0, 20) }
    $tt = ([string]$p.title -replace '^File:', '') -replace '\.(jpg|jpeg|png)$', ''
    $tt = ($tt -replace '[\d\s_\-]+$', '').ToLower()
    if ($tt.Length -gt 22) { $tt = $tt.Substring(0, 22) }
    $sk = $at + '|' + $tt
    if ($seriesSeen.ContainsKey($sk)) { continue }
    if ($authorCount.ContainsKey($at) -and ([int]$authorCount[$at] -ge 2)) { continue }
    $seriesSeen[$sk] = $true
    if (-not $authorCount.ContainsKey($at)) { $authorCount[$at] = 0 }
    $authorCount[$at] = [int]$authorCount[$at] + 1
    $rawDesc = ''
    try {
      $em = $ii.extmetadata
      if ($em) {
        foreach ($fnm in @('ObjectName','ImageDescription','Categories')) {
          $pr = $em.PSObject.Properties[$fnm]
          if ($pr -and $pr.Value) { $rawDesc += ' ' + (([string]$pr.Value.value) -replace '<[^>]+>', ' ') }
        }
      }
    } catch {}
    # 人文优先的词典; 匹配不到主体时才回退到中文主题词, 绝不硬编一个错名字。
    $titleTxt = $rawDesc + ' ' + ([string]$p.title -replace '^File:', '')
    $subj = Get-BwSubjectName $titleTxt 'urban'
    if (-not $subj) {
      # 2026-11-06 同上：不再用搜索关键词/主题词拼名字，认不出就留空退回作品名。
      $subj = ''
    }
    $scaled = [bool]($thumb -match 'thumb\.wikimedia\.org')
    $extra = Get-BwMetaExtra $ii $ii.extmetadata
    # 2026-11-08 同万象: 手机品牌器材禁入 + 荣誉检索式必须有真实获奖分类(见上面那段说明)。
    $camVal = Get-BwCameraModel $ii.metadata
    if (Test-BwPhoneGear $camVal ([string]$extra.cats)) {
      Log ('手机品牌器材, 不入池: ' + ([string]$p.title -replace '^File:', '') + ' [' + $camVal + ']')
      continue
    }
    if (Test-BwScanGear $camVal ([string]$extra.cats)) {
      Log ('底片/扫描仪器材(原生不锐), 不入池: ' + ([string]$p.title -replace '^File:', '') + ' [' + $camVal + ']')
      continue
    }
    $honorVal = Get-BwHonorLabel ([string]$extra.cats)
    # deepcategory 精选池: Wikimedia 搜索已保证图片在分类树里, 不再要求图片自己挂父类标签
    if (-not $honorVal -and $kw -eq '精选自然') { $honorVal = 'Commons 精选自然' }
    if (-not $honorVal -and $kw -eq '精选建筑') { $honorVal = 'Commons 精选建筑' }
    # 2026-12-18 修: 上面两条写死只认「精选自然/精选建筑」, 而这次扩到 18 条评审词后,
    # 精选风景/山脉/湖泊/日落/海岸/森林、优质风景/山脉/湖泊/日落/山谷/瀑布/海岸/雪景、
    # 优质楼宇/城堡、精选桥梁 这些检索式命中的图, 页面分类叫 "Featured pictures of mountains"
    # 而不是 "Winners of Wiki Loves X", Get-BwHonorLabel 认不出来 -> 被下一行当成
    # 「页面无真实获奖分类」挡掉。实测「精选风景」50 张过完其它闸还剩 12 张、最终候选 0 张。
    # 评审池(Featured/Quality)本身就是社群评审结果, 按检索式类型直接给标识。
    if (-not $honorVal -and $hq) {
      if ($hq -match '(?i)Featured pictures?') { $honorVal = 'Commons 精选' }
      elseif ($hq -match '(?i)Quality images?') { $honorVal = 'Commons 优质' }
      elseif ($hq -match '(?i)Pictures of the Year') { $honorVal = 'Commons 年度图片' }
      elseif ($hq -match '(?i)Winners of Wiki Loves') { $honorVal = 'Commons 获奖' }
    }
    if ($hq -and -not $honorVal) {
      Log ('荣誉池命中但页面无真实获奖分类, 不入池: ' + ([string]$p.title -replace '^File:', ''))
      continue
    }
    $out += [PSCustomObject]@{
      id      = [string]$p.pageid
      title   = ([string]$p.title) -replace '^File:', ''
      subject = $subj
      geo     = (Get-BwGeoLabel $titleTxt)
      thumb   = $thumb
      link    = [string]$ii.descriptionurl
      lic     = $lic
      artist  = $artist.Trim()
      shot    = $shot
      camera  = $camVal
      origname = [string]$extra.origname
      desc     = [string]$extra.desc
      cats     = [string]$extra.cats
      gps      = [string]$extra.gps
      expo     = [string]$extra.expo
      uploaded = [string]$extra.uploaded
      honor   = $honorVal
      scaled  = $scaled
    }
    if ($out.Count -ge 12) { break }
  }
  # 与万象同口径: 有国家/地名的城市人文图优先, 但不牺牲已缓存缩略图的下载速度
  $fast = @($out | Where-Object { $_.scaled -and $_.geo }) + @($out | Where-Object { $_.scaled -and -not $_.geo })
  $slow = @($out | Where-Object { -not $_.scaled -and $_.geo }) + @($out | Where-Object { -not $_.scaled -and -not $_.geo })
  if ($arSkip -gt 0) { Log ('候选阶段 16:9 比例闸筛掉 ' + $arSkip + ' 张(未抓页面未下载)') }
  return @($fast + $slow)
}

# ---- 本地文件夹图源 (2026-10-24 UI 整改新增) ----
# 用户自己指定一个文件夹当图源: 里面的图**不搬、不复制、不删**, 只把文件名排进轮换队列。
# 没设置(默认空串)时下面这些函数一律返回空, 老用户的行为一个字节都不变。
# 先不做目录监听(FileSystemWatcher): 换图时才现场扫目录, 简单、也没有句柄泄漏的风险;
# 所以"往文件夹里新丢一张图"要等到下一次换图(或面板上点「重新扫一遍」)才会进队列。
function Get-BwLocalDir([psobject]$c) {
  if (-not $c) { return '' }
  $d = ''
  try { if ($c.PSObject.Properties['local_src_dir']) { $d = [string]$c.local_src_dir } } catch { $d = '' }
  $d = $d.Trim()
  if (-not $d) { return '' }
  try {
    if (-not (Test-Path -LiteralPath $d -PathType Container)) { return '' }
  } catch { return '' }
  return $d
}
# 本地图源里能当壁纸的文件(只认 Windows 换壁纸接口支持的那几种格式: jpg/jpeg/png/bmp)。
# 带一句进程内缓存: Get-BwRotPool 在一次换图里会被调好几次, 不缓存会把同一个目录连扫好几遍。
function Get-BwLocalFiles([psobject]$c, [switch]$Force) {
  $dir = Get-BwLocalDir $c
  if (-not $dir) { return @() }
  $now = Get-Date
  $key = $dir.ToLower()
  if ((-not $Force) -and $global:BWLocalCache -and $global:BWLocalCache.ContainsKey($key)) {
    try {
      $ce = $global:BWLocalCache[$key]
      if (((($now) - [datetime]$ce['At']).TotalSeconds) -lt 3) { return @($ce['Files']) }
    } catch {}
  }
  $files = @()
  try {
    $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
               Where-Object { Test-BwWallFile $_.Name } | Sort-Object Name)
  } catch { $files = @() }
  if (-not $global:BWLocalCache) { $global:BWLocalCache = @{} }
  $global:BWLocalCache[$key] = @{ At = $now; Files = @($files) }
  return @($files)
}
# ---- 与既有机制的接合点 ----
# 队列里只存文件名, 图可能在四个库里的任何一个: 按文件名挨个找。
function Find-BwWallFile([psobject]$c, [string]$name) {
  if (-not ($c -and $name)) { return '' }
  $dirs = @([string]$c.spotlight_save_dir, [string]$c.bing_save_dir)
  $ld = Get-BwLocalDir $c
  if ($ld) { $dirs += $ld }
  foreach ($def in @(Get-BwSourceDefs)) {
    if (-not (Get-BwSrcEnabled $c $def.Key)) { continue }
    $d = Get-BwSrcDir $c $def.Key
    if ($d) { $dirs += $d }
  }
  # 当前模式若是 commons/picsum, 那个源的库目录无论如何都要进查找路径 ——
  # 即使它的 src_*_on 开关没开(模式本身就代表"用这一个源")。
  $mk = Get-BwModeSrcKey
  if ($mk) { $dirs += (Get-BwSrcDir $c $mk) }
  foreach ($d in $dirs) {
    if (-not $d) { continue }
    $p = Join-Path $d $name
    if (Test-Path -LiteralPath $p) { return $p }
  }
  return ''
}
# 参与轮换的图池。四模式严格隔离 —— 选哪个模式就只在那个库里循环, 绝不跨库串图。
#   2026-11-10 用户「四模式彻底隔离」: 聚焦/必应/万象/随拍各轮各的库, 互不混。
#   此前 focus 是"随拍+万象"混合池、bing 也落到同一池, 导致聚焦模式出万象图、
#   必应模式也串图 —— 根因是 11-08 把聚焦库移出轮换后没给各模式配回自己的库。
#   11-08 移出聚焦库的理由是老库文件名是诗意标题(非三要素命名); 该问题已由 11-09 的
#   approved_names.tsv 核定名机制在显示层解决, 恢复聚焦库不再有机翻乱串名风险。
function Get-BwRotPool {
  $c = Get-BwConfig
  $m = Get-BwMode
  if ($m -eq 'focus')   { return @(Get-BwSpotlightAll) }          # 聚焦模式 -> 只聚焦库
  if ($m -eq 'bing')    { return @(Get-BwBingAll) }               # 必应模式 -> 只必应库
  if ($m -eq 'commons') { return @(Get-BwSrcFiles (Get-BwSrcDir $c 'commons')) }
  if ($m -eq 'picsum')  { return @(Get-BwSrcFiles (Get-BwSrcDir $c 'picsum')) }
  # 2026-12-18 用户「精选还是要存在，其他模式不变」: 精选是第五个模式, 独立轮自己那个库;
  # 原来四个模式(聚焦/必应/万象/随拍)的名字与行为一个字都不动。
  if ($m -eq 'wallhaven') { return @(Get-BwSrcFiles (Get-BwSrcDir $c 'wallhaven')) }
  return @()
}
# 一张图真的换到桌面了 -> 记进它所属源名下的 rot 表(老图回收靠它算间隔)。
# 不是新图源的图就什么都不做; 写盘走原子写; -DryRun 一个字都不写。
function Add-BwSrcRot([string]$path) {
  if ($global:BWDry) { return }
  if (-not $path) { return }
  try {
    $dir = ''
    try { $dir = ([string](Split-Path $path -Parent)).TrimEnd('\') } catch { return }
    $key = Get-BwNameKey (Split-Path $path -Leaf)
    if (-not ($dir -and $key)) { return }
    $c = Get-BwConfig
    foreach ($def in @(Get-BwSourceDefs)) {
      if (-not (Get-BwSrcEnabled $c $def.Key)) { continue }
      $d = Get-BwSrcDir $c $def.Key
      if (-not $d) { continue }
      if (([string]$d).TrimEnd('\').ToLower() -ne $dir.ToLower()) { continue }
      $all = Get-BwSrcRecs
      $rec = Get-BwSrcRec $all $def.Key
      $rot = Get-BwSrcMap $rec.rot
      $rot[[string]$key] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      Set-BwSrcMap $rec 'rot' $rot $global:BWSrcRotMax
      Save-BwSrcRecs $all
      return
    }
  } catch { }
}
# 状态行(菜单 / 设置页共用): 一眼看出开着没有、库里有几张、现在处于哪种模式。
function Get-BwSrcStatusLine([string]$key) {
  $def = Get-BwSrcDef $key
  if (-not $def) { return '' }
  $c = Get-BwConfig
  $on = '关'
  if (Get-BwSrcEnabled $c $key) { $on = '开' }
  $dir = Get-BwSrcDir $c $key
  $files = @(Get-BwSrcFiles $dir)
  $cap = Get-BwSrcCap $c $key
  $capTxt = '不限'
  if ($cap -gt 0) { $capTxt = ($cap.ToString() + ' 张') }
  $rot = @{}
  $mode = '还有新图'
  try {
    $rec = Get-BwSrcRec (Get-BwSrcRecs) $key
    $rot = Get-BwSrcMap $rec.rot
    if ([string]$rec.mode -eq 'pool_end') { $mode = '已抓到尽头' }
  } catch {}
  $fresh = 0
  foreach ($f in $files) {
    $k = Get-BwNameKey $f.Name
    if ($k -and -not $rot.ContainsKey([string]$k)) { $fresh++ }
  }
  if (($mode -ne '已抓到尽头') -and ($fresh -lt $global:BWRecycleBelow)) { $mode = '老图循环' }
  # 2026-10-09: 画质门槛也摆在状态行里 —— 用户一眼能看到"这个源收图的两道线"。
  # 0 显示成"不限"(那道线不生效), 与菜单里填 0 的含义一致。
  $minW = Get-BwSrcMinWidth $c $key
  $fullW = Get-BwSrcFullWidth $c $key
  $minTxt = '不限'
  if ($minW -gt 0) { $minTxt = ('>=' + $minW) }
  $fullTxt = '不限'
  if ($fullW -gt 0) { $fullTxt = ('>=' + $fullW) }
  $gateTxt = ' · 门槛 ' + $minTxt + '(进库) / ' + $fullTxt + '(铺满)'
  if (Get-BwSrcLandscapeOnly $c $key) { $gateTxt += ' · 只收横图' }
  $g = Get-BwSrcGate $c $key
  if ([int]$g.Crop169MinWidth -gt 0) { $gateTxt += ' · 按裁成16:9后有效宽' }
  return ([string]$def.Name + ' ' + $on + ' · 库 ' + $files.Count + ' / ' + $capTxt + $gateTxt + ' · 没轮到过 ' + $fresh + ' 张 · ' + $mode)
}
# ---- 单个源的抓取 ----
# 与 Invoke-SpotlightFetch 同一套闸门与记账, 但**单源独立**: 一个源失败只写一行日志,
# 不影响别的源、更不影响换图(失败隔离)。
function Invoke-BwSrcFetch([string]$key, [int]$count, [switch]$Quiet, [switch]$Force, [switch]$IgnoreCap, [int]$MaxTries = 0, [int]$MaxSeconds = 0) {
  # -Force     : 不受"自动补新图"开关限制(用户明确要求 / 恢复模式)
  # -IgnoreCap : 不受这个源的库容上限限制(只有"库整个空了"的补救路径才传)
  # -MaxTries  : 单轮最多试几次(2026-11-29 加: 到点换图前的"先抓本源"必须限次,
  #              不然池子抽干后一次换图能翻二十多个候选、拖上十几二十分钟)
  $out = @()
  $def = Get-BwSrcDef $key
  if (-not $def) { return @() }
  # 试运行: 连搜索请求都不发, 也不写 sources.json
  if ($global:BWDry) {
    Log ('试运行: 本应抓取 ' + [string]$def.Name + ' 图(最多 ' + $count + ' 张), 不发请求、不下载、不写账本')
    return @()
  }
  # 2026-12-18 Wallhaven 走自己的取图路径: 它的详情页没有规范地理描述、也没有拍摄日期,
  # 硬塞进 Commons 那条流(Fetch-BwCommonsPage + 中文名闸门 + 拍摄日闸门)会一张都进不来。
  if ($key -eq 'wallhaven') {
    return @(Invoke-BwWallhavenFetch -count $count -Quiet:$Quiet -Force:$Force -IgnoreCap:$IgnoreCap -MaxTries $MaxTries -MaxSeconds $MaxSeconds)
  }
  try {
    $c = Get-BwConfig
    if (-not (Get-BwSrcEnabled $c $key)) {
      Log ([string]$def.Name + ' 源已关闭(设置里可开), 跳过')
      return @()
    }
    $dir = Get-BwSrcDir $c $key
    if (-not $dir) { Log ([string]$def.Name + ' 源没有配置库目录, 跳过'); return @() }
    [void](New-BwDir $dir)
    # 2026-11-05: 顺手把本库里"光写源名"的旧图补成中文描述名(每库每进程只扫一次)
    # 旧译名修正在后台补货末尾分批执行，前台缺图时不等待旧图翻译。
    $now = Get-Date
    $all = Get-BwSrcRecs
    $rec = Get-BwSrcRec $all $key
    # 低频模式(源池抓到尽头): 一天只放行一轮, 其余轮次不发任何请求, 日志每天一行
    if (-not (Test-BwFetchDue $rec $now)) {
      Write-BwSrcPoolEndLine $def $rec $dir $Quiet.IsPresent
      Save-BwSrcRecs $all
      return @()
    }
    # 慢源退避(2026-10-09): 上一轮这个源连着超时过 -> 在退避时间到达之前一轮都不碰它。
    # 实测有的图床能慢到 ~130 秒/张, 连着超时的时段里硬试只是白等; 别的源照常抓。
    $slowUntil = Get-BwTime ([string]$rec.slow_until)
    if ($slowUntil -and ($now -lt $slowUntil)) {
      Log ([string]$def.Name + ' 源在超时退避中(到 ' + $slowUntil.ToString('yyyy-MM-dd HH:mm') + '), 本轮跳过, 不影响其它源')
      if (-not $Quiet) { Write-Host ('  ' + [string]$def.Name + ' 上轮连续超时, 退避到 ' + $slowUntil.ToString('HH:mm') + ', 本轮跳过') -ForegroundColor DarkGray }
      return @()
    }
    if ($slowUntil -and ($now -ge $slowUntil)) { $rec.slow_until = '' }   # 退避期满, 清掉记号
    $cap = Get-BwSrcCap $c $key
    $have = @(Get-BwSrcFiles $dir)
    $haveKeys = @{}
    foreach ($f in $have) {
      $k = Get-BwNameKey $f.Name
      if ($k) { $haveKeys[[string]$k] = $true }
    }
    # 2026-11-06 防重复: 库里已有的 Commons 源文件号(文件名里的 commons<数字>)收进一张表,
    # 候选的源文件号命中就跳过 —— 不论这轮用哪个关键词、标题怎么变, 同一张图只下一份。
    $haveCommonsIds = @{}
    foreach ($f in $have) {
      $m = [regex]::Match($f.Name, '(?i)commons(\d+)')
      if ($m.Success) { $haveCommonsIds[[string]$m.Groups[1].Value] = $true }
    }
    # 库满不补: 到了该源自己的上限就不再下载(下回来也只会挤掉别的图, 白费源池)。
    # 只有 -IgnoreCap(库整个空了、有图最重要)才穿透这道闸; 菜单里的手动抓取不算。
    if (($cap -gt 0) -and ($have.Count -ge $cap) -and (-not $IgnoreCap)) {
      Log ([string]$def.Name + ' 源库已满(' + $have.Count + '/' + $cap + ' 张), 不再补货, 源池留着慢慢用')
      return @()
    }
    # 与聚焦那条一样: 自动补新图关着时只在"库还是空的"这种异常情况下才自动抓
    if (-not ($c.auto_fetch -or $Force -or ($have.Count -eq 0))) {
      Log ([string]$def.Name + ' 源跳过: 自动补新图关着, 且库里已有 ' + $have.Count + ' 张(不动现有这些图)')
      return @()
    }
    # 老图回收(零网络): 没轮到过的不足 20 张 -> 把够久没出现过的键放回轮换
    $minDays = Get-BwRecycleMinDays $c
    [void](Update-BwSrcRotRecycle $rec $haveKeys $now $minDays $def)
    # 2026-11-09 修: 库被掏空 / 历史累计额度超标时, day_used 可能已超过每日上限,
    # 把每日额度算成 0, 库永远补不回来。库低于低水位线时绕过每日额度紧急补货 ——
    # 没图可换比超一点每日额度严重得多。库健康时仍按每日额度节流。
    $bypassDay = ($have.Count -lt $global:BWSrcLowWater)
    if ($bypassDay) { Log ([string]$def.Name + ' 库仅 ' + $have.Count + ' 张(低于低水位 ' + $global:BWSrcLowWater + '), 紧急补货不受每日额度限制') }
    # 单轮 / 单日闸门(与聚焦共用同一组配置与同一段函数)
    $allow = Get-BwFetchAllow $c $rec $count -IgnoreDailyCap:$bypassDay
    if ($allow -le 0) {
      $capTxt = '80'
      try { $capTxt = [string][int]$c.fetch_day_cap } catch {}
      Log ([string]$def.Name + ' 抓取: 今天的额度已经用完(' + [int]$rec.day_used + '/' + $capTxt + ' 张), 这一轮不下载(源池留着慢慢用)')
      if (-not $Quiet) { Write-Host ('  ' + [string]$def.Name + ' 今天已经抓过 ' + [int]$rec.day_used + ' 张了(每日上限 ' + $capTxt + ' 张), 源池留着慢慢用。') -ForegroundColor DarkGray }
      return @()
    }
    if ($allow -lt $count) {
      Log ([string]$def.Name + ' 抓取: 按上限把这一轮从 ' + $count + ' 张收到 ' + $allow + ' 张')
      if (-not $Quiet) { Write-Host ('  ' + [string]$def.Name + ' 按上限收成 ' + $allow + ' 张') -ForegroundColor DarkGray }
    }
    $count = $allow
    $kws = @(Get-BwSrcKeywords $c $key)
    if ($kws.Count -eq 0) { Log ([string]$def.Name + ' 没有可用关键词, 跳过'); return @() }
    $ran = $true
    $ok = 0; $skip = 0; $fail = 0; $tries = 0; $reuse = 0
    # 2026-10-09 画质门槛 + 慢源: $qskip = 被门槛筛掉的张数(不算失败, 是"这张不合用"),
    # $toStreak = 这个源连续超时了几张(连着 2 张就本轮不再取它)。
    $qskip = 0; $toStreak = 0
    $toSec = Get-BwSrcTimeoutSec $c
    $gate = Get-BwSrcGate $c $key
    $seenMap = Get-BwSrcMap $rec.seen
    # 2026-11-05 用户定死: 「下载的新图片也要防止之前下过、用过」。
    # 源自己的 seen / rot + 全局「看过」名单三处都算, 命中就跳过, 不再允许过期重下。
    $rotMap = Get-BwSrcMap $rec.rot
    $usedGlobal = @{}
    try { foreach ($hh in @(Get-BwHist (Get-BwState))) { if ($hh) { $usedGlobal[[string]$hh] = $true } } } catch {}
    # 2026-11-06 防重复: 把 seen 表里以 'c:' 前缀记的源文件号还原出来, 跨运行也能拦重复。
    $seenCommonsIds = @{}
    foreach ($sk in @($seenMap.Keys)) {
      $m = [regex]::Match([string]$sk, '^c:(\d+)$')
      if ($m.Success) { $seenCommonsIds[[string]$m.Groups[1].Value] = $true }
    }
    $ki = 0
    try { $ki = [int]$rec.kw_i } catch { $ki = 0 }
    if ($ki -lt 0) { $ki = 0 }
    # 2026-11-08 修复: 库整个空了(被清理/重置)但 seen 账本还满 -> 去重把补货憋死(空库死锁)。
    # 空库时本轮越过本源 seen / seenCommonsIds 去重, 先让库补起来; 账本随新图重新积累。
    if ($have.Count -eq 0) {
      $seenMap = @{}; $seenCommonsIds = @{}
      Log ([string]$def.Name + ' 源库为空: 本轮越过 seen 去重补货(解除空库死锁)')
    }
    # 一轮最多用掉"每个关键词一批候选": 候选翻完就换下一个关键词, 全翻完就收工 ——
    # 不会在一个词上空转, 也不会把同一个搜索请求打十几遍。
    $cands = @()
    $usedKw = 0
    $maxTries = [Math]::Max($count * 6, 24)
    if ($MaxTries -gt 0) { $maxTries = [Math]::Min($maxTries, $MaxTries) }
    $swStart = Get-Date
    $overTime = $false
    while (($ok -lt $count) -and ($tries -lt $maxTries) -and ($usedKw -le $kws.Count)) {
      if ($MaxSeconds -gt 0) {
        if (((Get-Date) - $swStart).TotalSeconds -ge $MaxSeconds) { $overTime = $true; break }
      }
      if ($cands.Count -eq 0) {
        if ($usedKw -ge $kws.Count) { break }
        $kw = [string]$kws[($ki + $usedKw) % $kws.Count]
        $cands = @(Get-BwSrcCandidates $key $kw)
        $usedKw++
        if ($cands.Count -eq 0) {
          $fail++
          if (-not $Quiet) { Write-Host ('  ' + [string]$def.Name + ' 「' + $kw + '」没拿到候选') -ForegroundColor DarkGray }
          Start-Sleep -Milliseconds 400
          continue
        }
      }
      $cd = $cands[0]
      $cands = @($cands | Select-Object -Skip 1)
      $tries++
      # 2026-11-29 用户「日志必须严格记录故障，不能漏记或者不记」：
      # 每张候选都留一行进度(只在到点换图这种带硬截止的场合写, 后台补货不刷屏),
      # 一旦哪张卡住, 日志停在"第 N 张 读页面开始"就一眼看出是它, 不用再猜。
      $onTime = ((Get-BwDeadlineLeft) -ge 0)
      if ($onTime) {
        if ((Get-BwDeadlineLeft) -le 2) { $overTime = $true; Log ('抓源[' + [string]$def.Name + ']: 硬截止已到, 收手(已试 ' + $tries + ' 张)') 'WARN'; break }
        $elT = [math]::Round(((Get-Date) - $swStart).TotalSeconds, 1)
        Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: ' + (([string]$cd.title) -replace '^File:', '') + ' (已用 ' + $elT + ' 秒, 剩 ' + (Get-BwDeadlineLeft) + ' 秒)')
      }
      $token = Get-BwSrcKeyToken $key ([string]$cd.id)
      if (-not $token) { continue }
      if ($haveKeys.ContainsKey([string]$token)) { $skip++; Start-Sleep -Milliseconds 300; continue }
      # 2026-11-06 防重复(兜底): 同一 Commons 源文件号已在库里或已记过 -> 跳过, 不重复下同一张图。
      # 这一道独立于上面的 token 去重, 专治"同一张图经不同关键词命中、cd.id 不一样"导致 token 也不同的情况。
      $cid = Get-BwCommonsFileId ([string]$cd.id) '' ''
      if ($cid -and ($haveCommonsIds.ContainsKey($cid) -or $seenCommonsIds.ContainsKey($cid))) {
        $skip++; Start-Sleep -Milliseconds 300; continue
      }
      $isReuse = $false
      if ($seenMap.ContainsKey([string]$token) -or $rotMap.ContainsKey([string]$token) -or $usedGlobal.ContainsKey([string]$token)) {
        $skip++
        Start-Sleep -Milliseconds 300
        continue
      }
      $asset = Get-BwSrcAsset $key $cd
      if (-not ($asset -and $asset.url)) { $fail++; Start-Sleep -Milliseconds 400; continue }
      # 2026-11-06 尊重作者的拍摄时间: 拿不到 DateTimeOriginal 的候选不落盘。
      $shotDay = [string]$asset.shot
      if ($shotDay -notmatch '^\d{4}-\d{2}-\d{2}$') { $fail++; continue }
      # 2026-11-06 用户「三件事一起做」之一：同一天、同一处的图只留一张。
      # 判据见 Get-BwSceneKey（拍摄日 + 地点 / 作品名前缀），库里已有就跳过这一张。
      try {
        $geoKey = ''
        try { $geoKey = Get-BwGeoLabel ((([string]$asset.desc) + ' ' + ([string]$asset.origname))) } catch {}
        $sceneKey = Get-BwSceneKey $shotDay $geoKey ([string]$asset.origname)
        if ($sceneKey) {
          if (-not $sceneSeen) { $sceneSeen = Get-BwDirSceneKeys $dir }
          if ($sceneSeen.ContainsKey($sceneKey)) {
            $skip++
            Log ('同场景已有一张, 跳过: ' + $sceneKey + ' <- ' + [string]$asset.origname)
            Start-Sleep -Milliseconds 200
            continue
          }
          $sceneSeen[$sceneKey] = 'pending'
        }
      } catch {}
      # 三要素先读这张图片自己的 Commons 页面；候选接口残值不能冒充页面正文。
      $original = [string]$asset.origname
      if (-not $original) { $original = [string]$asset.title }
      $page = $null
      try {
        if ($onTime) { Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 读来源页开始(剩 ' + (Get-BwDeadlineLeft) + ' 秒)') }
        $page = Fetch-BwCommonsPage ([string]$asset.link)
        if ($onTime) { Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 读来源页完成(剩 ' + (Get-BwDeadlineLeft) + ' 秒)') }
      } catch { Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 读来源页失败: ' + $_.Exception.Message) 'WARN' }
      # 2026-11-12 修复：Flickr 导入的图 wikitext {{Information|description=}} 常为空，
      # Fetch-BwCommonsPage 会退回分类拼凑("October 2024 solar storms in Oregon")，
      # 而 extmetadata.ImageDescription(候选阶段已抓成 $asset.desc) 才有真正描述
      # ("2024 Aurora Borealis from Tillamook, Oregon")。wikitext 描述弱时用 extmetadata 顶上，
      # 否则具体地名(蒂拉穆克)和主体(极光)会被吞掉，名字退化成"美国俄勒冈州风光"。
      $enDesc = [string]$asset.desc
      if ($enDesc.Trim()) {
        $hasRealSentence = [regex]::IsMatch($enDesc, '(?i)\b(from|in|near|at|over|on|by|of)\s+[A-Z][a-z]')
        $pageWeak = (-not $page.desc) -or ($page.desc -notmatch '(?i)\b(from|in|near|at|over|on|by)\s+[A-Z][a-z]')
        if ($hasRealSentence -and $pageWeak) { $page.desc = $enDesc.Trim() }
      }
      if (-not $page -or $page.ok -ne $true -or (-not $page.desc -and -not $page.cats)) {
        $fail++
        Log ('来源页未读到正文，暂缓命名/下载并留待重试: ' + $original) 'WARN'
        if ($sceneKey -and $sceneSeen -and $sceneSeen.ContainsKey($sceneKey) -and $sceneSeen[$sceneKey] -eq 'pending') { $sceneSeen.Remove($sceneKey) }
        continue
      }
      $nameText = $original + ' ' + [string]$page.desc + ' ' + [string]$page.cats
      $caption = $null
      try {
        if ($onTime) { Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 命名/闸门开始(剩 ' + (Get-BwDeadlineLeft) + ' 秒)') }
        # 2026-11-29 实测：13:17:47 读完来源页、13:19:17 才开始下载 —— 中间 90 秒全花在命名/闸门上
        # (页面标题、离线词典成句、中文名终检)，完全不看截止。剩不到 25 秒就别再折腾这张了，
        # 直接收手走借库/轮回复用，保证到点换图。
        if ($onTime -and (Get-BwDeadlineLeft) -le 25) {
          $overTime = $true
          Log ('抓源[' + [string]$def.Name + ']: 硬截止已到(剩 ' + (Get-BwDeadlineLeft) + ' 秒), 这张不再命名/下载, 收手') 'WARN'
          break
        }
        $caption = Get-BwPageCaption $original ([string]$page.desc) ([string]$page.cats)
        if ($onTime) { Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 命名/闸门完成(剩 ' + (Get-BwDeadlineLeft) + ' 秒)') }
      } catch { Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 命名/闸门失败: ' + $_.Exception.Message) 'WARN' }
      # 2026-11-12 坐标反查提前: 命名阶段就要用GPS, 不能等闸门。
      $gpsVal = [string]$asset.gps
      if (-not $gpsVal) { try { $gpsVal = Get-BwCatCoord ([string]$asset.cats) } catch {} }
      # 2026-11-08 用户「原汁原味, 包括图片的名字」+「半天没有图片进来」:
      # 名字只取这张图自己的 Commons 页面(译文或原题), 不拼主题词、不补地理、不看图形容、不为通顺改写。
      # 删掉「三要素未齐就跳过候选」—— 它一轮拦掉 76 个候选, 是空库无限重试的主因。
      $subj = ''
      if ($caption) { $subj = [string]$caption.zhname }
      # 页面译文被闸门清空时, 用页面字段重组三要素(每词都有页面出处); 仍不成就把原题忠实译成中文。
      if (-not $subj) {
        $subj = New-BwPageTriadName $original ([string]$page.desc) ([string]$page.cats) ([string]$caption.zhdesc) ([string]$gpsVal)
      }
      if (-not $subj) { $subj = Get-BwLiteralPageName $original ([string]$page.desc) ([string]$page.cats) }
      # 2026-11-09 用户「命名要读图片的页面意思」: Get-BwLiteralPageName 是整句 desc 的直译,
      # 会落出「美国在曼哈顿片岩基岩露头的冰川条纹可见…中央公园纽约纽约」这种机翻长串。
      # 名字必须是「地点+场景」的干净短名; 不合格就退到本地地理+主题词典派生(纯离线零积分)。
      if (-not (Test-BwCleanZhName $subj)) {
        $clean = ''
        try {
          $mock = [pscustomobject]@{ origname=$original; title=[string]$asset.title;
            desc=[string]$page.desc; cats=[string]$page.cats; zhname=$subj; zhdesc=[string]$caption.zhdesc }
          $clean = [string](Get-BwPendingSrcName $mock)
        } catch {}
        if (Test-BwCleanZhName $clean) { $subj = $clean }
      }
      # 2026-11-08 一句话规则: 池子里的图片名字只能是中文。译不出中文的图不进池子。
      # 闸放在抓完页面之后、下载原图之前: 不合格就不下载、不落盘, 直接换下一张候选。
      # 2026-11-12 用户「两个源新进的图都要按规则执行, 不要每张让我指正」:
      # 闸门挡下的烂名(作品名艺术化直译/吞掉具体地点), 先用这张图自己的页面字段离线重算一个
      # 带国家+具体地点+主体的合格名再判一次; 重算得出就入库, 仍不过才拒。全程本地零积分。
      # gpsVal 已在上方提前计算(Nominatim反查用)。
      if (-not (Test-BwPoolChineseName $subj $original ([string]$page.desc) ([string]$page.cats) ([ref]$subj) ([string]$gpsVal))) {
        # 直接用页面字段走离线词典成句(Get-BwSubjectName), 不经过会沿用老烂名的 Get-BwPendingSrcName。
        # 词典整句本身是「国家+具体地点+主体」(实测 Aurora in Stockholm County -> 瑞典斯德哥尔摩的极光)。
        $retry = ''
        try {
          $retryText = ([string]$page.desc) + ' ' + $original + ' ' + ([string]$page.cats)
          $retry = [string](Get-BwSubjectName $retryText 'urban')
        } catch {}
        if ($retry -and (Test-BwPoolChineseName $retry $original ([string]$page.desc) ([string]$page.cats) ([ref]$retry) ([string]$gpsVal))) {
          $subj = $retry
          Log ('命名闸门挡下后已按页面字段重算: ' + $original + ' -> ' + $subj)
        } else {
          Log ('命名闸门未过且无法重算, 不入池: ' + $original + ' (原名: ' + $subj + ')') 'WARN'
          if ($sceneKey -and $sceneSeen -and $sceneSeen.ContainsKey($sceneKey) -and $sceneSeen[$sceneKey] -eq 'pending') { $sceneSeen.Remove($sceneKey) }
          continue
        }
      }
      # 2026-11-09 改: 取消「逐张核定」对下载的拦截。
      # 候选只要通过上面的中文名终检(名字已是中文、能看懂、非机翻腔), 就用自动生成的中文名直接入池下载;
      # approved_names.tsv 仍作为「人工核定名」保留——若某图原题已被人工核定过, 优先用核定名覆盖自动名。
      # 这样既不让机翻腔名字进池, 又不会让两个源只删不补、库被掏空、手动获取永远 0 张。
      $approved = Get-BwApprovedName $original
      if ($approved) { $subj = $approved }
      # 走到这里 $subj 一定是中文名(上方 Test-BwPoolChineseName 已过滤), 直接下载, 不再等人工核定。
      $path = Join-Path $dir (Get-BwSrcName $key $token ([string]$asset.title) ([string]$asset.url) $subj $shotDay)
      # 文件名与图片内嵌译名必须同源同句；页面词典兜底成功时也写入三要素名。
      $capVer = '2'
      # date = 作者拍摄日(与文件名前缀一致), shot_date 再显式记一份, added_date = 本机入库日。
      # 三者不混; 元数据写在图片自己身上, 拷走也不丢拍摄时间。
      # 2026-11-06 用户「三件事一起做」之二：EXIF 没有 GPS 时，退到页面分类的坐标（带 ≈ 标记近似）。
      # 2026-11-12 坐标反查接入后 $gpsVal 已提前到闸门之前算好, 与命名闸门共用同一个值, 这里不再重算。
      $m = @{ date=$shotDay; shot_date=$shotDay; added_date=(Get-Date -Format 'yyyy-MM-dd');
              title=[string]$asset.title; copyright=[string]$asset.copy; author=[string]$asset.author;
              camera=[string]$asset.camera;
              origname=[string]$asset.origname; desc=[string]$page.desc; cats=[string]$page.cats;
              gps=$gpsVal; expo=[string]$asset.expo; uploaded=[string]$asset.uploaded;
              zhname=$subj; zhdesc=[string]$caption.zhdesc; caption_version=$capVer;
              honor=[string]$asset.honor;
              source_type=[string]$def.Name; source_url=[string]$asset.url; source_link=[string]$asset.link }
      # 单张下载: 超时 $toSec 秒(默认 20, 可配), 宽度不到门槛 / 宽高比不达标的不落盘。
      # 真实分辨率由 Save-BwFile 用 System.Drawing 量, 写进日志与图片元数据。
      # -TotalDeadline: 新图源走"总时长硬期限"(慢图床到点就放弃), 必应/聚焦那条路不传这个开关。
      if ($onTime) {
        if ((Get-BwDeadlineLeft) -le 15) {
          $overTime = $true
          Log ('抓源[' + [string]$def.Name + ']: 硬截止已到(剩 ' + (Get-BwDeadlineLeft) + ' 秒), 这张不下载, 收手') 'WARN'
          break
        }
        Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 下载开始(剩 ' + (Get-BwDeadlineLeft) + ' 秒)')
      }
      $got = Save-BwFile -urls @([string]$asset.url) -path $path -meta $m -MaxBytes $global:BWSrcMaxBytes `
                          -TimeoutSec $toSec -MinWidth ([int]$gate.MinWidth) -MinAspect ([double]$gate.MinAspect) -MaxAspect ([double]$gate.MaxAspect) -Crop169MinWidth ([int]$gate.Crop169MinWidth) -TotalDeadline
      $dlSt = [string]$global:BWLastDlStatus
      if ($onTime) {
        $dlR = '成功'
        if (-not $got) { if ($dlSt) { $dlR = $dlSt } else { $dlR = '失败' } }
        Log ('抓源[' + [string]$def.Name + '] 第 ' + $tries + ' 张: 下载结束 -> ' + $dlR + ' (剩 ' + (Get-BwDeadlineLeft) + ' 秒)')
      }
      if ($got) {
        # 新图已用自己的 Commons 页面通过三要素终检，磁盘名与内嵌译名同源；
        # 不再调用旧图补名路径覆盖它。旧库的待补记录仍由后台扫描分批处理。
        $ok++
        $toStreak = 0
        if ($isReuse) { $reuse++ }
        $out += $path
        $seenMap[[string]$token] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $haveKeys[[string]$token] = $true
        # 2026-11-06 防重复: 把这张的 Commons 源文件号也记下来(本轮后续候选 + 跨运行 seen 表都拦得住)。
        if ($cid) {
          $seenMap['c:' + $cid] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
          $haveCommonsIds[[string]$cid] = $true
        }
        if (-not $Quiet) { Write-Host ('    OK  [' + [string]$def.Name + '] ' + (Split-Path $path -Leaf) + '  ' + (Get-BwImageDim $path)) }
      } elseif (($dlSt -eq 'toosmall') -or ($dlSt -eq 'aspect') -or ($dlSt -eq 'toobig') -or ($dlSt -eq 'blur')) {
        # 画质门槛筛掉的: 不是网络失败, 是"这张不合用"。单独记一笔, 日志里分得清。
        $qskip++
        $skip++
        $toStreak = 0
        if (-not $Quiet) { Write-Host ('    跳过 [' + [string]$def.Name + '] ' + $dlSt + ' ' + [string]$asset.title) -ForegroundColor DarkGray }
      } elseif ($dlSt -eq 'timeout') {
        $fail++
        $toStreak++
        if ($toStreak -ge 2) {
          # 同一个源连着两张都超时 -> 这个源本轮不再取它。图床慢的时候硬等只会把整轮
          # 拖成几十分钟, 后面的源全被挡住; 退避一会儿再来。别的源一点都不受影响。
          $rec.to_streak = $toStreak
          $rec.slow_until = $now.AddMinutes($global:BWSrcSlowMinutes).ToString('yyyy-MM-dd HH:mm:ss')
          $rec.last_err = ('连续 ' + $toStreak + ' 张下载超时(' + $toSec + ' 秒/张)')
          Log ([string]$def.Name + ' 连续 ' + $toStreak + ' 张下载超时(' + $toSec + ' 秒/张) -> 本轮不再取它, 退避 ' +
               $global:BWSrcSlowMinutes + ' 分钟(到 ' + $now.AddMinutes($global:BWSrcSlowMinutes).ToString('HH:mm') + '); 其它源不受影响') 'WARN'
          if (-not $Quiet) { Write-Host ('    ' + [string]$def.Name + ' 连着超时 ' + $toStreak + ' 张, 本轮不再取它(退避 ' + $global:BWSrcSlowMinutes + ' 分钟)') -ForegroundColor Yellow }
          break
        }
      } else {
        $fail++
        $toStreak = 0
      }
      Start-Sleep -Milliseconds 400
    }
    $rec.kw_i = (($ki + $usedKw) % $kws.Count)
    $rec.to_streak = $toStreak
    Set-BwSrcMap $rec 'seen' $seenMap $global:BWSrcSeenMax
    # 记账走聚焦那套纯函数: 单日额度 / 空轮计数 / 低频模式切换
    # (门槛筛掉的算进 $skip: 那一轮"见到了图但一张都没用上"就是源池到头的信号,
    #  连续 3 轮就该转低频, 不该为了翻过一堆小图每轮都跑满 —— 这是省流量也是省时间)
    Update-BwFetchStats $rec $ok $skip $fail $tries $ran $now | Out-Null
    Save-BwSrcRecs $all
    $extra = ''
    if ($reuse -gt 0) { $extra = ', 回收老图 ' + $reuse + ' 张' }
    if ($qskip -gt 0) {
      if ([int]$gate.Crop169MinWidth -gt 0) {
        $extra += ', 画质门槛筛掉 ' + $qskip + ' 张(裁成 16:9 后有效宽<' + [int]$gate.Crop169MinWidth + ')'
      } else {
        $extra += ', 画质门槛筛掉 ' + $qskip + ' 张(宽<' + [int]$gate.MinWidth + ' 或比例不在 ' + [double]$gate.MinAspect + '~' + [double]$gate.MaxAspect + ' 之间)'
      }
    }
    if ($overTime) { $extra += ', 到时限(超过 ' + $MaxSeconds + ' 秒)收手' }
    if (($ok -eq 0) -and ($skip -eq 0) -and ($tries -eq 0)) {
      Log ([string]$def.Name + ' 抓取: 一个候选都没拿到(网络或接口异常, 不影响别的源)') 'WARN'
    } elseif ([string]$rec.mode -eq 'pool_end') {
      if ([string]$rec.low_log_day -eq $now.ToString('yyyy-MM-dd')) {
        Log ([string]$def.Name + ' 抓取(低频模式): 新增' + $ok + ' 跳过' + $skip + ' 失败' + $fail + $extra + '；下次尝试 ' + (Format-BwTryTime ([string]$rec.next_try)))
      } else {
        Write-BwSrcPoolEndLine $def $rec $dir $Quiet.IsPresent
        Save-BwSrcRecs $all
      }
    } else {
      Log ([string]$def.Name + ' 抓取: 新增' + $ok + ' 跳过' + $skip + ' 失败' + $fail + $extra)
    }
    if (-not $Quiet) { Write-Host ('  完成 [' + [string]$def.Name + ']: 新增 ' + $ok + ', 已存在 ' + $skip + ', 失败 ' + $fail + $extra) }
    return @($out)
  } catch {
    # 失败隔离: 单个源出任何问题(网络 / 解析 / 写盘)都只写一行日志
    Log ([string]$def.Name + ' 源抓取异常(不影响其它源与换图): ' + $_.Exception.Message) 'WARN'
    return @($out)
  }
}
# 逐源抓取: 每个源各自独立, 谁失败都不影响谁。
# ======== Wallhaven 图源 (2026-12-18 接入) ========
# 关键词: 面板里存一行, 用英文(它的 q 参数只认英文); 名字另由 Get-BwWallhavenCn 转中文。
function Get-BwWallhavenKeywords([psobject]$c) {
  $raw = ''
  try { if ($c -and $c.PSObject.Properties['src_wallhaven_kw']) { $raw = [string]$c.src_wallhaven_kw } } catch { $raw = '' }
  if (-not $raw.Trim()) { $raw = [string](Get-BwSrcDef 'wallhaven').DefaultKw }
  # 注意: Format-BwSrcKeywords 只做清洗/截断, **不拆词**, 返回的是一条逗号串;
  # 必须自己 -split ',' 拆成关键词数组(和其它源 3946 行同一口径)。不拆就会把整串当 q 送出去,
  # Wallhaven 按整句匹配 -> total=0(2026-12-18 实测踩过)。
  $txt = [string](Format-BwSrcKeywords $raw)
  $kws = @($txt -split ',' | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
  if ($kws.Count -le 0) { $kws = @('landscape') }
  return @($kws)
}
# 英文关键词 -> 中文主题词(只收对得上的; 名字必须中文, 不能让 abc 顶上去)。
# 精确命中优先, 再按包含匹配(关键词常是 "mountain photography" 这种两词组合)。
function Get-BwWallhavenCn([string]$kw) {
  $t = ([string]$kw).ToLower().Trim()
  $map = @{
    'landscape'='风景'; 'scenery'='风景'; 'nature'='自然风光'; 'mountain'='山峦'; 'mountains'='山峦';
    'lake'='湖泊'; 'river'='河流'; 'forest'='森林'; 'woods'='森林'; 'waterfall'='瀑布';
    'desert'='沙漠'; 'coast'='海岸'; 'ocean'='海岸'; 'sea'='海岸'; 'beach'='海岸';
    'autumn'='秋色'; 'fall'='秋色'; 'winter'='冬雪'; 'snow'='雪景'; 'spring'='春色';
    'sunrise'='晨光'; 'sunset'='暮色'; 'night'='夜景'; 'city'='城市'; 'cityscape'='城市天际线';
    'sky'='天空'; 'clouds'='云海'; 'cloud'='云海'; 'canyon'='峡谷'; 'island'='海岛';
    'cave'='洞穴'; 'field'='田野'; 'grass'='草原'; 'fog'='雾景'; 'storm'='风暴'
  }
  if ($map.ContainsKey($t)) { return [string]$map[$t] }
  foreach ($k in @('landscape','nature','mountain','lake','river','forest','waterfall','desert','coast','ocean','beach','autumn','winter','snow','sunrise','sunset','night','city','canyon','island','field','fog')) {
    if ($t -match ('\b' + $k + '\b')) { return [string]$map[$k] }
  }
  return ''
}
# 候选: Wallhaven 公开 API(免 Key, SFW)。返回 data[] 里 id/path/尺寸/体积/上传时间/标签。
# 排序用 favorites(收藏量高 = 观感好的那种大片)。**不能用 toplist**: 那一档要登录账号的
# API Key, 匿名请求整页 0 结果(2026-12-18 实测踩过, 日志只报"连续 3 页无结果")。
function Get-BwWallhavenCandidates([string]$kw, [int]$page) {
  if ($page -lt 1) { $page = 1 }
  $api = 'https://wallhaven.cc/api/v1/search?atleast=3840x2160&ratios=16x9&categories=100&purity=100&sorting=favorites&order=desc&page=' + $page
  if ($kw) { $api = $api + '&q=' + [uri]::EscapeDataString($kw) }
  $txt = Get-BwText $api 20
  if (-not $txt) { Log ('Wallhaven 接口无返回(网络/代理): ' + $api) 'WARN'; return @() }
  try { $j = $txt | ConvertFrom-Json } catch {
    Log ('Wallhaven 接口返回非 JSON: ' + ([string]$txt).Substring(0, [Math]::Min(120, ([string]$txt).Length))) 'WARN'
    return @()
  }
  if (-not ($j -and $j.data)) {
    Log ('Wallhaven 接口无 data 字段: ' + ([string]$txt).Substring(0, [Math]::Min(160, ([string]$txt).Length))) 'WARN'
    return @()
  }
  $out = @()
  foreach ($d in @($j.data)) {
    try {
      if (-not $d.id -or -not $d.path) { continue }
      $tagNames = @()
      foreach ($tg in @($d.tags)) { try { if ($tg -and $tg.name) { $tagNames += [string]$tg.name } } catch {} }
      $tags = ($tagNames -join ', ')
      $out += [PSCustomObject]@{
        id       = [string]$d.id
        url      = [string]$d.path
        link     = 'https://wallhaven.cc/w/' + [string]$d.id
        title    = (([string]$d.id + ' ' + $tags).Trim())
        tags     = $tags
        w        = [int]$d.dimension_x
        h        = [int]$d.dimension_y
        size     = [long]$d.file_size
        fav      = [int]$d.favorites
        views    = [int]$d.views
        uploaded = [string]$d.created_at
      }
    } catch {}
  }
  return @($out)
}
# 详情接口才有 tags(搜索接口的 tags 是空的)。一次请求拿到标签, 两用:
# ① 挡掉 CG/插画(用户只要真实地理实拍, "每日精选"那种); ② 给中文命名提供地名与主体依据。
function Get-BwWallhavenDetail([string]$id) {
  if (-not $id) { return $null }
  $api = 'https://wallhaven.cc/api/v1/w/' + [uri]::EscapeDataString($id)
  $txt = Get-BwText $api 15
  if (-not $txt) { return $null }
  try { $j = $txt | ConvertFrom-Json } catch { return $null }
  if (-not ($j -and $j.data)) { return $null }
  $names = @()
  foreach ($t in @($j.data.tags)) { try { if ($t -and $t.name) { $names += [string]$t.name } } catch {} }
  return [PSCustomObject]@{ tags = ($names -join ', '); data = $j.data }
}
# 实拍判定: 标签里出现数字绘画/3D/插画这类词就不是照片。
# 2026-12-18 实测: 即使用 "landscape photography" 检索, general 分类里仍混着 3D 渲染小镇、
# 赛博朋克城市、拼接山景(约每 5 张 1 张)。Wallhaven 原图已被剥掉 EXIF(实拍图也查不到机型),
# 所以不能靠 EXIF 判, 只能看标签。判不了(标签为空)就放行, 宁可放过不误杀。
function Test-BwWallhavenPhoto([string]$tags) {
  if (-not ([string]$tags).Trim()) { return $true }
  $t = ([string]$tags).ToLower()
  $cg = '\b(digital art|digital 3d|3d|3d render|cg|cgi|render|rendering|illustration|concept art|fantasy|anime|cartoon|painting|drawing|vector art|photoshop|photo manipulation|photomanipulation|surreal|cyberpunk|game art|unreal engine|blender|octane|matte painting|fractal|abstract)\b'
  # 2026-12-18 用户「代理的这个图片，没有什么要过滤的吗」: AI 生成图在 Wallhaven 也会混进
  # general 分类, 看着像实拍但一张都不是真的。这类必须靠标签挡, 不能靠眼看。
  $ai = '\b(ai generated|ai-generated|ai art|aiart|generative art|stable diffusion|midjourney|dall-e|dalle|neural network|prompt)\b'
  if ($t -match $cg) { return $false }
  if ($t -match $ai) { return $false }
  return $true
}
# 认可度门槛(用户要的"认可度高"): Wallhaven 每张图都带收藏数与浏览数, 这是全站用户投票的结果。
# 实测 sorting=favorites 下第 1 页收藏 315~761、第 5 页 118~132, 所以 120 这个门槛不会白丢图,
# 只是把以后翻到更深页、或换检索词时掉到低分区的图挡在外面。
function Get-BwWallhavenMinFav([psobject]$c) {
  $v = 120
  try { if ($c -and $c.PSObject.Properties['src_wallhaven_min_fav'] -and $c.src_wallhaven_min_fav) { $v = [int]$c.src_wallhaven_min_fav } } catch {}
  if ($v -lt 0) { $v = 0 }
  return $v
}
function Get-BwWallhavenMaxMB([psobject]$c) {
  $v = 30
  try { if ($c -and $c.PSObject.Properties['src_wallhaven_max_mb'] -and $c.src_wallhaven_max_mb) { $v = [int]$c.src_wallhaven_max_mb } } catch {}
  if ($v -le 0) { $v = 30 }
  return $v
}
# 下载刻意**不传 -TotalDeadline**: 那条路走 Get-BwBytes(Proxy=$null 直连), wallhaven 会挂死;
# 不传时走 Invoke-WebRequest(跟随系统代理), 实测 3 张 3 成。
function Invoke-BwWallhavenFetch([int]$count, [switch]$Quiet, [switch]$Force, [switch]$IgnoreCap, [int]$MaxTries = 0, [int]$MaxSeconds = 0) {
  $out = @()
  $key = 'wallhaven'
  $def = Get-BwSrcDef $key
  if (-not $def) { return @() }
  if ($global:BWDry) { Log ('试运行: 本应抓取 ' + [string]$def.Name + ' 图, 不发请求、不下载'); return @() }
  try {
    $c = Get-BwConfig
    if (-not (Get-BwSrcEnabled $c $key)) { Log ([string]$def.Name + ' 源已关闭(设置里可开), 跳过'); return @() }
    $dir = Get-BwSrcDir $c $key
    if (-not $dir) { Log ([string]$def.Name + ' 源没有配置库目录, 跳过'); return @() }
    [void](New-BwDir $dir)
    $now = Get-Date
    $all = Get-BwSrcRecs
    $rec = Get-BwSrcRec $all $key
    $cap = Get-BwSrcCap $c $key
    $have = @(Get-BwSrcFiles $dir)
    if (($cap -gt 0) -and ($have.Count -ge $cap) -and (-not $IgnoreCap)) {
      Log ([string]$def.Name + ' 源库已满(' + $have.Count + '/' + $cap + ' 张), 不再补货, 源池留着慢慢用')
      return @()
    }
    if (-not ($c.auto_fetch -or $Force -or ($have.Count -eq 0))) {
      Log ([string]$def.Name + ' 源跳过: 自动补新图关着, 且库里已有 ' + $have.Count + ' 张(不动现有这些图)')
      return @()
    }
    $haveKeys = @{}
    foreach ($f in $have) { $k = Get-BwNameKey $f.Name; if ($k) { $haveKeys[[string]$k] = $true } }
    $seenMap = Get-BwSrcMap $rec 'seen'
    $seen = @{}
    foreach ($p in @($seenMap.Keys)) { $seen[[string]$p] = $true }
    $bypassDay = ($have.Count -lt $global:BWSrcLowWater)
    if ($bypassDay) { Log ([string]$def.Name + ' 库仅 ' + $have.Count + ' 张(低于低水位 ' + $global:BWSrcLowWater + '), 紧急补货不受每日额度限制') }
    $allow = Get-BwFetchAllow $c $rec $count -IgnoreDailyCap:$bypassDay
    if ($allow -le 0) { Log ([string]$def.Name + ' 本轮每日额度已用完, 不再取图'); return @() }
    $limit = [Math]::Min($count, [Math]::Max($allow, 1))
    $kws = @(Get-BwWallhavenKeywords $c)
    $ki = 0
    try { $ki = [int]$rec.kw_i } catch { $ki = 0 }
    if ($ki -lt 0 -or $ki -ge $kws.Count) { $ki = 0 }
    $page = 1
    try { if ($rec.PSObject.Properties['wh_page']) { $page = [int]$rec.wh_page } } catch { $page = 1 }
    if ($page -lt 1) { $page = 1 }
    # 单轮尝试上限: 一页 24 张, 门槛筛掉的不会太多; 默认按"要几张翻 4 倍"给, 并尊重调用方的 MaxTries。
    $maxTry = $limit * 4
    if ($MaxTries -gt 0 -and $MaxTries -lt $maxTry) { $maxTry = $MaxTries }
    if ($maxTry -lt 8) { $maxTry = 8 }
    $deadline = $null
    if ($MaxSeconds -gt 0) { $deadline = $now.AddSeconds($MaxSeconds) }
    $gate = Get-BwSrcGate $c $key
    $toSec = 90
    try { if ($c.src_timeout_sec) { $toSec = [int]$c.src_timeout_sec } } catch { $toSec = 90 }
    $ok = 0; $skip = 0; $fail = 0; $tries = 0; $qskip = 0; $toStreak = 0
    $emptyPages = 0
    while (($ok -lt $limit) -and ($tries -lt $maxTry)) {
      if ($deadline -and ((Get-Date) -ge $deadline)) { Log ([string]$def.Name + ' 到时限(' + $MaxSeconds + ' 秒)收手, 已新增 ' + $ok); break }
      $kw = [string]$kws[$ki]
      if (-not $Quiet) { Write-Host ('    [精选壁纸] 检索 "' + $kw + '" 第 ' + $page + ' 页') -ForegroundColor DarkGray }
      $cands = @(Get-BwWallhavenCandidates $kw $page)
      if ($cands.Count -le 0) {
        $emptyPages++
        if ($emptyPages -ge 3) { $pxHint = ''; try { if (-not (Get-BwSystemProxyObj)) { $pxHint = '；当前系统代理没开, 这个源要靠代理才连得上' } } catch {}; Log ([string]$def.Name + ' 连续 ' + $emptyPages + ' 页无结果(网络或接口异常, 不影响其它源)' + $pxHint) 'WARN'; break }
        $ki = ($ki + 1) % $kws.Count
        $page = 1
        continue
      }
      $emptyPages = 0
      foreach ($cd in $cands) {
        if (($ok -ge $limit) -or ($tries -ge $maxTry)) { break }
        if ($deadline -and ((Get-Date) -ge $deadline)) { break }
        $tries++
        $token = Get-BwSrcKeyToken $key ([string]$cd.id)
        if ($seen.ContainsKey([string]$token) -or $haveKeys.ContainsKey([string]$token)) { $skip++; continue }
        # 认可度硬闸(2026-12-18 用户「这个图片没有什么要过滤的吗」): 收藏数不够的直接不要,
        # 同时挡掉超大原图(30MB 以上下载慢、还容易断)。两道闸都在详情请求之前, 不浪费一次请求。
        $minFav = 0; $maxMB = 30
        try { $minFav = Get-BwWallhavenMinFav $c; $maxMB = Get-BwWallhavenMaxMB $c } catch {}
        $favN = 0; try { $favN = [int]$cd.fav } catch { $favN = 0 }
        if (($minFav -gt 0) -and ($favN -lt $minFav)) {
          Log ('精选壁纸 跳过认可度不足: ' + [string]$cd.id + ' 收藏 ' + $favN + ' < 门槛 ' + $minFav + ', 不影响其它图源')
          $qskip++; $seenMap[[string]$token] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); $seen[[string]$token] = $true
          continue
        }
        $szMB = 0.0
        try { if ($cd.size) { $szMB = [double]$cd.size / 1048576.0 } } catch {}
        if (($maxMB -gt 0) -and ($szMB -gt $maxMB)) {
          Log ('精选壁纸 跳过过大原图: ' + [string]$cd.id + ' ' + [string]::Format('{0:N1}', $szMB) + 'MB > ' + $maxMB + 'MB')
          $qskip++; $seenMap[[string]$token] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); $seen[[string]$token] = $true
          continue
        }
        # 详情: 搜索接口不给 tags, 单独取一次 —— 先挡非实拍, 再拿地名/主体去命名。
        $tagsTxt = ''
        try {
          $dt = Get-BwWallhavenDetail ([string]$cd.id)
          if ($dt) { $tagsTxt = [string]$dt.tags }
        } catch { $tagsTxt = '' }
        if (-not (Test-BwWallhavenPhoto $tagsTxt)) {
          Log ('精选壁纸 跳过非实拍(CG/插画): ' + [string]$cd.id + ' [' + $tagsTxt + ']')
          $qskip++; $skip++
          $seenMap[[string]$token] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
          $seen[[string]$token] = $true
          continue
        }
        $nameSource = $tagsTxt
        if (-not $nameSource) { $nameSource = [string]$cd.tags }
        # 名字: tags 里认出地名就「国家·地点 + 主体」, 认不出退到关键词的中文主题词, 兜底「风景」。
        $subj = ''
        try {
          $geo = ''
          try { $geo = [string](Get-BwGeoLabel $nameSource) } catch { $geo = '' }
          $body = ''
          try { $body = [string](Get-BwSubjectName $nameSource 'nature') } catch { $body = '' }
          if (-not $body) { $body = Get-BwWallhavenCn $kw }
          if (-not $body) { $body = '风景' }
          # 主体句里已经带了国家(如 "瑞士夜色中的银河星空")就不再拼国家, 否则会出
          # "瑞士瑞士夜色中的银河星空" / "美国·纽约美国纽约的城市天际线航拍" 这种重名。
          if ($geo) {
            $g0 = ([string]$geo -split '[·・]')[0]
            if ($g0 -and ($body -match [regex]::Escape($g0))) { $subj = $body } else { $subj = $geo + $body }
          } else { $subj = $body }
        } catch { $subj = '' }
        if (-not $subj) { $subj = Get-BwWallhavenCn $kw }
        if (-not $subj) { $subj = '风景' }
        # 拍摄日: Wallhaven 不给 EXIF 拍摄日, 用上传日(created_at)兜底, 只当文件名日期缀与元数据 date。
        $shotDay = ''
        $mm = [regex]::Match([string]$cd.uploaded, '^(\d{4}-\d{2}-\d{2})')
        if ($mm.Success) { $shotDay = $mm.Groups[1].Value } else { $shotDay = (Get-Date -Format 'yyyy-MM-dd') }
        $path = Join-Path $dir (Get-BwSrcName $key $token ([string]$cd.title) ([string]$cd.url) $subj $shotDay)
        $m = @{ date=$shotDay; shot_date=$shotDay; added_date=(Get-Date -Format 'yyyy-MM-dd');
                title=[string]$cd.title; copyright='Wallhaven'; author=''; camera='';
                origname=[string]$cd.title; desc=[string]$cd.tags; cats='';
                gps=''; expo=''; uploaded=[string]$cd.uploaded;
                zhname=$subj; zhdesc=''; caption_version='2'; honor='';
                source_type=[string]$def.Name; source_url=[string]$cd.url; source_link=[string]$cd.link }
        $got = Save-BwFile -urls @([string]$cd.url) -path $path -meta $m -MaxBytes $global:BWSrcMaxBytes `
                  -TimeoutSec $toSec -MinWidth ([int]$gate.MinWidth) -MinAspect ([double]$gate.MinAspect) -MaxAspect ([double]$gate.MaxAspect) -Crop169MinWidth ([int]$gate.Crop169MinWidth)
        $dlSt = [string]$global:BWLastDlStatus
        if ($got) {
          $ok++; $toStreak = 0
          $out += $path
          $seenMap[[string]$token] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
          $seen[[string]$token] = $true
          $haveKeys[[string]$token] = $true
          if (-not $Quiet) { Write-Host ('    OK  [' + [string]$def.Name + '] ' + (Split-Path $path -Leaf) + '  ' + (Get-BwImageDim $path)) -ForegroundColor Green }
        } elseif (@('toosmall','aspect','toobig','blur','phone','scan') -contains $dlSt) {
          $qskip++; $skip++
          if (-not $Quiet) { Write-Host ('    跳过 [' + [string]$def.Name + '] ' + $dlSt + ' ' + [string]$cd.title) -ForegroundColor DarkGray }
        } elseif ($dlSt -eq 'timeout') {
          $fail++; $toStreak++
          if ($toStreak -ge 2) {
            $rec.to_streak = $toStreak
            $rec.slow_until = $now.AddMinutes($global:BWSrcSlowMinutes).ToString('yyyy-MM-dd HH:mm:ss')
            Log ([string]$def.Name + ' 连续 ' + $toStreak + ' 张下载超时 -> 本轮不再取它, 退避 ' + $global:BWSrcSlowMinutes + ' 分钟') 'WARN'
            break
          }
        } else { $fail++; $toStreak = 0 }
        Start-Sleep -Milliseconds 350
      }
      $page++
      if ($page -gt 5) { $page = 1; $ki = ($ki + 1) % $kws.Count }
    }
    $rec.kw_i = $ki
    try { $rec | Add-Member -NotePropertyName wh_page -NotePropertyValue $page -Force } catch {}
    $rec.to_streak = $toStreak
    Set-BwSrcMap $rec 'seen' $seenMap $global:BWSrcSeenMax
    Update-BwFetchStats $rec $ok $skip $fail $tries $true $now | Out-Null
    Save-BwSrcRecs $all
    $extra = ''
    if ($qskip -gt 0) { $extra += ', 画质/比例门槛筛掉 ' + $qskip + ' 张' }
    if ($deadline) { $extra += ', 到时限收手' }
    Log ([string]$def.Name + ' 抓取: 新增' + $ok + ' 跳过' + $skip + ' 失败' + $fail + $extra)
    if (-not $Quiet) { Write-Host ('  完成 [' + [string]$def.Name + ']: 新增 ' + $ok + ', 已存在 ' + $skip + ', 失败 ' + $fail + $extra) }
    return @($out)
  } catch {
    Log ([string]$def.Name + ' 源抓取异常(不影响其它源与换图): ' + $_.Exception.Message) 'WARN'
    return @($out)
  }
}
function Invoke-BwAllSrcFetch([int]$count, [switch]$Quiet, [switch]$Force, [switch]$IgnoreCap) {
  $out = @()
  if ($count -le 0) { return $out }
  foreach ($def in @(Get-BwSourceDefs)) {
    try { $out += @(Invoke-BwSrcFetch -key $def.Key -count $count -Quiet:$Quiet -Force:$Force -IgnoreCap:$IgnoreCap) }
    catch { Log ([string]$def.Name + ' 图源异常(不影响其它源与换图): ' + $_.Exception.Message) 'WARN' }
  }
  return @($out)
}
# 【2026-10-10 修·由用户提问引出】老图循环应当"最早看过的先回来", 而不是洗牌。
#
# 用户原话:「**既然是老图循环, 为什么不从最早的图片开始循环呢**」
# 原来的行为: 回收的老图走 Get-BwBalancedOrder 洗牌; 而且"库里全看过、又没一张
# 够回收间隔"时会走「历史清零重来」分支, 把整库重新洗一遍 —— 于是同一张图两次
# 出现的间隔**忽长忽短**(平均 35 小时 = 70 张 x 30 分钟, 但有的 1 小时就撞回来)。
# 用户就是这么发现"这张壁纸怎么又出现了"的。
#
# 现在: 按"上次看过"从**最早到最近**排 —— 间隔被拉到最大而且均等。
# 时间戳不明的(Get-BwSeenDays 返回 -1)按"很老"处理排在最前: 它们本来就是靠
# Test-BwOldImageReusable 的"名单位置(最近 20 条之外)"判定为老的。
function Get-BwOldestFirst($s, [string[]]$names, [DateTime]$now) {
  $list = @($names | Where-Object { $_ })
  if ($list.Count -le 1) { return @($list) }
  $tmp = @($list | ForEach-Object {
    $d = -1
    try { $d = Get-BwSeenDays $s (Get-BwNameKey $_) $now } catch { $d = -1 }
    $age = 99999                      # 时间戳不明 -> 当"很老", 排最前
    if ($d -ge 0) { $age = $d }
    [pscustomobject]@{ Name = $_; Age = $age }
  } | Sort-Object -Property @{ Expression = { $_.Age }; Descending = $true },
                            @{ Expression = { $_.Name }; Descending = $false })
  return @($tmp | ForEach-Object { $_.Name })
}
# 2026-10-09 轮换均衡(用户要求"四个源轮流出现, 别让某源霸屏或缺席"):
# 纯随机洗牌在库容悬殊时很难看 —— 比如一类 100 张、另一类 6 张, 随机排出来经常
# "连着七八张都是同一类"或者"张数少的那类大半天没露面"。
# 做法: 先按来源分组、每组自己洗牌, 再**轮流从每组抽一张**;
# 起点每轮往后挪一格, 所以也不会永远是同一个源打头。张数少的源因此能均匀插在整个队列里。
function Get-BwBalancedOrder([string[]]$names, [int]$turn) {
  $list = @($names | Where-Object { $_ })
  if ($list.Count -le 1) { return @($list) }
  $c = $null
  try { $c = Get-BwConfig } catch { $c = $null }
  $srcOf = @{}
  $keys = @()
  try {
    foreach ($f in @(Get-BwSpotlightAll)) { $srcOf[[string]$f.Name] = 'spot' }
    $keys += 'spot'
    foreach ($def in @(Get-BwSourceDefs)) {
      $d = Get-BwSrcDir $c $def.Key
      if (-not $d) { continue }
      $keys += [string]$def.Key
      foreach ($f in @(Get-BwSrcFiles $d)) { $srcOf[[string]$f.Name] = [string]$def.Key }
    }
  } catch { }
  $keys += 'other'
  $buckets = @{}
  foreach ($k in $keys) { $buckets[$k] = @() }
  foreach ($n in $list) {
    $k = 'other'
    if ($srcOf.ContainsKey([string]$n)) { $k = [string]$srcOf[[string]$n] }
    $buckets[$k] = @($buckets[$k]) + @($n)
  }
  foreach ($k in @($buckets.Keys)) {
    if (@($buckets[$k]).Count -gt 1) { $buckets[$k] = @($buckets[$k] | Sort-Object { Get-Random }) }
  }
  $n0 = @($keys).Count
  if ($n0 -le 0) { return @($list) }
  $idx = [Math]::Abs($turn) % $n0
  $maxLen = 0
  foreach ($k in $keys) { if (@($buckets[$k]).Count -gt $maxLen) { $maxLen = @($buckets[$k]).Count } }
  $order = @()
  for ($i = 0; $i -lt $maxLen; $i++) {
    for ($j = 0; $j -lt $n0; $j++) {
      $kk = $keys[($idx + $j) % $n0]
      $arr = @($buckets[$kk])
      if ($i -lt $arr.Count) { $order += $arr[$i] }
    }
  }
  if ($order.Count -lt $list.Count) {
    # 有文件不属于任何已知目录(理论上不该发生): 剩下的照原样补在队尾, 一张都不能丢
    $got = @{}
    foreach ($o in $order) { $got[[string]$o] = $true }
    foreach ($n in $list) { if (-not $got.ContainsKey([string]$n)) { $order += $n } }
  }
  return @($order)
}

# 2026-10-23 用户要求: 「现在必应和聚焦的新图片比较多, 是否轮换切换?」-> 「改」。
# 改之前: 队列是**全局**按"最旧优先"排的, 于是 1109 张 2020-2023 的必应老图全排在前面,
# 205 张 2026 年的聚焦新图要等约 23 天才轮到 —— 库越大越明显。
# 现在: **每个来源内部仍按原来的"最旧优先"**, 来源之间**按各自张数比例均匀穿插**
# (1109 : 205 ≈ 每 6 张里 1 张聚焦)。这样两边的完整轮回时长也基本一样(都约 3 周),
# 既不会"新图老也轮不到", 也不会让某一个来源霸屏。
# 算法用"平滑加权轮转"(smooth weighted round-robin): 每步给每个还没出完的组加上它自己的
# 权重, 取权重最大的那组出一张, 再减掉总权重 —— 出来的比例平稳, 不会成段扎堆。
function Merge-BwQueueBySource([string[]]$ordered) {
  $list = @($ordered | Where-Object { $_ })
  if ($list.Count -le 2) { return @($list) }
  $c = $null
  try { $c = Get-BwConfig } catch { $c = $null }
  # 每张图属于哪个来源 —— 认不出来的一律算 other(照原顺序排在最后)
  $srcOf = @{}
  try {
    foreach ($f in @(Get-BwSpotlightAll)) { $srcOf[[string]$f.Name] = 'spot' }
    foreach ($def in @(Get-BwSourceDefs)) {
      $d = Get-BwSrcDir $c $def.Key
      if (-not $d) { continue }
      foreach ($f in @(Get-BwSrcFiles $d)) { $srcOf[[string]$f.Name] = [string]$def.Key }
    }
    foreach ($f in @(Get-BwBingAll)) { $srcOf[[string]$f.Name] = 'bing' }
  } catch { }
  $keys = @('spot', 'bing', 'other')
  try { foreach ($def in @(Get-BwSourceDefs)) { if ($keys -notcontains [string]$def.Key) { $keys += [string]$def.Key } } } catch { }
  $bucket = @{}
  foreach ($k in $keys) { $bucket[$k] = New-Object System.Collections.ArrayList }
  foreach ($n in $list) {
    $k = 'other'
    if ($srcOf.ContainsKey([string]$n)) { $k = [string]$srcOf[[string]$n] }
    if (-not $bucket.ContainsKey($k)) { $bucket[$k] = New-Object System.Collections.ArrayList; $keys += $k }
    [void]$bucket[$k].Add([string]$n)
  }
  $groups = @()
  foreach ($k in $keys) {
    $arr = @($bucket[$k] | Where-Object { $_ })
    if ($arr.Count -eq 0) { continue }
    $groups += ,@{ K = [string]$k; Items = $arr; Next = 0; Weight = $arr.Count; Credit = 0.0 }
  }
  if ($groups.Count -le 1) { return @($list) }
  $totalW = 0
  foreach ($g in $groups) { $totalW += [int]$g.Weight }
  $out = New-Object System.Collections.ArrayList
  while ($out.Count -lt $list.Count) {
    $pick = -1
    $best = -1.0e18
    for ($i = 0; $i -lt $groups.Count; $i++) {
      $g = $groups[$i]
      if ($g.Next -ge $g.Items.Count) { continue }
      $g.Credit = [double]$g.Credit + [double]$g.Weight
      if ($g.Credit -gt $best) { $best = $g.Credit; $pick = $i }
    }
    if ($pick -lt 0) { break }
    $pg = $groups[$pick]
    [void]$out.Add([string]$pg.Items[$pg.Next])
    $pg.Next = [int]$pg.Next + 1
    $pg.Credit = [double]$pg.Credit - [double]$totalW
  }
  if ($out.Count -lt $list.Count) {
    # 理论上不该发生(每个名字都在某个组里); 真漏了就照原顺序补在队尾, 一张都不能丢
    $got = @{}
    foreach ($o in $out) { $got[[string]$o] = $true }
    foreach ($n in $list) { if (-not $got.ContainsKey([string]$n)) { [void]$out.Add([string]$n) } }
  }
  # 一行日志, 日后翻日志就能确认"到底怎么穿插的"
  $sumTxt = ''
  foreach ($g in $groups) { $sumTxt += (' / ' + $g.K + ' ' + @($g.Items).Count + ' 张') }
  Log ('队列按来源交错: 共 ' + $list.Count + ' 张' + $sumTxt)
  return @($out)
}

# 把库里的图洗一次牌。
# 注意: 光"洗牌"只能保证**一轮之内**不重复 —— 队列发完再洗一轮时, 库里所有图
# (包括上一轮全看过的)都会被重新洗进来, 客户就会又看到昨天那张。
# 所以洗牌前先把「看过」名单里的挑出去, 只排没看过的。
# 开了「只看收藏」就只洗收藏里那几张; 收藏里一张都用不了(还没收藏、或全被删了)时
# 退回洗整个库 —— 不然会卡在"挑不出图"上, 永远不换壁纸。
function Get-BwFreshQueue($s) {
  $c = Get-BwConfig
  $names = @()
  if ([bool]$c.fav_only) {
    foreach ($f in @(Get-BwFavFiles $s)) { $names += [string]$f.Name }
    if ($names.Count -eq 0) {
      Log '只看收藏: 收藏里没有能用的图, 这一轮先从整个库里挑'
      foreach ($f in @(Get-BwRotPool)) { $names += [string]$f.Name }
    }
  } else {
    # 2026-10-09: 轮换图池 = 聚焦库 + 开着的其它图源库 —— 新源的图与聚焦图
    # **同一个队列**轮换(用户要求"参与正常轮换")。队列里只存文件名, 取图时各个库挨个找。
    foreach ($f in @(Get-BwRotPool)) { $names += [string]$f.Name }
    # 2026-12-18 (GitHub #10 「收藏 + 新增图里随意轮」): 「跨库打散」开关。
    # 默认关 = 老口径(当前模式的库优先, 用尽才串别的库); 打开 = 把当前模式的库 +
    # 所有启用图源的库 + 收藏 + 必应存档合成一个池, 下面再随机打散排队。
    # 只在这一层做并集: 取图 / 落盘 / 裁剪 / 回收全都按文件名处理, 一个字都不用动。
    if ([bool]$c.mix_pool) {
      try {
        foreach ($f in @(Get-BwFavFiles $s)) { $names += [string]$f.Name }
        foreach ($f in @(Get-BwBingAll)) { $names += [string]$f.Name }
        foreach ($sdef in @(Get-BwSourceDefs)) {
          if (-not (Get-BwSrcEnabled $c $sdef.Key)) { continue }
          $md = Get-BwSrcDir $c $sdef.Key
          if (-not $md) { continue }
          foreach ($f in @(Get-BwSrcFiles $md)) { $names += [string]$f.Name }
        }
        $names = @($names | Where-Object { $_ } | Select-Object -Unique)
      } catch { Log ('跨库打散: 并集出错(本轮按原池走): ' + $_.Exception.Message) 'WARN' }
    }
  }
  if ($names.Count -eq 0) { return @() }
  $allNames = @($names)

  # ===== 2026-11-05 用户定死: 桌面轮换的图片不能重复 =====
  # 只把「从没用过」的图排进队列。用过的一律不再回来 —— 老图循环 / 回收站搬回 /
  # 历史清零重来 / 源 rot 回收 全部退役; 下面那段历史实现保留但不执行。
  if ($global:BWNoRepeat) {
    $strictSeen = @{}
    foreach ($h in @(Get-BwHist $s)) { if ($h) { $strictSeen[[string]$h] = $true } }
    foreach ($sdef in @(Get-BwSourceDefs)) {
      try {
        $r0 = Get-BwSrcRec (Get-BwSrcRecs) $sdef.Key
        # 注意: seen 是"下载过"不是"用过", 刚下好还没轮到的新图必须能进队列, 不能算进来。
        foreach ($kk in @((Get-BwSrcMap $r0.rot).Keys)) { $strictSeen[[string]$kk] = $true }
      } catch {}
    }
    $strictFresh = @($names | Where-Object { -not $strictSeen.ContainsKey((Get-BwNameKey $_)) })
    if ($strictFresh.Count -eq 0) {
      Log ('重洗队列(不重复): 库里 ' + $names.Count + ' 张全都用过了 -> 交给换图流程淘汰旧图并下载新图')
      return @()
    }
    Log ('重洗队列(不重复): 库里 ' + $names.Count + ' 张, 只排没用过的 ' + $strictFresh.Count + ' 张')
    if ([bool]$c.mix_pool) {
      # 跨库打散: 不按"哪个库先下完谁优先", 全部混在一起随机排 —— 收藏 + 新图真正随手轮。
      $shuf = @($strictFresh | Sort-Object { Get-Random })
      Log ('跨库打散: 本轮按随机顺序排队 ' + $shuf.Count + ' 张')
      return $shuf
    }
    return @(Get-BwOldestFirst $s $strictFresh (Get-Date))
  }
  # ===== 以下为历史实现, 严格不重复模式下不再执行 =====

  # 挑掉看过的
  $recycleMode = $false     # 这一轮是不是"老图循环"
  $oldestFirst = $false     # 走了"历史清零重来"那条分支(整库按最早看过优先排)
  $freshPart = @()
  $oldPart = @()
  $seen = @{}
  foreach ($h in @(Get-BwHist $s)) { if ($h) { $seen[[string]$h] = $true } }
  # 2026-10-09: 新图源各有自己的「轮换过」表(sources.json 的 rot), 作用与「看过」名单一样。
  # 顺手做一次老图回收: 某个源没轮到过的不足 20 张时, 把 >= recycle_min_days 天没出现过的
  # 键从 rot 里摘掉 —— 它们立刻回到这一轮的队列里(文件本来就在库里, 零下载)。
  foreach ($sdef in @(Get-BwSourceDefs)) {
    if (-not (Get-BwSrcEnabled $c $sdef.Key)) { continue }
    try {
      $sall = Get-BwSrcRecs
      $srec = Get-BwSrcRec $sall $sdef.Key
      $sdir = Get-BwSrcDir $c $sdef.Key
      $shave = @{}
      foreach ($sf in @(Get-BwSrcFiles $sdir)) {
        $sk = Get-BwNameKey $sf.Name
        if ($sk) { $shave[[string]$sk] = $true }
      }
      if ((Update-BwSrcRotRecycle $srec $shave (Get-Date) (Get-BwRecycleMinDays $c) $sdef) -gt 0) {
        Save-BwSrcRecs $sall
      }
      foreach ($sk2 in @((Get-BwSrcMap $srec.rot).Keys)) { $seen[[string]$sk2] = $true }
    } catch {}
  }
  if ($seen.Count -gt 0) {
    $fresh = @($names | Where-Object { -not $seen.ContainsKey((Get-BwNameKey $_)) })
    # 2026-10-09 (源池保护): 未看过的快见底了(< 20 张), 先把「已看过」文件夹里还在本地的
    # 老图移回库(零网络开销), 再重新分一次组 —— 移回来的图就算"已经在库里"了。
    # 独立模式(commons/picsum)没有"已看过"回收站, 别把聚焦回收站里的老图搬进这个池子。
    if (($fresh.Count -lt $global:BWRecycleBelow) -and ((Get-BwMode) -eq 'focus')) {
      $back = @(Restore-BwRecycledFiles $s ($global:BWRecycleBelow - $fresh.Count))
      if ($back.Count -gt 0) {
        foreach ($p in $back) { $names += (Split-Path $p -Leaf) }
        $allNames = @($names)
        $fresh = @($names | Where-Object { -not $seen.ContainsKey((Get-BwNameKey $_)) })
      }
    }
    if ($fresh.Count -ge $global:BWRecycleBelow) {
      Log ('重洗队列: 库里 ' + $names.Count + ' 张, 看过 ' + ($names.Count - $fresh.Count) + ' 张 -> 没看过的 ' + $fresh.Count + ' 张排最前, 其余按"最旧优先"接在后面')
    }
    # 【2026-10-10 晚·用户要求: 永远按最旧优先(从远到近)】
    # 原来这里是 if/else 两条路: "没看过的够 20 张"就走单独一条 —— 这一轮只排没看过的,
    # 必应库和够老的老图全被挡在外面; 不足 20 张才走下面的"老图循环", 而必应库那时
    # 还要"等聚焦一张没看过的都不剩"。用户把口径定成一句话, 两条路就此合并成一条:
    #   · 池子 = 聚焦库 + 必应库(上面已排除做了记号的外来图);
    #   · 没看过的(没有"上次看过"时间)被 Get-BwOldestFirst 当成"最老"天然排最前, 内部按文件名日期从早到晚;
    #   · 看过的按"上次看过时间"从早到晚接在后面; 不够 recycle_min_days 天的老图仍不排(尊重"间隔"设置)。
    # 用户原话:「原则上是从最旧的图片开始切换 / 从远到近」「永远按最旧优先」。
    # (`$names.Count -gt 0` = 池子非空才组装; 进到这里池子必然是空的或非空, 不影响语义。)
    if ($names.Count -gt 0) {
      # 池子组装(2026-10-10 晚起: 无论有没有"没看过的", 都走这一条):
      # 够久没出现过(>= recycle_min_days 天)的老图也排进来, 由 Get-BwOldestFirst 统一排序;
      # 没看过的因为没有"上次看过"时间, 天然排在最前面。
      #
      # 【2026-10-10 修·用户提议】用户原话:
      #   「**可以打开思路, 聚焦的图片轮完了, 可以轮必应图库啊, 从最早开始轮**」
      # 对 —— 必应库那几十张本来**根本不参与轮换**(见 Get-BwRotPool 的说明:
      # 它按"每日一图"的节奏走), 于是聚焦那几十张被反复轮、必应那几十张一直躺着。
      # 现在: **必应库每一轮都并进池子**(2026-10-10 晚去掉"等聚焦轮完"的闸门之后,
      # 不再有"只有聚焦见底才并"这回事), 和聚焦图一起按"最旧优先"排 ——
      # 图池大一截、重复来得更慢; "每日一图"照旧, 不受影响。
      # 必应库并进队列只在 focus(混合)模式做; commons/picsum 是"独立模式", 池子里只有那一个源的图,
      # 绝不掺必应(用户要求"每个独立的源全部独立循环")。
      # 2026-11-08: 必应库(老库, 诗意标题非三要素)按用户要求移出轮换, 不再并入队列。
      $bingAdd = @()
      $allNames = @($names)
      $now2 = Get-Date
      $minDays2 = Get-BwRecycleMinDays (Get-BwConfig)
      $oldPart = @($names | Where-Object {
        $kk = Get-BwNameKey $_
        $seen.ContainsKey($kk) -and (Test-BwOldImageReusable $s $kk $now2 $minDays2)
      })
      # 【2026-10-10 修·审查 P1】刚并进来的必应图**既不在「看过」名单里、
      # hist_at 里也没记过时间**(规则 1 原来不记账, 同批已补), 所以上面那个
      # `$seen.ContainsKey(...)` 条件会把它们**全部漏掉** ——
      # 现象就是"并进来了、但排队时一张都用不上", 等于这次改动白做。
      # 这里把本次新并进来的必应图直接算作"老图": 它们都当过一天"每日一图",
      # 本来就属于"很久没见过"的那一类。
      # 顺序交给下面的 Get-BwOldestFirst —— 没有时间戳的按文件名里的日期从早到晚,
      # 而必应文件名正是 `2026-09-19_…` 这种带日期的, 所以就是"从最早开始轮"。
      # 【2026-10-10 晚·用户改口径: 永远按最旧优先】
      # 这里原来有一道 `$fresh.Count -eq 0` 的闸(必应图只在"聚焦一张没得轮"时才并进来)。
      # 用户后来把口径定成一句话 —— **永远按最旧优先**(从远到近) —— 闸门去掉,
      # 必应库**每一轮都并进池子**, 顺序全交给下面的 Get-BwOldestFirst。
      foreach ($bn in $bingAdd) { if ($oldPart -notcontains $bn) { $oldPart += $bn } }
      if ($oldPart.Count -gt 0) {
        $recycleMode = $true
        $freshPart = @($fresh)
        # 【2026-10-10 修】这一行原来固定写"最早 N 天前看过"。必应图并进来之后
        # 它们大多**没有时间戳**(hist_at 里没有), Get-BwSeenDays 返回 -1,
        # 于是 N 恒为 0, 日志会写成"最早 0 天前看过" —— 读起来像"刚看过",
        # 跟事实(其实是按文件名里的日期从早到晚排的)正好相反。这里如实分开说。
        $oldest = -1
        $unknown = 0
        foreach ($o in $oldPart) {
          $dd = Get-BwSeenDays $s (Get-BwNameKey $o) $now2
          if ($dd -lt 0) { $unknown++ } elseif ($dd -gt $oldest) { $oldest = $dd }
        }
        $ageTxt = '最早 ' + $oldest + ' 天前看过'
        if ($oldest -lt 0) { $ageTxt = '都没有时间戳' }
        elseif ($unknown -gt 0) { $ageTxt = $ageTxt + '; 另 ' + $unknown + ' 张没有时间戳(按文件名里的日期从早到晚)' }
        Log ('轮换队列: 按"最旧优先"共排 ' + ($fresh.Count + $oldPart.Count) + ' 张(没看过 ' + $fresh.Count + ' 张, 老图 ' + $oldPart.Count + ' 张: ' + $ageTxt + ', 间隔 >=' + $minDays2 + ' 天)')
      } elseif ($fresh.Count -eq 0) {
        # 库里的图全都看过、而且一张都还没到回收间隔: 退回老办法 —— 历史清零重来一轮,
        # 但留最近 20 条, 免得刚看完那张翻个身又排到队首。
        #
        # 【2026-10-10 注·第二轮审查指出】加了"聚焦轮完就轮必应库"(见上面那一段)之后,
        # 只要有必应图, 上面那个 `$oldPart.Count -gt 0` 就必然成立, 于是**这条分支
        # 在必应库非空时走不到了**。它现在只在"必应库整个为空"(用户删光了/盘没挂上)
        # 时才兜底 —— 这不是死代码, 但**注释必须说清**, 免得以后有人以为它还是主路径。
        # 顺带说明代价: 少掉的那个副作用是"把 history 裁到最近 20 条"。
        # 不裁也不会涨到天上去 —— Add-BwHist 本身给 history 封了顶(见那边的实现);
        # 而且现在这条路上真正决定顺序的是 Get-BwOldestFirst 的"按时间从早到晚"。
        $s.history = @(@(Get-BwHist $s) | Select-Object -Last 20)
        # 这一轮也**按"最早看过"优先排**, 不再整库洗牌 ——
        # 见 Get-BwOldestFirst 上面那段说明(由用户提问引出)。
        $oldestFirst = $true
        Log ('重洗队列: 库里 ' + $names.Count + ' 张全都看过且还没到回收间隔 -> 历史清零重来(留最近 20 条防连着重复; 本轮按"最早看过"优先排)')
      } else {
        Log ('重洗队列: 未看过的只剩 ' + $fresh.Count + ' 张(不到 ' + $global:BWRecycleBelow + ' 张), 但还没有够 ' + $minDays2 + ' 天的老图可回收 -> 这一轮只排这 ' + $fresh.Count + ' 张')
        $names = $fresh
      }
    }
  }
  # 再挑掉"做了记号的外来图" —— 程序只换自己下过的图。
  # 兜底: 万一库里**全是**外来图 (用户自己的照片放了一堆进来), 挑完就一张不剩了,
  # 那还不如照常用 —— 总不能因为认出来了就一张都不给换。
  $mark = @{}
  foreach ($k in @(@($s.strangers) | Where-Object { $_ })) { $mark[[string]$k] = $true }
  if ($mark.Count -gt 0) {
    $own = @($names | Where-Object { -not $mark.ContainsKey((Get-BwNameKey $_)) })
    if ($own.Count -gt 0) {
      $names = $own
      Log ('重洗队列: 跳过 ' + ($allNames.Count - $own.Count) + ' 张做了记号的外来图')
    } else {
      $names = $allNames
      Log '重洗队列: 库里全是做了记号的外来图, 这一轮照常用它们换 (总得有图可换)'
    }
  }
  # 老图循环: 新图洗牌排在前面(先把没看过的看完)。
  # 【2026-10-10 修·用户提问引出】回收的老图改成**按"上次看过"从最早到最近排**,
  # 不再洗牌 —— 这样每张图两次出现的间隔最大而且均等。
  # 用户原话:「既然是老图循环, 为什么不从最早的图片开始循环呢」。
  # 2026-10-09 那个"按来源轮流抽"的均衡(Get-BwBalancedOrder)是为**四个源**防霸屏加的;
  # 现在图源只剩聚焦一个, 均衡已无意义, 反而盖住了"按时间排"。
  $turn = 0
  try { $turn = [int]$s.refills + [int]$s.shown } catch { $turn = 0 }
  if ($recycleMode) {
    # 2026-10-10 晚·用户要求"永远按最旧优先": 没看过的与看过的放进**同一个**排序,
    # 不再"没看过的先洗牌、老图另排一段"。没看过的没有时间戳, Get-BwOldestFirst 会把它们
    # 当成"最老"排在最前(内部按文件名里的日期从早到晚), 看过的按上次看过时间从早到晚跟在后面。
    # 【2026-10-12 修·P0】freshPart/oldPart 是在上面外来图过滤(再往下 40 行)
    # 之前就定型的; 直接返回会**绕过过滤** —— 做了记号的外来图(用户自己丢进
    # 图库的照片)照样被定时换到桌面上。这里对最终队列补一道同样的过滤:
    # 挑掉有记号的; 万一全被挑光, 就照常用(总得有图可换, 口径与上面一致)。
    $pool = @(@($freshPart) + @($oldPart))
    if ($mark -and $mark.Count -gt 0) {
      $keep = @($pool | Where-Object { -not $mark.ContainsKey((Get-BwNameKey $_)) })
      if ($keep.Count -gt 0) { $pool = $keep }
    }
    return @(Merge-BwQueueBySource (Get-BwOldestFirst $s $pool $now2))
  }
  if ($oldestFirst) {
    # 「历史清零重来」那条分支: 整库按"最早看过"优先排, 不走洗牌
    return @(Merge-BwQueueBySource (Get-BwOldestFirst $s $names $now2))
  }
  return @(Get-BwBalancedOrder $names $turn)
}

# 2026-10-23: 新下载的图别只排在队尾 —— 队列平时只在"空了 / 重洗"时才重建,
# 新图要等下次重洗才轮得到(实测有时要等一整天)。这里把新图插进当前队列的**前 1/3**:
# 既不"下一张就是它"(避免刚换过的又撞回来), 也不至于等半天。
function Add-BwNewToQueue($s, [string[]]$names) {
  if (-not $s) { return 0 }
  $q = @($s.queue | Where-Object { $_ })
  $have = @{}
  foreach ($x in $q) { $have[[string]$x] = $true }
  $add = @()
  foreach ($n in @($names)) {
    $nm = [string]$n
    if (-not $nm) { continue }
    if ($have.ContainsKey($nm)) { continue }
    $have[$nm] = $true
    $add += $nm
  }
  if ($add.Count -eq 0) { return 0 }
  $at = [int][Math]::Floor($q.Count / 3)
  if ($at -lt 0) { $at = 0 }
  $head = @($q | Select-Object -First $at)
  $tail = @($q | Select-Object -Skip $at)
  $s.queue = @(@($head) + @($add) + @($tail))
  Log ('新图进队: ' + $add.Count + ' 张插在队列第 ' + ($at + 1) + ' 位 (队列现在 ' + @($s.queue).Count + ' 张)')
  return $add.Count
}
# 2026-10-24: 本地文件夹图源——扫一遍目录, 把文件名插进队里。
# 只动队列, 不搬文件、不复制、不删: 用户的照片永远原样留在原来的文件夹里。
# 上限 300 张, 免得一个几千张的文件夹把 state.json 和队列撑爆。
function Add-BwLocalToQueue {
  $c = Get-BwConfig
  $dir = Get-BwLocalDir $c
  if (-not $dir) { return 0 }
  # -Force: 用户点了「重新扫一遍」就必须现场重读目录, 不能吃那 3 秒的进程内缓存
  # (实测: 刚丢进文件夹的新图, 3 秒内点重新扫会扫不到 —— 会被当成"点了没反应")
  $files = @(Get-BwLocalFiles $c -Force)
  if ($files.Count -eq 0) { return 0 }
  $names = @()
  foreach ($f in $files) {
    $names += [string]$f.Name
    if ($names.Count -ge 300) { break }
  }
  $s = Get-BwState
  $n = Add-BwNewToQueue $s $names
  if ($n -gt 0) { Save-BwStateKeepFav $s }
  return $n
}
# 库里所有图名的快照(聚焦 + 必应 + 其它图源), 用来算"这一趟新下了哪几张"。
function Get-BwLibNameSet {
  $h = @{}
  try { foreach ($f in @(Get-BwSpotlightAll)) { $h[[string]$f.Name] = $true } } catch {}
  try { foreach ($f in @(Get-BwBingAll)) { $h[[string]$f.Name] = $true } } catch {}
  try {
    $c = Get-BwConfig
    foreach ($def in @(Get-BwSourceDefs)) {
      foreach ($f in @(Get-BwSrcFiles (Get-BwSrcDir $c $def.Key))) { $h[[string]$f.Name] = $true }
    }
    # 2026-10-24: 本地图源的文件也算"库里已经有的", 免得被当成"这趟新下的图"。
    foreach ($f in @(Get-BwLocalFiles (Get-BwConfig))) { $h[[string]$f.Name] = $true }
  } catch {}
  return $h
}

# ---- 收藏 ----
# 名单存在 state.json 里(和 queue 一个口径, 只记文件名), 不在壁纸目录写 sidecar ——
# 那样用户整理图片时会看到一堆额外的小文件, 平白把壁纸文件夹弄脏。
# 图被删掉或挪走后, 收藏项会指向不存在的图; 取用时剔除就行, 不提前清理
# (万一手滑删了, 把图拷回来收藏还在)。
function Get-BwFav($s) {
  if (-not $s) { return @() }
  return @(@($s.favorites | Where-Object { $_ }) | ForEach-Object { [string]$_ })
}
function Test-BwFav($s, [string]$name) {
  if (-not $name) { return $false }
  $n = [string]$name
  foreach ($f in (Get-BwFav $s)) { if ($f -eq $n) { return $true } }
  return $false
}
# 返回是否真的新增了 —— 已经收藏过的返回 False, 不重复记, 也不重复提示。
function Add-BwFav($s, [string]$name) {
  if (-not $name) { return $false }
  $n = [string]$name
  if (Test-BwFav $s $n) { return $false }
  # 必须写成 @(Get-BwFav $s) + @($n), 两边都是数组。
  # 单元素数组从函数返回时会被**展开成标量字符串**, 这时 `字符串 + 数组` 走的是
  # 字符串拼接而不是数组连接 —— 结果是收藏第二张时两个文件名首尾相连变成一条,
  # 收藏夹里就只剩一个拼坏的名字, 两张都不生效 (实测: 加第 2 张后 favcount 仍是 1)。
  $s.favorites = @(@(Get-BwFav $s) + @($n))
  return $true
}
function Remove-BwFav($s, [string]$name) {
  if (-not $name) { return $false }
  $n = [string]$name
  $before = @(Get-BwFav $s).Count
  $s.favorites = @(@(Get-BwFav $s) | Where-Object { $_ -ne $n })
  return (@(@($s.favorites)).Count -lt $before)
}
# 收藏里**现在还在库里**的文件 (必应、聚焦两个库都算)。不在库里的直接跳过。
function Get-BwFavFiles($s) {
  $want = @{}
  foreach ($n in (Get-BwFav $s)) { $want[$n] = $true }
  if ($want.Count -eq 0) { return @() }
  $out = @()
  # 2026-10-09: 轮换图池(聚焦 + 开着的新图源)都算"收藏里还能用的图"
  foreach ($f in @(Get-BwRotPool)) { if ($want.ContainsKey([string]$f.Name)) { $out += $f } }
  foreach ($f in @(Get-BwBingAll)) { if ($want.ContainsKey([string]$f.Name)) { $out += $f } }
  return @($out)
}
# 队列里存的是文件名, 而图随时可能被用户自己删掉或挪到别处 —— 这是完全正常的操作,
# 不是故障。所以每次取图之前先把"已经不在库里"的名字一次性剔掉, 而不是等轮到它
# 才发现不存在、一张一张慢慢淘汰 (队列上百张时能明显感到卡)。
# 注意: 库目录整个不见了 (移动硬盘没插、网络盘没连上) 时**不动队列** ——
# 那种情况只是暂时读不到, 清掉队列等于把用户的轮换进度白丢了。
# 2026-11-12 用户「做过的不能再做, 常看常新, 不能重复」: 两处换图路径要共用同一份
# 「已经当过壁纸」名单 —— 历史(Get-BwHist) + 各图源轮换表(rot)。抽出来给 Sync-BwQueue
# 和 Invoke-BwOnTimeSwap 共用, 杜绝「准时换图不重复、半小时到点却把旧图又放上去」的打架。
function Get-BwUsedKeys($s) {
  $used = @{}
  foreach ($h in @(Get-BwHist $s)) { if ($h) { $used[[string]$h] = $true } }
  foreach ($sdef in @(Get-BwSourceDefs)) {
    try {
      $r0 = Get-BwSrcRec (Get-BwSrcRecs) $sdef.Key
      foreach ($kk in @((Get-BwSrcMap $r0.rot).Keys)) { $used[[string]$kk] = $true }
    } catch {}
  }
  return $used
}
# ==================== 图池维护: 看过的清出去 / 不够就补 (2026-11-29 用户要求) ====================
# 用户原话:「看过的图片不会清理吗? 不会补图片吗?」
# 口径(与换图挑选共用同一份 Get-BwUsedKeys, 不许另立判据):
#   · 一个库「没看过的」少于 pool_min_fresh 张时才整理: 把**最久没看过**的那批移进
#     本库自己的「已看过」子目录 —— 不删除、可还原、不再参与轮换;
#     池里只留 pool_keep_seen 张看过的图, 当断网时的轮回底子(没图换比重复严重)。
#   · 池里文件太少(< pool_keep_seen + 2 张)时, 从「已看过」搬回最久没看过的补位(零下载)。
#   · 整理完没看过的仍不够 -> 转后台补新图(Start-BwBackfill, 异步, 不拖慢换图)。
#   · 每一步都写日志 —— 用户定死「维修入口必须如实记录, 不许静默」。
function Get-BwPoolMinFresh {
  $v = 12
  try { $c = Get-BwConfig; if ($c.PSObject.Properties['pool_min_fresh']) { $v = [int]$c.pool_min_fresh } } catch { Log ('读配置 pool_min_fresh 失败, 用默认 12: ' + $_.Exception.Message) 'WARN' }
  if ($v -lt 4) { $v = 4 }
  if ($v -gt 60) { $v = 60 }
  return $v
}
function Get-BwPoolKeepSeen {
  # 2026-12-03：原来留 12 张，池子被剃到 12~13 张，30 分钟一轮等于半天就轮回一遍，
  # 用户体感"老是这几张、越修越糟"。改成留 24 张（上限 60），池子不会再被压干。
  $v = 24
  try { $c = Get-BwConfig; if ($c.PSObject.Properties['pool_keep_seen']) { $v = [int]$c.pool_keep_seen } } catch { Log ('读配置 pool_keep_seen 失败, 用默认 24: ' + $_.Exception.Message) 'WARN' }
  if ($v -lt 2) { $v = 2 }
  if ($v -gt 60) { $v = 60 }
  return $v
}
function Get-BwPoolSeenFolder([string]$dir) {
  if (-not $dir) { return '' }
  return (Join-Path $dir '已看过')
}
# 把一张图移进本库的「已看过」子目录(不删)。重名加时间后缀; 连搬都搬不动才退回老办法。
function Move-BwToPoolSeen([string]$path, [string]$dir) {
  if (-not $path) { return $false }
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  $d2 = Get-BwPoolSeenFolder $dir
  if (-not $d2) { return (Move-BwToRecycle $path) }
  [void](New-BwDir $d2)
  $leaf = Split-Path $path -Leaf
  $dst = Join-Path $d2 $leaf
  if (Test-Path -LiteralPath $dst) {
    $base = [System.IO.Path]::GetFileNameWithoutExtension($leaf)
    $ext = [System.IO.Path]::GetExtension($leaf)
    $dst = Join-Path $d2 ($base + '_' + (Get-Date -Format 'yyyyMMddHHmmss') + $ext)
  }
  try {
    Move-Item -LiteralPath $path -Destination $dst -ErrorAction Stop
    return $true
  } catch {}
  return (Move-BwToRecycle $path)
}
# 一个库的现状: 总共几张 / 没看过的几张 / 看过的几张(File 对象)。
function Get-BwPoolStat($s, [string]$dir) {
  $files = @()
  if ($dir -and (Test-Path -LiteralPath $dir)) {
    $files = @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue)
  }
  $used = Get-BwUsedKeys $s
  $fresh = @()
  $seen = @()
  foreach ($f in $files) {
    $k = Get-BwNameKey $f.Name
    if ($k -and (-not $used.ContainsKey([string]$k))) { $fresh += $f } else { $seen += $f }
  }
  return [PSCustomObject]@{ Dir = $dir; Files = $files; Fresh = $fresh; Seen = $seen; FreshCount = $fresh.Count; SeenCount = $seen.Count; Total = $files.Count }
}
# 整理一个库: 没看过的不足阈值时, 把最久没看过的「看过图」移进「已看过」。返回移走张数。
function Invoke-BwPoolTidy($s, [string]$dir, [string]$label) {
  if (-not $dir) { return 0 }
  if (-not (Test-Path -LiteralPath $dir)) { return 0 }
  $st = Get-BwPoolStat $s $dir
  if ($st.Total -le 0) { return 0 }
  $minFresh = Get-BwPoolMinFresh
  if ($st.FreshCount -ge $minFresh) { return 0 }
  $keepSeen = Get-BwPoolKeepSeen
  # 当前正在显示的那张、收藏的图都不能动
  $curKey = ''
  if ($s.last_wall) { $curKey = Get-BwNameKey (Split-Path ([string]$s.last_wall) -Leaf) }
  $favKeys = @{}
  foreach ($fn in @(Get-BwFav $s)) {
    if (-not $fn) { continue }
    $favKeys[[string]$fn] = $true
    $fk = Get-BwNameKey ([string]$fn)
    if ($fk) { $favKeys[[string]$fk] = $true }
  }
  $hat = $null
  try { $hat = Get-BwHistAt $s } catch { $hat = $null }
  # 排序键先算成一张表(完整路径 -> 上次换上时刻), 再按它排。
  # 不用内嵌 try/catch 的 Sort-Object 表达式: PowerShell 解析器认不了脚本块里的 try。
  $keyTime = @{}
  foreach ($f in @($st.Seen)) {
    $t = [datetime]::MinValue
    $k = Get-BwNameKey $f.Name
    if ($hat -and $k -and $hat.ContainsKey([string]$k)) {
      try { $t = [datetime]::ParseExact([string]$hat[[string]$k], 'yyyy-MM-dd HH:mm:ss', $null) } catch { $t = [datetime]::MinValue }
    }
    $keyTime[[string]$f.FullName] = $t
  }
  $cand = @($st.Seen | Where-Object {
      $k = Get-BwNameKey $_.Name
      ($k -ne $curKey) -and (-not $favKeys.ContainsKey([string]$k)) -and (-not $favKeys.ContainsKey([string]$_.Name))
    })
  $cand = @($cand | Sort-Object -Property @{ Expression = { $keyTime[[string]$_.FullName] } })
  $over = $cand.Count - $keepSeen
  if ($over -le 0) {
    Log ('图池整理[' + $label + ']: 池里 ' + $st.Total + ' 张, 没看过的 ' + $st.FreshCount + ' 张(<' + $minFresh + '), 可移的看过图只有 ' + $cand.Count + ' 张(要留 ' + $keepSeen + ' 张做断网轮换), 这次不动')
    return 0
  }
  $plan = @($cand | Select-Object -First $over)
  # 试运行也必须有结论行(用户定死「日志不许空白、不许只打半句」): 说清本来要移几张、留几张
  if ($global:BWDry) {
    $names = (@($plan | ForEach-Object { $_.Name }) | Select-Object -First 3) -join ', '
    Log ('试运行[图池整理][' + $label + ']: 池里 ' + $st.Total + ' 张, 没看过的 ' + $st.FreshCount + ' 张(<' + $minFresh + '), 本应把 ' + $plan.Count + ' 张已看过的移进本库「已看过」, 池里留 ' + ($st.Total - $plan.Count) + ' 张(示例: ' + $names + ')')
    return 0
  }
  $moved = 0
  $failed = 0
  foreach ($f in $plan) {
    if (Move-BwToPoolSeen $f.FullName $dir) { $moved++ } else { $failed++ }
  }
  $tail = ''
  if ($failed -gt 0) { $tail = ', 另有 ' + $failed + ' 张没搬动(下一轮再试)' }
  Log ('图池整理[' + $label + ']: 池里 ' + $st.Total + ' 张, 没看过的 ' + $st.FreshCount + ' 张(<' + $minFresh + ') -> 把 ' + $moved + ' 张已看过的移进本库「已看过」(不删、可还原), 池里留 ' + ($st.Total - $moved) + ' 张' + $tail)
  return $moved
}
# 池子太瘦(文件不够)时, 从本库「已看过」搬回最久没看过的几张补位(零下载)。返回搬回张数。
function Invoke-BwPoolRestore($s, [string]$dir, [string]$label) {
  if (-not $dir) { return 0 }
  if (-not (Test-Path -LiteralPath $dir)) { return 0 }
  # 2026-11-29 实测: 补位阈值不能和整理保留数贴太近 —— 整理留 12 张、补位又想补到 14 张,
  # 两边一轮一轮互相搬(移 2 张又搬回 1 张), 文件白挪、日志全是噪音。
  # 补位只在"池里少于 keepSeen-2 张"时动(留 2 张缓冲), 整理后的池子绝不会立刻触发它。
  $want = (Get-BwPoolKeepSeen) - 2
  if ($want -lt 3) { $want = 3 }
  $curN = @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue).Count
  if ($curN -ge $want) { return 0 }
  $d2 = Get-BwPoolSeenFolder $dir
  if (-not (Test-Path -LiteralPath $d2)) { return 0 }
  $hat = $null
  try { $hat = Get-BwHistAt $s } catch { $hat = $null }
  $files = @(Get-ChildItem -LiteralPath $d2 -File -Filter *.jpg -ErrorAction SilentlyContinue)
  $keyTime = @{}
  foreach ($f in $files) {
    $t = [datetime]::MinValue
    $k = Get-BwNameKey $f.Name
    if ($hat -and $k -and $hat.ContainsKey([string]$k)) {
      try { $t = [datetime]::ParseExact([string]$hat[[string]$k], 'yyyy-MM-dd HH:mm:ss', $null) } catch { $t = [datetime]::MinValue }
    }
    $keyTime[[string]$f.FullName] = $t
  }
  $ord = @($files | Sort-Object -Property @{ Expression = { $keyTime[[string]$_.FullName] } })
  $need = $want - $curN
  $plan = @($ord | Select-Object -First $need)
  if ($global:BWDry) {
    if ($plan.Count -gt 0) { Log ('试运行[图池补位][' + $label + ']: 池里只剩 ' + $curN + ' 张, 本应从「已看过」搬回 ' + $plan.Count + ' 张') }
    return 0
  }
  $back = 0
  foreach ($f in $plan) {
    $dst = Join-Path $dir $f.Name
    if (Test-Path -LiteralPath $dst) { continue }
    try { Move-Item -LiteralPath $f.FullName -Destination $dst -ErrorAction Stop; $back++ } catch { Log ('图池补位[' + $label + ']: 搬回失败 ' + $f.Name + ' - ' + $_.Exception.Message) }
  }
  if ($back -gt 0) { Log ('图池补位[' + $label + ']: 池里只剩 ' + $curN + ' 张 -> 从「已看过」搬回 ' + $back + ' 张(零下载)') }
  return $back
}
# 一个模式的库做完整维护: 整理 + 补位 + 后台补新图。返回整理搬走的张数。
# -NoRefill: 调用方紧接着自己就要抓新图(到点换图), 不再另起后台补货, 免得两处同时抓同一个源。
function Invoke-BwPoolMaintain($s, [string]$mode, [string]$label, [switch]$NoRefill) {
  $c = Get-BwConfig
  $dir = ''
  if ($mode -eq 'focus') { $dir = [string]$c.spotlight_save_dir }
  elseif ($mode -eq 'bing') { $dir = [string]$c.bing_save_dir }
  else { try { $dir = Get-BwSrcDir $c $mode } catch { $dir = '' } }
  if (-not $dir) { return 0 }
  $moved = 0
  try { $moved = Invoke-BwPoolTidy $s $dir $label } catch { Log ('图池整理异常[' + $label + ']: ' + $_.Exception.Message) 'WARN' }
  try { [void](Invoke-BwPoolRestore $s $dir $label) } catch { Log ('图池补位异常[' + $label + ']: ' + $_.Exception.Message) 'WARN' }
  # 整理完还是不够没看过的 -> 后台补新图。人不在/断网(BW_LOCAL_ONLY=1)时不联网; 必应按日一换不掺和。
  if ((($env:BW_LOCAL_ONLY -ne '1') -and ($mode -ne 'bing') -and (-not $NoRefill))) {
    try {
      $fresh = (Get-BwPoolStat $s $dir).FreshCount
      $minFresh = Get-BwPoolMinFresh
      if ($fresh -lt $minFresh) {
        Log ('图池补图[' + $label + ']: 没看过的只有 ' + $fresh + ' 张(<' + $minFresh + '), 已转后台补新图(不拖慢这次换图)')
        Start-BwBackfill 3 -Mode $mode -ForceDue
      }
    } catch { Log ('图池补图异常[' + $label + ']: ' + $_.Exception.Message) 'WARN' }
  }
  return $moved
}
function Sync-BwQueue($s) {
  $c = Get-BwConfig
  $dir = $c.spotlight_save_dir
  if (-not (Test-Path -LiteralPath $dir)) { return 0 }
  $live = @{}
  # 2026-11-10 四模式彻底隔离: "还在库里"只认当前模式的库(Get-BwRotPool 已按模式返回各自库),
  # 不再无条件把必应库算进来 —— 那会让切模式后上一库的旧图留在队列里被继续换出。
  foreach ($f in @(Get-BwRotPool)) { $live[[string]$f.Name] = $true }
  $before = @($s.queue | Where-Object { $_ }).Count
  if ($before -eq 0) { return 0 }
  # 2026-11-12 修重复: 队列里"已经当过壁纸"的图也要剔除, 不能只剔被删的。
  # 原来队列是补货时一次性洗好的固定列表, 用过的图不移除 -> 「半小时到点」从队列
  # 又取到旧图, 与「准时换图」(只从没用过里挑) 打架, 于是同一批图反复出现。
  $used = @{}
  if ($global:BWNoRepeat) { $used = Get-BwUsedKeys $s }
  $s.queue = @($s.queue | Where-Object { $_ -and $live.ContainsKey([string]$_) -and (-not $used.ContainsKey((Get-BwNameKey [string]$_))) })
  $gone = $before - @($s.queue).Count
  if ($gone -gt 0) { Log ('队列剔除 ' + $gone + ' 张不在库里或已当过壁纸的图, 只留没用过的') }
  return $gone
}
# 取队列里下一张。队列空了(或剩下的图被手动删了) -> 下载一批新的重洗。
# 好处: 洗牌后的队列总有图可取, 所以不需要"抓不到新图就清空历史"那种兜底分支,
# 也就不会有"挑不出图 -> 永远不换壁纸"的死局。
# 后台补货 (v1.6.5): 把新图下到库里, 并重洗队列让下一张就能轮到。
# 在隐藏进程里由 Start-BwBackfill 调用, 前台换图不干等。
# (名字带 Spot: 1295 行附近那个不带参数的 Invoke-BwBackfill 是必应补漏, 别混)
function Invoke-BwSpotBackfill([int]$count, [switch]$Force, [string]$Mode, [switch]$ForceDue) {
  try {
    if ($count -le 0) { return }
    # 试运行: 后台补货什么都不做 —— 它要联网下载, 还要重洗队列并落盘(H-8 的口径:
    # -DryRun 不许有任何副作用)。原来这道闸只加在 Start-BwBackfill 上, 直接调用本函数
    # (后台子进程就是直接调的)照样会干活。
    if ($global:BWDry) { Log ('试运行: 本应后台补货 ' + $count + ' 张壁纸, 不下载、不重洗队列'); return }
    $c = Get-BwConfig
    # 2026-11-05: 后台子进程启动时读一次模式, 用户可能在这几分钟里切了模式。
    # 二次校验: 旧任务不许按旧模式下图, 否则会把别的源的图塞进新模式的库/队列。
    $curMode = Get-BwMode
    if ($Mode -and ($Mode -ne $curMode)) {
      Log ('后台补货跳过: 启动时为 ' + $Mode + ' 模式, 当前已是 ' + $curMode + ' 模式, 不按旧模式下图')
      return
    }
    # 必应模式每日一图: 不预取候选、不抓聚焦/其它图源, 只由定时巡检补齐错过的日期。
    if ($curMode -eq 'bing') {
      Log '后台补货跳过: 必应模式每天一张, 只由定时巡检补齐错过的日期, 不抓聚焦或其它图源'
      return
    }
    # commons/picsum 是独立模式: 后台补货只补那一个源, 不碰聚焦/必应(各自成循环)。
    $mk = Get-BwModeSrcKey
    if ($mk) {
      [void](Invoke-BwSrcFetch -key $mk -count $count -Quiet -Force:$Force -IgnoreCap:$Force)
      [void](Invoke-BwSrcGenericNameFix (Get-BwSrcDir $c $mk))
      $s = Get-BwState
      if ($s) {
        $q0 = @($s.queue | Where-Object { $_ })
        if ($q0.Count -eq 0) { $s.queue = @(Get-BwFreshQueue $s); Log ('后台补货结束(' + $mk + ' 模式): 队列空, 已重洗成 ' + @($s.queue).Count + ' 张') }
        Save-BwState $s
      }
      Log ('后台补货结束(' + $mk + ' 模式): 库中现有 ' + @(Get-BwSrcFiles (Get-BwSrcDir $c $mk)).Count + ' 张')
      return
    }    # focus(默认): 聚焦 + 所有开着的新图源一起补(老行为, 混合池)
    # 记下"下载之前库里有哪些", 下完一比就知道这次新下了哪几张
    $snap = Get-BwLibNameSet
    # 2026-10-09 用户要求"只在库低于阈值时补货": 阈值就是库上限 —— 库已经满了还去下载,
    # 下回来立刻又被 Trim-BwLibrary 淘汰, 纯属白白消耗源池(而且源池总共才 800+ 张)。
    $cap = Get-BwLibCap
    $libN = @(Get-BwSpotlightAll).Count
    if (($cap -gt 0) -and ($libN -ge $cap) -and (-not $Force)) {
      Log ('后台补货跳过: 库里已有 ' + $libN + ' 张 (达到上限 ' + $cap + ' 张), 不再下载, 源池留着慢慢用')
      return
    }
    # -Force = 恢复模式: 库被清空过, 前台先下 1 张之后库就不空了,
    # 光靠"库是空的"这个判断后台就再也不肯下(实测只补回 1 张), 所以显式穿透开关。
    if ($c.auto_fetch -or $Force -or ($libN -eq 0)) {
      $one = @(Invoke-SpotlightFetch -count $count -Quiet -ForceDue:$ForceDue)
    }
    # 2026-11-22 用户拍板: 聚焦模式后台补货时**顺手也补万象/随拍**, 让"借图池"不枯竭。
    # 起因: 库全看过时会借其它库的图顶上, 但那两库只由各自模式补, 聚焦模式下永远不更新,
    # 借完就没了 -> 图荒。现在补聚焦时也把这两个源各补一点, 池子持续有货。
    # 只补各自库(不混进聚焦队列、不改 wallpaper_mode), 面板仍显示用户选的聚焦模式。
    # 各源有自己的去重/画质/低频闸门, 抓不到会自动跳过, 不影响聚焦主库补货。
    foreach ($bk in @('commons','picsum')) {
      try {
        if ((Get-BwSrcEnabled $c $bk) -and ($c.auto_fetch -or $Force)) {
          $null = @(Invoke-BwSrcFetch -key $bk -count 2 -Quiet -Force:$Force -IgnoreCap:$Force)
          Log ('后台补货: 顺手补 ' + $bk + ' 库(为借图池续货, 模式仍 ' + $curMode + ')')
        }
      } catch {}
    }
    # (Invoke-BwAllSrcFetch 保留为公共函数, 但当前四个模式都不在补货路径上调它。)
    # 2026-10-23: 原来这里**整队重洗** —— 新图会被"最旧优先"排到队尾, 又等于没插队。
    # 现在只把**这次新下的**插进队列前 1/3; 队列本来就空才重洗。
    $s = Get-BwState
    if ($s) {
      $after = Get-BwLibNameSet
      $news = @()
      foreach ($k in @($after.Keys)) { if (-not $snap.ContainsKey($k)) { $news += [string]$k } }
      $q0 = @($s.queue | Where-Object { $_ })
      if ($q0.Count -eq 0) {
        $s.queue = @(Get-BwFreshQueue $s)
        Log ('后台补货结束: 队列本来就是空的, 已重洗成 ' + @($s.queue).Count + ' 张')
      } elseif ($news.Count -gt 0) {
        [void](Add-BwNewToQueue $s $news)
      }
      Save-BwState $s
    }
    # 【2026-12-21 issue #13】补货收尾顺手把库里英文标题的图补上中文显示名（只写映射表，不改文件名）。
    # 放在补货进程里：这里没有换图截止时间，翻译慢一点也没事，不会拖住用户按【换一张】。
    try { Repair-BwSpotZhNames 8 } catch {}
    Log ('后台补货结束: 库中现有 ' + @(Get-BwSpotlightAll).Count + ' 张')
  } catch { Log ('后台补货异常: ' + $_.Exception.Message) }
}
# 起一个脱离的隐藏 powershell 进程去跑 Invoke-BwSpotBackfill。
# 锁文件防止菜单和后台 daemon 同时各起一个补货进程; 锁 15 分钟自动过期,
# 进程崩了也不会把补货永久卡死。
function Start-BwBackfill([int]$count, [switch]$Force, [string]$Mode, [switch]$ForceDue) {
  if ($count -le 0) { return }
  if (-not $Mode) { $Mode = Get-BwMode }
  if ($global:BWDry) { Log ('试运行: 本应后台补货 ' + $count + ' 张壁纸(' + $Mode + ' 模式)'); return }
  try {
    $lock = Join-Path $global:BWRoot 'backfill.lock'
    if (Test-Path -LiteralPath $lock) {
      $age = 999.0
      try { $age = ((Get-Date) - (Get-Item -LiteralPath $lock).LastWriteTime).TotalMinutes } catch {}
      if ($age -lt 15) { Log ('后台补货已在进行, 不重复启动 (锁龄 ' + [int]$age + ' 分钟)'); return }
    }
    [System.IO.File]::WriteAllText($lock, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (New-Object System.Text.UTF8Encoding($false)))
    $core = Join-Path $global:BWRoot 'core.ps1'
    $forceTxt = ''
    if ($Force) { $forceTxt = ' -Force' }
    # 救命补货: 库里全用过时, 后台也要能穿透低频闸门, 否则库永远只剩刚下的那一张。
    if ($ForceDue) { $forceTxt += ' -ForceDue' }
    # 用 -EncodedCommand 传命令: Start-Process 拼 -Command 参数时不给带空格的
    # 值加引号, 长命令会被拆碎 —— 实测子进程"删了锁却什么都没干"。base64 免疫。
    $modeTxt = ''
    if ($Mode) { $modeTxt = " -Mode '$Mode'" }
    $cmd = ". '$core'; Invoke-BwSpotBackfill -count $count$forceTxt$modeTxt; Remove-Item -LiteralPath '$lock' -Force -ErrorAction SilentlyContinue"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
    Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand', $b64) | Out-Null
    Log ('换图不再等: 已转后台补货 ' + $count + ' 张 (' + $Mode + ' 模式)')
  } catch { Log ('后台补货启动失败(不影响本次换图): ' + $_.Exception.Message) }
}
# 独立模式的后台缓冲(用户 2026-11-05 要的「后台默默下载几张备用」):
# 队列里待换的图少于 BWSrcPrefetch 张, 就起隐藏子进程补到这个数。
# 图床单张要 8~30 秒也不挡换图 —— 换图只读本地库, 补货全程在后台跑。
# 聚焦/必应模式不进这里, 沿用原来那套按库容量补货的逻辑。
function Start-BwPrefetch {
  try {
    if ($global:BWDry) { return }
    $curMode = Get-BwMode
    # 必应模式每天一张, 不预取候选(补历史日期由定时巡检负责)。
    if ($curMode -eq 'bing') { return }
    $mk = Get-BwModeSrcKey
    $buf = 4
    try { $buf = [int]$global:BWSrcPrefetch } catch {}
    if ($buf -le 0) { return }
    $s = Get-BwState
    $left = 0
    if ($s) { $left = @($s.queue | Where-Object { $_ }).Count }
    if ($left -ge $buf) { return }
    $need = $buf - $left
    Log ('后台预热(' + $curMode + ' 模式): 待换 ' + $left + ' 张, 后台补 ' + $need + ' 张本模式备用, 不影响本次换图')
    Start-BwBackfill $need -Mode $curMode
  } catch { Log ('后台预热异常(不影响换图): ' + $_.Exception.Message) }
}
function Get-BwNextWall($s) {
  $c = Get-BwConfig
  for ($round = 1; $round -le 2; $round++) {
    [void](Sync-BwQueue $s)
    $q = @($s.queue | Where-Object { $_ })
    while ($q.Count -gt 0) {
      $name = [string]$q[0]
      $q = @($q | Select-Object -Skip 1)
      # 队列里只有文件名, 而图可能在几个库里的任何一个(聚焦 / 必应 / 其它图源) ——
      # 挨个找一遍, 都没找到才当"这张被删了"。
      $p = Find-BwWallFile $c $name
      if ($p) {
        # 最后一道闸: 不管前面哪里漏了, 设上桌面之前必须再验一遍 ——
        # 截断的图进了队列/库的话, 在这里隔离掉、换下一张。
        if (-not (Test-BwImageOk $p)) { [void](Move-BwBadImage $p); continue }
        # 2026-11-08: 轮换也只收 16:9。库里遗留的非 16:9 老图不再上桌面。
        $gd = Get-BwImageSize $p
        if ($gd -and ([int]$gd.H -gt 0)) {
          $gs = Get-BwScreenSize
          $sar = if ([int]$gs.H -gt 0) { [double]$gs.W / [double]$gs.H } else { 16.0 / 9.0 }
          $iar = [double]$gd.W / [double]$gd.H
          if (-not (Test-BwAspectFitMulti $iar $sar)) { continue }
        }
        $s.queue = $q; return (Get-Item -LiteralPath $p)
      }
      # 这张被删了, 丢掉接着取下一张
    }
    $s.queue = @()
    # 队列空了要不要下一批新图? 默认**不下** —— 库里现有的图轮着用就行,
    # 想让程序自己补新图的话去菜单 [S] 设置 - [0] 打开。
    # 例外: 库整个被清空(0 张)属于异常状态, 不论开关都自动补救 ——
    # 总不能让用户手动按 [3] 才有图可换。
    # 轮换池按模式取库: commons/picsum 只看各自的库, 其余(含 focus)看聚焦库。
    $mode = Get-BwMode
    $libAll = if ($mode -eq 'commons') { @(Get-BwSrcFiles (Get-BwSrcDir $c 'commons')) }
              elseif ($mode -eq 'picsum') { @(Get-BwSrcFiles (Get-BwSrcDir $c 'picsum')) }
              elseif ($mode -eq 'wallhaven') { @(Get-BwSrcFiles (Get-BwSrcDir $c 'wallhaven')) }
              else { @(Get-BwSpotlightAll) }
    $libCount = $libAll.Count
    $recover = ($libCount -eq 0)
    # 2026-11-05 用户定死: 「实在没有换的，删除旧图片，重新下载新图片」。
    # 队列洗不出来(库里全是用过的图)时, 把最老的几张移进回收站腾位置,
    # 再走下面的"库空补救"路径强制下载(不受 auto_fetch 开关限制)。
    if ($global:BWNoRepeat -and (-not $recover)) {
      $probe = @(Get-BwFreshQueue $s)
      if ($probe.Count -eq 0) {
        # 2026-11-09: 不再「先删旧图再下载」。下载可能长期失败(名字待核定 / 断网),
        # 旧写法会把库越删越空，最后一张都不剩。改为只标记"需要补货"，
        # 等下面真的下到新图之后，才按保留下限淘汰等量旧图。
        Log '队列洗不出来(库里全用过): 转为补货模式, 下载成功后才淘汰旧图'
        $recover = $true
      }
    }
    # 严格不重复: 不许把回收站里的老图再搬回来(搬回来就等于重复)。
    if ($recover -and ($mode -eq 'focus') -and (-not $global:BWNoRepeat)) {
      # 2026-10-09: 库整个空了的时候, 先把「已看过」文件夹里还在本地的老图移回来(零网络开销,
      # 比下载快得多), 移回来就不用再下载了 —— 这也是"老图回收"最省事的那条路。
      # (commons/picsum 没有这套"已看过"回收机制, 库空了就直接下, 不在这里搬)
      $backN = @(Restore-BwRecycledFiles $s 6 -AnyAge).Count
      if ($backN -gt 0) {
        $libCount = @(Get-BwSpotlightAll).Count
        $recover = ($libCount -eq 0)
        Log ('库是空的: 已从「已看过」移回 ' + $backN + ' 张老图, 库里现在 ' + $libCount + ' 张')
      }
    }
    # 2026-11-12: 有新鲜图就直接排队用, 不阻塞前台等下载(upload.wikimedia.org 超时 90 秒,
    #   期间面板队列显示 0, 用户以为坏了)。下载新图放后台 backfill 即可。
    if ($recover -and ($round -eq 1)) {
      # 库空了或全用过了: 前台必须先下 1 张才能换
      $want = Get-BwSpotlightWant
      Log ($mode + ' 库空或全用过, 自动补救 (不等用户手动), 先下 1 张立刻换, 其余后台补')
      $one = @()
      if (-not $global:BWDry) {
        if ($mode -eq 'focus') { $one = @(Invoke-SpotlightFetch -count 1 -Quiet -IgnoreDailyCap:$recover -ForceDue) }
        else { $one = @(Invoke-BwSrcFetch -key $mode -count 1 -Quiet -Force -IgnoreCap) }
      }
      if ($one.Count -gt 0) {
        $newName = Split-Path $one[0] -Leaf
        $newKey = Get-BwNameKey $newName
        # 新下的这张直接拿去换, 不再排回队列(不然稍后会重复看到它);
        # 其余的照常洗牌排成新队列
        $s.queue = @(Get-BwFreshQueue $s | Where-Object { (Get-BwNameKey $_) -ne $newKey })
        # 恢复模式下前台这一张让库"不空"了, 后台必须穿透 auto_fetch 开关才肯继续补
        if ($recover) { Start-BwBackfill ($want - 1) -Force -ForceDue }
        else { Start-BwBackfill ($want - 1) }
        # 补到了新图才允许淘汰旧图，且 Clear-BwUsedOldest 会守住「至少留 6 张」。
        if ($global:BWNoRepeat) {
          $purged = Clear-BwUsedOldest $s $mode 1
          if ($purged -gt 0) { Log ('补到新图后顺手淘汰 ' + $purged + ' 张最老的旧图') }
        }
        return (Get-Item -LiteralPath $one[0])
      }
      # 1 张都没下到 (网络不通/接口的图收干了) -> 不硬等整批, 直接重洗现有库
      $whyTxt = ''
      try { $whyTxt = [string]$global:BWLastDlStatus } catch {}
      Log ('先下的 1 张没下到 (最近状态=' + $whyTxt + '), 不再硬等, 直接重洗现有库')
    } elseif ($c.auto_fetch -and (-not $recover)) {
      # 有新鲜图但 auto_fetch 开着: 不阻塞前台下载, 后台补新图, 新鲜图直接排队
      Log ('有新鲜图可换, 后台补新图不阻塞')
      Start-BwBackfill (Get-BwSpotlightWant)
    } elseif ($c.auto_fetch -or $recover) {
      Log ('队列又空了: 这一轮已经补过货, 直接重洗现有库')
    } else {
      Log ('队列已空: 按设置不下载新图, 直接把库里现有的 ' + $libCount + ' 张重新洗一遍')
    }
    $s.refills = [int]$s.refills + 1
    $s.queue = @(Get-BwFreshQueue $s)
    if (@($s.queue).Count -eq 0) { return $null }
  }
  return $null
}
# 换一张聚焦壁纸并记账。返回是否成功。
function Invoke-BwSwap($s, [DateTime]$now, [string]$why) {
  $f = Get-BwNextWall $s
  if (-not $f) { Log ($why + ': 取不到聚焦图 (库是空的且下载失败), 稍后重试'); return $false }
  $ok = Set-BwWall $f.FullName
  $s.last_wall = $f.FullName
  $s.shown = [int]$s.shown + 1
  $s.last_swap = $now.ToString('yyyy-MM-dd HH:mm:ss')
  Add-BwHist $s $f.Name
  # 2026-10-09: 这张要是某个图源的图, 顺手记进它自己的「轮换过」表 ——
  # 老图回收(>= recycle_min_days 天再排回来)靠这个时间。(图源表目前是空的, 不动任何东西)
  Add-BwSrcRot $f.FullName
  Log ($why + ' -> ' + $f.Name + ' (ok=' + $ok + '; 队列还剩 ' + @($s.queue | Where-Object { $_ }).Count + ' 张)')
  # 库超上限就顺手淘汰看过的最老的(移进回收站, 能还原)
  [void](Trim-BwLibrary $s)
  # 2026-11-29 换完一张顺手维护池子(用户「看过的图片不会清理吗? 不会补图片吗?」):
  # 看过的移进本库「已看过」(不删可还原), 池子瘦了自动补位; 补新图交给下面的队列低水位逻辑, 不重复抓。
  try {
    $swMode = Get-BwMode
    if ($swMode -ne 'bing') {
      $swTag = switch ($swMode) { 'focus' {'聚焦库'} 'commons' {'万象库'} 'picsum' {'随拍库'} 'wallhaven' {'精选库'} default {'本模式库'} }
      [void](Invoke-BwPoolMaintain $s $swMode $swTag -NoRefill)
    }
  } catch { Log ('换图后图池维护异常(不影响换图): ' + $_.Exception.Message) 'WARN' }
  # v1.6.5: 队列快空(剩 2 张或更少)就提前后台补一整批 —— 补货在后台跑,
  # 等下次换图时新图已经躺在库里, 前台零等待。
  # 库被清空时不论 auto_fetch 开关都补 (恢复模式)。
  try {
    if (Get-BwModeSrcKey) {
      # 独立模式: 后台只补到 4 张备用。不能沿用聚焦那套"按库上限补一整批" ——
      # 维基单张 8~30 秒, 一次排 30 张就是十几分钟, 看着像卡死。
      Start-BwPrefetch
    } else {
      $left = @($s.queue | Where-Object { $_ }).Count
      $cfg = Get-BwConfig
      $empty = (@(Get-BwSpotlightAll).Count -eq 0)
      if (($left -le 2) -and ($cfg.auto_fetch -or $empty)) {
        if ($empty) { Start-BwBackfill (Get-BwSpotlightWant) -Force }
        else { Start-BwBackfill (Get-BwSpotlightWant) }
      }
    }
  } catch {}
  return $true
}
# 用户在菜单里手动挑一张设为壁纸 —— 也必须走同一套记账。
# 以前手动选图只调 Set-BwDesktopWallpaper, last_wall / history / shown 全都不写,
# 后果是三重的: 主菜单显示的"当前壁纸"停在上次自动换的那张; 按 [F] 收藏,
# 收藏到的是另一张图; 手动选的那张不进"看过"名单, 很快又被洗回来。
function Set-BwWallManual($s, [string]$path, [string]$why) {
  if (-not $path) { return $false }
  if (-not (Test-Path -LiteralPath $path)) { Write-Host '  这张图已经不在库里了'; return $false }
  # 手动挑的图可能是用户自己的 png / 小尺寸照片, 所以用宽松校验:
  # 只要求"能打开"。用下载那套严格标准会把好图当成坏图挪走 (2026-09-22 修)。
  if (-not (Test-BwUsableImage $path)) {
    Write-Host '  这张图打不开 (文件截断或已损坏), 不能设为壁纸 —— 已把它挪出图库' -ForegroundColor Yellow
    [void](Move-BwBadImage $path)
    return $false
  }
  $ok = Set-BwWall $path
  $s.last_wall = $path
  $s.shown = [int]$s.shown + 1
  $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  Add-BwHist $s (Split-Path $path -Leaf)
  Add-BwSrcRot $path
  Log ($why + ' -> ' + (Split-Path $path -Leaf) + ' (ok=' + $ok + ')')
  Save-BwState $s
  if ($ok) { try { [void](Reset-BwNextSwap $null ('菜单手动挑图 ' + (Split-Path $path -Leaf))) } catch {} }
  return $ok
}
function Get-BwMeta([int]$idx) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  for ($i = 1; $i -le 3; $i++) {
    try { return (Invoke-RestMethod -Uri "https://cn.bing.com/HPImageArchive.aspx?format=js&idx=$idx&n=1&mkt=zh-cn" -TimeoutSec 20 -UseBasicParsing).images[0] }
    catch { Start-Sleep -Seconds 5 }
  }
  return $null
}
function Get-BwDisplayDate($meta) {
  # 官方字段: enddate=这张图展示到哪天 (就是"今天是哪张"), startdate=开始展示的日期。
  # 别用 fullstartdate: 接口给的是 12 位 yyyyMMddHHmm (没有秒), 老代码按 14 位
  # yyyyMMddHHmmss 去 ParseExact, 每次必然抛异常 -> 掉进兜底分支返回"今天"。
  # 结果就是日期永远等于下载当天, 补漏时永远对不上目标日期。
  # 只取前 8 位当 yyyyMMdd, 稳。
  foreach ($cand in @($meta.enddate, $meta.startdate)) {
    $s = [string]$cand
    if ($s.Length -lt 8) { continue }
    $d = $null
    try { $d = [DateTime]::ParseExact($s.Substring(0, 8), 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture) } catch {}
    if ($d) { return $d.ToString('yyyy-MM-dd') }
  }
  return (Get-Date -Format 'yyyy-MM-dd')
}
function Get-BwName($meta) {
  $titlePart = ($meta.copyright -replace '\s*[(（]©.*$','') -replace '[，,]','_'
  $n = ('{0}_{1}_{2}.jpg' -f (Get-BwDisplayDate $meta), $meta.title, $titlePart)
  return ($n -replace '[\\/:*?\"<>| ]','')
}
# 屏幕**物理**像素。
# Screen::PrimaryScreen.Bounds 给的是逻辑像素: 4K 屏开 150% 缩放时它只报 2560x1440,
# 拿去判断"要不要下 4K 图"就会挑成 1080p —— 图存下来是缩水的, 还看不出为什么。
# 乘上系统 DPI 还原成物理像素; 拿不到 DPI(老系统)就按 96(100%) 走, 与旧行为一致。
function Get-BwScreenPhysical {
  try {
    Add-Type -AssemblyName System.Windows.Forms
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $dpi = 96
    if (-not ('BwDpi' -as [type])) {
      Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class BwDpi { [DllImport("user32.dll")] public static extern uint GetDpiForSystem(); }'
    }
    try { $d = [int][BwDpi]::GetDpiForSystem(); if ($d -gt 0) { $dpi = $d } } catch {}
    return @([int]($b.Width * $dpi / 96), [int]($b.Height * $dpi / 96))
  } catch { return @(0, 0) }
}
function Get-BwCandidates($meta, $mode) {
  $ub = "https://cn.bing.com$($meta.urlbase)"
  $suf = @()
  if ($mode -eq 'auto') {
    $w = 0; $h = 0
    $ph = @(Get-BwScreenPhysical)
    if ($ph.Count -ge 2) { $w = [int]$ph[0]; $h = [int]$ph[1] }
    if ($w -le 0) {
      # DPI 那条路走不通, 退回逻辑像素, 至少还能挑个大概
      try {
        Add-Type -AssemblyName System.Windows.Forms
        $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
        $w = $b.Width; $h = $b.Height
      } catch {}
    }
    # 2026-10-10 晚: 门槛从 3840 降到 2560 —— 2K 屏原来会先试 1920x1200,
    # 铺满 2560 宽时被放大, 反而比 4K 糊。1080p 及以下的屏照旧走小档(省硬盘)。
    if ($w -ge 2560) { $suf += '_UHD' }
    elseif ($h -ge 1200) { $suf += '_1920x1200'; $suf += '_UHD' }
    elseif ($w -ge 1920) { $suf += '_1920x1080'; $suf += '_1920x1200'; $suf += '_UHD' }
    else { $suf += '_1366x768'; $suf += '_1920x1080'; $suf += '_UHD' }
  } else { $suf = @('_UHD') }
  $suf += '_1920x1080'
  $urls = @($suf | Select-Object -Unique | ForEach-Object { "$ub$_.jpg" })
  # 2026-11-29 删掉原来追加的无后缀地址($ub.jpg)：必应只提供带尺寸后缀的文件，
  # 无后缀实测 404。它排在候选最后，会把"前两张被闸门筛掉"的结论覆盖成
  # "下载失败(fail)"，看上去像网络问题，排查方向全被带偏。
  # 不要写 `return ,$urls` —— 那会把整个数组当成一个元素, 调用方一旦写成
  # @(Get-BwCandidates ...) 就只看到 1 个。(文件里另一处注释专门讲过这个坑。)
  return $urls
}
function Get-BwTargetPath([string]$date, [string]$name) {
  $c = Get-BwConfig
  return (Join-Path $c.bing_save_dir $name)
}
# 壁纸填充方式。注册表两个值配合: WallpaperStyle + TileWallpaper。
#   fill 填充 10/0   保持比例铺满, 多出来的裁掉 (v1.3.0 及更早的写死值, 保持默认不动)
#   fit 适应   6/0   保持比例完整显示, 两边留黑边
#   stretch 拉伸 2/0 拉满屏幕, 比例会变形
#   center 居中 0/0  原尺寸居中
#   tile 平铺  0/1   原尺寸铺满
#   span 跨区  22/0  多显示器横跨 (单屏效果同填充)
# 以前这里硬写 10 —— 用户自己在系统设置里选的"适应"会被每次换图覆盖回去。
# 那是用户的设置, 程序不该反复改它; 现在按 config 走, 且只在值不同时才写。
function Get-BwWallStyle {
  $c = Get-BwConfig
  $k = 'fill'
  if ($c.wallpaper_style) { $k = ([string]$c.wallpaper_style).ToLower() }
  switch ($k) {
    'fit'     { return @{ Style = '6';  Tile = '0'; Label = '适应' } }
    'stretch' { return @{ Style = '2';  Tile = '0'; Label = '拉伸' } }
    'center'  { return @{ Style = '0';  Tile = '0'; Label = '居中' } }
    'tile'    { return @{ Style = '0';  Tile = '1'; Label = '平铺' } }
    'span'    { return @{ Style = '22'; Tile = '0'; Label = '跨区' } }
    # auto(智能): 合成链已停用, 原始文件直出。样式恢复用户原值 10/0, 不擅自替用户改填充方式。
    'auto'    { return @{ Style = '10'; Tile = '0'; Label = '智能(按图自适应)' } }
    # keep 跟随系统: 程序**一个字节都不写**这两个注册表值(见 Set-BwDesktopWallpaper)。
    # 用来兑现"恢复我原来的填充方式"—— 还原之后再换图, 也不该又把用户的设置改回去。
    'keep'    { return @{ Style = '';   Tile = '';  Label = '跟随系统(不改)' } }
    default   { return @{ Style = '10'; Tile = '0'; Label = '填充' } }
  }
}
# ---- 「填充方式」的用户原值: 记下来 + 能还原 (2026-10-10 复核 P2) ----
# 程序会按需改 HKCU\Control Panel\Desktop 的 WallpaperStyle / TileWallpaper。
# 以前**从不记录原值**, 卸载也不还原 —— 用户机器上真实的原值事后无从得知,
# 对外文档只好照实写"不记录你的原值、卸载后也不会自动还原"。
# 现在: 第一次真要写这两个值**之前**, 先把"当时是什么"存进数据目录的 config.json;
# 已经有记录就一个字都不改(后来再写进去的都是程序自己改的值, 不是用户的原值)。
# 注册表里那一项**根本不存在**时记成 <absent> —— 还原时把它删掉, 而不是写个空值
# (空字符串本身也是一种取值, 跟"没有这一项"不是一回事)。
$global:BwStyleOrigKey    = 'wall_style_orig'
$global:BwStyleOrigAbsent = '<absent>'
# 读出记下来的原值; 没有记录返回 $null(调用方按"还没改过"处理)。
function Get-BwStyleOrig {
  try {
    $c = Get-BwConfig
    if (-not $c) { return $null }
    if (-not $c.PSObject.Properties[$global:BwStyleOrigKey]) { return $null }
    $o = $c.PSObject.Properties[$global:BwStyleOrigKey].Value
    if (-not $o) { return $null }
    if (-not $o.PSObject.Properties['style']) { return $null }
    if (-not $o.PSObject.Properties['tile']) { return $null }
    return $o
  } catch { return $null }
}
# 记录用户原值。返回 $true = 这次真的记下了; $false = 早就有记录 / 没记成, 都没动它。
function Save-BwStyleOrig($cur) {
  if (Get-BwStyleOrig) { return $false }
  $style = ''; $tile = ''
  try {
    if ($cur) {
      if ($cur.PSObject.Properties['WallpaperStyle']) { $style = [string]$cur.WallpaperStyle }
      if ($cur.PSObject.Properties['TileWallpaper'])  { $tile  = [string]$cur.TileWallpaper }
    }
  } catch {}
  if (-not $style) { $style = $global:BwStyleOrigAbsent }
  if (-not $tile)  { $tile  = $global:BwStyleOrigAbsent }
  try {
    $c = Get-BwConfig
    $c | Add-Member -NotePropertyName $global:BwStyleOrigKey -NotePropertyValue ([PSCustomObject]@{
      style = $style
      tile  = $tile
      at    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }) -Force
    Save-BwConfig $c
    Log ('填充方式: 已记下你原来的值 (WallpaperStyle=' + $style + ', TileWallpaper=' + $tile + '), 以后可以还原')
    return $true
  } catch { Log ('填充方式: 原值没能记下来: ' + $_.Exception.Message) 'WARN'; return $false }
}
# 把注册表里的两个值翻译回本程序的那几档; 认不出来返回 ''(说明用户用的是别的组合)。
function Get-BwStyleKeyByReg([string]$style, [string]$tile) {
  $k = (([string]$style).Trim() + '/' + ([string]$tile).Trim())
  switch ($k) {
    '10/0' { return 'fill' }
    '6/0'  { return 'fit' }
    '2/0'  { return 'stretch' }
    '0/0'  { return 'center' }
    '0/1'  { return 'tile' }
    '22/0' { return 'span' }
    default { return '' }
  }
}
# 把记下来的原值说成人话(菜单里显示用)。
function Format-BwStyleOrig($o) {
  if (-not $o) { return '没有记录' }
  $style = [string]$o.style; $tile = [string]$o.tile
  if (($style -eq $global:BwStyleOrigAbsent) -and ($tile -eq $global:BwStyleOrigAbsent)) { return '原来没有这两项(系统默认)' }
  $sTxt = $style; $tTxt = $tile
  if ($style -eq $global:BwStyleOrigAbsent) { $sTxt = '没这一项' }
  if ($tile  -eq $global:BwStyleOrigAbsent) { $tTxt = '没这一项' }
  $lab = ''
  switch (Get-BwStyleKeyByReg $style $tile) {
    'fill'    { $lab = '填充' }
    'fit'     { $lab = '适应' }
    'stretch' { $lab = '拉伸' }
    'center'  { $lab = '居中' }
    'tile'    { $lab = '平铺' }
    'span'    { $lab = '跨区' }
  }
  if ($lab) { $lab = ' (' + $lab + ')' }
  return ('WallpaperStyle=' + $sTxt + ', TileWallpaper=' + $tTxt + $lab)
}
# 恢复用户原来的填充方式。返回 @{ Ok; Msg } —— 调用方(菜单)照 Msg 说话。
function Restore-BwStyleOrig {
  $o = Get-BwStyleOrig
  if (-not $o) {
    return @{ Ok = $false; Msg = '没有你的原值记录 —— 程序还没改过你的填充方式, 所以没什么要还原的。' }
  }
  $style = [string]$o.style
  $tile  = [string]$o.tile
  $k = 'HKCU:\Control Panel\Desktop'
  $bad = @()
  foreach ($it in @(@('WallpaperStyle', $style), @('TileWallpaper', $tile))) {
    $nm = [string]$it[0]; $v = [string]$it[1]
    try {
      if ($v -eq $global:BwStyleOrigAbsent) {
        # 原来没有这一项 -> 删掉它(不是写个空值)
        Remove-ItemProperty -Path $k -Name $nm -ErrorAction SilentlyContinue
      } else {
        Set-ItemProperty -Path $k -Name $nm -Value $v -ErrorAction Stop
      }
    } catch { $bad += $nm; Log ('填充方式: 还原 ' + $nm + ' 失败: ' + $_.Exception.Message) 'WARN' }
  }
  # 还原之后还要让程序**不再覆盖它**: 认得出是程序那几档就按那一档走,
  # 认不出(用户自己用的别的组合)就设成 keep —— 以后一个字节都不动这两个值。
  $key = Get-BwStyleKeyByReg $style $tile
  $mode = 'keep'
  if ($key) { $mode = $key }
  try {
    $c = Get-BwConfig
    $c.wallpaper_style = $mode
    Save-BwConfig $c
  } catch { Log ('填充方式: 还原后没能更新设置: ' + $_.Exception.Message) 'WARN' }
  # 立刻生效: 把当前这张壁纸再设一次(keep 模式下不会写注册表)。
  try { [void](Apply-BwWallStyle) } catch {}
  if ($bad.Count -gt 0) {
    return @{ Ok = $false; Msg = ('没还原干净: ' + ($bad -join ', ') + ' 写不进去(见日志)。') }
  }
  $tail = '以后换图不会再动它'
  if ($key) { $tail = '以后换图还按「' + (Get-BwWallStyle).Label + '」走, 想换回程序那几档, 在「壁纸填充方式」里再选一次就行' }
  Log ('填充方式: 已还原为你原来的值 (WallpaperStyle=' + $style + ', TileWallpaper=' + $tile + '), ' + $tail)
  return @{ Ok = $true; Msg = ('已经还原成 ' + (Format-BwStyleOrig $o) + ' —— 立刻生效; ' + $tail + '。') }
}
function Set-BwDesktopWallpaper([string]$path) {
  if (-not ('WinWall' -as [type])) {
    Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public class WinWall { [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern bool SystemParametersInfo(uint a, uint p, string v, uint f); }'
  }
  $w = Get-BwWallStyle
  $k = 'HKCU:\Control Panel\Desktop'
  $cur = Get-ItemProperty $k -ErrorAction SilentlyContinue
  # 2026-10-10 (复核 P2): 真要写之前先把用户原值记下来。只在第一次记, 已有的记录不动 ——
  # 否则第二次写入时"当时的值"已经是程序自己改过的, 原值就永久丢了。
  # Style/Tile 为空串 = keep(跟随系统), 那就一个字都不写。
  $needWrite = (($w.Style -and ([string]$cur.WallpaperStyle -ne $w.Style)) -or ($w.Tile -and ([string]$cur.TileWallpaper -ne $w.Tile)))
  if ($needWrite) { [void](Save-BwStyleOrig $cur) }
  if ($w.Style -and ([string]$cur.WallpaperStyle -ne $w.Style)) { Set-ItemProperty $k -Name WallpaperStyle -Value $w.Style }
  if ($w.Tile  -and ([string]$cur.TileWallpaper  -ne $w.Tile))  { Set-ItemProperty $k -Name TileWallpaper  -Value $w.Tile }
  return [WinWall]::SystemParametersInfo(0x0014, 0, $path, 3)
}
# 只改填充方式、不换图时, 得把当前这张再设一次才能立刻看到效果。
# 返回是否成功; 当前壁纸不存在就返回 False。
function Apply-BwWallStyle {
  $cur = (Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper
  if (-not $cur) { return $false }
  if (-not (Test-Path -LiteralPath $cur)) { return $false }
  $w = Get-BwWallStyle
  Log ('填充方式改为 ' + $w.Label + ', 重设当前壁纸使其立刻生效')
  return [bool](Set-BwDesktopWallpaper $cur)
}
function Remove-BwFile([string]$path) {
  # 走 .NET 删: 本机 Remove-Item 走回收站, 中文路径下会报 trash 失败
  if ($path -and (Test-Path -LiteralPath $path)) { try { [System.IO.File]::Delete($path) } catch {} }
}
# ---- 借鉴 SpotlightWall: 文件名带哈希, 强制壁纸刷新 ----
# 把图片"唯一身份"hash 进文件名: 不同图 -> 不同路径 -> Windows 永远重新加载,
# 不会拿缓存里的旧版本糊弄桌面; 同一张图(身份不变) -> 同一路径 -> 不重复下载。
# Bing 用 urlbase、Spotlight 用 slug+url 作身份, 都稳定, 所以幂等。
function Get-BwHash([string]$s) {
  if (-not $s) { return '00000000' }
  try {
    $sha = [System.Security.Cryptography.SHA1]::Create()
    $b = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($s))
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt 4; $i++) { [void]$sb.Append($b[$i].ToString('x2')) }
    return $sb.ToString()
  } catch { return '00000000' }
}
# ---- 元数据写进图片自己身上 (JPEG 注释段 FF FE) ----
# 不在图库里另建文件, 也就不存在"白纸图标的 json 混在图里"那回事;
# 数据跟着图片走 —— 图拷到哪儿、发给谁, 来源信息还在 (海风: "元数据应该写在
# 图片里, 这样你调取也方便, 用户也看不见")。
# 插在 SOI/APP0 后面的注释段, 不重新编码、不动像素, 文件只变大几百字节,
# 画质和体积都不受影响, 尾部 FF D9 也依然是 FF D9 (坏图校验不受干扰)。
function Get-BwMetaPayload($info) {
  # 2026-11-06: 两个新图源额外写 shot_date(作者拍摄日)、added_date(本机入库日)、
  # author(完整作者名)。CC BY / CC BY-SA 的署名要用完整标识, 缩写不算合规署名。
  $o = [ordered]@{ app = '桌面壁纸'; date = ''; shot_date = ''; added_date = ''; title = ''; copyright = ''; author = ''; camera = ''; origname = ''; desc = ''; cats = ''; gps = ''; expo = ''; uploaded = ''; zhname = ''; zhdesc = ''; caption_version = ''; honor = ''; source_type = ''; source_url = ''; source_link = ''; width = 0; height = 0 }
  if ($info) {
    foreach ($k in @('date', 'shot_date', 'added_date', 'title', 'copyright', 'author', 'camera', 'origname', 'desc', 'cats', 'gps', 'expo', 'uploaded', 'zhname', 'zhdesc', 'caption_version', 'honor', 'source_type', 'source_url', 'source_link')) {
      if ($info.ContainsKey($k)) { $o[$k] = [string]$info[$k] }
    }
    # 2026-10-09: 真实分辨率也写进去(用户要求"每张图落盘时把宽度 x 高度写进元数据/日志")。
    # 写成数字而不是字符串 —— 以后要按分辨率筛图, 读出来就能直接比大小。
    foreach ($k in @('width', 'height')) {
      if ($info.ContainsKey($k)) { try { $o[$k] = [int]$info[$k] } catch {} }
    }
  }
  return ($o | ConvertTo-Json -Compress)
}
function Read-BwImageMeta([string]$path) {
  # 从 JPEG 注释段里读回程序自己写的元数据。没有就返回 $null。
  try {
    $b = [System.IO.File]::ReadAllBytes($path)
    $i = 2
    while ($i -lt ($b.Length - 3)) {
      if ($b[$i] -ne 0xFF) { break }
      $m = $b[$i + 1]
      if ($m -eq 0xDA) { break }              # SOS: 后面是压缩数据, 不再有段
      if (($m -ge 0xD0 -and $m -le 0xD7) -or $m -eq 0x01) { $i += 2; continue }
      $len = ($b[$i + 2] * 256) + $b[$i + 3]
      if ($len -lt 2) { break }
      if ($m -eq 0xFE) {
        $n = $len - 2
        if ($n -gt 2 -and ($i + 4 + $n) -le $b.Length) {
          $s = [System.Text.Encoding]::UTF8.GetString($b, $i + 4, $n)
    # 写入侧标记一直是「桌面壁纸」; 「微软壁纸助手」是**更早年代图片**里的历史标记 ——
    # 2026-10-12 产品改名后这个匹配**必须永久保留**, 否则老图的内嵌元数据全部读不回。
    if ($s.StartsWith('{') -and (($s.Contains('桌面壁纸')) -or ($s.Contains('微软壁纸助手')))) {
            $o = $s | ConvertFrom-Json
            return @{
              date        = [string]$o.date
              title       = [string]$o.title
              copyright   = [string]$o.copyright
              source_type = [string]$o.source_type
              source_url  = [string]$o.source_url
              source_link = [string]$o.source_link
              shot_date   = [string]$o.shot_date
              added_date  = [string]$o.added_date
              author      = [string]$o.author
              camera      = [string]$o.camera
              origname    = [string]$o.origname
              desc        = [string]$o.desc
              cats        = [string]$o.cats
              gps         = [string]$o.gps
              expo        = [string]$o.expo
              uploaded    = [string]$o.uploaded
              zhname      = [string]$o.zhname
              zhdesc      = [string]$o.zhdesc
              caption_version = [string]$o.caption_version
              honor       = [string]$o.honor
              width       = [int]$o.width
              height      = [int]$o.height
            }
          }
        }
      }
      $i += 2 + $len
    }
  } catch {}
  return $null
}
function Write-BwImageMeta([string]$path, [hashtable]$info, [switch]$ReplaceCaption) {
  if (-not ($path -and $info)) { return $false }
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  # 修正旧译名只替换自己的COM段，不改文件名、像素、作者或其他EXIF。
  $oldMeta = Read-BwImageMeta $path
  if ($oldMeta -and -not $ReplaceCaption) { return $true }
  try {
    $pay = [System.Text.Encoding]::UTF8.GetBytes((Get-BwMetaPayload $info))
    if ($pay.Length -gt 65500) { return $false }
    $b = [System.IO.File]::ReadAllBytes($path)
    if ($b.Length -lt 4 -or $b[0] -ne 0xFF -or $b[1] -ne 0xD8) { return $false }
    if ($oldMeta -and $ReplaceCaption) {
      $i = 2; $removed = $false
      while ($i -lt ($b.Length - 3)) {
        if ($b[$i] -ne 0xFF -or $b[$i+1] -eq 0xDA) { break }
        $len = ([int]$b[$i+2] * 256) + [int]$b[$i+3]
        if ($len -lt 2 -or ($i + $len + 2) -gt $b.Length) { break }
        if ($b[$i+1] -eq 0xFE) {
          $raw = [Text.Encoding]::UTF8.GetString($b, $i+4, $len-2)
          $json = $null
          try { $json = $raw | ConvertFrom-Json } catch {}
          if ($json -and $json.app -in @('桌面壁纸','微软壁纸助手')) {
            # 保留未来版本的未知元数据字段，只替换明确传入的内容。
            $merged = @{}
            foreach ($pr in $json.PSObject.Properties) { $merged[$pr.Name] = $pr.Value }
            foreach ($k in $info.Keys) { $merged[$k] = $info[$k] }
            $pay = [Text.Encoding]::UTF8.GetBytes(($merged | ConvertTo-Json -Depth 12 -Compress))
            if ($pay.Length -gt 65500) { return $false }
            $without = New-Object byte[] ($b.Length - $len - 2)
            [Array]::Copy($b, 0, $without, 0, $i)
            [Array]::Copy($b, $i+$len+2, $without, $i, $b.Length-$i-$len-2)
            $b = $without; $removed = $true; break
          }
        }
        $i += $len + 2
      }
      if (-not $removed) { return $false }
    }
    # 插入点: SOI 之后; 如果紧跟着 APP0 (JFIF), 就插在它后面, 顺序才合规
    $at = 2
    if ($b[2] -eq 0xFF -and $b[3] -eq 0xE0) { $at = 4 + ($b[4] * 256) + $b[5] }
    $L = $pay.Length + 2
    $seg = New-Object byte[] (4 + $pay.Length)
    $seg[0] = 0xFF; $seg[1] = 0xFE
    $seg[2] = [byte](($L -shr 8) -band 0xFF); $seg[3] = [byte]($L -band 0xFF)
    [Array]::Copy($pay, 0, $seg, 4, $pay.Length)
    $out = New-Object byte[] ($b.Length + $seg.Length)
    [Array]::Copy($b, 0, $out, 0, $at)
    [Array]::Copy($seg, 0, $out, $at, $seg.Length)
    [Array]::Copy($b, $at, $out, ($at + $seg.Length), ($b.Length - $at))
    $tmp = $path + '.' + [guid]::NewGuid().ToString('N') + '.metatmp'
    $stamp = [System.IO.File]::GetLastWriteTimeUtc($path)
    try {
      [System.IO.File]::WriteAllBytes($tmp, $out)
      if ($ReplaceCaption) {
        # PowerShell 会把 $null 当空字符串递给第三个参数，.NET 判「路径形式不合法」；
        # 本仓库另两处原子替换都用 [NullString]::Value（见 677 / 1425 行），这里保持一致。
        [System.IO.File]::Replace($tmp, $path, [NullString]::Value)
        [System.IO.File]::SetLastWriteTimeUtc($path, $stamp)
      } else { Move-Item -LiteralPath $tmp -Destination $path -Force }
    } finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
    return $true
  } catch { return $false }
}
# ---- 借鉴 SpotlightWall: 多区域并抓 ----
# 各国聚焦图池不一样。每次请求轮换到下一个区域, 配合按 slug 去重,
# 一次更新就能拿到比单区域多得多的不重复 4K 图 (实测 4 区域 x 4 轮可 60+ 张)。
$script:BWSpotIdx = 0
function Get-BwSpotRegion {
  $c = Get-BwConfig
  $regs = $null
  if ($c.PSObject.Properties['spotlight_regions']) { $regs = @($c.spotlight_regions | Where-Object { $_ }) }
  if (-not $regs -or $regs.Count -eq 0) { $regs = @('cn|zh-CN') }
  if (-not $script:BWSpotIdx) { $script:BWSpotIdx = 0 }
  $r = $regs[$script:BWSpotIdx % $regs.Count]
  $script:BWSpotIdx = ($script:BWSpotIdx + 1) % $regs.Count
  return $r
}

# ---- 坏图拦截: 截断的 JPEG 也常常能被 GDI+ "打开", 光查能不能解码拦不住 ----
# 2026-09-21 实测两连: 一张聚焦图正好下到 4MB 整被掐断(尾部不是 FF D9),
# GDI+ FromFile 报得出宽高; 又以为"强制整张解码"能现原形, 结果 GDI+ 对截断
# 更宽容 —— 整张解完也不抛异常, 解出来就是那半张灰图。两次都拦不住,
# 结论: **尾部 FF D9 是唯一可靠的硬标准**, 没有就一律当坏图, 不给第二次机会。
# 校验共三层:
#   1) 文件不小于 100KB;
#   2) 头 3 字节必须是 FF D8 FF (JPEG 起点);
#   3) 尾 2 字节必须是 FF D9 (JPEG 结束标记, 下载被掐断几乎必然没有)。
function Test-BwImageOk([string]$path) {
  if (-not $path) { return $false }
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  try { if ((Get-Item -LiteralPath $path -ErrorAction Stop).Length -lt 100KB) { return $false } } catch { return $false }
  try {
    $fs = [System.IO.File]::OpenRead($path)
    try {
      if ($fs.Length -lt 4) { return $false }
      $h = New-Object byte[] 3
      if ($fs.Read($h, 0, 3) -lt 3) { return $false }
      if (-not ($h[0] -eq 0xFF -and $h[1] -eq 0xD8 -and $h[2] -eq 0xFF)) { return $false }
      $null = $fs.Seek(-2, [System.IO.SeekOrigin]::End)
      $t = New-Object byte[] 2
      if ($fs.Read($t, 0, 2) -lt 2) { return $false }
      if (-not ($t[0] -eq 0xFF -and $t[1] -eq 0xD9)) { return $false }
    } finally { $fs.Close() }
  } catch { return $false }
  Add-Type -AssemblyName System.Drawing
  $im = $null
  try { $im = [System.Drawing.Image]::FromFile($path); return $true } catch { return $false }
  finally { if ($im) { $im.Dispose() } }
}

# ── 2026-12-22：到点换图（-Quick）的时间预算 ──────────────────────────────
# 事故：云端 5 台机器 19 条「准时换图异常 TimeoutExpired」（指纹 e77fbc046356618d，全在 2.5.9），
# 守护等 75 秒没回来；同一台 3440x1440 的机器连「本地兜底 45 秒」也超（指纹 eb88662f7c830ca4）。
# 逐段核对后不是某一条网络卡死，而是几段「看着便宜、其实不便宜」的活叠在换图节拍上：
#   ① 图池维护（扫全库、逐张摸文件，杀软扫描时几十秒）被塞进了换图通道；
#   ② 每一张候选都过 Test-BwImageOk —— 它要 GDI+ 整图解码，大图 + 慢盘单张上百毫秒，200 张就是几十秒；
#   ③ 预抓本源 18 秒 + 本模式抓源 20 秒，两段网络预算 38 秒，还没算 PowerShell 冷启动。
# 处理原则：这条通道给一个硬预算（$script:BwQuickDeadline），每段开始、每张候选都先问「还剩多少」；
# 超了就立刻用最便宜的方式把图设上去 —— 到点换图宁可比例糊一点，也绝不能到点不换。
function Test-BwQuickOutOfTime([int]$reserveSec = 0) {
  if (-not $script:BwQuickDeadline) { return $false }
  $t = $script:BwQuickDeadline
  if ($reserveSec -gt 0) { $t = $t.AddSeconds(-1 * $reserveSec) }
  return ((Get-Date) -ge $t)
}
function Get-BwQuickLeftSec {
  if (-not $script:BwQuickDeadline) { return 999 }
  return [int]((($script:BwQuickDeadline) - (Get-Date)).TotalSeconds)
}
# -Quick 通道专用的「便宜版」可用性判断：只看够不够大 + JPEG 头尾完整，不做 GDI+ 解码。
# 图库里的图在下载时就过了整套校验（坏图早被挪进「坏图」目录），这一步足够挡住截断文件。
function Test-BwImageOkFast([string]$path) {
  if (-not $path) { return $false }
  try { if (-not (Test-Path -LiteralPath $path)) { return $false } } catch { return $false }
  try { if ((Get-Item -LiteralPath $path -ErrorAction Stop).Length -lt 100KB) { return $false } } catch { return $false }
  try {
    $fs = [System.IO.File]::OpenRead($path)
    try {
      if ($fs.Length -lt 4) { return $false }
      $h = New-Object byte[] 3
      if ($fs.Read($h, 0, 3) -lt 3) { return $false }
      if (-not ($h[0] -eq 0xFF -and $h[1] -eq 0xD8 -and $h[2] -eq 0xFF)) { return $false }
      $null = $fs.Seek(-2, [System.IO.SeekOrigin]::End)
      $t = New-Object byte[] 2
      if ($fs.Read($t, 0, 2) -lt 2) { return $false }
      if (-not ($t[0] -eq 0xFF -and $t[1] -eq 0xD9)) { return $false }
    } finally { $fs.Close() }
  } catch { return $false }
  return $true
}
# 只用进程内缓存里的尺寸（不为了判比例去解码一张图）。缓存里没有就返回 $null = 「尺寸未知」。
function Get-BwImageSizeCached([string]$path) {
  if (-not $path) { return $null }
  if (-not $global:BWArtDimCache) { return $null }
  $k = [string]$path
  if ($global:BWArtDimCache.ContainsKey($k)) { return $global:BWArtDimCache[[string]$k] }
  return $null
}
# 超时保护：不再挑「最合适」，只保证「能设上去」。从给定文件里随便取一张（看过的也算），
# 便宜校验过一遍立刻设桌面并记账。返回 $true 表示桌面真的换了。
function Invoke-BwQuickEmergencySet($s, $files, [string]$cur, [string]$why) {
  try {
    $cand = @($files | Where-Object { $_ } | Sort-Object { Get-Random })
    foreach ($f in $cand) {
      $p = ''
      try { $p = [string]$f.FullName } catch { $p = [string]$f }
      if ((-not $p) -or ($p -ieq $cur)) { continue }
      if (-not (Test-BwImageOkFast $p)) { continue }
      if (-not (Set-BwWall $p)) { continue }
      $s.last_wall = $p
      $s.shown = [int]$s.shown + 1
      $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      Add-BwHist $s ([System.IO.Path]::GetFileName($p))
      Add-BwSrcRot $p
      try { if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) } } catch {}
      Save-BwStateKeepFav $s
      Log ('准时换图(超时保护: ' + $why + '，剩余 ' + (Get-BwQuickLeftSec) + ' 秒，不再挑比例，直接设桌面) -> ' + [System.IO.Path]::GetFileName($p)) 'WARN'
      return $true
    }
  } catch { Log ('准时换图(超时保护)本身出错: ' + $_.Exception.Message) 'WARN' }
  return $false
}

# 「这张图 Windows 能不能打开」—— 给**用户自己放进图库的图**用的宽松校验。
#
# 为什么需要它: Test-BwImageOk 那套标准(>=100KB + 头 FF D8 FF + 尾 FF D9)是给
# "程序自己下载的 jpg"定的 —— 较真的是下载被掐断。拿它去量用户的图会误伤:
#   * 用户丢进图库的 png / webp / bmp / gif / tif 头几个字节不是 FF D8 FF,
#     一律被判"已损坏", 选中设壁纸时还会被挪进「坏图」文件夹;
#   * 用户自己的小照片(手机压缩图、缩略图)常常不到 100KB, 同样被误判。
# 这里只回答一个问题: GDI+ 能不能打开它。空文件/截断文件/非图片文件都会抛异常。
function Test-BwUsableImage([string]$path) {
  if (-not $path) { return $false }
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
  $im = $null
  try { $im = [System.Drawing.Image]::FromFile($path); return $true } catch { return $false }
  finally { if ($im) { $im.Dispose() } }
}
# 真实分辨率(像素)。返回 @{W=宽; H=高} —— 读不出来返回 $null。
# 2026-10-09: 画质门槛与"不放大显示"都要拿它判, 而它一次调用就要开一次图,
# 所以带一层进程内缓存(键 = 完整路径)。库里的图不会变, 缓存是安全的;
# 长跑时缓存上限 200 条, 超了整个丢掉重建, 不会一直涨。
function Get-BwImageSize([string]$path) {
  if (-not $path) { return $null }
  if (-not $global:BWArtDimCache) { $global:BWArtDimCache = @{} }
  if ($global:BWArtDimCache.ContainsKey([string]$path)) { return $global:BWArtDimCache[[string]$path] }
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue
  $im = $null
  $o = $null
  try { $im = [System.Drawing.Image]::FromFile($path); $o = @{ W = [int]$im.Width; H = [int]$im.Height } }
  catch { $o = $null }
  finally { if ($im) { $im.Dispose() } }
  if ($global:BWArtDimCache.Count -gt 200) { $global:BWArtDimCache = @{} }
  $global:BWArtDimCache[[string]$path] = $o
  return $o
}
function Get-BwImageDim([string]$path) {
  $sz = Get-BwImageSize $path
  if (-not $sz) { return '' }
  return "$($sz.W)x$($sz.H)"
}
# 坏图挪出图库 —— 图库里只该有能用的图 (海风: "图库里就应该是图片,
# 不应该有其他无关的文件存在")。挪到程序数据目录的「坏图」文件夹,
# 不删: 万一哪次是程序自己看走眼, 图还在, 还能拿回来。
function Move-BwBadImage([string]$path) {
  if (-not ($path -and (Test-Path -LiteralPath $path))) { return $false }
  try {
    $bad = Join-Path $global:BWRoot '坏图'
    if (-not (Test-Path -LiteralPath $bad)) { New-Item -ItemType Directory -Path $bad -Force | Out-Null }
    # 文件名用 .NET 取: 这里曾用 Split-Path -Leaf, 实测在部分路径上取回空串,
    # 目标就变成「坏图\.225526」这种点开头的怪名, Move 直接失败 —— 坏图一张都
    # 没挪走, 外面看扫描"跑过了", 其实库里原样躺着装满半张灰图的 jpg。
    $leaf = [System.IO.Path]::GetFileName($path)
    if (-not $leaf) { $leaf = 'bad.jpg' }
    $dst = Join-Path $bad ($leaf + '.' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    [System.IO.File]::Move($path, $dst)
    Log ('坏图隔离: ' + $leaf)
    return $true
  } catch {
    # 隔离失败必须留痕: 以前 catch 里一声不吭返回 False, 坏图就一直赖在图库里,
    # 外面看着是"扫过了", 其实一张都没挪走 (2026-09-21 羽扇豆)。
    try { Log ('坏图隔离失败: ' + (Split-Path -LiteralPath $path -Leaf) + ' -> ' + $_.Exception.Message) } catch {}
    return $false
  }
}
# 扫两个库, 把截断/损坏的图隔离出去; 顺手把 .meta.json 元数据小文件清掉
# (这功能已取消, 图库里只该有图 —— 白纸图标的 json 用户只当它是坏文件)。
function Sweep-BwBadImages {
  $c = Get-BwConfig
  # 严格标准(>=100KB / JPEG 头尾)只用来量**程序自己下载的**图 —— 截断是下载环节
  # 引入的, 只有它需要较真。用户自己丢进图库的图(不到 100KB 的小照片等)只要求
  # "能打开", 否则会被当成坏图挪走 (2026-09-22 修)。
  # 下载清单在这里取一次: 它是文件读取, 放进循环里按文件读会白白重复几千次。
  $dlKeys = Get-BwDlKeys
  $n = 0
  foreach ($dir in @($c.spotlight_save_dir, $c.bing_save_dir)) {
    if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue)) {
      $bad = $false
      if ($dlKeys.Contains((Get-BwNameKey $f.Name))) { $bad = (-not (Test-BwImageOk $f.FullName)) }
      else { $bad = (-not (Test-BwUsableImage $f.FullName)) }
      if ($bad) { if (Move-BwBadImage $f.FullName) { $n++ } }
    }
    # 老版本把 .meta.json 直接写在图库里, 文件管理器里混着一片白纸图标 —— 清掉
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter *.meta.json -ErrorAction SilentlyContinue)) {
      Remove-BwFile $f.FullName
    }
    # 下载中断留下的 .part 半成品同理: 图库里不该有它, 见到就删
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter *.part -ErrorAction SilentlyContinue)) {
      Remove-BwFile $f.FullName
    }
  }
  return $n
}

# 把一个 URL 搬到文件上, 带**总时长**硬期限(超时抛 WebException, 由调用方按"超时"处理)。
#
# 为什么不能只靠 Invoke-WebRequest 的 -TimeoutSec: 它管的是"多久拿到响应头",
# 一旦响应头到手就开始慢慢吐字节的图床, 它一点办法都没有 ——
# 2026-10-09 自测实测: 本地一个"每 2 秒才给 1KB"的服务器, -TimeoutSec 5 照样一直下下去
# (卡了 2 分多钟还没回来, 只能人为掐掉)。实测有的图床 ~130 秒/张, 正是这种慢法。
# 所以新图源这条路自己盯表: 超过 $TimeoutSec 秒还没搬完就中止。
# 两个都设: Timeout 管"连不上/不回响应头", ReadWriteTimeout 管"连上了但一直不给数据",
# 循环里的 deadline 管"一直在给、但给得太慢"。
function Save-BwUrlToFile([string]$u, [string]$tmp, [int]$TimeoutSec) {
  # 2026-11-29 到点换图的硬截止也管下载: 剩余时间不够就按剩余时间收手(最长 90 秒也砍掉)。
  $left = Get-BwDeadlineLeft
  if ($left -ge 0) {
    if ($left -le 2) {
      Log ('到点换图: 硬截止已到, 放弃这次下载 -> ' + $u) 'WARN'
      throw (New-Object System.Net.WebException ('到点换图: 硬截止已到, 放弃下载'))
    }
    if ($left -lt $TimeoutSec) { $TimeoutSec = [int]$left }
    if ($TimeoutSec -lt 3) { $TimeoutSec = 3 }
  }
  $req = $null; $resp = $null; $st = $null; $fs = $null
  try {
    $req = [System.Net.HttpWebRequest]::Create($u)
    $req.UserAgent = $global:BWSrcUa
    $req.Method = 'GET'
    $req.AllowAutoRedirect = $true
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $resp = $req.GetResponse()
    $st = $resp.GetResponseStream()
    $fs = [System.IO.File]::Create($tmp)
    $buf = New-Object byte[] 65536
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
      if ((Get-Date) -gt $deadline) {
        throw (New-Object System.Net.WebException ('下载超时(总时长超过 ' + $TimeoutSec + ' 秒)'))
      }
      $n = $st.Read($buf, 0, $buf.Length)
      if ($n -le 0) { break }
      $fs.Write($buf, 0, $n)
    }
    return $true
  } finally {
    if ($fs) { $fs.Dispose() }
    if ($st) { $st.Dispose() }
    if ($resp) { $resp.Dispose() }
  }
}
# 2026-11-29: 单图下载加一层「瞬断重试」。
# 起因: 维基/图床偶尔一来就把连接掐断("基础连接已经关闭: 发送时发生错误"),
# 一次失败就让整轮换图往后拖十几分钟(实测约定 11:25 那次拖到 11:40 才换上)。
# 口径: 只重试「对端断开」这一档, 超时不重试(慢图床越重试越慢); 每张最多 3 次, 间隔 2s / 4s。
# 失败的尝试照实写日志(看得见), 三次都断才按原来的失败处理往上抛。
function Test-BwTransientNetErr($ex) {
  $guard = 0
  while ($ex -and ($guard -lt 6)) {
    $guard++
    if ($ex -is [System.Net.WebException]) {
      $st = $ex.Status
      if ($st -eq [System.Net.WebExceptionStatus]::Timeout) { return $false }
      if (($st -eq [System.Net.WebExceptionStatus]::ConnectionClosed) -or
          ($st -eq [System.Net.WebExceptionStatus]::KeepAliveFailure) -or
          ($st -eq [System.Net.WebExceptionStatus]::ReceiveFailure)) { return $true }
    }
    $em = [string]$ex.Message
    if ($em -match '(?i)基础连接已经关闭|连接被意外关闭|远程主机强迫关闭|ConnectionClosed|发送时发生错误|prematurely') { return $true }
    $ex = $ex.InnerException
  }
  return $false
}
function Invoke-BwDownloadRetry([string]$u, [string]$tmp, [int]$TimeoutSec, [switch]$TotalDeadline) {
  $maxTry = 3
  for ($n = 1; $n -le $maxTry; $n++) {
    try {
      if ($TotalDeadline) {
        # 走这条路的图源: 总时长硬期限, 慢图床到点就放弃(见 Save-BwUrlToFile 上面的说明)
        [void](Save-BwUrlToFile $u $tmp $TimeoutSec)
      } else {
        # 必应 / 聚焦 / 归档: **一行没动**, 还是老样子(它们本来就快)
        Invoke-WebRequest -Uri $u -OutFile $tmp -TimeoutSec $TimeoutSec -UseBasicParsing
      }
      return
    } catch {
      if (($n -ge $maxTry) -or (-not (Test-BwTransientNetErr $_.Exception))) { throw }
      Log ('下载瞬断(对端关闭连接), 第 ' + $n + ' 次重试: ' + (Split-Path $tmp -Leaf))
      Remove-BwFile $tmp
      Start-Sleep -Seconds (2 * $n)
    }
  }
}
# 2026-11-08: 清晰度(模糊)闸门 —— 技术达标(分辨率够)但糊/抖动/失焦的图挡在入库前。
# 用拉普拉斯方差(Laplacian variance)当模糊度量: 边缘越锐、方差越大; 运动模糊/失焦的方差塌到很低。
# 图先缩到长边 512 算, 既快又把"原图尺寸不同"带来的量纲差抹平, 阈值好定。
$global:BWBlurMin = 400  # 清晰度闸门: 拉普拉斯方差低于此值的"糊/失焦/低细节"图不入库。
                          #   2026-11-29 用户「万象和随拍有些图片真的像素太低」：原来 100 只拦严重糊图，
                          #   实测两库 82 张里 5 张明显发虚（147 / 176 / 182 / 269 / 345，雾天手机照、
                          #   柔焦雪山、隔玻璃拍的标本），设 400 正好清这 5 张，其余 77 张（最低 440）全保留。
$global:BWDarkLumaMin = 50  # 极暗闸门(2026-11-22): 平均亮度低于此值的图不入库。用户口径: 亮度<50 观感发虚。
                            #   标定: 用户清除的暗场图亮度 37~58; 现存清晰夜景 58~62 不受影响。调参只动这一行。
# 2026-11-22 补充「暗闷图」闸门: 水下老照片那种"不糊但发闷"(锐度尚可比纯糊图高, 但画面暗+低对比+发虚)。
# 判据: 亮度 < 70 且 拉普拉斯方差 < 400 -> 拒收。只针对"又暗又柔"这一档, 不动清晰夜景/星空。
# 标定(闸门 C# 真算法): 被清的珊瑚鱼 锐366/亮60 命中; 现存 7 张暗图(星空/夜景)锐 526~1514 全放行;
#   明亮低锐度的雪景(锐177/亮79)也不误伤。全库 89 张现存图实测误杀 0。调参只动这两行。
$global:BWMurkVariaMax = 400
$global:BWMurkVariaLumaMax = 70
if (-not ('BwQuality' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class BwQuality {
  public static double GetLaplacianVariance(string path) {
    using (var bmp = new Bitmap(path)) {
      int w = bmp.Width, h = bmp.Height;
      int maxSide = 512;
      int dw = w, dh = h;
      if (w >= h && w > maxSide) { dw = maxSide; dh = (int)(h * (double)maxSide / w); }
      else if (h > w && h > maxSide) { dh = maxSide; dw = (int)(w * (double)maxSide / h); }
      using (var img = new Bitmap(bmp, new System.Drawing.Size(dw, dh))) {
        var bd = img.LockBits(new Rectangle(0, 0, dw, dh), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        int stride = bd.Stride;
        int bytes = stride * dh;
        byte[] data = new byte[bytes];
        Marshal.Copy(bd.Scan0, data, 0, bytes);
        img.UnlockBits(bd);
        double sum = 0, sumSq = 0; long count = 0;
        for (int y = 1; y < dh - 1; y++) {
          for (int x = 1; x < dw - 1; x++) {
            int i = y * stride + x * 3;
            double p  = 0.299 * data[i + 2] + 0.587 * data[i + 1] + 0.114 * data[i];
            double up = 0.299 * data[(y - 1) * stride + x * 3 + 2] + 0.587 * data[(y - 1) * stride + x * 3 + 1] + 0.114 * data[(y - 1) * stride + x * 3];
            double dn = 0.299 * data[(y + 1) * stride + x * 3 + 2] + 0.587 * data[(y + 1) * stride + x * 3 + 1] + 0.114 * data[(y + 1) * stride + x * 3];
            double lf = 0.299 * data[y * stride + (x - 1) * 3 + 2] + 0.587 * data[y * stride + (x - 1) * 3 + 1] + 0.114 * data[y * stride + (x - 1) * 3];
            double rt = 0.299 * data[y * stride + (x + 1) * 3 + 2] + 0.587 * data[y * stride + (x + 1) * 3 + 1] + 0.114 * data[y * stride + (x + 1) * 3];
            double lap = 4 * p - up - dn - lf - rt;
            sum += lap; sumSq += lap * lap; count++;
          }
        }
        if (count == 0) { return 0; }
        double mean = sum / count;
        return sumSq / count - mean * mean;
      }
    }
  }
  public static double GetMeanLuma(string path) {
    using (var bmp = new Bitmap(path)) {
      using (var img = new Bitmap(bmp, new System.Drawing.Size(256, 256))) {
        var bd = img.LockBits(new Rectangle(0, 0, 256, 256), ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
        int stride = bd.Stride; byte[] data = new byte[stride * 256];
        Marshal.Copy(bd.Scan0, data, 0, data.Length); img.UnlockBits(bd);
        double sum = 0; long count = 0;
        for (int y = 0; y < 256; y++) {
          for (int x = 0; x < 256; x++) {
            int i = y * stride + x * 3;
            sum += 0.299 * data[i + 2] + 0.587 * data[i + 1] + 0.114 * data[i];
            count++;
          }
        }
        return count == 0 ? 0 : sum / count;
      }
    }
  }
}
'@ -ReferencedAssemblies @('System.Drawing')
}
function Test-BwQualityGate([string]$path, [switch]$OfficialDaily) {
  # 返回 $false = 太糊, 不入库; $true = 通过(或无法判定时放行, 避免误杀)。
  # 2026-11-29 用户「必应模式还是坚持每日一换」：官方每日图（必应当日图）免检。
  # 实测当天图 luma 44.5（低于极暗闸 50）但拉普拉斯方差 941（很清晰）——
  # 它是编辑精选、一天只有这一张，被闸门拦掉就等于当天彻底没图换，
  # 日志还会每 15 分钟刷一遍"下载失败"，看着像网络坏了。
  if ($OfficialDaily) { return $true }
  if (-not (Test-Path -LiteralPath $path)) { return $true }
  try {
    $score = [BwQuality]::GetLaplacianVariance($path)
    if (($score -is [double]) -and ($score -lt $global:BWBlurMin)) { return $false }
    # 2026-11-22 用户要求加固: 极暗发虚的图不入库。
    # 用平均亮度单独判(与方差无关) —— 用户实测口径: 亮度<50 的极暗图观感发虚, 一律拒收。
    # 阈值标定(本机真实 C# 算法): 用户清除的 6 张亮度 37~58, 其中 4 张<50 会被拦;
    # 现存 8 张清晰夜景亮度 58~62, 不受影响。只拦极暗端, 不误杀正常夜景/星空。
    $luma = [BwQuality]::GetMeanLuma($path)
    if (($luma -is [double]) -and ($luma -lt $global:BWDarkLumaMin)) {
      Log ('极暗发虚(亮度 ' + [math]::Round($luma, 0) + '), 跳过不落盘: ' + (Split-Path $path -Leaf))
      return $false
    }
    # 2026-11-22 补: 水下老照片那种"不糊但发闷"——画面暗(亮度<70)且柔(锐度<400)。
    # 星空/清晰夜景锐度 526+, 不受影响; 明亮雪景亮度 79+, 也不受影响。
    if (($luma -is [double]) -and ($luma -lt $global:BWMurkVariaLumaMax) -and ($score -is [double]) -and ($score -lt $global:BWMurkVariaMax)) {
      Log ('暗闷发虚(亮度 ' + [math]::Round($luma, 0) + ' 锐度 ' + [math]::Round($score, 0) + '), 跳过不落盘: ' + (Split-Path $path -Leaf))
      return $false
    }
    return $true
  } catch { return $true }
}
function Save-BwFile([string[]]$urls, [string]$path, [hashtable]$meta = $null, [int64]$MaxBytes = 0, [int]$TimeoutSec = 300, [int]$MinWidth = 0, [double]$MinAspect = 0, [double]$MaxAspect = 0, [int]$Crop169MinWidth = 0, [switch]$TotalDeadline, [switch]$OfficialDaily) {
  # 试运行: 只说一声, 一张都不下。-DryRun 的意思就是"什么都不改",
  # 少了这道闸, 后台补漏 (Invoke-BwBackfill) 在试运行时照样会真去下载。
  if ($global:BWDry) { Log ('试运行: 本应下载 -> ' + (Split-Path $path -Leaf)); return $false }
  # 2026-10-09: 这次下载的结局写在这里, 给调用方分类用 ——
  #   ok / toobig(超过大小上限) / badimage(截断或坏图) / toosmall(宽度不到门槛)
  #   / aspect(宽高比不达标, 竖幅或方形) / timeout(超时) / fail(其它网络失败)
  # 为什么必须分出来: 那种慢图床, "超时"和"图不合格"要做的事完全不同 ——
  # 前者要退避, 后者要接着翻下一张。老的两源不看这个字段, 行为一个字没变。
  $global:BWLastDlStatus = 'fail'
  # 2026-11-08 落盘前最后一道闸(覆盖所有入库路径, 含强制落库脚本):
  # 摄影器材是手机品牌的照片一律不落盘 —— 连 .part 都不下载, 不占库容不进队列。
  if ($meta -and (Test-BwPhoneGear ([string]$meta.camera) ([string]$meta.cats))) {
    Log ('手机品牌器材, 不落盘: ' + (Split-Path $path -Leaf) + ' [' + [string]$meta.camera + ']')
    $global:BWLastDlStatus = 'phone'
    return $false
  }
  # 2026-11-29: 底片/扫描仪器材同理 —— 原生不锐，扫出来颗粒满屏，不占库容。
  if ($meta -and (Test-BwScanGear ([string]$meta.camera) ([string]$meta.cats))) {
    Log ('底片/扫描仪器材(原生不锐), 不落盘: ' + (Split-Path $path -Leaf) + ' [' + [string]$meta.camera + ']')
    $global:BWLastDlStatus = 'scan'
    return $false
  }
  # 先落地成 .part, 确认是张能用的图再改名进库。
  # 以前直接写到目标名: 下载到一半被截断 / 拿到的是 HTML 错误页(同样超过 100KB),
  # 半成品会留在图库里, 被计入库容, 甚至被挑去设为壁纸 —— 桌面直接黑掉或花掉。
  $tmp = $path + '.part'
  Remove-BwFile $tmp
  foreach ($u in $urls) {
    try {
      # 下载（对端偶发截断时会自动重试，见 Invoke-BwDownloadRetry）
      Invoke-BwDownloadRetry $u $tmp $TimeoutSec -TotalDeadline:$TotalDeadline
      if ((Get-Item $tmp -ErrorAction SilentlyContinue).Length -gt 100KB) {
        # 2026-10-09: 可选的大小上限(给将来的图源用)。有的源条目挂着几十 MB 的原图,
        # 当壁纸没意义还白占盘; 超过上限的就地丢弃、换下一个地址(和"截断"一个处理法)。
        $tmpLen = 0
        try { $tmpLen = (Get-Item -LiteralPath $tmp -ErrorAction Stop).Length } catch { $tmpLen = 0 }
        if (($MaxBytes -gt 0) -and ($tmpLen -gt $MaxBytes)) {
          Log ('下载的图超过大小上限(' + [math]::Round($tmpLen / 1MB, 2) + ' MB > ' + [math]::Round($MaxBytes / 1MB, 0) + ' MB), 已丢弃: ' + (Split-Path $path -Leaf))
          Remove-BwFile $tmp
          $global:BWLastDlStatus = 'toobig'
          continue
        }
        if (-not (Test-BwImageOk $tmp)) {
          # 大小够了但校验不过 = 截断/坏图。以前只查"能不能打开",
          # 截断的 JPEG 照样能打开, 半张灰图就上了桌面 (2026-09-21 羽扇豆)。
          Log ('下载的图不完整(截断或坏图), 已丢弃: ' + (Split-Path $path -Leaf))
          Remove-BwFile $tmp
          $global:BWLastDlStatus = 'badimage'
          continue
        }
        # 2026-11-14 修: 11-08 那句「只收 16:9」被实现成了「与屏幕比例差 >1% 就不落盘」,
        # 16:10 屏(1.600)把必应 16:9(1.778)整批判死 —— 用户日志里「比例 1.778 != 屏幕 1.600」连刷 5 张,
        # 必应库只剩 6 张且换不上桌面。改成按「铺满裁切幅度」判(见 Test-BwAspectFit):
        # 16:9 配 16:10 只裁 10% 照收; 4:3(裁 17%)、竖幅、长卷仍挡在库外, 11-08 的本意不变。
        # 覆盖全部入库路径(必应/聚焦/commons/picsum/强制落库), 不看调用方传没传门槛参数。
        try { if ($global:BWArtDimCache) { [void]$global:BWArtDimCache.Remove([string]$tmp) } } catch { }
        $gateDim = Get-BwImageSize $tmp
        if ($gateDim -and ([int]$gateDim.H -gt 0)) {
          $gateScr = Get-BwScreenSize
          $gateSar = if ([int]$gateScr.H -gt 0) { [double]$gateScr.W / [double]$gateScr.H } else { 16.0 / 9.0 }
          $gateIar = [double]$gateDim.W / [double]$gateDim.H
          if (-not (Test-BwAspectFit $gateIar $gateSar)) {
            Log ('比例 ' + $gateIar.ToString('0.000') + ' 与屏幕 ' + $gateSar.ToString('0.000') + ' 铺满要裁掉太多, 跳过不落盘: ' + (Split-Path $path -Leaf))
            Remove-BwFile $tmp
            $global:BWLastDlStatus = 'aspect'
            continue
          }
        }
        # 2026-10-09 画质门槛(用户要求"门槛 1600 / 满屏线 2560"): 拿**真实分辨率**判,
        # 不看接口自称的尺寸。不达标的图就地丢掉 —— 不落盘、不进库、不占库容。
        # 判定放在"校验过是张完整图"之后: 截断的半张图读出来的宽度是假的, 不能拿来判门槛。
        if (($MinWidth -gt 0) -or ($MinAspect -gt 0) -or ($MaxAspect -gt 0) -or ($Crop169MinWidth -gt 0)) {
          # .part 是**临时文件名**: 同一个名字先后可能装过两张不同的图(前一次失败重下),
          # 分辨率缓存里那份不算数, 先把它抹掉再量 —— 不然门槛会拿上一张的尺寸做判断。
          try { if ($global:BWArtDimCache) { [void]$global:BWArtDimCache.Remove([string]$tmp) } } catch { }
          $dim = Get-BwImageSize $tmp
          if (-not $dim) {
            Log ('下载的图读不出分辨率, 已丢弃: ' + (Split-Path $path -Leaf))
            Remove-BwFile $tmp
            $global:BWLastDlStatus = 'badimage'
            continue
          }
          if (($MinWidth -gt 0) -and ([int]$dim.W -lt $MinWidth)) {
            Log ('宽度 ' + $dim.W + ' 不到门槛 ' + $MinWidth + ', 跳过不落盘: ' + (Split-Path $path -Leaf))
            Remove-BwFile $tmp
            $global:BWLastDlStatus = 'toosmall'
            continue
          }
          if ($Crop169MinWidth -gt 0) {
            # 万象: 按裁成 16:9 后的有效宽度判, 不再看原图比例(见 Get-BwCrop169Width)。
            $ew = Get-BwCrop169Width ([int]$dim.W) ([int]$dim.H)
            if ($ew -lt $Crop169MinWidth) {
              Log ('裁成 16:9 后有效宽 ' + $ew + ' 不到门槛 ' + $Crop169MinWidth + ' (' + $dim.W + 'x' + $dim.H + '), 跳过不落盘: ' + (Split-Path $path -Leaf))
              Remove-BwFile $tmp
              $global:BWLastDlStatus = 'aspect'
              continue
            }
          } elseif (($MinAspect -gt 0) -or ($MaxAspect -gt 0)) {
            $ar = 0.0
            if ([int]$dim.H -gt 0) { $ar = [double]$dim.W / [double]$dim.H }
            if (($MinAspect -gt 0) -and ($ar -lt $MinAspect)) {
              Log ('宽高比 ' + [math]::Round($ar, 2) + ' 不到 ' + $MinAspect + '(竖幅/方形), 跳过不落盘: ' + (Split-Path $path -Leaf))
              Remove-BwFile $tmp
              $global:BWLastDlStatus = 'aspect'
              continue
            }
            if (($MaxAspect -gt 0) -and ($ar -gt $MaxAspect)) {
              Log ('宽高比 ' + [math]::Round($ar, 2) + ' 超过 ' + $MaxAspect + '(太宽/长卷), 跳过不落盘: ' + (Split-Path $path -Leaf))
              Remove-BwFile $tmp
              $global:BWLastDlStatus = 'aspect'
              continue
            }
          }
        }
        # 2026-11-08: 清晰度(模糊)闸门 —— 分辨率达标还不够, 糊/抖动/失焦的图照样挡在入库前。
        if ((Test-BwQualityGate $tmp -OfficialDaily:$OfficialDaily) -eq $false) {
          Log ('清晰度不足(模糊/失焦), 跳过不落盘: ' + (Split-Path $path -Leaf))
          Remove-BwFile $tmp
          $global:BWLastDlStatus = 'blur'
          continue
        }
        # 2026-10-09 (审查 H-10): 落地这一步必须**确认真的落地了**才算成功。
        # Move-Item 在 ErrorActionPreference=Continue 下失败只是非终止错误, catch 抓不到,
        # 于是"移动失败"照样被记成"下载成功"、还会写进下载流水 —— 而流水同时就是
        # 「已下过清单」(Get-BwDlKeys), 这一张从此**永远不再下**。同一类坑在升级路径
        # 2026-10-05 已经修过(见上面小助手那段), 这里补上。
        $wantBytes = 0
        try { $wantBytes = (Get-Item -LiteralPath $tmp -ErrorAction Stop).Length } catch { $wantBytes = 0 }
        Remove-BwFile $path
        $moved = $false
        try { Move-Item -LiteralPath $tmp -Destination $path -Force -ErrorAction Stop; $moved = $true }
        catch { Log ('下载落地失败(文件可能正被占用): ' + (Split-Path $path -Leaf) + ' - ' + $_.Exception.Message) }
        $fi = $null
        if ($moved) { try { $fi = Get-Item -LiteralPath $path -ErrorAction Stop } catch { $fi = $null } }
        if ((-not $fi) -or ($fi.Length -le 0) -or (($wantBytes -gt 0) -and ($fi.Length -ne $wantBytes))) {
          # 没落地 / 落地了但字节数对不上 -> 这一张按失败处理: 不记流水、不报成功,
          # 换下一个候选地址再试(这里 continue, 与上面的截断分支一致)。
          Log ('下载落地校验不过(文件不在或不完整), 按失败处理: ' + (Split-Path $path -Leaf))
          Remove-BwFile $tmp
          continue
        }
        # 真实分辨率同时写进两条路: ① 日志(用户要求"日志/心跳能看到本张 3840x2160")
        # ② 图片自己的注释段(元数据跟着图片走, 换台机器也认得)。
        $dims = Get-BwImageDim $path
        Log ('下载成功: ' + (Split-Path $path -Leaf) + ' (' + $dims + ')')
        # 元数据(标题/版权/来源)写进图片自己的注释段, 图库里不另外生成文件
        if ($meta) {
          try {
            $sz = Get-BwImageSize $path
            if ($sz) { $meta['width'] = [int]$sz.W; $meta['height'] = [int]$sz.H }
          } catch {}
          [void](Write-BwImageMeta $path $meta)
        }
        # 记一笔: 从装上那天起一共下载过多少张(删掉的、清走的都不往回减)。
        # 带上图片编号 —— 流水文件同时是「程序下载清单」, 菜单 [9] 校验图库靠它。
        Add-BwDlCount 1 (Get-BwNameKey (Split-Path $path -Leaf))
        $global:BWLastDlStatus = 'ok'
        return $true
      }
      Remove-BwFile $tmp
    } catch {
      # 超时单独认出来(实测有的图床能慢到 ~130 秒/张)。判据两条腿走路:
      # 先看 WebException 的 Status, 再退回消息里的关键字(中文系统上是"操作已超时")。
      $isTo = $false
      try {
        $ex = $_.Exception
        $guard = 0
        while ($ex -and (-not $isTo) -and ($guard -lt 6)) {
          $guard++
          if ($ex -is [System.Net.WebException]) {
            if ($ex.Status -eq [System.Net.WebExceptionStatus]::Timeout) { $isTo = $true }
          }
          if ((-not $isTo) -and ([string]$ex.Message -match '(?i)超时|timeout|timed out')) { $isTo = $true }
          $ex = $ex.InnerException
        }
      } catch { $isTo = $false }
      if ($isTo) {
        $global:BWLastDlStatus = 'timeout'
        Log ('下载超时(' + $TimeoutSec + ' 秒): ' + $u) 'WARN'
      } else {
        $global:BWLastDlStatus = 'fail'
        Log ('下载失败: ' + $_.Exception.Message)
      }
      Remove-BwFile $tmp
    }
  }
  Remove-BwFile $tmp
  return $false
}# ---- 归档源: niumoo/bing-wallpaper (2021-02 至今, 4K UHD, 用户要求批量下载近几年壁纸) ----
function Get-BwRawUrls([string]$rawPath) {
  $p = "https://raw.githubusercontent.com/$rawPath"
  return @("https://ghfast.top/$p", "https://gh-proxy.com/$p", $p)
}
function Get-BwMonthItems([string]$ym) {
  $items = @(); $md = $null
  foreach ($u in (Get-BwRawUrls "niumoo/bing-wallpaper/master/picture/$ym/README.md")) {
    try { $md = (Invoke-WebRequest -Uri $u -TimeoutSec 60 -UseBasicParsing).Content; if ($md) { break } } catch {}
  }
  if (-not $md) { return $null }
  foreach ($m in [regex]::Matches($md, '(\d{4}-\d{2}-\d{2}) \[download 4k\]\((https://cn\.bing\.com/th\?id=[^)]+)\)')) {
    $code = [regex]::Match($m.Groups[2].Value, 'OHR\.([A-Za-z0-9]+)_').Groups[1].Value
    $items += [psobject]@{ date = $m.Groups[1].Value; code = $code; url = $m.Groups[2].Value }
  }
  return $items
}
function Get-BwMonthName($item) { '{0}_{1}.jpg' -f $item.date, $item.code }
function Invoke-BwArchiveBatch([string]$ym) {
  $items = Get-BwMonthItems $ym
  if (-not $items -or $items.Count -eq 0) { Write-Host ('  未取到 ' + $ym + ' 的清单(检查网络)'); return }
  $snap0 = Get-BwLibNameSet
  Write-Host ('  共 ' + $items.Count + ' 张, 开始批量下载(跳过已有)...')
  $ok = 0; $skip = 0; $fail = 0
  foreach ($it in $items) {
    $path = Get-BwTargetPath $it.date (Get-BwMonthName $it)
    if (Test-Path $path) { $skip++; continue }
    $dir = Split-Path $path -Parent
    [void](New-BwDir $dir)
    $m = @{ date=$it.date; title=''; copyright=''; source_type='必应归档'; source_url=$it.url; source_link='' }
    if (Save-BwFile @($it.url) $path $m) { $ok++ } else { $fail++ }
    Start-Sleep -Milliseconds 400
  }
  Write-Host ('  完成: 成功 ' + $ok + ', 跳过 ' + $skip + ', 失败 ' + $fail)
  Log ("归档批量 $ym : 成功$ok 跳过$skip 失败$fail")
  # 2026-10-23: 新补齐的图也尽快进轮换(插在队列前 1/3), 不要等下次重洗
  try {
    if ($ok -gt 0) {
      $s0 = Get-BwState
      if ($s0) {
        $after0 = Get-BwLibNameSet
        $news0 = @()
        foreach ($k in @($after0.Keys)) { if (-not $snap0.ContainsKey($k)) { $news0 += [string]$k } }
        if ($news0.Count -gt 0) { [void](Add-BwNewToQueue $s0 $news0); Save-BwState $s0 }
      }
    }
  } catch { }
}
function Invoke-BwArchiveSingle([string]$ym, [string]$date, [switch]$SetWall) {
  $items = Get-BwMonthItems $ym
  $it = $items | Where-Object { $_.date -eq $date } | Select-Object -First 1
  if (-not $it) { Write-Host '  该日期不存在于当月清单'; return }
  $path = Get-BwTargetPath $it.date (Get-BwMonthName $it)
  $dir = Split-Path $path -Parent
  [void](New-BwDir $dir)
  if (-not (Test-Path $path)) {
    $m = @{ date=$it.date; title=''; copyright=''; source_type='必应归档'; source_url=$it.url; source_link='' }
    if (-not (Save-BwFile @($it.url) $path $m)) { Write-Host '  下载失败'; return }
  }
  if ($SetWall) { $ok = Set-BwDesktopWallpaper $path; Write-Host ("  已设为壁纸: ok=$ok") } else { Write-Host ("  已保存: $path") }
}
# ---- 补漏: 几天没开机, 错过的必应壁纸一张不少 ----
# 原理: 必应库文件名都以日期开头。找出库里最新的日期, 它和昨天之间缺的日子全部补下载。
# 近 7 天的缺口走必应官方接口 (idx=相差天数); 更早的走 niumoo 归档源。
# 只下载不切壁纸; 文件在就跳过, 幂等, 补完之后每次自检秒过。
function Get-BwLatestDate([string]$dir) {
  $latest = $null
  foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter *.jpg -ErrorAction SilentlyContinue)) {
    if ($f.Name -match '^(\d{4}-\d{2}-\d{2})') {
      $d = $null
      try { $d = [DateTime]::ParseExact($Matches[1], 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture) } catch {}
      if ($d -and (($null -eq $latest) -or ($d -gt $latest))) { $latest = $d }
    }
  }
  return $latest
}
function Get-BwBingAll {
  $c = Get-BwConfig
  return @(Get-ChildItem -LiteralPath $c.bing_save_dir -File -Filter *.jpg -ErrorAction SilentlyContinue)
}
# 补漏的起点 = 「库里最新日期」和「水位线」里更晚的那个。
#
# 为什么需要水位线: 用户把最近几天的必应图删掉或者挪走, 是很正常的操作。
# 只按"库里最新"算的话, 水位会跟着往回退好几天, 于是程序会把用户刚删掉的那些天
# 再下载一遍 —— 删了又自己回来, 等于变相不许人删。
# 水位线只往前不后退, 所以删图不会引起重复下载; 它记的是"这件事已经办到哪天了",
# 不是"现在库里还有多少张"。
function Get-BwHighDate($s, [string]$dir) {
  $latest = Get-BwLatestDate $dir
  $high = $null
  if ($s.bing_high_date) {
    try { $high = [DateTime]::ParseExact([string]$s.bing_high_date, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture) } catch { $high = $null }
  }
  if (-not $high) {
    # 水位线还是空的 (从老版本升级上来的): 就地用库里最新日期把它立起来,
    # 这样"删掉最新那几张"从这一刻起也不会引起回退。
    if ($latest) { $s.bing_high_date = $latest.ToString('yyyy-MM-dd') }
    return $latest
  }
  if ((-not $latest) -or ($high -gt $latest)) { return $high }
  return $latest
}
# 水位只往前推。'yyyy-MM-dd' 的字典序等于时间序, 直接比字符串就行。
function Set-BwHighDate($s, [string]$day) {
  if (-not $day) { return }
  $cur = ''
  if ($s.bing_high_date) { $cur = [string]$s.bing_high_date }
  if ($day -gt $cur) { $s.bing_high_date = $day }
}
function Invoke-BwBackfill($s) {
  # 2026-11-05 用户定死: 「选中哪个模式, 哪个模式就下载图片」。这是**必应历史补漏**,
  # 只属于必应/聚焦模式(那两个池子里有必应图)。万象/随拍模式连定时巡检都不许碰它,
  # 否则人在随拍模式, 后台照样悄悄下几十张必应老图。
  $m0 = Get-BwMode
  if ($m0 -eq 'commons' -or $m0 -eq 'picsum' -or $m0 -eq 'wallhaven') { return }
  if (-not $s) { $s = Get-BwState }
  $c = Get-BwConfig
  $today = Get-Date
  $latest = Get-BwHighDate $s $c.bing_save_dir
  if (-not $latest) { return }
  $first = $latest.AddDays(1)
  $yesterday = $today.AddDays(-1)
  $missing = @()
  # 一轮最多补 30 天。以前一口气把整段缺口全列出来: 半年没开机就是 180 张 4K 图,
  # 一次巡检跑十几分钟, 计划任务的时限一到直接被掐断, 水位线还推不动,
  # 于是"每次都从头开始补" —— 永远补不完还每次都卡。分批补, 每轮都能往前推。
  $leftBehind = 0
  for ($d = $first; $d.Date -le $yesterday.Date; $d = $d.AddDays(1)) {
    if ($missing.Count -ge 30) { $leftBehind++; continue }
    $missing += $d.Date
  }
  if ($leftBehind -gt 0) {
    Log ('补漏: 缺口超过 30 天, 这一轮先补最近这批 (' + $missing.Count + ' 天), 更早的 ' + $leftBehind + ' 天往后接着补')
  }
  if ($missing.Count -eq 0) { return }
  $gotThrough = $null
  $monthCache = @{}
  $ok = 0; $skip = 0; $fail = 0
  foreach ($day in $missing) {
    $daysAgo = ($today.Date - $day).Days
    $path = $null; $urls = $null
    if ($daysAgo -le 7) {
      $meta = Get-BwMeta $daysAgo
      $bday = ''
      if ($meta) { $bday = Get-BwDisplayDate $meta }
      if ($bday -ne $day.ToString('yyyy-MM-dd')) { $fail++; continue }
      $path = Get-BwTargetPath $bday (Get-BwName $meta)
      $urls = Get-BwCandidates $meta ($c.resolution_mode)
    } else {
      $ym = $day.ToString('yyyy-MM')
      if (-not $monthCache.ContainsKey($ym)) { $monthCache[$ym] = (Get-BwMonthItems $ym) }
      $it = $null
      $items = $monthCache[$ym]
      if ($items) { $it = @($items | Where-Object { $_.date -eq $day.ToString('yyyy-MM-dd') })[0] }
      if (-not $it) { $fail++; continue }
      $path = Get-BwTargetPath $it.date (Get-BwMonthName $it)
      $urls = @($it.url)
    }
    if (Test-Path -LiteralPath $path) { $skip++; $gotThrough = $day; continue }
    $m = $null
    if ($meta) { $m = @{ date=$bday; title=$meta.title; copyright=($meta.copyright -replace '\s*[(（]©.*$',''); source_type='必应'; source_url=('https://cn.bing.com' + $meta.urlbase); source_link='https://www.bing.com' } }
    elseif ($it) { $m = @{ date=$it.date; title=''; copyright=''; source_type='必应归档'; source_url=$it.url; source_link='' } }
    if (Save-BwFile $urls $path $m -OfficialDaily) { $ok++; $gotThrough = $day } else { $fail++ }
    Start-Sleep -Milliseconds 400
  }
  if (($ok + $skip + $fail) -gt 0) {
    Log ('补漏 ' + $missing[0].ToString('yyyy-MM-dd') + ' ~ ' + $missing[$missing.Count - 1].ToString('yyyy-MM-dd') + ': 新增 ' + $ok + ' 已有 ' + $skip + ' 失败 ' + $fail)
  }
  # 水位只推到"确实拿到过的那天"。以前不看成败一律推到最后一天,
  # 于是断一次网那几天的图就永久漏了, 而且再也不会补。
  if ($gotThrough) {
    Set-BwHighDate $s $gotThrough.ToString('yyyy-MM-dd')
    # 必须走 KeepFav 合并写: 补漏可能连着下 30 天(好几分钟), 这期间用户很可能
    # 正在菜单里按 [F] 收藏、手动挑图。整份覆盖会把人家刚写进 state 的
    # 收藏/队列/看过名单无声抹掉 —— 这正是 Invoke-BwCycle 注释里承认过的那类漏改
    # (2026-09-22 修)。
    Save-BwStateKeepFav $s
  }
}
# ---- Windows 聚焦图源 (微软官方桌面聚焦, 3840x2160, 与 Bing 壁纸同一壁纸团队) ----
function Get-SpotlightOne {
  # 单次请求 -> @{title,url,copyright,slug,id}; 失败返回 $null
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
  # 借鉴 SpotlightWall: 每次请求轮换到下一个区域, 不同区域图池不一样 -> 更多不重复 4K 图。
  $reg = Get-BwSpotRegion
  $cc = 'cn'; $loc = 'zh-CN'
  if ($reg -and $reg.Contains('|')) { $cc = $reg.Split('|')[0]; $loc = $reg.Split('|')[1] }
  $u = ('https://fd.api.iris.microsoft.com/v4/api/selection?placement=88000820&aid=1195280&country={0}&locale={1}&fmt=json' -f $cc, $loc)
  try { $j = Invoke-RestMethod -Uri $u -UserAgent $ua -TimeoutSec 20 -UseBasicParsing } catch { return $null }
  $ad = $j.ad
  if (-not $ad) { return $null }
  $img = $ad.landscapeImage.asset
  if (-not $img) { return $null }
  $parts = (($img -split '/')[-1]) -split '_'
  $id = $parts[0]
  $slug = ''
  for ($i = 0; $i -lt ($parts.Count - 1); $i++) {
    if ($parts[$i] -eq 'ds') { $slug = $parts[$i + 1]; break }
  }
  if (-not $slug) { $slug = $id.Substring(0, 8) }
  $title = $ad.title
  if (-not $title) { $title = 'Spotlight' }
  return [psobject]@{ title = $title; url = $img; copyright = $ad.copyright; slug = $slug; id = $id }
}
function Get-SpotlightName($it) {
  $t = ($it.title -replace '[\\/:*?"<>|\s？：＊＜＞｜]', '')
  if ($t.Length -gt 28) { $t = $t.Substring(0, 28) }
  # 借鉴 SpotlightWall: 把身份哈希嵌进文件名(slug 仍留在最后, 去重/历史不受影响)。
  # 不同图 -> 不同路径 -> Windows 必重新加载, 不会拿缓存里的旧图糊弄桌面。
  $h = Get-BwHash (($it.slug) + '|' + ($it.url))
  return ('{0}_{1}_{2}_{3}.jpg' -f (Get-Date -Format 'yyyy-MM-dd'), $t, $h, $it.slug)
}
# ---- 聚焦图的中文显示名 (issue #13, 2026-12-21) ----
# 聚焦抓图按 spotlight_regions 轮换区域，只有中文区域返回中文标题，其余区域直接把英文标题
# 当文件名；面板前端只好拿 12 个固定兜底名按文件名 hash 分配，几百张图撞成一堆「海岸云影」。
# 这里落一张 slug -> 中文名 的小表（spot-zh.json）：
#   · 新抓的图当场翻，文件名直接用中文；
#   · 老图由后台补货慢慢补翻 —— **不改文件名**。改名会动 favorites/history 里记着的名字，
#     为了一条显示名去动用户账本不值当；显示名走这张表就够。
$global:BwSpotZh = $null
function Get-BwSpotZhPath { return (Join-Path ([string]$global:BWRoot) 'spot-zh.json') }
function Get-BwSpotZhTable {
  if ($null -ne $global:BwSpotZh) { return $global:BwSpotZh }
  $m = @{}
  try {
    $p = Get-BwSpotZhPath
    if (Test-Path -LiteralPath $p) {
      $o = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json
      foreach ($pp in @($o.PSObject.Properties)) {
        if ($pp.Name -and $pp.Value) { $m[([string]$pp.Name).ToLower()] = [string]$pp.Value }
      }
    }
  } catch {}
  $global:BwSpotZh = $m
  return $m
}
function Save-BwSpotZhTable {
  try {
    $m = Get-BwSpotZhTable
    $o = [ordered]@{}
    foreach ($k in @($m.Keys)) { if ($m[$k]) { $o[[string]$k] = [string]$m[$k] } }
    $txt = ($o | ConvertTo-Json -Depth 3 -Compress)
    $p = Get-BwSpotZhPath
    $tmp = $p + '.tmp'
    [IO.File]::WriteAllText($tmp, $txt, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $p -Force
  } catch {}
}
function Set-BwSpotZhName([string]$slug, [string]$name) {
  if (-not $slug -or -not $name) { return }
  $m = Get-BwSpotZhTable
  $m[([string]$slug).ToLower()] = [string]$name
  Save-BwSpotZhTable
}
function Get-BwSpotZhByKey([string]$key) {
  if (-not $key) { return '' }
  $m = Get-BwSpotZhTable
  $k = ([string]$key).ToLower()
  if ($m.ContainsKey($k)) { return [string]$m[$k] }
  return ''
}
# 英文标题 -> 中文名。翻不出来 / 不成句 / 还夹着拉丁字母，一律返回空串：
# 宁可界面显示英文原名（每张都不一样，至少不重名），也绝不编一个假中文名。
function ConvertTo-BwSpotZhName([string]$title) {
  $t = ([string]$title).Trim()
  if (-not $t) { return '' }
  if ($t.Length -gt 120) { $t = $t.Substring(0, 120) }
  if ($t -match '[\u4e00-\u9fa5]') { return '' }          # 本来就是中文，不用翻
  if ($t -notmatch '[A-Za-z]') { return '' }
  # 文件名那段是被剥掉空格的连写（GlowovertheGreatDivide），先按驼峰拆回词，翻译引擎才认得出
  $pre = [regex]::Replace($t, '(?<=[a-z])(?=[A-Z])', ' ')
  $pre = [regex]::Replace($pre, '\s+', ' ').Trim()
  $zh = ''
  # 老通道（腾讯 / 有道）在不可用的机器上每条要白等 25 秒（2 次腾讯 12s + 3 次有道）。
  # 第一次失败就记一笔，本进程后面直接走 MyMemory —— 不然补 8 张图要四分钟。
  if (-not $global:BwZhOldEnginesDead) {
    try { $zh = [string](Get-BwZhText $pre '') } catch { $zh = '' }
    if (-not $zh) { $global:BwZhOldEnginesDead = $true }
  }
  if (-not $zh) {
    # 腾讯/谷歌在本机被挡、有道已要登录 —— 老通道全空时走 MyMemory 兜底（同样带缓存）
    try {
      $ck = 'spotmm|' + $pre
      if ($global:BwZhCache.ContainsKey($ck)) { $zh = [string]$global:BwZhCache[$ck] }
      else {
        $zh = Get-BwZhMyMemory $pre
        if ($zh) { $global:BwZhCache[$ck] = $zh }
      }
    } catch { $zh = '' }
  }
  if (-not $zh) { return '' }
  $nm = ''
  try { $nm = [string](Format-BwZhName $zh) } catch { $nm = '' }
  if (-not $nm) { return '' }
  if (([regex]::Matches($nm, '[\u4e00-\u9fa5]')).Count -lt 2) { return '' }
  if ($nm -match '[A-Za-z]') { return '' }
  if ($nm.Length -gt 28) { $nm = $nm.Substring(0, 28) }
  return $nm.Trim(' ', '，', ',', '、', '；', ';', '：', ':')
}
# 后台补翻：扫聚焦库 + 「已看过」，给还没有中文名的图补一条映射（只补显示名，不动文件）。
# 每轮只做几张：翻译接口要塞网络，跑在补货进程里慢慢来，别把补货拖死。
function Repair-BwSpotZhNames([int]$max = 0) {
  if ($global:BWDry) { return }
  if ($max -le 0) { $max = 8 }
  try { if ((Get-BwDeadlineLeft) -ge 0) { return } } catch {}
  $c = Get-BwConfig
  $dirs = @([string]$c.spotlight_save_dir)
  try { $sf = Get-BwSeenFolder; if ($sf) { $dirs += $sf } } catch {}
  $m = Get-BwSpotZhTable
  $done = 0
  foreach ($d in $dirs) {
    if ($done -ge $max) { break }
    if (-not $d -or -not (Test-Path -LiteralPath $d)) { continue }
    foreach ($f in @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue)) {
      if ($done -ge $max) { break }
      try {
        if (-not (Test-BwImgFile $f.Name)) { continue }
        $key = Get-BwNameKey $f.Name
        if (-not $key) { continue }
        $kl = ([string]$key).ToLower()
        if ($m.ContainsKey($kl) -and $m[$kl]) { continue }
        $stem = [IO.Path]::GetFileNameWithoutExtension([string]$f.Name)
        $parts = $stem -split '_'
        $titlePart = ''
        if ($parts.Count -ge 3) { $titlePart = [string]$parts[1] }
        if ($titlePart -match '[\u4e00-\u9fa5]') {
          $m[$kl] = $titlePart
          $done++
          continue
        }
        # 英文标题的先看内嵌元数据里的原始标题：那里保留着空格，翻出来比连写的好
        $src = ''
        try { $md = Get-BwFileCredit $f.FullName; if ($md) { $src = [string]$md.title } } catch {}
        if (-not $src) { $src = $titlePart }
        if (-not $src) { continue }
        $zh = ConvertTo-BwSpotZhName $src
        if ($zh) {
          $m[$kl] = $zh
          $done++
          Log ('聚焦图补中文名: ' + $f.Name + ' -> ' + $zh)
        }
      } catch {}
    }
  }
  if ($done -gt 0) { Save-BwSpotZhTable }
  if ($done -gt 0) { Log ('聚焦图补中文名: 本轮补 ' + $done + ' 张') }
}
function Test-SpotlightDup([string]$dir, $it) {
  if (-not (Test-Path -LiteralPath $dir)) { return $false }
  if ($it.slug) {
    # 必须 -LiteralPath: 库路径里带 [ ] 这类字符时, 默认 -Path 会把它当通配符,
    # 于是"库里明明有这张图"查不出来, 同一张被反复下载。
    $hit = Get-ChildItem -LiteralPath $dir -Filter "*_$($it.slug).jpg" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($hit) { return $true }
  }
  return $false
}
# 菜单 [2] 下载聚焦图片的计数动效 (方案 A): 虚线增长 + 游标流动。
# 固定的中括号轨道里, 已下载的张数越多, 实线 '-' 越长 (增长);
# 一颗 '>' 游标在轨道里从左向右不停流动 (流动), 数字同步递增。
# 只有手动按 [2] 才开 (-Counter), 后台自动补图不开。
function Show-BwDashedCounter([int]$ok, [int]$frame) {
  $W = 18
  $fill = [Math]::Min($ok, $W)
  $cursor = $frame % $W
  $sb = New-Object System.Text.StringBuilder
  $sb.Append('  下载聚焦图片 [') > $null
  for ($i = 0; $i -lt $W; $i++) {
    if ($i -eq $cursor) { $sb.Append('>') > $null }
    elseif ($i -lt $fill) { $sb.Append('-') > $null }
    else { $sb.Append(' ') > $null }
  }
  $sb.Append('] ') > $null
  $sb.Append([string]$ok) > $null
  $sb.Append('  ') > $null
  Write-Host ("`r" + $sb.ToString()) -NoNewline
}
# 在两次下载之间的等待里, 让游标持续流动几步, 屏幕一直有动静 (不会像卡死)。
function Wait-BwFlow([int]$ms, [int]$ok, [ref]$frame) {
  $step = 90
  $n = [Math]::Max(1, [Math]::Round($ms / $step))
  for ($j = 0; $j -lt $n; $j++) {
    $frame.Value++
    Show-BwDashedCounter $ok $frame.Value
    Start-Sleep -Milliseconds $step
  }
}

function Invoke-SpotlightFetch([int]$count, [switch]$SetWall, [switch]$Quiet, [switch]$Counter, [switch]$IgnoreDailyCap, [switch]$ForceDue, [int]$MaxTries = 0) {
  # -ForceDue: 「库全用过、队列洗不出来」的救急专用 —— 允许穿透低频模式(pool_end)闸门。
  # 2026-11-16 事故: 本地库 29 张全看过, 低频闸门把 next_try 锁到次日 08:00,
  # 期间一次请求都不发, 日志却写"先下的 1 张没下到" -> 桌面一整天换不了图,
  # 而源接口实测 0.6 秒就能返回全新 4K 图。省流量的闸门不能把"没图可换"钉死。
  # $Counter: 菜单 [2] 手动下载时开 —— 每下成一张就在同一行把数字加一,
  # 并用「虚线增长 + 游标流动」的动效显示进度 (Show-BwDashedCounter / Wait-BwFlow),
  # 不然联网这几秒屏幕上一点动静都没有, 像卡住了。
  # 后台自动补图不开: 它跑在没人的时候, 也不需要有人看。
  # 聚焦接口每次请求几乎都返回一张不同的图(实测 40 次 / 39 张唯一), 因此可批量刷。
  # 返回本次新增的文件全名数组, 调用方可以立刻把它们排进轮换队列。
  #
  # 2026-10-09 (用户要求: 别把 800+ 张的源池一次抽干) —— 抓取一律在这里收口, 三道闸:
  #   · 单轮上限 fetch_round_cap、单日上限 fetch_day_cap: 不管谁调、要多少, 都按闸门收;
  #   · 低频模式(源池抓到尽头)期间一天只放行一轮, 恢复靠"某轮新增 >0";
  #   · 老图循环模式下放行"过期重下"(>= recycle_min_days 天没出现过), 但拦住近期看过的。
  # -IgnoreDailyCap: 库整个被清空时的补救专用(那时候"有图"比"省着用"重要)。
  $c = Get-BwConfig
  $dir = $c.spotlight_save_dir
  [void](New-BwDir $dir)
  $ok = 0; $skip = 0; $fail = 0; $first = $null
  $newFiles = @()
  $frame = 0   # 游标流动用的动画帧计数 (仅 -Counter 时用到)
  $tries = 0
  $reuse = 0   # 这一轮"回收老图"重下了几张
  $ran = $false
  $now = Get-Date
  if ($global:BWDry) {
    # 试运行: 连请求都不发 (H-8 的口径: -DryRun 不许有任何副作用, 联网请求也算)
    Log ('试运行: 本应抓取聚焦图(最多 ' + $count + ' 张), 不发请求、不下载、不写账本')
    return @()
  }
  $st = Get-BwFetchStats
  $s0 = Get-BwState
  if (-not (Test-BwFetchDue $st $now)) {
    if ($ForceDue) {
      # 救急穿透: 日额度(fetch_day_cap)照样收口(下面 $allow 会算), 只是不再"等到明天"。
      Log ('低频闸门拦着(原定下次 ' + (Format-BwTryTime ([string]$st.next_try)) + '), 但库里全用过了: 救急放行本次抓取')
    } else {
      # 低频模式: 源池抓到尽头了, 今天已经试过 -> 只留一行聚合日志, 不再每轮刷"新增0 跳过N"
      Write-BwPoolEndLine $st $Quiet.IsPresent
      return @()
    }
  }
  $minDays = Get-BwRecycleMinDays $c
  $libNow = @(Get-BwSpotlightAll).Count
  $freshLeft = Get-BwFreshLeft $s0
  # 老图循环: 未看过的快见底(或上一轮已经出现过空轮)时才开 —— 平时新图优先
  $recycle = [bool](([int]$st.zero_rounds -gt 0) -or ($freshLeft -lt $global:BWRecycleBelow))
  $anyAge = ($libNow -eq 0)      # 库空了: 有图最重要, 老图门槛放宽
  $allow = Get-BwFetchAllow $c $st $count -IgnoreDailyCap:$IgnoreDailyCap
  if ($allow -le 0) {
    $capTxt = '80'
    try { $capTxt = [string][int]$c.fetch_day_cap } catch {}
    Log ('聚焦抓取: 今天的额度已经用完 (' + [int]$st.day_used + '/' + $capTxt + ' 张), 这一轮不下载(源池留着慢慢用)')
    if (-not $Quiet) { Write-Host ('  今天已经抓过 ' + [int]$st.day_used + ' 张了(每日上限 ' + $capTxt + ' 张), 源池留着慢慢用, 明天再抓。') -ForegroundColor DarkGray }
    return @()
  }
  if ($allow -lt $count) {
    $left = Get-BwFetchBudget $c $st
    Log ('聚焦抓取: 按上限把这一轮从 ' + $count + ' 张收到 ' + $allow + ' 张 (单轮上限 ' + [int]$c.fetch_round_cap + ' 张 / 今日还剩 ' + $left + ' 张)')
    if (-not $Quiet) { Write-Host ('  按上限收成 ' + $allow + ' 张 (单轮上限 ' + [int]$c.fetch_round_cap + ' 张 / 今日还剩 ' + $left + ' 张)') -ForegroundColor DarkGray }
  }
  $count = $allow
  $ran = $true
  # 2026-11-16: 原来 maxTries = count*5 且下限 20，碰上"源只返回当天那几张"时
  # 抽 20 次只成 1 张，队列永远补不满、每轮都得走救急。多区域打开后单张成本约 0.6s，
  # 给到 count*8 / 下限 24，一轮就能把队列补够（后台跑，不挡换图）。
  $maxTries = [Math]::Max($count * 8, 24)
  # 2026-11-29: 到点换图前的"先抓本源"要限时, 不能因为源慢/没货把整次换图拖上几分钟。
  if ($MaxTries -gt 0) { $maxTries = [Math]::Min($maxTries, $MaxTries) }
  # 循环只看**真的新增了几张**。以前把"已存在"也算进配额, 于是库一大(几十张),
  # 连着抽到的全是库里已有的图, 配额被"已存在"耗尽 -> 一张新图都不下,
  # 客户就一直轮换那批老图, 越用越觉得"怎么老是这几张"。
  # 另: 「看过」名单也拦一道 —— 客户把库里的图备份到网盘(本地删掉)之后,
  # 本地查不到, 光靠文件去重会把同一张图再下一遍。
  $seen = @{}
  foreach ($h in @(Get-BwHist $s0)) { if ($h) { $seen[[string]$h] = $true } }
  # 也认下载流水账(dl_ledger.log)里的编号: 库被清空/回收站清走过、或「看过」名单
  # 超 400 淘汰掉的图, 光靠文件和历史拦不住, 会被同一张图反复下。流水账是
  # “下过哪些图”的永久记录 —— 认过就不再下, 哪怕本地文件已经没了。
  foreach ($k in @(Get-BwDlKeys)) { if ($k) { $seen[[string]$k] = $true } }
  if ($Counter) { $frame = 0; Show-BwDashedCounter 0 $frame }
  while (($ok -lt $count) -and ($tries -lt $maxTries)) {
    $tries++
    $isReuse = $false
    $it = Get-SpotlightOne
    if (-not $it) { if ($Counter) { Wait-BwFlow 800 $ok ([ref]$frame) } else { Start-Sleep -Milliseconds 800 }; continue }
    # 下过的图不再下(流水账/看过名单都认)。**例外**(2026-10-09 老图回收):
    # 老图循环模式下, 至少 recycle_min_days 天没出现过的老图允许"回收重下" ——
    # 这是源池被官方新增枯竭之后"永久运行也有图可换"的兜底; 近期看过的照样拦住。
    if ($it.slug -and $seen.ContainsKey([string]$it.slug)) {
      if ($recycle -and (Test-BwOldImageReusable $s0 $it.slug $now $minDays -AnyAge:$anyAge)) {
        $isReuse = $true
      } else {
        $skip++
        if ($Counter) { Wait-BwFlow 400 $ok ([ref]$frame) } else { Start-Sleep -Milliseconds 400 }
        continue
      }
    }
    if (Test-SpotlightDup $dir $it) {
      $skip++
      if (-not $first) { $first = (Get-ChildItem -LiteralPath $dir -Filter "*_$($it.slug).jpg" -ErrorAction SilentlyContinue | Select-Object -First 1).FullName }
      if ($Counter) { Wait-BwFlow 400 $ok ([ref]$frame) } else { Start-Sleep -Milliseconds 400 }
      continue
    }
    # 【2026-12-21 issue #13】非中文区域返回的是英文标题，直接当文件名，面板只能套 12 个兜底名，
    # 几百张图撞成一堆「海岸云影」。抓的时候就翻一次：翻得出来用中文名并记进映射表；
    # 翻不出来就保留英文原名（宁可英文，也别撞名）。
    $useTitle = [string]$it.title
    if ($useTitle -and ($useTitle -notmatch '[\u4e00-\u9fa5]')) {
      $zhNew = ''
      if ($it.slug) { $zhNew = Get-BwSpotZhByKey ([string]$it.slug) }
      if (-not $zhNew) {
        try { $zhNew = ConvertTo-BwSpotZhName $useTitle } catch { $zhNew = '' }
        if ($zhNew -and $it.slug) { Set-BwSpotZhName ([string]$it.slug) $zhNew }
      }
      if ($zhNew) { $useTitle = $zhNew }
    }
    $path = Join-Path $dir (Get-SpotlightName ([pscustomobject]@{ title = $useTitle; slug = $it.slug; url = $it.url }))
    $m = @{ date=(Get-Date -Format 'yyyy-MM-dd'); title=$it.title; copyright=$it.copyright; source_type='聚焦'; source_url=$it.url; source_link='' }
    if (Save-BwFile @($it.url) $path $m) {
      $ok++
      if ($isReuse) { $reuse++ }
      $newFiles += $path
      if ($it.slug) { $seen[[string]$it.slug] = $true }   # 同一轮里别把同一张抓第二次
      if (-not $first) { $first = $path }
      if (-not $Quiet) { Write-Host ('    OK  ' + (Split-Path $path -Leaf)) }
      elseif ($Counter) { Show-BwDashedCounter $ok $frame }
    } else {
      # 2026-11-16: 被「比例 / 画质」闸筛掉的**不算下载失败**。
      # 用户日志(issue #1)里 20 张必应图全被比例闸挡下, 却打成「聚焦抓取: 新增0 跳过0 失败20」,
      # 看上去像网络坏了、图源挂了, 实际是闸门把一个屏都筛空了 —— 计数口径必须分得清,
      # 否则下次还是照着"失败"去查网络, 方向全错。
      $dlSt = [string]$global:BWLastDlStatus
      if (($dlSt -eq 'aspect') -or ($dlSt -eq 'toosmall') -or ($dlSt -eq 'toobig') -or ($dlSt -eq 'blur')) {
        $skip++
      } else {
        $fail++
      }
    }
    if ($Counter) { Wait-BwFlow 600 $ok ([ref]$frame) } else { Start-Sleep -Milliseconds 600 }
  }
  # 计数器那行是 -NoNewline 写的, 先把这一行收掉再打总结, 免得总结接在数字后面。
  if ($Counter) {
    if ($ok -eq 0) { Show-BwDashedCounter 0 $frame }
    Write-Host ''
  }
  # 记账: 单日额度用掉多少 / 这一轮算不算空轮 / 要不要进(或退出)低频模式
  Update-BwFetchStats $st $ok $skip $fail $tries $ran $now | Out-Null
  Save-BwFetchStats $st
  $extra = ''
  if ($reuse -gt 0) { $extra = ', 回收老图 ' + $reuse + ' 张' }
  Write-Host ("  完成: 新增 $ok, 已存在 $skip, 失败 $fail" + $extra)
  if ([string]$st.mode -eq 'pool_end') {
    # 抓到尽头了: 写聚合一行(每天最多一行), 不再每轮刷"新增0 跳过N"
    if ([string]$st.low_log_day -eq $now.ToString('yyyy-MM-dd')) {
      Log ('聚焦抓取(低频模式): 新增' + $ok + ' 跳过' + $skip + ' 失败' + $fail + $extra + '；下次尝试 ' + (Format-BwTryTime ([string]$st.next_try)))
    } else {
      Write-BwPoolEndLine $st $Quiet.IsPresent
    }
  } else {
    Log ("聚焦抓取: 新增$ok 跳过$skip 失败$fail" + $extra)
  }
  if ($SetWall -and $first) {
    $r = Set-BwDesktopWallpaper $first
    Write-Host ("  已设为壁纸 (ok=$r): " + (Split-Path $first -Leaf))
  }
  return $newFiles
}
# ---- 巡检: 跟随官方更新节奏 (官方出了新图就下载并切换; 没出则秒退, 完全幂等) ----
function Invoke-BwUpdate {
  try {
    $c = Get-BwConfig
    $meta = $null
    for ($i = 1; $i -le 4; $i++) {
      $meta = Get-BwMeta 0
      if ($meta) { break }
      Log ("巡检: 网络未就绪, 第${i}次等待..."); Start-Sleep -Seconds 10
    }
    if (-not $meta) { Log '巡检: 元数据失败, 退出'; return }
    $name = Get-BwName $meta
    $path = Get-BwTargetPath (Get-BwDisplayDate $meta) $name
    $dir = Split-Path $path -Parent
    [void](New-BwDir $dir)
    if (-not (Test-Path $path)) {
      $m = @{ date=(Get-BwDisplayDate $meta); title=$meta.title; copyright=($meta.copyright -replace '\s*[(（]©.*$',''); source_type='必应'; source_url=('https://cn.bing.com' + $meta.urlbase); source_link='https://www.bing.com' }
      if (-not (Save-BwFile (Get-BwCandidates $meta ($c.resolution_mode)) $path $m -OfficialDaily)) { Log '巡检: 下载失败, 下次再试'; return }
      Log ('巡检: 官方已更新 -> ' + $name)
    }
    $cur = (Get-ItemProperty 'HKCU:\Control Panel\Desktop' -ErrorAction SilentlyContinue).Wallpaper
    if ($cur -ne $path) {
      $ok = Set-BwDesktopWallpaper $path
      Log ('巡检: 切换壁纸 ok=' + $ok + ' -> ' + $name)
    } else {
      Log ('巡检: ' + $name + ' 已经是当前壁纸, 不用重设')
    }
    # 手动切必应也要记账。以前这一步只换壁纸不写 state, 于是 15 分钟后
    # 后台巡检看到 last_bing_date 还是昨天, 又插一张必应进来 ——
    # 用户刚挑的聚焦图被顶掉, 还以为程序没听他的。
    $s = Get-BwState
    if ($s) {
      $s.last_wall = $path
      $s.last_bing_date = (Get-Date).ToString('yyyy-MM-dd')
      $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      Add-BwHist $s $name
      Save-BwStateKeepFav $s
    }
  } catch { Log ('巡检异常: ' + $_.Exception.Message) }
}

# ---- 还能换几张：面板「队列剩余」与心跳共用同一个口径 ----
# 2026-11-29 用户「所有模式都必须显示队列数字，不能显示都是空，没有图片就去找图片」：
# 队列数字必须**真实**。真实可换数 = 本模式库里除正在显示那张以外的全部 —— 没看过的先换，
# 全看过了就轮回复用「最久没换过的一张」，两条路能换的都是这同一批图。
# 以前只数「没看过的」，四个库全看过时永远显示 0，看着像"没图、到点不会换"，是假象；
# 数字为 0 才是真的库里一张能换的都没有（那时补货链路会去抓新图）。
function Get-BwSwapLeft($s, $c) {
  $n = 0; $fresh = 0
  try {
    if (-not $c) { $c = Get-BwConfig }
    if (-not $s) { $s = Get-BwState }
    $m = Get-BwMode
    $files = @()
    if ($m -eq 'commons') { $files = @(Get-BwSrcFiles (Get-BwSrcDir $c 'commons')) }
    elseif ($m -eq 'picsum') { $files = @(Get-BwSrcFiles (Get-BwSrcDir $c 'picsum')) }
    elseif ($m -eq 'wallhaven') { $files = @(Get-BwSrcFiles (Get-BwSrcDir $c 'wallhaven')) }
    elseif ($m -eq 'bing') { $files = @(Get-ChildItem -LiteralPath $c.bing_save_dir -Filter *.jpg -ErrorAction SilentlyContinue) }
    else { $files = @(Get-BwSpotlightAll) }
    $seen = @{}
    foreach ($h in @($s.history)) { if ($h) { $seen[[string]$h] = $true } }
    $curKey = ''
    try { if ($s.last_wall) { $curKey = Get-BwNameKey (Split-Path ([string]$s.last_wall) -Leaf) } } catch { Log ('读当前壁纸名失败: ' + $_.Exception.Message) 'WARN' }
    foreach ($f in $files) {
      $k = Get-BwNameKey $f.Name
      if (-not $k) { continue }
      if ($curKey -and ($k -eq $curKey)) { continue }   # 正在桌面上的这张不算"还能换"
      if (-not $seen.ContainsKey($k)) { $fresh++ }
      $n++
    }
  } catch { $n = 0; $fresh = 0 }
  return [PSCustomObject]@{ Left = $n; Fresh = $fresh }
}

# ---- 心跳: 每轮结束留一行状态 ----
# 目的: 万一半夜出问题(壁纸不换了 / 队列卡住 / 库空了), 第二天翻日志就能一眼看出
# "它到底还在不在跑、当时是什么状态", 不用去猜。一次轮换一行, 一天约 48 行。
function Write-BwHeartbeat {
  try {
    $c = Get-BwConfig
    $s = Get-BwState
    if (-not $s) { return }
    # 2026-11-14 (Issue #1 用户反馈·2.4.2「老图片不会自动删除, 已经超过了数量限制」):
    # 库裁剪原来只挂在「换完一张」那一个时机上（见 Invoke-BwSwap）。库里全是用过的图、
    # 或者下载长期失败时，一次都换不成 —— 裁剪就永远不执行，上限形同虚设，库越攒越大。
    # 心跳每一轮都会跑，这里顺手裁一次（纯本地列目录，只有超上限才动文件），
    # 让清理不再依赖"换图成功"。
    try { [void](Trim-BwLibrary $s) } catch {}
    $lib  = @(Get-BwSpotlightAll).Count
    $b    = @(Get-BwBingAll).Count
    # 队列数字走统一口径(见 Get-BwSwapLeft): 以前只数没看过的, 四个库全看过时心跳一直报 0。
    $q = (Get-BwSwapLeft $s $c).Left
    $hist = @(Get-BwHist $s).Count
    $last = Get-BwTime $s.last_swap
    $next = '--:--'
    if ($last) { $next = $last.AddMinutes((Get-BwCycleMinutes $c)).ToString('MM-dd HH:mm') }
    # 源池状态进心跳: 翻日志就知道现在处于三种模式的哪一种(用户要求"别让人以为程序坏了")
    $poolLine = ''
    try { $poolLine = (Get-BwSourcePoolStatus $s).Line } catch { $poolLine = '' }
    # 2026-12-15: 处于"暂停换图"状态时也进心跳 —— 翻日志一句话就能看出为什么这轮没换。
    $pauseTxt = ''
    try { $pz = Get-BwPauseState; if ($pz -and $pz.why) { $pauseTxt = ' / 暂停: ' + [string]$pz.why + '(不消耗库存)' } } catch { $pauseTxt = '' }
    # 2026-10-09: 两个新图源各有多少张也进心跳 —— 用户要求"翻日志能看出各源各有多少张"。
    # 关掉的源也照实报 0, 免得日志里时有时无、看不懂。
    $srcTxt = ''
    try {
      foreach ($sdef in @(Get-BwSourceDefs)) {
        $sdir = Get-BwSrcDir $c $sdef.Key
        $srcTxt += ' / ' + $sdef.Name + '库 ' + @(Get-BwSrcFiles $sdir).Count + ' 张'
      }
    } catch { $srcTxt = '' }
    # 2026-10-09: 现在桌面上这张的真实分辨率也进心跳(用户要求"心跳能看到本张 3840x2160")。
    # 顺手标一句它是怎么显示的: 铺满 / 居中+模糊底 —— 日后想复盘"这张为什么有边"时一眼就懂。
    # 注意: 取扩展名必须用 [IO.Path]::GetExtension —— 本机是 PowerShell 5.1,
    # 它**没有** Split-Path -Extension 这个参数(那是 PowerShell 7 才有的),
    # 用了会抛 ParameterBindingException, 被下面的 catch 一口吞掉 ——
    # 表现就是"心跳里永远看不到本张分辨率", 而且一声不吭(2026-10-09 自测抓到)。
    $nowTxt = ''
    try {
      $lw = [string]$s.last_wall
      if ($lw -and (Test-Path -LiteralPath $lw)) {
        $dims = Get-BwImageDim $lw
        $ext = ''
        try { $ext = [System.IO.Path]::GetExtension($lw).ToLower() } catch { $ext = '' }
        $how = ', 铺满'
        if ($ext -eq '.png') { $how = ', 居中+模糊底' }
        if ($dims) { $nowTxt = ' / 本张 ' + $dims + $how }
      }
    } catch { $nowTxt = '' }
    Log ('心跳: 聚焦库 ' + $lib + ' 张 / 必应库 ' + $b + ' 张' + $srcTxt + ' / 队列剩 ' + $q +
         ' 张 / 看过 ' + $hist + ' 条 / 累计换 ' + $s.shown + ' 次 / 上次 ' +
         $s.last_swap + $nowTxt + ' / 下次 ' + $next + $pauseTxt + ' / 源池: ' + $poolLine)
  } catch {}
}

# ==================== 自动轮换 ====================
# 三条规则 + 一个补漏, 装完不用管:
#   0) 补漏: 几天没开机, 错过的必应壁纸全部补下载 (只下载, 不切壁纸)
#   1) 每天第一次进入桌面 -> 换【必应当前官方图】, 顺手确认它在库里
#   2) 每次重启电脑       -> 立刻换一张【聚焦】(不重复)
#   3) 每 30 分钟         -> 换一张【聚焦】(不重复)
# 聚焦的"不重复"靠 queue: 库里所有图洗一次牌按顺序发, 发完自动再下载 6 张重洗一轮。
# 必应只在"每天第一次"出现, 所以手动换的壁纸不会被必应抢回去。
# ---------------------------------------------------------------- 准时换图
# 2026-12-02 用户「该切换的时候，它不切换」「切换模式逻辑混乱」：
#   ① 到点必须先换（本地库零等待），联网抓新图挪到后台，不再挡在换图前面；
#   ② 借图只在**本模式**库里轮回，绝不跨库（选万象却冒出聚焦图就是这么来的）。
function Get-BwModePoolFiles([psobject]$c, [string]$mode) {
  $out = @()
  try {
    switch ($mode) {
      'bing'    { $out = @(Get-ChildItem -LiteralPath ([string]$c.bing_save_dir) -Filter *.jpg -File -ErrorAction SilentlyContinue) }
      'focus'   { $out = @(Get-ChildItem -LiteralPath ([string]$c.spotlight_save_dir) -Filter *.jpg -File -ErrorAction SilentlyContinue) }
      'commons' { $out = @(Get-BwSrcFiles (Get-BwSrcDir $c 'commons')) }
      'picsum'  { $out = @(Get-BwSrcFiles (Get-BwSrcDir $c 'picsum')) }
      'wallhaven' { $out = @(Get-BwSrcFiles (Get-BwSrcDir $c 'wallhaven')) }
    }
  } catch {}
  return $out
}

function Invoke-BwRecycleSwap($s, [psobject]$c, [string]$mode, [double]$sar, [string]$cur, [string]$tag, [switch]$OwnOnly) {
  # 本模式库全看过了：按「上次换上时间」从最早的一张轮回，仍然只在本模式库里挑。
  $allF = @(Get-BwModePoolFiles $c $mode)
  # 2026-12-03「越修越糟」：图池整理只留 12 张做断网轮换，池里就剩十来张在转，
  # 30 分钟一轮 -> 6 小时又回到同一张，用户看着就是"老是这几张"。
  # 轮回时把本库「已看过」一并纳入（还是本模式的图，不跨库、不改模式），重复周期拉长；
  # 「已看过」只是本库下的归档目录，文件还在、不删。
  $seenDir = ''
  switch ($mode) {
    'focus'   { $seenDir = Join-Path ([string]$c.spotlight_save_dir) '已看过' }
    'bing'    { $seenDir = Join-Path ([string]$c.bing_save_dir) '已看过' }
    'commons' { $seenDir = Join-Path (Get-BwSrcDir $c 'commons') '已看过' }
    'picsum'  { $seenDir = Join-Path (Get-BwSrcDir $c 'picsum') '已看过' }
    'wallhaven' { $seenDir = Join-Path (Get-BwSrcDir $c 'wallhaven') '已看过' }
  }
  if ($seenDir -and (Test-Path -LiteralPath $seenDir)) {
    try {
      $allF += @(Get-ChildItem -LiteralPath $seenDir -Filter *.jpg -File -ErrorAction SilentlyContinue)
    } catch { Log ('读本库「已看过」失败(跳过): ' + $seenDir + ' ' + $_.Exception.Message) 'WARN' }
  }
  # 2026-12-03 用户「可以串」：本库的图轮完之后，从其它三个库借最久没换过的一张顶上，
  # 别再在十来张里来回倒（聚焦 18 + 万象 37 + 随拍 34 + 必应 18 ≈ 100 张，30 分钟一轮能撑两天）。
  # 本库的图仍然优先：算排序键时把本库的时间往前挪 30 分钟（只在时间相差不多时才起作用）。
  $ownDirs = @()
  switch ($mode) {
    'focus'   { $ownDirs = @([string]$c.spotlight_save_dir) }
    'bing'    { $ownDirs = @([string]$c.bing_save_dir) }
    'commons' { $ownDirs = @((Get-BwSrcDir $c 'commons')) }
    'picsum'  { $ownDirs = @((Get-BwSrcDir $c 'picsum')) }
    'wallhaven' { $ownDirs = @((Get-BwSrcDir $c 'wallhaven')) }
  }
  # 2026-12-15 用户「切到聚焦模式后，都在去其它图源借图，而不是下载」：
  # 跨库借图从「随时掺进来」改成**最后一道兜底** —— 先单独跑一遍只看本库(-OwnOnly)，
  # 本库真的一张都挑不出来，才允许并别的库。以前在这里直接并库，靠"本库时间往前挪
  # 30 分钟"当优先，别的库有更久没看的图就照样排前面，用户看到的就是"模式没切、图却是别的源的"。
  if (-not $OwnOnly) {
    foreach ($mo in @('focus', 'bing', 'commons', 'picsum', 'wallhaven')) {
      if ($mo -eq $mode) { continue }
      try { $allF += @(Get-BwModePoolFiles $c $mo) } catch { Log ('读其它库失败(跳过): ' + $mo + ' ' + $_.Exception.Message) 'WARN' }
    }
  }
  if ($allF.Count -eq 0) { return $false }
  $hat = $null
  try { $hat = Get-BwHistAt $s } catch { $hat = $null }
  $keyTime = @{}
  foreach ($f in $allF) {
    $t = [datetime]::MinValue
    $nm = Get-BwNameKey $f.Name
    if ($hat -and $nm -and $hat.ContainsKey([string]$nm)) {
      try { $t = [datetime]::ParseExact([string]$hat[[string]$nm], 'yyyy-MM-dd HH:mm:ss', $null) } catch {}
    }
    foreach ($od in $ownDirs) {
      if ($od -and $f.FullName.StartsWith([string]$od, [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($t -gt [datetime]::MinValue) { $t = $t.AddMinutes(-30) }
        break
      }
    }
    $keyTime[[string]$f.FullName] = $t
  }
  $ord = @($allF | Where-Object { $_.FullName -ine $cur } | Sort-Object -Property @{ Expression = { $keyTime[[string]$_.FullName] } })
  foreach ($f in $ord) {
    try {
      $p = [string]$f.FullName
      if ((-not $p) -or (-not (Test-Path -LiteralPath $p))) { continue }
      if (-not (Test-BwImageOk $p)) { continue }
      $gd = $null
      try { $gd = Get-BwImageSize $p } catch {}
      if ($gd -and ([int]$gd.H -gt 0)) {
        if (-not (Test-BwAspectFitMulti ([double]$gd.W / [double]$gd.H) $sar)) { continue }
      }
      if (Set-BwWall $p) {
        $s.last_wall = $p
        $s.shown = [int]$s.shown + 1
        $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Add-BwHist $s $f.Name
        Add-BwSrcRot $p
        if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
        Save-BwStateKeepFav $s
        Log ('准时换图(' + $tag + '都看过了 -> 轮回借最久没换的一张(本库优先, 不够用才跨库), 模式 ' + $mode + ' 不变) -> ' + $f.Name)
        return $true
      }
    } catch {}
  }
  return $false
}

# ── 快速换图（-Quick）单飞闸（2026-12-02）───────────────────────────────
# 事故：界面点「立即换图」和守护到点撞在一起时，两路 core.ps1 -Quick 各跑各的，
# 抢 state.json / config.json、各自联网抓图，谁也没在 175 秒内收尾，
# 结果报「准时换图异常 TimeoutExpired」，桌面却没换。
# 这里加三道闸：① 一次只许一轮换图（命名互斥体）；② 上一轮卡死超过 200 秒的旧
# 进程当场结束；③ 本轮超过 150 秒就不再往下找图，宁可返回失败让守护走本地兜底。
function Get-BwSwapMutexName { return 'Local\MSWallpaperAssistantSwap' }
function Wait-BwSwapMutex([int]$ms = 2500) {
  # 拿到返回 $true；拿不到（有别的一轮在换）返回 $false；互斥体本身出错时放行，绝不拦用户。
  try {
    $m = $null
    try { $m = [System.Threading.Mutex]::OpenExisting((Get-BwSwapMutexName)) }
    catch [System.Threading.WaitHandleCannotBeOpenedException] { $m = New-Object System.Threading.Mutex($false, (Get-BwSwapMutexName)) }
    $got = $false
    try { $got = $m.WaitOne($ms) } catch [System.Threading.AbandonedMutexException] { $got = $true }
    if ($got) { $script:BwSwapMutex = $m } else { try { $m.Dispose() } catch {} }
    return $got
  } catch { return $true }
}
function Release-BwSwapMutex {
  if ($script:BwSwapMutex) {
    try { $script:BwSwapMutex.ReleaseMutex() } catch {}
    try { $script:BwSwapMutex.Dispose() } catch {}
    $script:BwSwapMutex = $null
  }
}
function Stop-BwStaleQuickSwap {
  # 只认「同一个程序目录 + core.ps1 + -Quick + 已经跑了 200 秒以上」，别的 PowerShell 一律不碰。
  # 200 秒 = 远超它自己的 110 秒抓源硬截止，还能活着就是卡住了（多半在等锁或网络挂死）。
  try {
    $now = Get-Date; $me = $PID; $killed = 0
    # 2026-12-25：CIM 查询本身也可能慢（WMI 服务忙、机器刚开机），给 3 秒上限；
    # 到点换图不能被「查一下谁卡住了」这件事拖住。
    $ps = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -OperationTimeoutSec 3 -ErrorAction SilentlyContinue)
    foreach ($p in $ps) {
      if ([int]$p.ProcessId -eq $me) { continue }
      $cl = [string]$p.CommandLine
      if (-not $cl) { continue }
      if (($cl -notlike '*-Quick*') -or ($cl -notlike '*core.ps1*')) { continue }
      if ($cl -notlike ('*' + [string]$global:BWRoot + '*')) { continue }
      $st = $null
      try { $st = [Management.ManagementDateTimeConverter]::ToDateTime([string]$p.CreationDate) } catch {}
      if (-not $st) { continue }
      if (($now - $st).TotalSeconds -lt 200) { continue }
      try { Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction Stop; $killed++ } catch {}
    }
    if ($killed -gt 0) { Log ('快速换图: 结束 ' + $killed + ' 个卡死超过 200 秒的旧换图进程(避免抢状态拖到超时)') 'WARN' }
  } catch {}
}

function Invoke-BwOnTimeSwap {
  if (-not $script:BwSwapT0) { $script:BwSwapT0 = Get-Date }
  # 2026-11-09 用户「倒计时一定要准确，到时间必须切换壁纸，不能有等待时间」。
  # 旧的 -Cycle 会先升级检查 / 补漏 / 联网抓图，网络卡住时十几分钟换不了图，
  # 倒计时却早已归零（实测 14:44 到点，15:00 壁纸仍是 14:34 那张）。
  # 这条通道的主体仍是从**本地已有的图**里挑一张立刻设上桌面（不删图、不补货）。
  # 2026-11-29 用户补了一条顺序：「切到独立模式后先执行本模式的操作，实在没有图片
  # 可抓才切换图源，而不是立马换源」—— 所以本模式库没有未看过的图时，先按本模式
  # 抓一次（限 8 次请求、10 分钟内不重复抓），仍抓不到才退到其它本地库。
  try {
    $null = Ensure-BwDirs
    $c = Get-BwConfig
    $s = Get-BwState
    $cur = ''
    if ($s.last_wall) { $cur = [string]$s.last_wall }
    # 2026-11-12 与队列取图共用同一份「已用过」名单(历史+各源rot), 杜绝两处判据打架。
    $used = Get-BwUsedKeys $s
    # 2026-11-10 四模式彻底隔离: 到点换图只从当前模式的库取, 绝不跨库回退。
    # 原实现本模式库取完后会依次退到聚焦库/必应库/随拍库, 于是"聚焦模式出万象图";
    # 且那个随拍 fallthrough 用的 'snapshot' key 根本不存在(源定义只有 commons/picsum)。
    # Get-BwRotPool 已改为按模式返回各自的库, 这里直接用它, 单一真源。
    $mode = Get-BwMode
    $tag  = switch ($mode) { 'focus' {'聚焦库'} 'bing' {'必应库'} 'commons' {'万象库'} 'picsum' {'随拍库'} 'wallhaven' {'精选库'} default {'本模式库'} }
    # 2026-11-29 用户「看过的图片不会清理吗? 不会补图片吗?」：
    # 到点先整理当前模式库 —— 看过的移进本库「已看过」(可还原), 没看过的不足阈值就后台补新图。
    # 整理只动池子, 不占换图节拍; 出错也只记 WARN, 不影响这次换图。
    # 2026-12-22：图池维护要扫全库、逐张摸文件，慢盘 + 杀软时几十秒都下不来 ——
    # 它留在换图节拍上正是「到点 75 秒超时」的来源之一。到点通道（-Quick）只负责换图，
    # 维护交给后台轮换（-Cycle 每轮都会做），非到点通道保持原样。
    if ($script:BwQuickBudget) {
      Log ('准时换图: 图池维护交给后台轮换（它要扫全库，不占换图节拍），本轮到点只换图')
    } else {
      try { [void](Invoke-BwPoolMaintain $s $mode $tag -NoRefill) } catch { Log ('图池维护异常(不影响换图): ' + $_.Exception.Message) 'WARN' }
    }
    # 2026-12-03：图池维护也是耗时大头（大库 + 杀软扫描时每张都要摸一遍），超 5 秒就记一行，
    # 下次别的机器再报 175 秒，日志里能直接看出是哪一段吃的。
    if ($script:BwSwapT0) {
      $elM = [int]((Get-Date) - $script:BwSwapT0).TotalSeconds
      if ($elM -ge 5) { Log ('准时换图: 图池维护用了 ' + $elM + ' 秒') 'WARN' }
    }
    $pools = @()
    $pools += [PSCustomObject]@{ Tag = $tag; Files = @(Get-BwRotPool) }
    $gs = Get-BwScreenSize
    $sar = if ([int]$gs.H -gt 0) { [double]$gs.W / [double]$gs.H } else { 16.0 / 9.0 }
    # 2026-12-25：以前预算闸门只管「每张候选之前」，扫图池这一步（Get-BwRotPool + 目录枚举 +
    # 状态反序列化）整段在闸门之外。大库 + 慢盘 + 杀软时这一段就能吃掉十几秒，之后每张候选
    # 又被 8 秒保留量挡住，于是整轮一路磨到墙钟 —— 这里补两道：先记耗时，再在预算见底时直接设图。
    if ($script:BwSwapT0) {
      $elP = [int]((Get-Date) - $script:BwSwapT0).TotalSeconds
      if ($elP -ge 3) { Log ('准时换图: 扫图池用了 ' + $elP + ' 秒（剩 ' + (Get-BwQuickLeftSec) + ' 秒）') 'WARN' }
    }
    if ($script:BwQuickBudget -and (Test-BwQuickOutOfTime 14)) {
      Log ('准时换图: 图池扫完已用 ' + [int]((Get-Date) - $script:BwSwapT0).TotalSeconds + ' 秒，剩 ' + (Get-BwQuickLeftSec) + ' 秒，不再逐张挑，直接超时保护设一张') 'WARN'
      $emFilesP = @()
      foreach ($poolP in $pools) { $emFilesP += @($poolP.Files) }
      if (Invoke-BwQuickEmergencySet $s $emFilesP $cur '扫完图池预算已到') {
        try { Start-BwBackfill 4 -Mode $mode -ForceDue } catch {}
        return $true
      }
    }
    foreach ($pool in $pools) {
      $files = @($pool.Files)
      if ($files.Count -eq 0) { continue }
      # 2026-11-10 用户定死「做过的图不能再做, 常看常新」: 只从没用过的里挑,
      # 绝不退回到看过的。全用过了就返回失败 -> 守护走短重试 + 后台补新图,
      # 不靠重复旧图填空(那正是同一张万象图反复出现的根因)。
      # 全库范围挑没用过的(各库上限 200 张, 内存筛一遍很快), 再打散 —— 只取前 60 张会
      # 永远卡在文件名升序的头部, 后面的图再新也轮不到, 不算"常看常新"。
      $fresh = @($files | Where-Object { -not $used.ContainsKey((Get-BwNameKey $_.Name)) } | Sort-Object { Get-Random })
      foreach ($f in @($fresh)) {
        # 2026-12-22：每张候选前问一次预算；每张都用「便宜校验 + 只读缓存尺寸」，不再逐张整图解码。
        if (Test-BwQuickOutOfTime 8) { Log ('准时换图: 候选还剩 ' + @($fresh).Count + ' 张，预算已到（剩 ' + (Get-BwQuickLeftSec) + ' 秒），转超时保护') 'WARN'; break }
        $p = [string]$f.FullName
        if (-not $p -or $p -ieq $cur) { continue }
        if (-not (Test-Path -LiteralPath $p)) { continue }
        if ($script:BwQuickBudget) {
          if (-not (Test-BwImageOkFast $p)) { continue }
          $gd = Get-BwImageSizeCached $p
          # 比例闸门不能丢：只给「马上要判比例的这一张」解码，且整轮最多解 3 张。
          # 这样既保住「不铺一张被裁一半的图」，又不会像以前那样把两百张候选全解一遍。
          if ((-not $gd) -and ([int]$script:BwQuickDecodes -lt 3) -and (-not (Test-BwQuickOutOfTime 6))) {
            $script:BwQuickDecodes = [int]$script:BwQuickDecodes + 1
            try { $gd = Get-BwImageSize $p } catch {}
          }
        } else {
          if (-not (Test-BwImageOk $p)) { continue }
          $gd = $null
          try { $gd = Get-BwImageSize $p } catch {}
        }
        if ($gd -and ([int]$gd.H -gt 0)) {
          $iar = [double]$gd.W / [double]$gd.H
          if (-not (Test-BwAspectFitMulti $iar $sar)) { continue }
        }
        $tSet = Get-Date
        $ok = Set-BwWall $p
        $setMs = [int]((Get-Date) - $tSet).TotalMilliseconds
        $s.last_wall = $p
        $s.shown = [int]$s.shown + 1
        $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Add-BwHist $s $f.Name
        Add-BwSrcRot $p
        # 2026-11-12 修: 这条「准时换图/点一下直接切」主通道原来只挑新图换上、从不维护 s.queue,
        # 导致面板「队列剩余」一直堆着已用过的图(只在另一次 Invoke-BwSwap 时才被去重清空),
        # 用户看到的数字长期失准。这里换图后同步调用 Sync-BwQueue, 与 Get-BwNextWall 同一把尺:
        # 把刚换上的(已进 rot)和其余已用过的图一并从队列剔除, 面板数字即刻真实。
        if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
        Save-BwStateKeepFav $s
        Log ('准时换图(本地零等待, 用时 ' + [int]((Get-Date) - $script:BwSwapT0).TotalSeconds + ' 秒, 其中设桌面 ' + $setMs + ' ms) -> ' + $f.Name + ' [' + $pool.Tag + ']')
        return $true
      }
    }
    # 2026-11-16 兜底（issue #1 固化）: 严格闸全灭时，桌面不能一动不动。
    # 从本模式库里挑「铺满裁得最少」的一张，只要求裁切 ≤40%
    # （方图铺 16:9 要裁 43.75%、竖幅更多，仍然排除；4:3 图铺 16:9 裁 25% 可以用）。
    $best = $null; $bestTrim = 1.0
    foreach ($pool in $pools) {
      foreach ($f in @($pool.Files)) {
        if (Test-BwQuickOutOfTime 8) { break }
        try {
          $p = [string]$f.FullName
          if ((-not $p) -or ($p -ieq $cur) -or (-not (Test-Path -LiteralPath $p))) { continue }
          if ($script:BwQuickBudget) {
            if (-not (Test-BwImageOkFast $p)) { continue }
            $gd = Get-BwImageSizeCached $p
            if ((-not $gd) -and ([int]$script:BwQuickDecodes -lt 3) -and (-not (Test-BwQuickOutOfTime 6))) {
              $script:BwQuickDecodes = [int]$script:BwQuickDecodes + 1
              try { $gd = Get-BwImageSize $p } catch {}
            }
          } else {
            if (-not (Test-BwImageOk $p)) { continue }
            $gd = Get-BwImageSize $p
          }
          if ($used.ContainsKey((Get-BwNameKey $f.Name))) { continue }
          if (-not $gd -or ([int]$gd.H -le 0)) { continue }
          $tr = Get-BwTrimRatioMulti ([double]$gd.W / [double]$gd.H) $sar
          if (($tr -le 0.40) -and ($tr -lt $bestTrim)) {
            $bestTrim = $tr
            $best = [PSCustomObject]@{ File = $f; Path = $p }
          }
        } catch {}
      }
    }
    if ($best) {
      $okBest = Set-BwWall $best.Path
      if ($okBest) {
        $s.last_wall = $best.Path
        $s.shown = [int]$s.shown + 1
        $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Add-BwHist $s $best.File.Name
        Add-BwSrcRot $best.Path
        if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
        Save-BwStateKeepFav $s
        Log ('准时换图(兜底: 比例不是最理想, 铺满裁 ' + [math]::Round($bestTrim * 100, 1) + '%) -> ' + $best.File.Name)
        return $true
      }
    }
    # 2026-12-15 用户「切到聚焦模式后，都在去其它图源借图，而不是下载」：
    # 原来的顺序是「本地有图(哪怕全看过) → 当场轮回/借图 → return」，抓新图那段永远轮不到，
    # 补货只是 return 前丢给后台的一次 Start-BwBackfill，常被守护的 175 秒超时打断。
    # 结果聚焦库长期停在 26 张、桌面天天是借来的老图。这里把顺序改回他要的：
    #   ① 先给本源一次快手机会（限时 18 秒、只抓 1 张，远小于守护超时）→ 抓到就用新图
    #   ② 抓不到 → 只在本模式库里轮回
    #   ③ 本模式库一张都挑不出来 → 才跨库借
    # BW_LOCAL_ONLY=1（守护超时后的二次跑）整段跳过，保证那一趟一定不联网。
    # 2026-12-25：到点通道（-Quick）整段不联网。云端的「准时换图异常 TimeoutExpired」（2.5.12 仍有
    # 46 条、14 台）就是这条 75 秒墙被两段抓源（18 + 20 秒）+ 合成 + 脚本冷启动一起顶穿的；
    # 到点换图的第一目标是「换掉」，抓新图由后台轮换/补货（Start-BwBackfill）兜着走。
    if (($mode -ne 'bing') -and ($env:BW_LOCAL_ONLY -ne '1') -and (-not $script:BwQuickBudget) -and (Test-BwQuickOutOfTime 22)) {
      Log ('准时换图: 预算只剩 ' + (Get-BwQuickLeftSec) + ' 秒，跳过「先抓本源」，直接用本地库换') 'WARN'
    }
    if (($mode -ne 'bing') -and ($env:BW_LOCAL_ONLY -ne '1') -and (-not $script:BwQuickBudget) -and (-not (Test-BwQuickOutOfTime 22))) {
      $preTag = switch ($mode) { 'focus' {'聚焦'} 'commons' {'万象'} 'picsum' {'随拍'} 'wallhaven' {'精选'} default {''} }
      if ($preTag) {
        $preDebounce = $false
        try {
          $preLt = $null
          if ($mode -eq 'focus') { $preLt = Get-BwTime ([string](Get-BwFetchStats).last_try) }
          else {
            $preRec = Get-BwSrcRec (Get-BwSrcRecs) $mode
            if ($preRec) { $preLt = Get-BwTime ([string]$preRec.last_try) }
          }
          if ($preLt -and (((Get-Date) - $preLt).TotalMinutes -lt 1)) { $preDebounce = $true }
        } catch {}
        if (-not $preDebounce) {
          $preT0 = Get-Date
          $global:BWHardDeadline = $preT0.AddSeconds(18)
          $preGot = @()
          try {
            if ($mode -eq 'focus') { $preGot = @(Invoke-SpotlightFetch -count 1 -Quiet -ForceDue -MaxTries 1) }
            else { $preGot = @(Invoke-BwSrcFetch -key $mode -count 1 -Quiet -Force -MaxTries 1 -MaxSeconds 18) }
          } catch { Log ('准时换图: 先抓本源(' + $preTag + ')异常, 退回本地轮回: ' + $_.Exception.Message) 'WARN' }
          $global:BWHardDeadline = $null
          Log ('准时换图: 先抓本源(' + $preTag + ') -> 新增 ' + @($preGot).Count + ' 张，用时 ' + [int]((Get-Date) - $preT0).TotalSeconds + ' 秒')
          foreach ($pre0 in @($preGot)) {
            try {
              $preP = [string]$pre0
              if ((-not $preP) -or (-not (Test-Path -LiteralPath $preP))) { continue }
              if (-not (Test-BwImageOk $preP)) { continue }
              $preGd = $null
              try { $preGd = Get-BwImageSize $preP } catch {}
              if ($preGd -and ([int]$preGd.H -gt 0)) {
                if (-not (Test-BwAspectFitMulti ([double]$preGd.W / [double]$preGd.H) $sar)) { continue }
              }
              if (Set-BwWall $preP) {
                $s.last_wall = $preP
                $s.shown = [int]$s.shown + 1
                $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                Add-BwHist $s ([System.IO.Path]::GetFileName($preP))
                Add-BwSrcRot $preP
                if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
                Save-BwStateKeepFav $s
                Log ('准时换图(先用刚抓到的新图, 模式 ' + $mode + ' 不变) -> ' + [System.IO.Path]::GetFileName($preP))
                return $true
              }
            } catch {}
          }
        }
      }
    }
    # 2026-12-02 用户「该切换的时候，它不切换」：本模式库还有图（哪怕都看过了）时，
    # **当场先换**，联网抓新图交给后台补货，绝不再让桌面等一两分钟。
    # 2026-12-03 用户「175 秒超时到底是什么」：到点换图**一律本地优先**，不再看 BW_LOCAL_ONLY
    # —— 只要本地有图（本库或其它库），当场就换，网络抓源整段跳过。别的机器上一天十几条
    # 175 秒超时，就是这段网络兜底（100 秒抓源 + 40 秒硬截止 + 下载 90 秒）叠出来的。
    if ($mode -ne 'bing') {
      $modeFiles = @(Get-BwModePoolFiles $c $mode)
      if ($modeFiles.Count -gt 0) {
        # 2026-12-15: 先只在本模式库里轮回（-OwnOnly），挑不出来才允许跨库借。
        if (Invoke-BwRecycleSwap $s $c $mode $sar $cur $tag -OwnOnly) {
          try { Start-BwBackfill 4 -Mode $mode -ForceDue } catch {}
          return $true
        }
      }
      # 本模式库一张都挑不出来（含"已看过"也不可用），才跨库借最久没换的一张。
      if (Invoke-BwRecycleSwap $s $c $mode $sar $cur $tag) {
        try { Start-BwBackfill 4 -Mode $mode -ForceDue } catch {}
        return $true
      }
    }
    # 2026-11-29 用户要求「四个模式虽然互通，但切到独立模式后先执行本模式的操作，
    # 实在没有图片可抓才切换图源，而不是立马执行切换」。
    # 原来到点换图时本地没有未看过的图就直接借别的库，桌面冒出万象/随拍的图，
    # 用户体感就是"被自动换源"。现在先按本模式抓一次（限 8 次请求、10 分钟内不重复抓），
    # 抓到新图就用；确实抓不到才走下面的借图兜底。必应模式仍按每日一换，不参与。
    $ownTag = ''
    $ownGot = 0
    # 2026-11-29: 这一段「先抓本源」整段限时 100 秒(硬截止, 网络请求自己按剩余时间收手),
    # 并且开始/结束各写一行日志 —— 以前这段时间一句日志都没有, 用户问「日志有记录吗」时
    # 看到的就是几分钟空白, 等于没记。
    $swapT0 = Get-Date
    # 2026-11-29 用户「到时间桌面的壁纸根本不会切换」：守护发现这一步超时/失败后，
    # 会带 BW_LOCAL_ONLY=1 再跑一次 —— 这次不联网，直接从本地库借/轮回，保证图一定换。
    if ($script:BwQuickBudget) {
      # 2026-12-25：到点通道不联网（见上），这一段现在只是留日志，说明为什么没抓新图。
      Log ('准时换图: 到点通道不联网（抓新图交给后台轮换/补货），直接从本地库挑(模式 ' + $mode + ' 不变)')
    } elseif (($env:BW_LOCAL_ONLY -eq '1') -or (Test-BwQuickOutOfTime 18)) {
      # 2026-12-22：本地兜底那趟本来就不许联网；正常那趟如果预算只剩不到 18 秒，也不再抓源，
      # 免得把调用方的 75 秒等成超时（到点换图的第一目标是「换掉」，不是「换新」）。
      Log ('准时换图: 本地兜底/预算不足(剩 ' + (Get-BwQuickLeftSec) + ' 秒)，不联网，直接从本地库挑(模式 ' + $mode + ' 不变)')
    } else {
      $global:BWHardDeadline = $swapT0.AddSeconds(20)
      Log ('准时换图: 开始 -> 模式 ' + $mode + '，本地实在一张都没有，才抓本源(硬截止 20 秒)')
      try {
        $ownTag = switch ($mode) { 'focus' {'聚焦'} 'commons' {'万象'} 'picsum' {'随拍'} 'wallhaven' {'精选'} default {''} }
        if ($ownTag) {
          $lt0 = $null
          try {
            if ($mode -eq 'focus') { $lt0 = Get-BwTime ([string](Get-BwFetchStats).last_try) }
            else {
              $rec0 = Get-BwSrcRec (Get-BwSrcRecs) $mode
              if ($rec0) { $lt0 = Get-BwTime ([string]$rec0.last_try) }
            }
          } catch {}
          if ($lt0 -and (((Get-Date) - $lt0).TotalMinutes -lt 1)) {
            Log ('准时换图: 本模式(' + $ownTag + ') 1 分钟内刚抓过(连点防抖), 这次不重复请求')
          } else {
            $got = @()
            # 2026-11-29 用户「所有模式都必须显示队列数字，不能显示都是空」: 原来一次只抓 1 张,
            # 抓回来当场换掉 -> 队列永远是 0。现在一次抓 2 张(150 秒预算够两张, 单张实测约 68 秒),
            # 换掉一张后队列还能剩 1 张, 下一轮再抓 2 张, 队列数字逐轮累积, 面板不再显示空。
            $fetchN = 1
            if ($mode -eq 'focus') { $got = @(Invoke-SpotlightFetch -count $fetchN -Quiet -ForceDue -MaxTries 2) }
            else { $got = @(Invoke-BwSrcFetch -key $mode -count $fetchN -Quiet -Force -MaxTries 2 -MaxSeconds 20) }
            $ownGot = @($got).Count
            Log ('准时换图: 先执行本模式(' + $ownTag + ')抓取 -> 新增 ' + $ownGot + ' 张')
            # 2026-11-29 用户「没图片就去找图片」: 本模式这一轮一张没抓到(随拍源常出无题名废片,
            # 全被命名闸门拒收) 时, 立刻改抓聚焦源补 2 张 —— 聚焦有中文标题、成功率高,
            # 补进聚焦库后到点换图可直接借, 队列才有真实数字。必应模式不参与(每日一换)。
            if (($ownGot -eq 0) -and ($mode -ne 'focus')) {
              try {
                $fb = @(Invoke-SpotlightFetch -count 1 -Quiet -ForceDue -MaxTries 2)
                Log ('准时换图: 本模式(' + $ownTag + ') 一张没抓到, 改抓聚焦源补货 -> 新增 ' + @($fb).Count + ' 张(换图可借)')
              } catch { Log ('准时换图: 改用聚焦源补货失败(不影响换图): ' + $_.Exception.Message) 'WARN' }
            }
          }
        }
      } catch { Log ('准时换图: 本模式抓取异常(不影响换图): ' + $_.Exception.Message) 'WARN' }
      $global:BWHardDeadline = $null
      $swapEl = [int]((Get-Date) - $swapT0).TotalSeconds
      $swapTail = ''
      if ($swapEl -ge 95) { $swapTail = '（已到硬截止，直接走借库 / 轮回复用）' }
      Log ('准时换图: 抓源阶段结束，用时 ' + $swapEl + ' 秒，本源新增 ' + $ownGot + ' 张' + $swapTail)
    }
    if ($ownTag) {
      $ownFiles = @(Get-BwRotPool)
      $usedNow = Get-BwUsedKeys $s
      $ownFresh = @($ownFiles | Where-Object { -not $usedNow.ContainsKey((Get-BwNameKey $_.Name)) } | Sort-Object { Get-Random })
      foreach ($f in @($ownFresh)) {
        if (Test-BwQuickOutOfTime 8) { break }
        try {
          $p = [string]$f.FullName
          if ((-not $p) -or ($p -ieq $cur) -or (-not (Test-Path -LiteralPath $p))) { continue }
          if ($script:BwQuickBudget) {
            if (-not (Test-BwImageOkFast $p)) { continue }
            $gd = Get-BwImageSizeCached $p
          } else {
            if (-not (Test-BwImageOk $p)) { continue }
            $gd = $null
            try { $gd = Get-BwImageSize $p } catch {}
          }
          if ($gd -and ([int]$gd.H -gt 0)) {
            $iar = [double]$gd.W / [double]$gd.H
            if (-not (Test-BwAspectFitMulti $iar $sar)) { continue }
          }
          if (Set-BwWall $p) {
            $s.last_wall = $p
            $s.shown = [int]$s.shown + 1
            $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Add-BwHist $s $f.Name
            Add-BwSrcRot $p
            if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
            Save-BwStateKeepFav $s
            Log ('准时换图(先抓本模式(' + $ownTag + ') -> 用上本源新图) -> ' + $f.Name)
            return $true
          }
        } catch {}
      }
    }
    # 2026-12-02 自保：整段已经跑了 45 秒就别再往下找（守护 175 秒硬超时，留足余量给本地兜底）。
    # 返回失败，守护会立刻用 BW_LOCAL_ONLY=1 再跑一次纯本地换图（实测 6 秒），图一定换得掉。
    if ($script:BwSwapT0) {
      $elQ = [int]((Get-Date) - $script:BwSwapT0).TotalSeconds
      # 2026-12-25：到点通道不联网以后，正常一轮只要 5~15 秒；30 秒还没换掉就说明某一段出问题了，
      # 直接走超时保护（别再等到 45 秒，把调用方的 75 秒墙留满余量）。
      $qLimit = 45
      if ($script:BwQuickBudget) { $qLimit = 30 }
      $qLow = ($script:BwQuickBudget -and ($null -ne $script:BwQuickDeadline) -and ((Get-BwQuickLeftSec) -le 8))
      if (($elQ -ge $qLimit) -or $qLow) {
        Log ('快速换图: 已用 ' + $elQ + ' 秒（剩 ' + (Get-BwQuickLeftSec) + ' 秒），不再继续找图（避免拖到调用方超时），先试超时保护') 'WARN'
        # 2026-12-22：以前这里直接 return $false，等于把「到点没换」丢给守护再等 45 秒兜底；
        # 现在先用最便宜的方式换掉，兜底只在真的一张可用图都没有时才发生。
        $emFiles = @()
        foreach ($poolE in $pools) { $emFiles += @($poolE.Files) }
        if (Invoke-BwQuickEmergencySet $s $emFiles $cur ('整轮已用 ' + $elQ + ' 秒')) {
          try { Start-BwBackfill 4 -Mode $mode -ForceDue } catch {}
          return $true
        }
        return $false
      }
    }
    # 2026-11-18 口径保留：绝不切 wallpaper_mode、不写 auto_switch —— 面板显示与第二天都按你选的模式走。
    # 2026-11-22 用户选「借图但不切模式」：本模式库看完时，从别的本地库借一张没看过的图先换上，
    # 只借"图"用，模式不动。必应模式维持原样（用户 11-18 明确它保持不动），不参与借图。
    # 2026-11-29 起这一条只在本模式**确实抓不到**新图之后才执行（见上面的先抓本源）。
    if ([bool]$c.bing_only) {
      $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      Save-BwStateKeepFav $s
      try { Start-BwBackfill 6 -Mode $mode } catch {}
      Log '必应模式: 今日必应图已在桌面, 保持不动（必应模式不参与自动换源）'
      return $true
    }
    # 2026-12-02 用户「逻辑混乱」：借图只许在本模式库里借，不再跨库串。
    $fbSrcs = @($mode)
    foreach ($fk in $fbSrcs) {
      $fbName = switch ($fk) { 'focus' {'聚焦'} 'bing' {'必应'} 'commons' {'万象'} 'picsum' {'随拍'} 'wallhaven' {'精选'} default {[string]$fk} }
      $fbFiles = @()
      try {
        if ($fk -eq 'bing') { $fbFiles = @(Get-ChildItem -LiteralPath ([string]$c.bing_save_dir) -Filter *.jpg -ErrorAction SilentlyContinue) }
        elseif ($fk -eq 'focus') { $fbFiles = @(Get-ChildItem -LiteralPath ([string]$c.spotlight_save_dir) -Filter *.jpg -ErrorAction SilentlyContinue) }
        else { $fbFiles = @(Get-BwSrcFiles (Get-BwSrcDir $c $fk)) }
      } catch { $fbFiles = @() }
      $freshF = @($fbFiles | Where-Object { -not $used.ContainsKey((Get-BwNameKey $_.Name)) } | Sort-Object { Get-Random })
      foreach ($f in $freshF) {
        if (Test-BwQuickOutOfTime 8) { break }
        try {
          $p = [string]$f.FullName
          if ((-not $p) -or ($p -ieq $cur) -or (-not (Test-Path -LiteralPath $p))) { continue }
          if ($script:BwQuickBudget) {
            if (-not (Test-BwImageOkFast $p)) { continue }
            $gd = Get-BwImageSizeCached $p
            if ((-not $gd) -and ([int]$script:BwQuickDecodes -lt 3) -and (-not (Test-BwQuickOutOfTime 6))) {
              $script:BwQuickDecodes = [int]$script:BwQuickDecodes + 1
              try { $gd = Get-BwImageSize $p } catch {}
            }
          } else {
            if (-not (Test-BwImageOk $p)) { continue }
            $gd = $null
            try { $gd = Get-BwImageSize $p } catch { Log ('读图片尺寸失败(跳过): ' + $p + ' ' + $_.Exception.Message) 'WARN' }
          }
          if ($gd -and ([int]$gd.H -gt 0)) {
            if (-not (Test-BwAspectFitMulti ([double]$gd.W / [double]$gd.H) $sar)) { continue }
          } elseif (-not $script:BwQuickBudget) { continue }
          if (Set-BwWall $p) {
            $s.last_wall = $p
            $s.shown = [int]$s.shown + 1
            $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Add-BwHist $s $f.Name
            Add-BwSrcRot $p
            if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
            Save-BwStateKeepFav $s
            Log ('准时换图(本模式库已看完 -> 临时借' + $fbName + '库一张, 模式保持 ' + $mode + ' 不变) -> ' + $f.Name)
            return $true
          }
        } catch {}
      }
    }
    # 2026-11-29 用户「到时间桌面的壁纸根本不会切换」：四个库**全部看过**、又没抓到新图时，
    # 老代码只把 last_swap 刷新一下就说"保持当前壁纸不动" —— 用户看到的界面就是到点一动不动。
    # 池子攒到 133 张、看过名单 400 条以后天天触发这个分支，实际几小时都不换。
    # 兜底：从所有库里挑一张**最久没在历史里出现过**的（历史里干脆没记录的排最前），
    # 照旧过一遍坏图 / 比例闸，换上去 —— 等于"看完一轮就从最早的重新轮"，而不是卡死。
    try {
      $c2 = Get-BwConfig
      # 2026-12-02：轮回也只在本模式库内，不再把四个库混在一起挑。
      $dirs2 = switch ($mode) {
        'focus'   { @([string]$c2.spotlight_save_dir) }
        'bing'    { @([string]$c2.bing_save_dir) }
        'commons' { @((Get-BwSrcDir $c2 'commons')) }
        'picsum'  { @((Get-BwSrcDir $c2 'picsum')) }
        'wallhaven' { @((Get-BwSrcDir $c2 'wallhaven')) }
        default   { @() }
      }
      $allF = @()
      foreach ($dd in $dirs2) {
        if (-not $dd) { continue }
        try { $allF += @(Get-ChildItem -LiteralPath $dd -Filter *.jpg -File -ErrorAction SilentlyContinue) } catch { Log ('扫图库目录失败(跳过): ' + $dd + ' ' + $_.Exception.Message) 'WARN' }
      }
      $hd = @(Get-BwHist $s)
      $pos = @{}
      for ($hi = 0; $hi -lt $hd.Count; $hi++) { if ($hd[$hi]) { $pos[[string]$hd[$hi]] = $hi } }
      # 2026-11-29 实测事故: 13:07 刚换上"阿尔卑斯山发夹弯", 13:20 轮回复用又挑了同一张 ——
      # 因为按**历史名单位置**排序, 而 Add-BwHist 只在首次出现时追加、之后不再挪位置,
      # 老图位置永远靠前, 「最久没换过」就变成了「最早被记录的那张」。
      # 改成按**上次换上时间**($s.hist_at) 排序: 从没换过的排最前, 其余按时间由远到近。
      $hat = $null
      try { $hat = Get-BwHistAt $s } catch { $hat = $null }
      # 排序键先算成一张表(文件名 -> 上次换上的时刻), 再按它排。
      # 不用内嵌 try/catch 的 Sort-Object 表达式: PowerShell 解析器认不了脚本块里的 try。
      $keyTime = @{}
      foreach ($f in $allF) {
        $t = [datetime]::MinValue
        $nm = Get-BwNameKey $f.Name
        if ($hat -and $nm -and $hat.ContainsKey([string]$nm)) {
          try { $t = [datetime]::ParseExact([string]$hat[[string]$nm], 'yyyy-MM-dd HH:mm:ss', $null) } catch { $t = [datetime]::MinValue }
        } elseif ($pos.ContainsKey($f.Name)) {
          $t = [datetime]::MinValue.AddSeconds($pos[$f.Name])
        }
        $keyTime[[string]$f.FullName] = $t
      }
      $ord = @($allF | Where-Object { $_.FullName -ine $cur } | Sort-Object -Property @{ Expression = { $keyTime[[string]$_.FullName] } })
      foreach ($f in $ord) {
        if (Test-BwQuickOutOfTime 8) { break }
        try {
          $p = [string]$f.FullName
          if ((-not $p) -or (-not (Test-Path -LiteralPath $p))) { continue }
          if ($script:BwQuickBudget) {
            if (-not (Test-BwImageOkFast $p)) { continue }
            $gd = Get-BwImageSizeCached $p
            if ((-not $gd) -and ([int]$script:BwQuickDecodes -lt 3) -and (-not (Test-BwQuickOutOfTime 6))) {
              $script:BwQuickDecodes = [int]$script:BwQuickDecodes + 1
              try { $gd = Get-BwImageSize $p } catch {}
            }
          } else {
            if (-not (Test-BwImageOk $p)) { continue }
            $gd = $null
            try { $gd = Get-BwImageSize $p } catch { Log ('读图片尺寸失败(跳过): ' + $p + ' ' + $_.Exception.Message) 'WARN' }
          }
          if ($gd -and ([int]$gd.H -gt 0)) {
            if (-not (Test-BwAspectFitMulti ([double]$gd.W / [double]$gd.H) $sar)) { continue }
          } elseif (-not $script:BwQuickBudget) { continue }
          if (Set-BwWall $p) {
            $s.last_wall = $p
            $s.shown = [int]$s.shown + 1
            $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Add-BwHist $s $f.Name
            Add-BwSrcRot $p
            if ($global:BWNoRepeat) { [void](Sync-BwQueue $s) }
            Save-BwStateKeepFav $s
            Log ('准时换图(四个库都看完了 -> 轮回复用最久没换过的一张, 模式 ' + $mode + ' 不变) -> ' + $f.Name)
            return $true
          }
        } catch {}
      }
    } catch { Log ('准时换图: 轮回复用异常: ' + $_.Exception.Message) 'WARN' }
    # 所有库都没有没看过的图了 —— 先用超时保护随便换一张（看过的也算），
    # 真的一张可用图都没有才退回"保持不动"。2026-12-22：原来这里直接「保持不动 + 刷新 last_swap」，
    # 守护读到 last_swap 变了就记「完成」，用户看到的是「到点一动不动」—— 到点换图绝不能这样收尾。
    $emAll = @()
    try { $emAll = @(Get-BwModePoolFiles (Get-BwConfig) $mode) } catch { $emAll = @() }
    foreach ($poolE2 in $pools) { $emAll += @($poolE2.Files) }
    if (Invoke-BwQuickEmergencySet $s $emAll $cur '所有库都看过了') {
      try { Start-BwBackfill 8 -Mode $mode -ForceDue } catch {}
      return $true
    }
    # 2026-11-22 图荒根治: 兜底补货必须 -ForceDue 穿透低频闸门 ——
    # 否则连续 3 轮"新增0"进 pool_end 后, 后台补货被 next_try(次日08:00) 拦住,
    # 期间一张都不抓, 桌面就一直停在旧图, 用户体感"不换图了"。
    # 实测聚焦源多区域接口随时能出全新 4K 图(一轮 6 张全成功), 省流量闸门不该把"没图换"钉死。
    $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Save-BwStateKeepFav $s
    try { Start-BwBackfill 8 -Mode $mode -ForceDue } catch {}
    Log ('本模式(' + $mode + ')库 + 其它库都已全部看过: 保持当前壁纸不动, 已转后台补货(穿透低频闸门立即抓新图)') 'WARN'
    return $true
  } catch {
    Log ('准时换图异常: ' + $_.Exception.Message) 'WARN'
    return $false
  }
}

function Invoke-BwCycle {
  # 2026-10-12 (审查 P1): 跨实例锁。计划任务(开机+周期)与菜单/守护并发进来时,
  # 两个进程按同一份 last_swap 各自判定"到点了"、各换一张 -> 连跳两张、
  # history 重复记账、两份进程快照互相整份覆盖。锁 15 分钟自动过期,
  # 进程崩了不会把轮换永久卡死(照 backfill.lock 的做法)。试运行不碰锁(守 H-8 零副作用)。
  $cycLock = Join-Path $global:BWRoot 'cycle.lock'
  $lkVal = ''
  if (-not $global:BWDry) {
    if (Test-Path -LiteralPath $cycLock) {
      $lkAge = 999.0
      $lkPid = 0
      try {
        $lkRaw = [System.IO.File]::ReadAllText($cycLock).Trim()
        $lkAge = ((Get-Date) - (Get-Item -LiteralPath $cycLock).LastWriteTime).TotalMinutes
        if ($lkRaw -match '^(\d+)\|') { $lkPid = [int]$Matches[1] }
      } catch {}
      $lkAlive = $false
      if ($lkPid -gt 0) {
        try { $lkAlive = [bool](Get-Process -Id $lkPid -ErrorAction Stop) } catch {}
      }
      # 2026-12-23: 锁里记 PID。上次轮换进程崩了/被杀时立刻判陈旧锁放行,
      # 不再让它白占 15 分钟(今早 08:46 的死锁把 08:48、08:53 两次开机补换全挡了)。
      # 老格式锁(只有时间戳、没有 PID)仍按 15 分钟兜底, 保证并发语义不破。
      if ($lkAlive -or ($lkPid -le 0 -and $lkAge -lt 15)) {
        Log ('轮换: 已有一次轮换在进行(锁龄 ' + [int]$lkAge + ' 分钟), 本次跳过'); return
      }
      Log ('轮换: 上次轮换进程已退出(锁龄 ' + [int]$lkAge + ' 分钟), 接管陈旧锁')
    }
    $lkVal = ([string]$PID + '|' + (Get-Date -Format 'o'))
    try { [System.IO.File]::WriteAllText($cycLock, $lkVal, (New-Object System.Text.UTF8Encoding($false))) } catch {}
  }
  # 每天顺带看一次有没有新版脚本: 只换脚本、不需要管理员权限。
  # 整段包在 try 里 —— 升级出任何问题都不许影响换壁纸。
  try {
    $dueUpd = $true
    if (Test-Path -LiteralPath $global:BWUpdateFile) {
      $cached = Get-Content -LiteralPath $global:BWUpdateFile -Raw -Encoding UTF8 | ConvertFrom-Json
      $dueUpd = (((Get-Date) - ([datetime]::FromFileTime([int64]$cached.checked_ft))).TotalHours -ge 20)
    }
    if ($dueUpd) { [void](Invoke-BwScriptUpdate -Quiet) }
  } catch { Log ('升级检查异常(不影响换壁纸): ' + $_.Exception.Message) }

  try {
    $c = Get-BwConfig
    $null = Ensure-BwDirs
    # 每次巡检顺带认一遍: 库里哪些图不是本程序下载的。只打记号, 不动文件。
    [void](Update-BwStrangers)
    $s = Get-BwState
    $now = Get-Date
    $today = $now.ToString('yyyy-MM-dd')
    # 2026-11-16 用户「第二天又自动切换到聚焦；命令里手动切换的按用户来」：
    # auto_switch 是**程序自动**换源时留的标记，跨天就回原模式；
    # 用户手动切模式会把标记清空（见 Invoke-BwPanelSet），所以手动选的不会被拽回去。
    try {
      $asw = $null
      if ($c.PSObject.Properties['auto_switch']) { $asw = $c.auto_switch }
      if ($asw -and ([string]$asw.by -eq 'auto') -and ([string]$asw.from) -and ([string]$asw.date -ne $today)) {
        $fromK = [string]$asw.from
        if (@('focus','bing','commons','picsum','wallhaven') -contains $fromK) {
          $rc = Get-Content $global:CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
          $rc | Add-Member -NotePropertyName wallpaper_mode -NotePropertyValue $fromK -Force
          $rc | Add-Member -NotePropertyName bing_only -NotePropertyValue ([bool]($fromK -eq 'bing')) -Force
          $rc | Add-Member -NotePropertyName auto_switch -NotePropertyValue $null -Force
          Save-BwConfig $rc
          Log ('新的一天: 昨天是自动借用的' + [string]$asw.to + '库, 今天回到 ' + $fromK + ' 模式')
          $c = Get-BwConfig
        }
      }
    } catch { Log ('跨天回原模式失败(不影响换图): ' + $_.Exception.Message) 'WARN' }
    # 换图间隔走护栏: 就算 config.json 被手改成离谱的值(比如一亿分钟),
    # 这里也只会拿到 1440, AddMinutes 不会溢出, 后台不会崩。
    $gap = Get-BwCycleMinutes $c

    $boot = ''
    try { $boot = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss') } catch {}
    $rebooted = [bool]($boot -and $s.last_boot -and ($s.last_boot -ne $boot))
    if ($boot) { $s.last_boot = $boot }
    # 2026-10-17: 开机/重启后, Windows 常把“壁纸填充方式”重置回居中 —— 这里按配置校对一遍,
    # 避免开机第一张壁纸显示成居中。只在确实被改掉时才重设(不白重绘)。试运行不碰。
    if (-not $global:BWDry) {
      if (-not (Test-BwStyleOk)) {
        try {
          [void](Apply-BwWallStyle)
          Log ('开机校对填充方式: 已被系统重置, 已恢复为 ' + (Get-BwWallStyle).Label)
        } catch { Log ('开机校对填充方式失败: ' + $_.Exception.Message) 'WARN' }
      }
    }
    $last = Get-BwTime $s.last_swap
    $due = $true
    if ($last) { $due = ((($now - $last).TotalMinutes) -ge $gap) }
    # 2026-11-16 用户要求: 电脑不是 24 小时开着, 休眠 / 息屏 / 人离开的时段就是"非工作时间",
    # 这时**不许换图**(换了也看不见, 还白耗库存)。$due 不清零, 人一回来第一轮就立刻补换一张。
    $userAway = $false
    $idleMin = 0
    if ($due) {
      $idleMin = Test-BwUserIdleMinutes
      $skipIdle = 10
      try { $skipIdle = Limit-BwNum $c.idle_skip_minutes 'idle_skip_minutes' } catch { $skipIdle = 10 }
      if (($skipIdle -gt 0) -and ($idleMin -ge $skipIdle)) {
        $userAway = $true
        $due = $false
        Log ('到点但不换图: 你已 ' + $idleMin + ' 分钟没动电脑(休眠/息屏/离开), 回来第一轮再换(不消耗库存)')
      }
    }

    # 2026-12-15: 到点但**全屏程序在前台 / 笔记本用电池**时也不换 —— 与"人不在"同一条口径:
    # 换了看不见、白耗库存; $due 不落盘、last_swap 不动, 退出全屏 / 插回电源第一轮立刻补换。
    # 原因写进 pause.json, 心跳与面板都读它(用户不用翻日志猜"为什么今天没换")。
    $paused = $userAway
    $pauseWhy = ''
    if ($due) {
      $pauseWhy = Get-BwPauseReason $c
      if ($pauseWhy) { $due = $false; $paused = $true }
    }
    Set-BwPauseState $pauseWhy

    # ---- 补漏: 错过日子的必应壁纸 (只下载, 不切壁纸) ----
    Invoke-BwBackfill $s

    # ---- 规则 1: 每天第一次 -> 必应当日壁纸 ----
    # 拿不到元数据就不记账, 让下面的规则照常走, 15 分钟后自然再试一次 ——
    # 不会把整条节奏卡死在这一步, 也不会漏下载。
    # 独立模式(commons/picsum)不走这一条: 每天头一张必须是本模式库里的图,
    # 否则"独立循环"每天都会被一张必应图打断(用户要求每个源自己轮自己的)。
    # 补漏 Invoke-BwBackfill 照旧跑 —— 它只下载入库, 不切桌面。
    $cycMode = Get-BwMode
    if (($cycMode -ne 'commons') -and ($cycMode -ne 'picsum') -and ($cycMode -ne 'wallhaven') -and ($s.last_bing_date -ne $today) -and (-not $paused)) {
      $meta = $null
      # 2026-12-23 用户「每天开机第一次」「没切换下次开机必须接换」:
      # 开机头两三分钟网络常常还没起来, 原来 4 次 x 10 秒(40 秒)太短,
      # 一失败就贴回昨天的图。改成 8 次 x 15 秒(约 2 分钟), 仍拿不到就不记账,
      # 后台退避重试 + 下次开机第一件事继续补换, 绝不把昨天误记成今天。
      for ($i = 1; $i -le 8; $i++) {
        $meta = Get-BwMeta 0
        if ($meta) { break }
        Log ("必应: 网络未就绪, 第${i}次等待..."); Start-Sleep -Seconds 15
      }
      $bday = ''
      if ($meta) { $bday = Get-BwDisplayDate $meta }
      # 不再要求"接口日期 == 今天": 必应下午 16:00 才发新图, 卡这个闸门会整天不切也不下载。
      # 现在只要拿到"官方当前这张"就入库并切换, 一张不漏。
      if ($meta) {
        $name = Get-BwName $meta
        $path = Get-BwTargetPath $bday $name
        $dir = Split-Path $path -Parent
        [void](New-BwDir $dir)
        if ($global:BWDry) {
          Log ('试运行: 本应换必应当日壁纸 -> ' + $name + ' (库中已存在=' + (Test-Path -LiteralPath $path) + ')')
        } else {
          if (-not (Test-Path -LiteralPath $path)) {
            $m = @{ date=$bday; title=$meta.title; copyright=($meta.copyright -replace '\s*[(（]©.*$',''); source_type='必应'; source_url=('https://cn.bing.com' + $meta.urlbase); source_link='https://www.bing.com' }
            if (-not (Save-BwFile (Get-BwCandidates $meta ($c.resolution_mode)) $path $m -OfficialDaily)) { $path = $null }
          }
          if (-not $path) {
            # 这里必须直接 return 且不记账。以前下载失败也照样把 last_bing_date 写成今天,
            # 而 15 分钟后要不要重试恰恰是看这个字段 —— 当天就再也不会重试了,
            # 上面那句"15 分钟后再试"的日志其实是假的。
            # 2026-11-16: 分清"网络没下到"和"下到了但不合闸(比例/画质)"。
            # 以前一律报「下载失败」, 用户(issue #1)那台 16:10 屏就是被比例闸整批判死,
            # 日志却写"下载失败", 排查方向直接被带偏到网络上。
            $dlSt = [string]$global:BWLastDlStatus
            if (($dlSt -eq 'aspect') -or ($dlSt -eq 'toosmall') -or ($dlSt -eq 'toobig') -or ($dlSt -eq 'blur')) {
              Log ('必应当日壁纸没通过画质/比例闸(' + $dlSt + '), 15 分钟后重试')
            } else {
              Log '必应当日壁纸下载失败, 15 分钟后再试'
            }
            # 2026-10-09 (审查 H-11): 这里以前是全份覆盖写。$s 是 40 多行前读的快照,
            # 中间还跑过 Invoke-BwBackfill(可能几分钟), 用户这期间按 [F] 收藏的图
            # 会被无声抹掉。同函数下面的规则 2/3 早就是 KeepFav, 这一条漏改。
            Save-BwStateKeepFav $s
            return
          }
          $ok = Set-BwWall $path
          $s.last_wall = $path
          # 【2026-10-10 修】必应当日图也要记进"看过"时间表(hist_at)。
          # 别处都记了(手动切必应见上面巡检那一段、轮换取图见 Add-BwSrcRot/Add-BwHist),
          # 只有这一处漏 —— 后果: hist_at 里永远没有必应图, Get-BwSeenDays 一律返回 -1。
          # 一旦"聚焦轮完就轮必应"(见 Get-BwFreshQueue), 它们会被当成"很老"全排到队首,
          # 今天早上刚当每日一图换过的那张, 约 21 次换图(约 10 小时)后就会原样再出现一次。
          Add-BwHist $s $name
          Log ('今日首次 -> 必应当日壁纸 ' + $name + ' (ok=' + $ok + ')')
        }
        $s.last_bing_date = $today
        # 用"此刻"而不是进入本轮的时刻: 下载当天必应图可能花几分钟,
        # 时间戳要是记成开始时间, 下一次轮换就会提前触发。
        $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Save-BwStateKeepFav $s
        return
      }
      Log '必应元数据取不到, 今天不记账; 后台退避重试, 下次开机第一件事补换当日图'
      # 故意不 return: 继续往下走, 免得整条节奏卡在这里
    }

    # ---- 必应模式: 只换必应、每天一张 (2026-10-20 用户要求) ----
    # 规则 1 已经负责"每天第一次换成必应当日图"; 这里只额外处理"重启后把当天那张贴回去",
    # 然后直接收工 —— 不做半小时轮换、不抓聚焦。
    if ((Get-BwMode) -eq 'bing') {
      if ($rebooted) {
        $bwp = ''
        try {
          $bmeta = Get-BwMeta 0
          if ($bmeta) {
            $bdt = Get-BwDisplayDate $bmeta
            $bpp = Get-BwTargetPath $bdt (Get-BwName $bmeta)
            if (Test-Path -LiteralPath $bpp) { $bwp = $bpp }
          }
        } catch {}
        if (-not $bwp -and $s.last_wall -and (Test-Path -LiteralPath $s.last_wall)) { $bwp = $s.last_wall }
        if ($bwp) {
          if ($global:BWDry) {
            Log ('试运行: 必应模式重启后本应贴回 ' + (Split-Path $bwp -Leaf))
          } else {
            [void](Set-BwWall $bwp)
            $s.last_wall = $bwp
            Log ('必应模式: 重启后贴回 ' + (Split-Path $bwp -Leaf))
          }
        } else {
          Log '必应模式: 重启后没找到当日必应图, 等下一轮再试'
        }
      }
      Save-BwStateKeepFav $s
      return
    }

    # ---- 规则 2: 重启电脑 -> 立刻换一张聚焦 ----
    # 写回一律走 KeepFav: 换图要花几分钟(下载/补货), 这期间用户很可能正在菜单里
    # 收藏、挑图。整份覆盖会把人家刚做的事无声吞掉 —— 规则 1 早就这么写了,
    # 这两条却还在用 Save-BwState, 属于漏改。
    if ($rebooted) {
      Invoke-BwSwap $s (Get-Date) '重启电脑进入桌面' | Out-Null
      Save-BwStateKeepFav $s
      return
    }

    # ---- 规则 3: 半小时到点 -> 换一张聚焦 ----
    if ($due) {
      Invoke-BwSwap $s (Get-Date) '半小时到点' | Out-Null
      Save-BwStateKeepFav $s
      return
    }

    # 未到点: 静默, 只把开机时间存下来
    Save-BwStateKeepFav $s
  } catch { Log ('轮换异常: ' + $_.Exception.Message) }
  finally {
    # 2026-10-12: 释放轮换锁 —— 只删自己写的那一份(内容对得上才删),
    # 免得锁被判定过期后由新持有者接管、旧持有者反而把人家的锁删了。
    if (-not $global:BWDry -and $lkVal) {
      try {
        if ((Test-Path -LiteralPath $cycLock) -and ((Get-Content -LiteralPath $cycLock -Raw -ErrorAction SilentlyContinue) -eq $lkVal)) {
          [System.IO.File]::Delete($cycLock)
        }
      } catch {}
    }
    # 每轮都留一行心跳 —— 正常结束、异常、以及三条规则里提前 return 的路径
    # 都会走到 finally, 所以日志里"有没有这行"本身就能判断它是否还活着。
    Write-BwHeartbeat
  }
}
# ==================== 网页控制台接口 (V2.4.0) ====================
# 为什么面板 HTML 内嵌在本文件里:
#   升级只替换 core.ps1 / menu.ps1 两个文件 —— 老客户端的升级循环里**写死了这两个名字**,
#   多放一个 panel.html 老用户永远收不到。所以 HTML 跟着脚本走, 由 launcher 释放成
#   数据目录里的 panel.html, 再交给浏览器。
# 为什么用"请求文件 / 结果文件"而不是命令行参数 / stdout:
#   PS 5.1 传中文参数、抓 stdout 都踩过编码坑(ANSI 乱码、BOM 混入)。写文件 + 明确 UTF-8 最省事。
# 为什么不在本文件里开端口:
#   本文件会被计划任务、菜单、面板同时调用, 每次都是独立进程, 活不长。端口、令牌、浏览器
#   都归 launcher.py 管; 这里只负责"读一个请求 → 干活 → 写一个结果"。

# >>> PANEL_HTML_BEGIN（本段由 tools/embed_panel.py 从 panel.html 生成，勿手改）
$global:BwPanelHtml = @'
<!DOCTYPE html>
<!--
  桌面壁纸 · 控制台
  作者: 海风（kele551）   https://github.com/kele551/ms-wallpaper-assistant
  说明: 由 menu.ps1 起本地服务后打开; 只与本机 127.0.0.1 通信, 不联网、不引外部资源。
        页面里的 {{BWPANEL_TOKEN}} 由脚本在返回时替换成一次性令牌。
  2026-10-24 UI 整改: 分「当前 / 图库 / 设置」三块(单页切换, 不路由);
        图库走新接口 ?panel=gallery 与 ?panel=thumb(只读、只回数据目录里的图片、支持 304)。
        倒计时环纯前端计时 —— 页面**不再轮询**本机服务(它是单线程手写 TcpListener)。
-->
<html lang="zh-CN" data-theme="dark">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="theme-color" content="#171a20">
<title>桌面壁纸 · 控制台</title>
<style>
  :root{
    --font:"Manrope","Geist","Microsoft YaHei UI","Microsoft YaHei","PingFang SC",system-ui,sans-serif;
    --mono:"Cascadia Mono",Consolas,"Courier New",monospace;
    /* 2026-11-06 工业风署名条用的 DIN 系字体：Windows 10+ 自带 Bahnschrift（DIN 1451 血统），
       没有就退到 DIN Alternate / Segoe UI。只做排版性格近似，不嵌字体文件。 */
    --din:"Bahnschrift","DIN Alternate","Segoe UI",system-ui,sans-serif;
    /* 暗色(默认) = 石墨灰 */
    /* 2026-11-07 精修：三级灰拉开层次（底 / 卡 / 浮层）——原来卡片和背景明度差太小，看着糊在一起。 */
    --bg:#171a20; --bg-1:#1c2027; --card:#20252d; --card-2:#262d37;
    --line:#303844; --line-2:#3e4856;
    --txt:#e7ebf1; --txt-2:#a3aebe; --txt-3:#8b95a3;
    --ok:#3ecf8e; --warn:#f0b429; --danger:#ff6b70; --info:#4f8cff;
    --accent:#35d07f; --accent-ink:#062016;
    --fs-title:20px; --fs-h:14px; --fs-body:13px; --fs-meta:12px; --fs-micro:11px;
    --r-card:10px; --r-btn:8px; --r-pill:999px;
    --shadow-1:0 1px 0 rgba(0,0,0,.18); --shadow-2:0 14px 40px rgba(0,0,0,.45);
    /* 2026-11-07 精修：间距阶梯统一成 4/8/12/16/24/32（原来是 4/8/12/16/20/24，页面顶部和卡片节奏对不齐）。 */
    --sp-1:4px; --sp-2:8px; --sp-3:12px; --sp-4:16px; --sp-5:24px; --sp-6:32px;
    --knob:#fff; --on-art:#fff; --on-art-2:rgba(255,255,255,.78);
    --scrim:rgba(6,9,14,.66); --scrim-2:rgba(6,9,14,.12);
    --accent-soft:rgba(53,208,127,.14);
    --accent-line:rgba(53,208,127,.45);
    --ok-soft:rgba(62,207,142,.16); --warn-soft:rgba(240,180,41,.16); --danger-soft:rgba(255,107,112,.16);
    /* 浏览器原生那部分（滚动条/表单控件/日期弹层）跟着主题走，
       否则暗色面板配一条亮色滚动条。2026-10-24 四款一起补。 */
    color-scheme:dark;
  }
  [data-theme="light"]{
    --bg:#f3f5f9; --bg-1:#e9edf4; --card:#ffffff; --card-2:#f7f9fc;
    --line:#e2e7ef; --line-2:#d3dae5;
    --txt:#17202b; --txt-2:#5b6675; --txt-3:#8a96a5;
    --ok:#12a150; --warn:#a86f00; --danger:#d13438; --info:#1a5fd0;
    --accent:#0f9d58; --accent-ink:#fff;
    --shadow-1:0 1px 0 rgba(16,30,54,.04); --shadow-2:0 18px 40px rgba(20,34,60,.14);
    --scrim:rgba(4,10,18,.58); --scrim-2:rgba(4,10,18,.06);
    --accent-soft:rgba(15,157,88,.12);
    --accent-line:rgba(15,157,88,.42);
    --ok-soft:rgba(18,161,80,.12); --warn-soft:rgba(168,111,0,.12); --danger-soft:rgba(209,52,56,.12);
    color-scheme:light;
  }
  *{box-sizing:border-box}
  html,body{height:100%}
  body{margin:0;background:var(--bg);color:var(--txt);font:var(--fs-body)/1.5 var(--font);-webkit-font-smoothing:antialiased}
  h1,h2,h3,p{margin:0}
  button,select,input{font:inherit;color:inherit}
  button{cursor:pointer;background:none;border:0}
  :focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:6px}
  html{scrollbar-color:var(--line-2) transparent;scrollbar-width:auto}
  @supports not (scrollbar-color: auto){
    ::-webkit-scrollbar{width:10px;height:10px}
    ::-webkit-scrollbar-thumb{background:var(--line-2);border-radius:8px;border:2px solid var(--bg)}
    ::-webkit-scrollbar-track{background:transparent}
  }

  .wrap{max-width:1160px;margin:0 auto;padding:var(--sp-5) var(--sp-5) var(--sp-6);
        display:flex;flex-direction:column;gap:var(--sp-4)}

  /* 顶栏 */
  .top{display:flex;align-items:center;justify-content:space-between;gap:var(--sp-4);flex-wrap:wrap}
  .brand{display:flex;align-items:center;gap:var(--sp-3);min-width:0}
  .logo{width:36px;height:36px;border-radius:10px;background:var(--accent);color:var(--accent-ink);
        display:grid;place-items:center;font-weight:700;font-size:15px;flex:none}
  .brand h1{font-size:var(--fs-title);font-weight:650;letter-spacing:.2px}
  .brand p{color:var(--txt-3);font-size:var(--fs-meta);margin-top:2px}
  .top-r{display:flex;align-items:center;gap:var(--sp-2)}
  /* 分段控件(当前 / 图库 / 设置) */
/* ===WX-CSS-BEGIN=== */
/* 顶栏天气：图标 + 温度 + 天气词 + 城市，一行四个，不占正文空间、不带按钮。
   数据 Open-Meteo 免 key，地区按本机直连查到的真实网络位置（不走代理）；体感/湿度/风/空气/三日放在悬停提示里。
   拉不到就整条隐藏，不影响页面其它功能。 */
.wx-top{display:inline-flex;align-items:center;gap:6px;height:28px;flex:none;
  font-size:12px;color:var(--txt-2);white-space:nowrap;font-variant-numeric:tabular-nums}
.wx-top[hidden]{display:none}
.wx-top .wx-ico{width:18px;height:18px;display:inline-flex;align-items:center;flex:none;color:var(--txt-2)}
.wx-top .wx-ico svg{width:18px;height:18px;display:block}
.wx-top b{font-weight:600;color:var(--txt)}
.wx-top b::after{content:"°";color:var(--txt-3);font-weight:400;margin-left:1px}
.wx-top #wxCity{color:var(--txt-3)}
/* ===WX-CSS-END=== */





  .segbar{display:flex;align-items:center;gap:var(--sp-3);flex-wrap:wrap}
  .seg{display:inline-flex;gap:2px;padding:3px;border:1px solid var(--line);border-radius:var(--r-pill);background:var(--card)}
  .seg-btn{height:28px;padding:0 var(--sp-4);border-radius:var(--r-pill);border:0;background:none;
           color:var(--txt-2);font-size:var(--fs-meta);transition:color 300ms cubic-bezier(0.22,1,0.36,1),background-color 300ms cubic-bezier(0.22,1,0.36,1)}
  .seg-btn:hover{color:var(--txt)}
  .seg-btn.on{background:var(--card-2);color:var(--txt);font-weight:600}
  .seg-info{margin-left:auto;color:var(--txt-3);font-size:var(--fs-micro);font-family:var(--mono)}
  .screen{display:none}
  .screen.on{display:block;animation:fade .15s ease}
  @keyframes fade{from{opacity:0;transform:translateY(3px)}to{opacity:1;transform:none}}

  /* 通用组件 */
  .card{background:var(--card);border:1px solid var(--line);border-radius:var(--r-card);padding:var(--sp-4);
        box-shadow:var(--shadow-1)}
  .card.pad0{padding:0;overflow:hidden}
  .card-h{display:flex;align-items:center;gap:var(--sp-2);margin-bottom:var(--sp-3);flex-wrap:wrap}
  .card-h h2{font-size:var(--fs-h);font-weight:600}
  .card-h .right{margin-left:auto;display:flex;align-items:center;gap:var(--sp-2);flex-wrap:wrap}
  .muted{color:var(--txt-3)}
  /* 2026-11-06 用户「所有图片的出处都集中在主页上反映」: 一行一条, 低对比小字,
     默认收起、展开才按需加载, 不抢当前壁纸那张卡的画面。 */
  /* 2026-11-06 用户「还是按照原来的布局」：它是一张备查清单，不是主界面 ——
     就用普通卡片的 .card / .card-h 外壳，标题在左、右侧一个「展开 ›」小按钮，
     收起时只占一行。不另做遥测条、不塞进两栏。 */
  .mono{font-family:var(--mono);font-size:var(--fs-meta)}
  /* 2026-11-06 用户「这个位置安排照片的曝光参数，GPS」+「照片的好多信息没有展示」：
     署名行下面再加两行 —— 第二行放曝光与拍摄地点，第三块放原图信息（页面原文+译文）。 */
  /* 2026-11-06 用户「有工业风、品牌相机的字体加持」，参考 GitHub：
  /* 2026-11-06 用户「还是按照没有改之前的样子排版」：署名行回到最初那两行 ——
     第一行「摄影 / 摄于 / 机型 / 许可 / 来源」，第二行「参数 / 位置」，
     标签低对比、值等宽数字、项间 1px 细线，不做分舱格子，也不加外壳边框。
     机型保留用户选定的粗 grotesque 字体（Helvetica/Arial），大小写按品牌官方写法。 */
  .crd1,.crd2{display:flex;flex-wrap:wrap;align-items:baseline;row-gap:2px}
  .crd2{margin-top:5px}
  .ci{display:inline-flex;align-items:baseline;white-space:nowrap}
  .cs{align-self:center;width:1px;height:9px;margin:0 11px;background:currentColor;opacity:.22;flex:none}
  .cl{color:var(--txt-3);margin-right:7px;font-size:.94em;letter-spacing:.06em}
  .cv{color:var(--txt-2);font-variant-numeric:tabular-nums}
  .cv.tec{font-family:var(--mono);font-size:.93em;letter-spacing:.01em}
  /* 坐标：DIN 读数 + 虚线可点，点一下复制（不跳外网地图）。 */
  .cv.coordm{font-family:var(--din);font-weight:600;font-size:.98em;letter-spacing:.04em;
    color:var(--txt);cursor:pointer;border-bottom:1px dotted var(--line-2);padding-bottom:1px}
  .cv.coordm:hover{color:var(--txt);border-color:var(--txt-2)}
  .crd1 .camfg,.crd2 .camfg{color:var(--txt-2);font-weight:700;letter-spacing:0;
    font-family:"Helvetica Neue",Helvetica,Arial,"Segoe UI",sans-serif}
  .crd1 a{color:inherit;text-decoration:none;border-bottom:1px solid currentColor;padding-bottom:1px;opacity:.9}
  .crd1 a:hover{opacity:1}
  /* 2026-11-07 用户「凡是年度最佳照片要注明，以来源出处的标识体现」：
     获奖标识紧跟在「来源」这一行里，细边框小徽章，不加色块、不另起一行，
     与 1px 细线的工业仪表排版保持同一套语言。只在图片自己的分类确有获奖记录时出现。 */
  .cv.honor{color:var(--txt);font-size:.88em;font-weight:600;letter-spacing:.05em;
    border:1px solid var(--line-2);border-radius:2px;padding:1px 6px;opacity:.86;white-space:nowrap}
  .imeta{margin:2px 16px 14px;padding:10px 12px;border:1px solid var(--line);border-radius:10px;background:var(--card-2)}
  .imeta-h{display:flex;align-items:baseline;gap:8px;margin:0 0 7px}
  .imeta-h b{font-size:var(--fs-micro);font-weight:600;letter-spacing:.02em;color:var(--txt-2)}
  .imeta-list{display:block;margin:0;font-size:var(--fs-micro);line-height:1.7}
  .imeta-list dt{color:var(--txt-3)}
  .imeta-list dd{margin:0;color:var(--txt-2);overflow-wrap:anywhere}
  .xs{font-size:var(--fs-micro)}
  .t-lg{font-size:16px;font-weight:600}

  /* 2026-10-25（用户截图：控制台整页都是「—」）：连不上本机服务时，唯一的提示是顶栏
     那颗小胶囊，一滚动就没影了，剩下满屏"读不到值"看着像程序坏了。真实原因是控制台
     每从快捷图标打开一次就换一个随机端口、服务闲置约 30 分钟自动退出 —— 旧标签页永远
     连不回去。所以在内容区顶部（三个视图都看得见）钉一条说明，把话说清楚。 */
  .offnote{display:flex;flex-direction:column;gap:var(--sp-2);align-items:flex-start;
           background:var(--danger-soft);border:1px solid var(--danger);border-radius:var(--r-card);
           padding:var(--sp-4);margin-bottom:var(--sp-4)}
  .offnote[hidden]{display:none}
  .offnote b{font-size:var(--fs-h);color:var(--txt)}
  .offnote span{font-size:var(--fs-body);color:var(--txt-2);line-height:1.7}

  .pill{display:inline-flex;align-items:center;gap:6px;height:24px;padding:0 var(--sp-3);border-radius:var(--r-pill);
        border:1px solid var(--line);font-size:var(--fs-micro);color:var(--txt-2);white-space:nowrap;background:var(--card-2)}
  .pill i{width:6px;height:6px;border-radius:50%;background:var(--txt-3);flex:none}
  .pill.ok i{background:var(--ok)}
  .pill.warn i{background:var(--warn);box-shadow:0 0 0 3px var(--warn-soft)}
  .pill.bad i{background:var(--danger);box-shadow:0 0 0 3px var(--danger-soft)}

  .btn{height:30px;padding:0 var(--sp-3);border-radius:var(--r-btn);border:1px solid var(--line);
       background:var(--card-2);color:var(--txt);font-size:var(--fs-meta);display:inline-flex;align-items:center;gap:6px;
       transition:border-color 300ms cubic-bezier(0.22,1,0.36,1),background-color 300ms cubic-bezier(0.22,1,0.36,1),color 300ms cubic-bezier(0.22,1,0.36,1);white-space:nowrap}
  .btn:hover{border-color:var(--line-2);background:var(--card)}
  .btn:disabled{opacity:.45;cursor:not-allowed}
  .btn.primary{background:var(--accent);border-color:transparent;color:var(--accent-ink);font-weight:600}
  .btn.primary:hover{filter:brightness(1.07);background:var(--accent)}
  .btn.ghost{background:transparent;border-color:transparent;color:var(--txt-2)}
  .btn.ghost:hover{color:var(--txt);background:var(--card-2)}
  .btn.danger{color:var(--danger);border-color:var(--danger)}
  .btn.danger:hover{background:var(--danger-soft)}
  .btn.sm{height:24px;padding:0 var(--sp-2);font-size:var(--fs-micro)}
  .btn.icon{width:30px;padding:0;justify-content:center}
  .btn.primary kbd{border-color:var(--accent-ink);color:var(--accent-ink);opacity:.7;background:transparent}
  .btn svg{width:16px;height:16px;stroke:currentColor;fill:none;stroke-width:1.7;stroke-linecap:round;stroke-linejoin:round}
  .btn.on{border-color:var(--accent-line);color:var(--accent);background:var(--accent-soft)}

  kbd{font:500 10px/1 var(--mono);color:var(--txt-3);border:1px solid var(--line-2);border-radius:5px;
      padding:3px 5px;background:var(--card)}

  .chip{height:26px;padding:0 var(--sp-3);border-radius:var(--r-pill);border:1px solid var(--line);
        background:transparent;color:var(--txt-2);font-size:var(--fs-meta);display:inline-flex;align-items:center;gap:6px;
        transition:background-color 300ms cubic-bezier(0.22,1,0.36,1),border-color 300ms cubic-bezier(0.22,1,0.36,1),color 300ms cubic-bezier(0.22,1,0.36,1);white-space:nowrap;cursor:pointer}
  .chip:hover{color:var(--txt);border-color:var(--line-2)}
  .chip.on{background:var(--card-2);border-color:var(--line-2);color:var(--txt);font-weight:600}
  .chip.add{border-style:dashed;color:var(--txt-3)}
  .chiprow{display:flex;gap:6px;flex-wrap:wrap}

  .sw{width:36px;height:20px;border-radius:var(--r-pill);background:var(--line-2);position:relative;
      flex:none;transition:background-color 300ms cubic-bezier(0.22,1,0.36,1);border:0}
  .sw::after{content:"";position:absolute;top:2px;left:2px;width:16px;height:16px;border-radius:50%;
             background:var(--knob);transition:transform 300ms cubic-bezier(0.22,1,0.36,1);box-shadow:0 1px 2px rgba(0,0,0,.35)}
  .sw.on{background:var(--accent)}
  .sw.on::after{transform:translateX(16px)}

  /* 句子式设置行(标题 + 一句说明 + 控件)
     2026-10-25 再收口（用户指着「高级」卡问"这样好看吗"）：这一卡里三种排版打架——
     「版本」是标题左、值右；「数据目录」的「打开」被三行文字挤到行中间浮着；「操作」
     又整行左对齐。根因是 .ctl 用 align-self:center，控件对齐的是**整行的中线**，
     行里文字一多，控件就飘到半空。改成一律对齐**标题那一行**：
     标题行高写死 28px（正好是最常用控件 .inp/.btn.sm 的高度），控件给 min-height:28px，
     于是文字值、开关、输入框、按钮的垂直中心全落在同一条线上，右边界本来就贴着卡片内边距。 */
  .set{display:flex;align-items:flex-start;gap:var(--sp-3);padding:var(--sp-3) 0;border-top:1px solid var(--line)}
  .set:first-of-type{border-top:0}
  .set .txt{flex:1;min-width:0}
  .set .txt b{display:block;font-size:var(--fs-body);font-weight:550;line-height:28px}
  .set .txt span{display:block;color:var(--txt-3);font-size:var(--fs-meta);margin-top:2px}
  .set .ctl{align-self:flex-start;flex:none;min-height:28px;display:flex;align-items:center;gap:var(--sp-2);flex-wrap:wrap;justify-content:flex-end}
  .set.col{flex-direction:column;align-items:stretch}
  /* 2026-10-25 对齐/收边：上面 .set .ctl 的 align-self 在竖排行里会赢过
     .set.col 的 align-items:stretch，于是「补货/补齐」「本地文件夹图源」这些
     整行排开的控件全部飘到卡片中间，和左边的标题对不上。这里把它掰回左对齐，
     同时给 max-width:100% —— 长路径、长目录名换行收在卡片里，不再顶穿右边框。 */
  .set.col .ctl{align-self:flex-start;justify-content:flex-start;max-width:100%;margin-top:var(--sp-2)}
  .set.col .ctl .mono{text-align:left;overflow-wrap:anywhere}

  .inp{height:28px;border-radius:var(--r-btn);border:1px solid var(--line-2);background:var(--card-2);
       color:var(--txt);padding:0 var(--sp-2);font-size:var(--fs-meta);width:88px;text-align:right;
       font-family:var(--mono);font-variant-numeric:tabular-nums}
  .selinp{height:28px;border-radius:var(--r-btn);border:1px solid var(--line-2);background:var(--card-2);
       color:var(--txt);padding:0 var(--sp-2);font-size:var(--fs-meta)}
  input[type=range]{-webkit-appearance:none;appearance:none;flex:1;height:6px;border-radius:var(--r-pill);
       background:var(--line-2);outline:none;min-width:120px}
  input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:16px;height:16px;border-radius:50%;
       background:var(--accent);box-shadow:0 2px 8px rgba(0,0,0,.4);cursor:pointer}
  input[type=range]::-moz-range-thumb{width:16px;height:16px;border:0;border-radius:50%;background:var(--accent);cursor:pointer}
  input[type=range]:disabled{opacity:.45;cursor:not-allowed}
  .chiprow.locked{opacity:.5;pointer-events:none}

  /* 统计卡 */
  .stats{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:var(--sp-3)}
  .stat{background:var(--card);border:1px solid var(--line);border-radius:var(--r-card);padding:var(--sp-3) var(--sp-4)}
  .stat .k{color:var(--txt-3);font-size:var(--fs-micro);letter-spacing:.04em}
  .stat .v{font-size:24px;font-weight:650;line-height:1.25;margin-top:var(--sp-1);
           font-variant-numeric:tabular-nums}
  .stat .v small{font-size:var(--fs-meta);font-weight:500;color:var(--txt-3);margin-left:var(--sp-1)}
  .stat .d{font-size:var(--fs-micro);color:var(--txt-3);margin-top:2px}

  /* 进度条 / 倒计时环 */
  .meter{height:6px;border-radius:var(--r-pill);background:var(--line);overflow:hidden;margin:var(--sp-3) 0 var(--sp-2)}
  .meter i{display:block;height:100%;border-radius:var(--r-pill);background:var(--txt-2);opacity:.7;width:0;
           transition:width .15s linear}
  .ring{width:52px;height:52px;border-radius:50%;flex:none;display:grid;place-items:center;
        background:conic-gradient(var(--accent) calc(var(--p)*1%),var(--line) 0);position:relative;
        transition:background .15s linear}
  .ring::before{content:"";position:absolute;inset:5px;border-radius:50%;background:var(--card)}
  .ring span{position:relative;font-size:var(--fs-h);font-weight:650;font-variant-numeric:tabular-nums;
             display:inline-flex;align-items:baseline;gap:1px}
  .ring small{font-size:var(--fs-micro);color:var(--txt-3);font-weight:400}

  /* 当前壁纸大图 */
  .art{position:relative;aspect-ratio:16/9;background:var(--bg-1);overflow:hidden}
  /* 2026-11-07 用户「马赛克效果」：换图时旧图垫在下面，新图先以大块马赛克铺满，
     再逐级变细（56→40→28→20→14→10→6→3→1 像素块），最后化成清晰图。
     实现是一块盖在图片上的 canvas：缩小绘制 + 关闭插值放大 = 方块感；
     全程本地、零依赖。系统开了"减少动效"就直接切，不跑动画。 */
  .art img{width:100%;height:100%;object-fit:cover;display:block;opacity:0;
    transition:opacity 300ms cubic-bezier(0.22,1,0.36,1)}
  .art img.ready{opacity:1}
  .art img.prev{position:absolute;inset:0;opacity:0;transition:opacity 300ms cubic-bezier(0.22,1,0.36,1);z-index:1}
  .art #heroImg{position:relative;z-index:2}
  .art canvas.mosaic{position:absolute;inset:0;width:100%;height:100%;z-index:3;
    display:none;pointer-events:none;image-rendering:pixelated}
  /* 2026-11-07 用户「类似魔方的效果」：换图时把画面切成 34px 的小方块，每块绕 Y 轴翻 90° 露出背面
     （背面就是新图对应那一块），按"左上→右下 + 随机抖动"错峰，像一整面小魔方依次翻面。
     纯 CSS 3D（preserve-3d + backface-visibility），翻完整个覆盖层直接移除。 */
  #heroFlip{position:absolute;inset:0;z-index:4;display:block;pointer-events:none;perspective:1100px}
  #heroFlip .ft{position:absolute;transform-style:preserve-3d;
    transition:transform .62s cubic-bezier(.35,.1,.25,1);transition-delay:var(--d,0s)}
  #heroFlip .ft.on{transform:rotateY(180deg)}
  #heroFlip .fc{position:absolute;inset:0;backface-visibility:hidden;background-repeat:no-repeat}
  #heroFlip .fb{transform:rotateY(180deg)}
  /* 2026-11-07 用户「类似魔方的效果」「不行就参考 github 的项目」：
     照 Swiper 的 cube effect 那套做法（perspective + preserve-3d + rotateY 90°）做成
     **整幅立方体翻转**：旧图是正面、新图是右侧面，绕 Y 轴转 90° 把新图转到面前。
     每块面板贴的是同一张壁纸（background-size:cover），所以翻过来就是新的整幅画面。 */
  #heroCube{position:absolute;inset:0;z-index:5;perspective:1300px;perspective-origin:50% 50%;pointer-events:none}
  #heroCube .cb3{position:absolute;inset:0;transform-style:preserve-3d;
    transition:transform .85s cubic-bezier(.35,.05,.2,1)}
  #heroCube .face{position:absolute;inset:0;background-size:cover;background-position:center;
    backface-visibility:hidden;box-shadow:0 0 60px rgba(0,0,0,.45)}
  #heroCube .face::after{content:"";position:absolute;inset:0;
    background:linear-gradient(90deg,rgba(0,0,0,.28),rgba(0,0,0,0) 45%)}
  #heroCube .f-new::after{background:linear-gradient(270deg,rgba(0,0,0,.28),rgba(0,0,0,0) 45%)}
  /* 2026-11-07 用户「看的晕车，还是采用第一种百叶窗」：回到最初那版 ——
     旧图垫在下面，新图用 12 条横向叶片"拉开"盖上去。可动画的自定义属性 --bo 驱动蒙版，
     Chromium 逐帧插值；不支持 @property 的浏览器退化成淡入，不影响使用。 */
  @property --bo{ syntax:'<percentage>'; inherits:false; initial-value:0% }
  .art img.blinds{
    -webkit-mask-image:repeating-linear-gradient(to bottom,#000 0 var(--bo),transparent var(--bo) 8.3333%);
    mask-image:repeating-linear-gradient(to bottom,#000 0 var(--bo),transparent var(--bo) 8.3333%);
    animation:bwOpen .95s cubic-bezier(.25,.8,.25,1) both}
  @keyframes bwOpen{ from{--bo:0%} to{--bo:8.3333%} }
  @media (prefers-reduced-motion: reduce){
    .art img{transition:none}
    .art img.blinds{animation:none;-webkit-mask-image:none;mask-image:none}
  }
  .art img:not([src]){visibility:hidden}
  .art::after{content:"";position:absolute;inset:0;pointer-events:none;
    background:linear-gradient(to top,var(--scrim),var(--scrim-2) 56%,transparent 82%)}
  .art .cap{position:absolute;left:var(--sp-4);right:var(--sp-4);bottom:0;z-index:2;margin:0}
  .art .cap .badge{display:inline-block;font-size:var(--fs-micro);letter-spacing:.05em;color:var(--on-art);
    background:rgba(255,255,255,.16);border:1px solid rgba(255,255,255,.22);border-radius:var(--r-pill);
    padding:3px var(--sp-2);margin-top:var(--sp-2)}
  .art .cap #heroTitle{color:var(--on-art);font-size:var(--fs-title);font-weight:650;margin-top:0;
    text-shadow:0 2px 12px rgba(0,0,0,.45);white-space:normal;word-break:normal;overflow-wrap:anywhere}
  .art .cap p{color:var(--on-art-2);font-size:var(--fs-meta);margin-top:2px}
  /* 2026-11-06 机型小字：按品牌做排版性格近似（见 camSpan 注释），不引字体文件、不用商标字形。 */
  .cam{font-variant-numeric:tabular-nums;white-space:nowrap}
  .cam.nikon,.cam.sony{text-transform:uppercase;letter-spacing:.09em;font-weight:600}
  .cam.canon{font-weight:650;letter-spacing:.005em}
  .cam.lumix,.cam.fuji,.cam.olympus{letter-spacing:.03em;font-weight:600}
  /* 手机拍的：小一号、不加重，别和单反机型抢注意力（Redmi 3S / iPhone 15 这类）。 */
  .cam.phone{font-size:.92em;opacity:.85;letter-spacing:.01em}
  .art .empty{position:absolute;inset:0;display:grid;place-items:center;color:var(--txt-3);
    font-size:var(--fs-meta);z-index:1}

  .nextrow{display:flex;align-items:center;gap:var(--sp-3);padding:var(--sp-3) var(--sp-4) 0}
  .nextrow .grow{flex:1;min-width:0}
  .acts{display:flex;gap:var(--sp-2);flex-wrap:wrap;padding:var(--sp-3) var(--sp-4)}
  .monrow{display:flex;align-items:center;gap:var(--sp-2);padding:0 var(--sp-4) var(--sp-4);flex-wrap:wrap}
  .lbl{letter-spacing:.04em}

  /* 缩略图网格(16:10)
     【2026-10-25 用户「文字比例不和谐」】原来一行 6 张：单张 112x70，悬停那排按钮
     （设为壁纸 58px + 收藏 + 原图，共约 130px）比格子还宽，直接溢出到隔壁格、
     第三个按钮被切掉 —— 看着就是"字比图大"。改成一行 4 张（约 170x106），
     和下方图库 .gallery 的格子同一量级，按钮排得下、文字比例也就顺了。 */
  .thumbs{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:var(--sp-2)}
  .gallery{display:grid;grid-template-columns:repeat(auto-fill,minmax(152px,1fr));gap:var(--sp-2)}
/* 2026-12-18 (GitHub #11 「图太小、想一行三张」): 图库密度两档。
   standard 就是上面这条(152px 自适应, 屏越宽一行越多 —— 正是"收藏前看不清"的来源);
   large 一行 3~4 张, 格子宽了按钮排得下, 顺便让三个按钮常显, 看中就点、不用再点开原图。 */
.gallery.large{grid-template-columns:repeat(auto-fill,minmax(300px,1fr))}
.gallery.large .tile-acts{opacity:1;transform:none}
  .tile{position:relative;margin:0;aspect-ratio:16/10;border-radius:var(--r-btn);overflow:hidden;
        border:1px solid var(--line);background:var(--bg-1);cursor:default;padding:0;
        transition:border-color 300ms cubic-bezier(0.22,1,0.36,1),transform 300ms cubic-bezier(0.22,1,0.36,1)}
  .tile:hover{border-color:var(--accent);transform:translateY(-2px)}
  .tile img{width:100%;height:100%;object-fit:cover;display:block}
  .tile.sel{outline:2px solid var(--accent);outline-offset:1px}
  .tile-d{position:absolute;left:6px;top:6px;font-size:var(--fs-micro);color:var(--on-art);
    background:rgba(0,0,0,.45);border-radius:5px;padding:1px 5px;font-variant-numeric:tabular-nums}
  /* 2026-11-05 用户「要显示图片的名字」: 图库每张缩略图底部直接写出中文图片名 */
  .tile-n{position:absolute;left:0;right:0;bottom:0;padding:16px 6px 5px;
    background:linear-gradient(to top,rgba(0,0,0,.82),transparent);color:var(--on-art);
    font-size:var(--fs-micro);line-height:1.25;white-space:nowrap;overflow:hidden;
    text-overflow:ellipsis;pointer-events:none}
  .tile:hover .tile-n,.tile:focus-within .tile-n{opacity:0}
  .tile-star{position:absolute;right:6px;top:5px;font-size:var(--fs-micro);color:var(--warn);
    background:rgba(0,0,0,.5);border-radius:5px;padding:1px 5px;line-height:1.3}
  .tile-acts{position:absolute;left:0;right:0;bottom:0;display:flex;justify-content:center;gap:var(--sp-1);padding:var(--sp-2);
    background:linear-gradient(to top,var(--scrim),transparent);opacity:0;transform:translateY(4px);
    transition:opacity 300ms cubic-bezier(0.22,1,0.36,1),transform 300ms cubic-bezier(0.22,1,0.36,1)}
  .tile:hover .tile-acts,.tile:focus-within .tile-acts{opacity:1;transform:none}
  /* 2026-11-06 用户「三个按钮均匀分布、居中」: 用 flex:1 1 0%(单位%不可省——裸 0 在部分 WebView
     会被判非法而整条 flex 丢弃, 退化为内容宽度导致三钮参差/偏移); 文字水平+垂直居中用
     display:flex;align-items:center;justify-content:center(仅 text-align 对 flex 子项不生效)。
     2026-11-09 修复「文字溢出底色/裁字」: ① min-width:0 强制等分会让「设为壁纸(4)/取消收藏(5)」字溢绿底,
     改 min-width:auto 让宽字钮至少包住自身文字; ② 栅格 .gallery 是 minmax(152px,1fr)、.tile-acts 自带
     8px 内缩, 按钮行可用宽约 136px, 三钮文字总宽才 ~88px, 故按钮**不加水平内边距**(padding:0)——
     flex 等分后盒比字宽、天然留白; 之前加的 0 8px 把整行顶到 144px>136px, 三列窄格里最左「设为壁纸」
     被 tile 边缘裁掉。 */
  .tile-acts .btn{flex:1 1 0%;min-width:auto;max-width:none;margin:0;height:24px;padding:0;font-size:11px;line-height:24px;text-align:center;display:flex;align-items:center;justify-content:center;
    white-space:nowrap;overflow:hidden;text-overflow:ellipsis;background:rgba(18,18,22,.82);color:#fff;border-color:transparent}
  /* 2026-11-09 修复「设为壁纸等按钮文字糊」: 浮层按钮原来透出底下缩略图、字小(10px)又压在图上,
     看着发糊。改为统一实底深背景+白字、字号提到 11px, 三个按钮(设为壁纸/收藏/原图)都清晰。 */
  .tile-acts .btn.primary{background:var(--accent);color:var(--accent-ink)}
  .tile-acts .btn.ghost{background:rgba(18,18,22,.55);color:#fff}
  .empty{padding:var(--sp-5) var(--sp-4);text-align:center;color:var(--txt-3);font-size:var(--fs-meta);
    display:flex;flex-direction:column;align-items:center;gap:var(--sp-2)}
  .loadmore{display:flex;justify-content:center;padding-top:var(--sp-3)}

  /* 2026-10-25 收边（「最近动作」末行被横切半截，用户截图）：
     1) 断词从 break-all 换成 anywhere：中文按词断行，只有超长 URL / 长 token 这种没有
        空格的东西才允许在任意位置断开，不再出现「版本 v / 2.4.1」这种断法。
     2) 行高写死 18px，框高 = 7 行 + 边框。关键是**竖向内边距只能是 0 或 18px 的整数倍**：
        overflow 的裁剪线在内边距盒上，底部那 8px 内边距也算可视区，于是第 8 行总会露出
        上半截（实测 7~8px）；就算把它挪到顶部，钉到底时裁剪线又会落在某一行的中间
        （实测上沿切 8px）。改成上下 0 之后，滚动到底的裁剪位置 = 18 的整数倍，
        两头都正好压在行与行之间。以后要给日志框加呼吸感，请把内边距写成 18px 的整倍数。
     3) 光对齐还不够：日志是从旧往新排的，框只放得下 7 行，停在顶部就等于把最新那条
        藏在滚动条下面（截图里被切半截的正是最新那条）。渲染完钉到底见 renderLog()。
     4) 2026-10-25 再改（用户："这个日志框可以再往下拉，对齐左边"）：
        · 左对齐：框的边框本来就贴着卡片内容左沿，但**里面那 12px 横向内边距**把第一行字
          顶到比「最近动作」标题还右 12px，看着就是没对齐。改成框往外扩 12px（负外边距）、
          内边距仍 12px —— 边框离卡片边 4px，文字左沿和卡里所有文字同一条线。
        · 往下拉：框高不再写死 7 行，改由 fitLog() 按卡片剩余空间取**整行**填到底
          （等高网格里邻居卡片撑出来的空白，正好被它吃掉）。CSS 这里留 12 行做兜底。 */
  .log{font:var(--fs-micro)/18px var(--mono);color:var(--txt-2);background:var(--bg-1);
       border:1px solid var(--line);border-radius:var(--r-btn);padding:0 var(--sp-3);
       margin:0 calc(var(--sp-3) * -1);
       max-height:calc(18px*12 + 2px);overflow:auto;white-space:pre-wrap;
       overflow-wrap:anywhere}

  /* 库容条（下载卡底部）：名称 44px + 进度槽 + 右对齐数值，五行同宽同基线 */
  .capbar{display:flex;flex-direction:column;gap:6px;margin-top:var(--sp-2)}
  .capline{display:flex;align-items:center;gap:var(--sp-2);font-size:var(--fs-meta)}
  .capline .capname{width:44px;flex:none;color:var(--txt-2)}
  .capline .captrack{flex:1;min-width:60px;height:6px;border-radius:3px;background:var(--card-2);overflow:hidden}
  .capline .captrack i{display:block;height:100%;width:0;border-radius:3px;background:var(--accent)}
  .capline .captrack i.full{background:var(--warn)}
  .capline .capnum{width:104px;flex:none;text-align:right;color:var(--txt-3);
                   font-family:var(--mono);font-size:var(--fs-micro)}
  /* 当前模式那一行高亮：删掉「库里有多少」后，靠这个标出正在轮的是哪个库 */
  .capline.cur .capname{color:var(--accent);font-weight:700}
  .capline.cur .capnum{color:var(--txt-1)}

  .sk{background:linear-gradient(90deg,var(--line) 25%,var(--line-2) 37%,var(--line) 63%);
      background-size:400% 100%;animation:sk 1.4s linear infinite;border-radius:5px;height:10px}
  @keyframes sk{0%{background-position:100% 0}100%{background-position:-100% 0}}

  .toast{position:fixed;left:50%;bottom:var(--sp-6);transform:translate(-50%,14px);opacity:0;pointer-events:none;
    background:var(--card);border:1px solid var(--line-2);box-shadow:var(--shadow-2);border-radius:var(--r-btn);
    padding:var(--sp-2) var(--sp-4);font-size:var(--fs-meta);z-index:40;max-width:min(560px,92vw);
    transition:opacity 300ms cubic-bezier(0.22,1,0.36,1),transform 300ms cubic-bezier(0.22,1,0.36,1)}
  .toast.on{opacity:1;transform:translate(-50%,0)}
  .toast.bad{border-color:var(--danger);color:var(--danger)}

  .foot{display:flex;flex-direction:column;align-items:center;gap:var(--sp-2);text-align:center;
        color:var(--txt-3);font-size:var(--fs-meta);padding-top:var(--sp-2)}
  .foot .links{display:flex;gap:var(--sp-3);flex-wrap:wrap;justify-content:center}
  .foot a{color:var(--txt-2);text-decoration:none;border-bottom:1px dotted var(--line-2)}
  .foot a:hover{color:var(--accent);border-bottom-color:var(--accent-line)}
  .foot .repo{font-family:var(--mono);font-size:var(--fs-micro);display:flex;gap:6px;flex-wrap:wrap;justify-content:center}

  .cols-2{display:grid;grid-template-columns:minmax(0,1.55fr) minmax(300px,1fr);gap:var(--sp-4);align-items:start}
  .col{display:flex;flex-direction:column;gap:var(--sp-4);min-width:0}
  /* 2026-10-25（用户："这样好看吗"）：align-items:start 让同一行的两张卡各自高度，
     「换图」卡到 1000px、「下载」卡到 830px，底边一高一低。改成 stretch 后同一行等高，
     底边齐平；矮的那张多出来的空白在卡内，读起来是留白而不是错位。 */
  .setgrid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:var(--sp-4)}
  .setfoot{margin-top:var(--sp-4);text-align:center}
  @media (max-width:1000px){
    .cols-2{grid-template-columns:minmax(0,1fr)}
    .setgrid{grid-template-columns:minmax(0,1fr)}
  }
  @media (max-width:640px){
    .wrap{padding:var(--sp-3) var(--sp-3) var(--sp-5)}
    .thumbs{grid-template-columns:repeat(2,minmax(0,1fr))}
    .brand p{display:none}
  }
  @media (prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
</style>
<script>
/* 首屏观感（2026-10-24 加防闪 + 2026-10-25 把持久层从浏览器搬到 config.json）
   两件老毛病一起治：
   1) 防闪：<html> 上写死 data-theme="dark"，真主题原来要等 body 末尾才赋值 —— 系统浅色时
      打开会先黑一下再变白。这段在 </head> 前就把明暗（和主色）定下来。
   2) 别再丢：面板端口是每次开机现抢的随机口（实测同一台机器 10845 -> 38919），端口一变
      就是另一个 origin，localStorage 里存的明暗/主色再也读不出来 —— 用户选过的等于静默丢失。
      现在 core.ps1 出页面时把 config.json 里的值替换进 BWUI_THEME / BWUI_ACCENT 两个占位符。
   取值口径（本页唯一一处，下面 themeMode() 和「外观」面板都走它）：
      ?theme= 最优先（截图/验收用，不写记忆）
      > 本次页面上刚点的
      > 服务端下发的 seed（空串 = 服务端没意见）
      > 本机 localStorage（升级前只有这一层的老用户，观感不变样）
      > 跟随系统
   这段只读不写；写入由页尾「外观」面板负责（同时落 localStorage 和 config.json）。 */
(function(){
  var TL = ['auto','light','dark'], AL = ['default','blue','green','violet','amber'];
  function pick(v, list){
    v = String(v === null || v === undefined ? '' : v).trim().toLowerCase();
    return list.indexOf(v) >= 0 ? v : '';
  }
  /* 占位符没被替换（直接双击打开这个文件）时 pick 认不出来 -> 空串 = 没意见，不会把花括号当主题 */
  var seedT = pick('{{BWUI_THEME}}', TL);
  var seedA = pick('{{BWUI_ACCENT}}', AL);
  var curM = '', curA = '';
  function ls(k){ try { return localStorage.getItem(k) || ''; } catch(e){ return ''; } }
  window.__BWUI = {
    mode:   function(){ return curM || seedT || pick(ls('ui-theme-mode'), TL) || pick(ls('bw-theme'), ['light','dark']) || 'auto'; },
    accent: function(){ return curA || seedA || pick(ls('ui-accent'), AL) || 'default'; },
    sysTheme: function(){
      try { return (window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches) ? 'light' : 'dark'; }
      catch(e){ return 'dark'; }
    },
    effTheme: function(){ var m = this.mode(); return (m === 'light' || m === 'dark') ? m : this.sysTheme(); },
    /* 记在本机浏览器这一层（老键一并写，升级回来的用户观感不断档） */
    setLS: function(obj){
      try { for (var k in obj){ if (Object.prototype.hasOwnProperty.call(obj, k)) localStorage.setItem(k, obj[k]); } } catch(e){}
      if (obj['ui-theme-mode']) curM = pick(obj['ui-theme-mode'], TL);
      if (obj['ui-accent']) curA = pick(obj['ui-accent'], AL);
    },
    /* 落到 config.json：这样换端口、换浏览器、重开都还在。api() 是后面那段脚本里的函数，
       这里只在用户点击后才调用，那时它已经定义好了。失败不拦界面（面板会 toast）。 */
    persist: function(key, value){
      var m = pick(value, key === 'panel_theme' ? TL : AL);
      if (!m) return;
      try { if (typeof api === 'function') api('set', { key: key, value: m })['catch'](function(){}); } catch(e){}
    },
    seedTheme: seedT, seedAccent: seedA
  };
  var U = window.__BWUI, R = document.documentElement;
  try {
    var q = String(location.search || '').match(/[?&]theme=(dark|light)\b/);
    R.setAttribute('data-theme', q ? q[1] : U.effTheme());
  } catch(e){}
  try { var a = U.accent(); if (a !== 'default') R.setAttribute('data-accent', a); } catch(e){}
})();
</script>
</head>
<body>
<div class="wrap">

  <header class="top">
    <div class="brand">
      <span class="logo" aria-hidden="true">壁</span>
      <div>
        <h1>桌面壁纸</h1>
        <p>必应每日 + 聚焦 + 万象 + 随拍 · 自动更换 · 绿色单文件</p>
      </div>
    </div>
    <div class="top-r">
<!-- ===WX-DOM-BEGIN=== -->
<div class="wx-top" id="wx" hidden>
  <span class="wx-ico" id="wxIco" aria-hidden="true"></span>
  <b id="wxTemp">--</b>
  <span id="wxDesc"></span>
  <span id="wxCity"></span>
</div>
<!-- ===WX-DOM-END=== -->
      <button class="btn ghost icon" id="themeBtn" title="切换明暗" aria-label="切换明暗">
        <svg viewBox="0 0 24 24" id="themeIcon"><path d="M20 14.5A8.5 8.5 0 0 1 9.5 4a8.5 8.5 0 1 0 10.5 10.5z"/></svg>
      </button>
    </div>
  </header>

  <div class="segbar">
    <div class="seg" role="tablist" aria-label="视图">
      <button class="seg-btn on" data-screen="now" role="tab" aria-selected="true">当前</button>
      <button class="seg-btn" data-screen="lib" role="tab" aria-selected="false">图库</button>
      <button class="seg-btn" data-screen="set" role="tab" aria-selected="false">设置</button>
    </div>
    <span class="seg-info" id="segInfo">正在读取本机状态…</span>
  </div>

  <main>
    <!-- 连不上本机服务时才会显示（默认 hidden），三个视图都在它下面，见 .offnote 注释 -->
    <div class="offnote" id="offNote" hidden>
      <b>这一页没连上本机服务，所以下面全是「—」</b>
      <span>不是壁纸出了故障：控制台每从「桌面壁纸」图标打开一次就换一个随机端口，服务闲置约 30 分钟也会自动退出，
        旧标签页从此连不回去。重新双击一次「桌面壁纸」（桌面上的图标、任务栏上钉着的那个、或者那个 exe，
        哪个顺手用哪个），就会开出一页新的控制台。</span>
      <span>服务还活着的时候点「重试」也能连回来。<i id="offWhy" class="muted xs"></i></span>
      <button class="btn sm" id="offRetry">重试</button>
    </div>
    <!-- ============ 1. 当前 ============ -->
    <section class="screen on" id="s-now">
      <div class="cols-2">
        <div class="col">
          <div class="card pad0">
            <div class="art" id="hero">
              <img id="heroPrev" class="prev" alt="">
              <img id="heroImg" alt="">
              <canvas id="heroMosaic" class="mosaic" aria-hidden="true"></canvas>
              <div class="empty" id="heroEmpty">正在读取本机状态…</div>
              <div class="cap">
                <!-- 2026-11-06 用户「这个标题移到图片的名字下方」：模式徽标放到标题下面。 -->
                <h3 id="heroTitle">—</h3>
                <span class="badge" id="heroBadge">当前壁纸</span>
                <p id="heroSub">—</p>
              </div>
            </div>
            <div class="acts">
              <button class="btn primary" id="btnSwap">立即换一张 <kbd>Space</kbd></button>
              <button class="btn" id="btnFav">收藏 <kbd>F</kbd></button>
              <button class="btn" id="btnOpenImg">看原图</button>
            </div>
            <!-- 2026-11-06 尊重作者 + 工业风：万象/随拍的三舱遥测条（CAMERA / RIGHTS / POSITION）。
                 只在当前壁纸属于这两个模式、且拿得到作者时出现；整块由 render() 生成。 -->
            <div class="muted xs" id="heroCredit" style="display:none;padding:0 var(--sp-4) var(--sp-3);line-height:1.6;white-space:normal;overflow-wrap:anywhere"></div>
            <div class="monrow">
              <span class="muted xs lbl">显示器</span>
              <span class="chip on" id="chipScreen" title="主屏分辨率">主屏 —</span>
              <span class="muted xs" id="chipScreenMore" title="每块显示器都会报出来；选图时每块屏都要合闸，只收裁得不多的">单屏</span>
            </div>
          </div>

          <div class="card">
            <div class="card-h">
              <h2>最近换过</h2>
              <span class="muted xs">点一下设为壁纸</span>
              <div class="right"><button class="btn ghost sm" id="btnAll">全部 ›</button></div>
            </div>
            <div class="thumbs" id="hist"></div>
            <div class="empty" id="histEmpty" style="display:none">还没有换过图</div>
          </div>
        </div>

        <div class="col">
          <div class="card">
            <div class="card-h">
              <h2>更换节奏</h2>


              <span class="pill ok"><i></i><span id="cycPill">—</span></span>
            </div>
            <!-- 2026-11-06 用户「把图片上时间安排在这里」：换上时间从标题副行挪进本卡。 -->
            <p class="muted xs" id="cycLastSwap" style="margin:0 0 10px">—</p>
            <div class="chiprow" id="cycChips">
              <button class="chip cyc-chip" data-v="10">10 分</button>
              <button class="chip cyc-chip" data-v="30">30 分</button>
              <button class="chip cyc-chip" data-v="60">1 小时</button>
              <button class="chip cyc-chip" data-v="240">4 小时</button>
              <button class="chip cyc-chip" data-v="720">12 小时</button>
              <button class="chip cyc-chip" data-v="1440">24 小时</button>
            </div>
            <div class="meter"><i id="cycMeter"></i></div>
            <p class="muted xs" id="cycHint">—</p>
          </div>

          <div class="stats">
            <div class="stat"><div class="k">图库</div><div class="v" id="statLib">—</div><div class="d" id="statLibDesc">必应 + 聚焦</div></div>
            <div class="stat"><div class="k">收藏</div><div class="v" id="statFav">—</div><div class="d">打开「只看收藏」单独看</div></div>
            <div class="stat"><div class="k">队列剩余</div><div class="v" id="statQueue">—</div><div class="d">剩 2 张时自动补</div></div>
            <div class="stat"><div class="k">累计下载</div><div class="v" id="statDl">—</div><div class="d">从装上那天算起</div></div>
          </div>
        </div>
      </div>


    </section>

    <!-- ============ 2. 图库 ============ -->
    <section class="screen" id="s-lib">
      <div class="card">
        <div class="card-h">
          <h2>图库</h2>
          <span class="muted xs" id="libCount">—</span>
          <div class="right">
            <span class="chip on lib-chip" data-src="all">全部</span>
            <span class="chip lib-chip" data-src="bing">必应</span>
            <span class="chip lib-chip" data-src="spotlight">聚焦</span>
            <span class="chip lib-chip" data-src="commons">万象</span>
            <span class="chip lib-chip" data-src="picsum">随拍</span>
            <span class="chip lib-chip" data-src="wallhaven">精选</span>
            <span class="chip lib-chip" data-src="local" id="libLocalChip" style="display:none">本地文件夹</span>
            <button class="btn ghost sm" id="libFav">只看收藏</button>
            <button class="btn ghost sm" id="libOpenDir">打开这个库的文件夹</button>
            <button class="btn ghost sm" id="libReload">刷新</button>
          </div>
        </div>
        <div class="gallery" id="lib"></div>
        <div class="empty" id="libEmpty" style="display:none">
          <span id="libEmptyText">正在读取图库…</span>
          <button class="btn sm" id="libEmptyBtn">重新读一次</button>
        </div>
        <div class="loadmore" id="libMoreWrap" style="display:none">
          <button class="btn ghost sm" id="libMore">加载更多</button>
        </div>
        <p class="muted xs" id="libHint" style="margin-top:var(--sp-3)">
          点缩略图直接设为壁纸；鼠标移上去有「设为壁纸 / 收藏 / 看原图」。缩略图走本机服务，支持缓存。
        </p>
      </div>
    </section>

    <!-- ============ 3. 设置 ============ -->
    <section class="screen" id="s-set">
      <div class="setgrid">
        <div class="card">
          <div class="card-h"><h2>换图</h2><span class="muted xs">多久换一次、按什么顺序换</span></div>
          <div class="set">
            <div class="txt"><b>更换节奏</b><span id="setCycHint">每多少分钟自动换一张</span></div>
            <div class="ctl"><span class="num muted" id="setCycNum">—</span></div>
          </div>
          <div class="set col">
            <input type="range" id="setCyc" min="5" max="240" step="5" value="30" aria-label="换图间隔（分钟）">
            <div class="chiprow" id="setCycChips" style="margin-top:var(--sp-2)">
              <span class="chip cyc-chip" data-v="10">10 分</span>
              <span class="chip cyc-chip" data-v="30">30 分</span>
              <span class="chip cyc-chip" data-v="60">1 小时</span>
              <span class="chip cyc-chip" data-v="240">4 小时</span>
              <span class="chip cyc-chip" data-v="720">12 小时</span>
              <span class="chip cyc-chip" data-v="1440">24 小时</span>
            </div>
          </div>
          <div class="set">
            <div class="txt"><b>自动补新图</b><span>关掉就只在现有图库里轮换</span></div>
            <div class="ctl"><button class="sw" id="swAuto" aria-label="自动补新图"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>只在收藏里轮换</b><span>只挑你收藏过的图来换</span></div>
            <div class="ctl"><button class="sw" id="swFav" aria-label="只在收藏里轮换"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>跨库打散轮换</b><span>关 = 本库用尽才串别的库；开 = 收藏、必应、各图源混在一起随机</span></div>
            <div class="ctl"><button class="sw" id="swMix" aria-label="跨库打散轮换"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>图库密度</b><span>大图一行三到四张，缩略图按钮常显</span></div>
            <div class="ctl">
              <span class="chip" id="denStd" data-den="standard" title="每格 152px，屏越宽一行越多（现状）">标准</span>
              <span class="chip" id="denLarge" data-den="large" title="每格 300px，1080p 一行 3～4 张">大图</span>
            </div>
          </div>
          <div class="set col">
            <div class="txt"><b>更换模式</b><span id="modeHint">—</span></div>
            <div class="ctl">
              <span class="chip" id="modeFocus" data-mode="focus" title="只换 Windows 聚焦图，不掺必应、万象、随拍">只换聚焦</span>
              <span class="chip" id="modeBing" data-mode="bing" title="只换必应每日一图，一天一张">只换必应</span>
              <span class="chip" id="modeCommons" data-mode="commons" title="只在万象图库里循环">只换万象</span>
              <span class="chip" id="modePicsum" data-mode="picsum" title="只在随拍图库里循环">只换随拍</span>
              <span class="chip" id="modeWallhaven" data-mode="wallhaven" title="只在精选壁纸图库里循环（Wallhaven 实拍大片）">只换精选</span>
            </div>
          </div>
          <div class="set">
            <div class="txt"><b>队列剩余</b><span>还能按顺序换多少张；剩 2 张时会自动补</span></div>
            <div class="ctl"><span class="num muted" id="queueNum">—</span></div>
          </div>
          <div class="set">
            <div class="txt"><b>源池状态</b><span>取图池还剩多少新图</span>
              <!-- 同上：这句「抓到尽头 / 进入老图循环」最长有四五十字，
                   以前挤在右列里两边都变形，改成标题下面整行铺开。 -->
              <div class="muted xs" id="poolLine" style="margin-top:4px;overflow-wrap:anywhere">—</div>
            </div>
          </div>
          <div class="set col">
            <div class="txt"><b>安全软件弹窗</b>
              <span>火绒等安全软件弹提示是误报：本程序只改壁纸、只写系统「个性化」同一个位置
                （HKCU\Control Panel\Desktop），不装服务、不写开机启动注册表项、不要管理员权限。
                弹窗里选「允许 / 放行」即可，也可以把 桌面壁纸.exe 加进软件的白名单。</span>
            </div>
          </div>
          <div class="set col">
            <div class="txt"><b>补货 / 补齐</b><span>在后台跑，进度看下面的「最近动作」</span></div>
            <div class="ctl">
              <span class="chip" id="jobRefill">补几张新图</span>
              <span class="chip" id="jobBackfill">补漏必应</span>
              <span class="chip" id="jobArchive">补齐某月</span>
              <span class="chip" id="jobReset">清空源池记录</span>
            </div>
          </div>
          <div class="set col">
            <div class="txt"><b>本地文件夹图源</b><span id="localHint">把你自己的照片文件夹也接进来：只记文件名，不搬、不复制、不删；只收 jpg / png / bmp</span></div>
            <div class="ctl" style="flex-wrap:wrap">
              <span class="mono muted" id="localDir" style="overflow-wrap:anywhere">未启用</span>
              <span class="muted xs" id="localCount">—</span>
            </div>
          </div>
          <div class="set col">
            <div class="txt"><b>换一个文件夹 / 重新扫一遍</b><span>不做目录监听：新丢进去的图，点一下「重新扫一遍」才进队列（一次最多进队 300 张）</span></div>
            <div class="ctl">
              <span class="chip" id="btnLocalPick">选目录…</span>
              <span class="chip" id="btnLocalScan">重新扫一遍</span>
              <span class="chip" id="btnLocalOpen">打开这个文件夹</span>
              <span class="chip" id="btnLocalOff">关掉本地图源</span>
            </div>
          </div>
        </div>

        <div class="card">
          <div class="card-h"><h2>下载</h2><span class="muted xs">画质、张数与回收</span></div>
          <div class="set">
            <div class="txt"><b>下载画质</b><span>自动 = 1080p 屏只下 1080p，省一半空间</span></div>
            <div class="ctl">
              <select class="selinp" id="selRes">
                <option value="auto">按屏幕自动</option>
                <option value="uhd">固定 4K</option>
              </select>
            </div>
          </div>
          <div class="set">
            <div class="txt"><b>图库上限</b><span>0 = 不限；超了把看过的、最老的移进回收站</span></div>
            <div class="ctl"><input class="inp" type="number" id="numLib" min="0" max="2000" step="10"></div>
          </div>
          <div class="set">
            <div class="txt"><b>必应库上限</b><span>0 = 不限</span></div>
            <div class="ctl"><input class="inp" type="number" id="numBing" min="0" max="2000" step="10"></div>
          </div>
          <div class="set">
            <div class="txt"><b>每轮抓几张</b><span>一轮补几张聚焦图（1–50）</span></div>
            <div class="ctl"><input class="inp" type="number" id="numRound" min="1" max="50" step="1"></div>
          </div>
          <div class="set">
            <div class="txt"><b>单张下载超时</b><span>秒；慢图床到点就放弃、换下一张</span></div>
            <div class="ctl"><input class="inp" type="number" id="numTimeout" min="0" max="300" step="5"></div>
          </div>
          <div class="set">
            <div class="txt"><b>单轮抓取上限</b><span>一轮最多抓几张（硬上限）</span></div>
            <div class="ctl"><input class="inp" type="number" id="numRoundCap" min="1" max="50" step="1"></div>
          </div>
          <div class="set">
            <div class="txt"><b>每日抓取上限</b><span>跨菜单 / 后台 / 面板统一算，换天归零</span></div>
            <div class="ctl"><input class="inp" type="number" id="numDayCap" min="1" max="200" step="1"></div>
          </div>
          <div class="set">
            <div class="txt"><b>老图回收间隔</b><span>同一张图至少隔这么多天才再轮到</span></div>
            <div class="ctl"><input class="inp" type="number" id="numRecycle" min="0" max="365" step="1"></div>
          </div>
          <div class="set">
            <div class="txt"><b>累计下载</b><span>从装上这个程序那天算起</span></div>
            <div class="ctl"><span class="muted" id="dlTotal">—</span></div>
          </div>
          <div class="set">
            <div class="txt"><b>不是程序下载的图</b><span>你自己放进库的；只做记号，不会换到桌面上</span></div>
            <div class="ctl"><span class="muted" id="strangers">—</span></div>
          </div>
          <!-- 2026-10-25（用户指着这张卡底下的空白说"这里可以加点内容"）：等高网格让矮的
               一张卡空出 ~145px，画成库容条。2026-11-05 新增两个图源后统一按四个图源口径：
               必应 / 聚焦 / 万象 / 随拍 各一行，本地图源另算，到顶会变黄。
               2026-11-06 用户「库里有多少和库容是不是有点多余了」：确实重复 —— 当前模式
               的张数在顶部统计卡、副标题里已经各报一次，库容条五行又全列一遍。删掉
               「库里有多少」这一行，改由库容条高亮当前模式那一行来标出正在轮的是哪个库。 -->
          <div class="set col">
            <div class="txt"><b>库容</b><span>四个图源各自的已用 / 上限；高亮一行是当前模式，到顶会把最老的移进回收站，上限填 0 = 不限</span></div>
            <div class="capbar">
              <div class="capline" id="capRowBing"><span class="capname">必应</span><span class="captrack"><i id="capBingBar"></i></span><span class="capnum" id="capBing">—</span></div>
              <div class="capline" id="capRowSpot"><span class="capname">聚焦</span><span class="captrack"><i id="capSpotBar"></i></span><span class="capnum" id="capSpot">—</span></div>
              <div class="capline" id="capRowCommons"><span class="capname">万象</span><span class="captrack"><i id="capCommonsBar"></i></span><span class="capnum" id="capCommons">—</span></div>
              <div class="capline" id="capRowPicsum"><span class="capname">随拍</span><span class="captrack"><i id="capPicsumBar"></i></span><span class="capnum" id="capPicsum">—</span></div>
              <div class="capline" id="capRowWallhaven"><span class="capname">精选</span><span class="captrack"><i id="capWallhavenBar"></i></span><span class="capnum" id="capWallhaven">—</span></div>
              <div class="capline" id="capRowLocal"><span class="capname">本地</span><span class="captrack"><i id="capLocalBar"></i></span><span class="capnum" id="capLocal">—</span></div>
            </div>
          </div>
        </div>

        <div class="card">
          <div class="card-h"><h2>桌面</h2><span class="muted xs">跟系统桌面有关的几项</span></div>
          <div class="set">
            <div class="txt"><b>壁纸填充方式</b><span>跟系统「填充 / 适应」等价</span></div>
            <div class="ctl">
              <select class="selinp" id="selStyle">
                <option value="fill">填充</option>
                <option value="fit">适应</option>
                <option value="stretch">拉伸</option>
                <option value="center">居中</option>
                <option value="tile">平铺</option>
                <option value="span">跨区</option>
                <option value="keep">跟随系统（不改）</option>
              </select>
            </div>
          </div>
          <!-- 2026-10-25 补：程序第一次改这个值之前会把你的原值记在 config.json 里,
               这里给那条记录一个出口。没有记录时按钮灰着，点了也不会有任何动作。 -->
          <div class="set">
            <div class="txt"><b>还原我原来的填充方式</b><span id="origHint">程序第一次改这个值前会记下你的原值</span></div>
            <div class="ctl"><button class="btn ghost" id="btnRestoreStyle">还原</button></div>
          </div>
          <div class="set">
            <div class="txt"><b>小图不放大</b><span>开 = 1:1 居中 + 同图模糊底；关 = 拉大铺满（会糊）</span></div>
            <div class="ctl"><button class="sw" id="swFit" aria-label="小图不放大"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>全屏时不换图</b><span>玩游戏 / 看全屏视频 / 投屏在前台时先不动；退出后第一轮立刻补换，不扣库存</span></div>
            <div class="ctl"><button class="sw" id="swPauseFull" aria-label="全屏时不换图"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>用电池时不换图</b><span>笔记本拔了电源先不动；插回电源第一轮立刻补换，不扣库存</span></div>
            <div class="ctl"><button class="sw" id="swPauseBatt" aria-label="用电池时不换图"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>桌面快捷方式</b><span id="deskHint">关掉会删掉那个图标</span></div>
            <div class="ctl"><button class="sw" id="swDesk" aria-label="桌面快捷方式"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>开机自动换</b><span id="autoHint">关 = 登录后不会自己换</span></div>
            <div class="ctl"><button class="sw" id="swAutoStart" aria-label="开机自动换"></button></div>
          </div>
          <div class="set">
            <div class="txt"><b>壁纸保存位置</b><span>改到别的盘会把「必应」「聚焦」两个库搬过去</span></div>
            <div class="ctl"><span class="chip" id="btnMoveBase">换位置…</span></div>
          </div>
          <div class="set">
            <div class="txt"><b>显示器</b><span>选图时每块屏都要合闸，只收裁得不多、铺上去不糊的图</span></div>
            <div class="ctl"><span class="chip" id="chipScreen2" title="主屏分辨率">主屏 —</span></div>
          </div>
          <!-- 2026-10-25（用户："日志框再往下拉"）：日志能显示几行，取决于左边「桌面」卡多高
               （等高网格）。而「上次换上 / 累计换到桌面」这两个数本来就有、以前哪都没露过
               —— 补在这里，既是有用的信息，也把日志框顶到 11~12 行。 -->
          <div class="set">
            <div class="txt"><b>上次换上</b><span>最近一次真正贴到桌面的时间</span></div>
            <div class="ctl"><span class="muted" id="lastSwapLine">—</span></div>
          </div>
          <div class="set">
            <div class="txt"><b>累计换到桌面</b><span>装上天数里换过的总次数（同一张重复算）</span></div>
            <div class="ctl"><span class="num muted" id="shownNum">—</span></div>
          </div>
        </div>

        <div class="card">
          <div class="card-h"><h2>高级</h2><span class="muted xs">看状态 / 排错用</span></div>
          <div class="set">
            <div class="txt"><b>版本</b><span>脚本与主程序各自的版本号</span></div>
            <div class="ctl"><span class="mono muted" id="versionLine">—</span></div>
          </div>
          <div class="set">
            <div class="txt"><b>数据目录</b><span>config.json / state.json / 日志都在这里</span>
              <!-- 2026-10-25 收边：这条路径以前塞在右边那一列（还限了 70% 宽），
                   卡片一窄就把「数据目录」那两行字压成三四行，路径自己又顶到右边框。
                   挪到标题下面独占一行，长路径在卡片内换行，左右都不贴边。 -->
              <div class="mono muted xs" id="dirsLine" style="margin-top:4px;overflow-wrap:anywhere">—</div>
            </div>
            <div class="ctl">
              <button class="btn sm" id="btnOpenDir2" title="在资源管理器里打开数据目录">打开</button>
            </div>
          </div>
          <!-- 「操作」以前是 .set.col（按钮独占一行、左对齐），和同一张卡里
               「版本 / 数据目录」的"值贴右边界"是两种语法，看着像漏了一行。三个小按钮
               一共 ~250px，放得进右列，所以收回普通行，跟标题同一水平线。 -->
          <div class="set">
            <div class="txt"><b>操作</b><span>检查更新走的是线上升级源；改错了可以手动还原；「退出程序」连后台一起停</span></div>
            <div class="ctl">
              <button class="btn sm" id="btnCheckUpd">检查更新</button>
              <button class="btn sm" id="btnRefresh">刷新状态</button>
              <button class="btn sm danger" id="btnQuit">退出程序</button>
            </div>
          </div>
          <div class="set col">
            <div class="txt"><b>最近动作</b><span>只在本机，最近几行日志</span></div>
            <div class="log" id="logBox">—</div>
          </div>
        </div>
      </div>
      <!-- 快捷键是全局提示，不属于「高级」这一张卡，以前挂在卡尾变成卡里多出来的一行 -->
      <p class="muted xs setfoot">
        快捷键：<kbd>Space</kbd> 立即换一张 · <kbd>F</kbd> 收藏 · <kbd>1</kbd><kbd>2</kbd><kbd>3</kbd> 切视图
      </p>
    </section>
  </main>

  <footer class="foot">
    <span>桌面壁纸 · 作者 海风（kele551）　·　<a href="https://github.com/kele551/ms-wallpaper-assistant" target="_blank" rel="noopener">github.com/kele551/ms-wallpaper-assistant</a>　·　所有请求只在本机；本页唯一的对外请求是右上角的天气（Open-Meteo，免 key，只发本机坐标、不携带任何个人数据）</span>
  </footer>
</div>

<div class="toast" id="toast" role="status" aria-live="polite"></div>
<!-- 页面内的 JS 错误钩子: 有报错就把内容写进这个隐藏元素（验收时可以 --dump-dom 看） -->
<div id="jsErr" hidden></div>

<script>
var TOKEN = "{{BWPANEL_TOKEN}}";
/* 页面内错误钩子: 任何 JS 报错都记下来, 用无头浏览器 --dump-dom 一看就知道有没有错 */
window.__errs = [];
window.onerror = function(m){
  try {
    window.__errs.push(String(m));
    var d = document.getElementById("jsErr");
    if (d){ d.textContent = window.__errs.join(" | "); d.hidden = false; }
  } catch (e) {}
};
var S = null;                    /* 最近一次 /api/state 的结果 */
var busy = false;                /* 一次只跑一个动作 */
var G = { src: "all", fav: false, skip: 0, items: [], more: false, loaded: false,
          nameVer: "", stale: false };
var tickTimer = null;
var cycMin = 30;                 /* 当前间隔(分钟), 只用于前端倒计时 */
var nextAt = 0;                  /* 下一次自动换的时间戳(毫秒), 0 = 不知道 */
/* 【2026-10-25 用户「当前预览图没有锁定当前壁纸的图像，关闭窗口[重开]才恢复」】
   这一页是**打开时拉一次状态**, 之后只有前端计时在跑(服务是单线程 TcpListener,
   故意不做轮询)。所以后台到点换了一张、或者在别的窗口按了 F1, 这一页的「当前壁纸」
   大卡就一直停在旧的那张上 —— 看着像预览和桌面不一致, 重开窗口才对上。
   下面三个变量用来做"不轮询的前提下补拉": ①记最后一次拉取时间; ②倒计时归零那一刻
   补拉一次(每个 nextAt 只补一次, 不会变成每分钟打一遍); ③标签页切回前台时补拉一次。 */
var LAST_STATE_AT = 0;           /* 最后一次真的发出 /api/state 的时刻 */
var CROSS_AT = 0;                /* 已经为哪一个 nextAt 补拉过了 */
var REVEAL_MIN_GAP = 8000;       /* 切回前台补拉的最小间隔(毫秒) */

function $(id){ return document.getElementById(id); }
function setText(id, t){ var e = $(id); if (e) e.textContent = (t == null ? "" : String(t)); }
function setHTML(id, t){ var e = $(id); if (e) e.innerHTML = (t == null ? "" : String(t)); }

function toast(msg, bad){
  var t = $("toast");
  t.textContent = msg;
  t.className = "toast on" + (bad ? " bad" : "");
  clearTimeout(toast._t);
  toast._t = setTimeout(function(){ t.className = "toast"; }, 2800);
}

/* 2026-11-06 用户「地图打不开，是外网」：坐标舱不再往 OpenStreetMap 跳（国内打不开，
   而且 WGS-84 直接扔给高德/腾讯会偏移几百米，等于给错位置）。改成点一下复制坐标，
   纯本地、不联网，粘到任何本地地图工具里都能用。 */
function copyText(t){
  var txt = String(t || "");
  if (!txt) return;
  function ok(){ toast("坐标已复制：" + txt); }
  function fallback(){
    try {
      var ta = document.createElement("textarea");
      ta.value = txt; ta.style.position = "fixed"; ta.style.left = "-9999px"; ta.style.top = "0";
      document.body.appendChild(ta); ta.focus(); ta.select();
      var done = document.execCommand("copy");
      document.body.removeChild(ta);
      if (done) { ok(); } else { toast("复制失败：请手动选中这段坐标", true); }
    } catch (e) { toast("复制失败：请手动选中这段坐标", true); }
  }
  try {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(txt).then(ok, fallback);
      return;
    }
  } catch (e) {}
  fallback();
}
/* 本机接口: 只有 /api/do 与 /api/state, 都带一次性令牌 */
function api(doName, extra){
  var q = "/api/do?t=" + encodeURIComponent(TOKEN) + "&do=" + encodeURIComponent(doName);
  if (extra){
    for (var k in extra){
      if (extra[k] === undefined || extra[k] === null) continue;
      q += "&" + k + "=" + encodeURIComponent(extra[k]);
    }
  }
  return fetch(q, { cache: "no-store" }).then(function(r){ return r.json(); })
    .then(function(j){
      if (!j) throw new Error("空响应");
      if (j.ok === false && j.error) toast(j.error, true);
      if (j && j.scriptVer !== undefined) render(j);
      return j;
    })
    .catch(function(e){ toast("本机服务没响应：" + e.message, true); throw e; });
}

function wallUrl(p){
  return p ? ("/api/wall?t=" + encodeURIComponent(TOKEN) + "&p=" + encodeURIComponent(p)) : "";
}
/* 面板图片名优先用后端的中文 display，整串校验后保留标点、数字与括注，
   不剥括注或拼接碎片；缺少有效中文 metadata 时才走原有文件名兼容逻辑。 */
var CN_FALLBACK = ["山野晨光","湖畔暮色","林间薄雾","海岸云影","雪原晴光",
  "田野夕照","城郭夜色","溪谷清影","花间微风","远山层云","云海初晴","松林雪霁"];
function safeDisplay(value){
  if (typeof value !== "string") return "";
  var text = value.trim();
  if (!/[\u3400-\u9fff\uf900-\ufaff]/.test(text) ||
      !/^[\u3400-\u9fff\uf900-\ufaff0-9０-９ \t\r\n\u3000-\u303f，．！？；：“”‘’（）［］｛｝…—–·・‧～.,!?;:'"()\[\]\-]+$/.test(text)) return "";
  return text;
}
function displayName(it){
  var display = safeDisplay(it && it.display);
  if (display) return display;
  var raw = (it && (it.name || it.path)) || (typeof it === "string" ? it : "");
  var t = "";
  try { t = parseName(baseName(raw)).title || ""; } catch (e) { t = ""; }
  /* 2026-11-06: 名字改成「一句通顺中文短句」后, 可能含阿拉伯数字(如阿波罗9号、
     2025 冬日), 旧正则只留汉字会把数字吞掉。日期与去重键在 parseName 里已被剥离,
     所以这里放行 0-9 不会把哈希/日期带进来。
     2026-11-06 用户报「名字只剩 2024」: 英文原名 BrooklynDinerNewYorkCity2024
     剥掉字母后就是纯数字 —— 那不是名字。至少两个汉字才算, 否则走下面稳定的中文场景名。 */
  var cn = (String(t).match(/[\u4e00-\u9fa5·0-9]+/g) || []).join("");
  var cnZh = (String(t).match(/[\u4e00-\u9fa5]/g) || []).length;
  if (cnZh >= 2 && cn.length >= 2) return cn;
  /* 2026-12-21 issue #13 用户「英文标题的聚焦图没有中文名，面板大量重名（一堆『海岸云影』）」：
     以前名字不够中文就按文件名 hash 从 12 个固定兜底名里挑一个 —— 几百张图分 12 个名字，
     必然撞成一堆同名，而且这个名字跟图本身毫无关系，等于骗人。
     现在：有英文标题就**如实显示英文标题**（每张文件名不同，天然不重名，悬停看到的也是它）；
     标题实在拿不到（只有一个字/纯数字/空）才用兜底名，并拼上文件编号后 3 位，保证不重名。 */
  var en = String(t || "").trim();
  if (en.length >= 3 && /[A-Za-z]/.test(en)) {
    var pretty = en.replace(/([a-z])([A-Z])/g, "$1 $2").replace(/_/g, " ").trim();
    return pretty.length > 34 ? (pretty.slice(0, 33) + "…") : pretty;
  }
  var h = 0;
  for (var i = 0; i < raw.length; i++){ h = (h * 31 + raw.charCodeAt(i)) >>> 0; }
  var tag = "";
  try {
    var slug = (parseName(baseName(raw)) || {}).key || "";
    tag = String(slug || baseName(raw).replace(/\.[^.]+$/, "")).slice(-3);
  } catch (e) { tag = ""; }
  var fb = CN_FALLBACK[h % CN_FALLBACK.length];
  return tag ? (fb + " · " + tag) : (fb + " · " + (h % 997));
}
function baseName(p){
  if (!p) return "";
  var i = Math.max(p.lastIndexOf("\\"), p.lastIndexOf("/"));
  return i >= 0 ? p.slice(i + 1) : p;
}
/* 2026-11-06 用户「这些设备的名称字体，能不能按照厂家的字体来体现出来」：
   厂家字标是注册商标 + 定制字形，商用授权不开放，不能拿来用。
   这里只用系统自带字体做**排版性格近似**（大写/字距/粗细），不嵌任何字体文件，
   也不冒充商标 —— NIKON/SONY 字标是大写宽字距，Canon 偏正体，机型数字用等宽。 */
/* 2026-11-07 用户「类似魔方的效果」：换图时把画面切成 34px 的小方块，每块绕 Y 轴翻 90°，
   背面就是新图对应那一块 —— 一整面小魔方依次翻面，翻完覆盖层整个移除。
   纯 CSS 3D（preserve-3d + backface-visibility），错峰靠每块的 transition-delay；
   系统开「减少动效」就跳过，直接显示新图。 */
/* 2026-11-07 用户「类似魔方的效果」「不行就参考 github 的项目」：
   改用 WebGL 做真正的翻面 —— 思路取自 gl-transitions 那类片元着色器过渡：
   每格算自己的进度，用 cos(t*PI) 当"绕 Y 轴转过来的角度"，把采样点按 |cos| 横向压缩，
   cos>0 采旧图、cos<0 采新图，再按 |cos| 加明暗 —— 看起来就是一块块真在翻，而不是平面缩放。
   画面 34px 一格（uGrid 按实际尺寸算），错峰 = 左上→右下波浪 + 每格伪随机。
   WebGL 不可用/图像跨域就拿不到纹理 → 自动退回 DOM 版 playCubeFlip，不会白屏。 */
var BW_CUBE_GL = {
  vs: "attribute vec2 aPos; varying vec2 vUv; void main(){ vUv = aPos * 0.5 + 0.5; gl_Position = vec4(aPos, 0.0, 1.0); }",
  fs: [
    "precision mediump float;",
    "varying vec2 vUv;",
    "uniform sampler2D uOld; uniform sampler2D uNew;",
    "uniform float uP; uniform vec2 uGrid; uniform float uStagger;",
    "void main(){",
    "  vec2 uv = vec2(vUv.x, 1.0 - vUv.y);",
    "  vec2 cell = floor(uv * uGrid);",
    "  vec2 cuv = fract(uv * uGrid);",
    "  float rnd = fract(sin(dot(cell, vec2(12.9898, 78.233))) * 43758.5453);",
    "  float delay = (cell.x / uGrid.x * 0.45 + cell.y / uGrid.y * 0.2 + rnd * 0.35) * uStagger;",
    "  float span = max(0.001, 1.0 - uStagger);",
    "  float t = clamp((uP - delay) / span, 0.0, 1.0);",
    "  float ang = t * 3.14159265;",
    "  float c = cos(ang);",
    "  float sx = (cuv.x - 0.5) / max(abs(c), 0.03) + 0.5;",
    "  bool inside = sx >= 0.0 && sx <= 1.0;",
    "  vec2 suv = (cell + vec2(clamp(sx,0.0,1.0), cuv.y)) / uGrid;",
    "  vec3 o = texture2D(uOld, suv).rgb;",
    "  vec3 n = texture2D(uNew, suv).rgb;",
    "  vec3 col = (c >= 0.0) ? o : n;",
    "  col *= 0.35 + 0.65 * abs(c);",
    "  if (!inside) { col = texture2D(uNew, uv).rgb * 0.9; }",
    "  gl_FragColor = vec4(col, 1.0);",
    "}"
  ].join("\n")
};
/* 2026-11-07 用户「类似魔方的效果」「不行就参考 github 的项目」：
   整幅立方体翻转（照 Swiper cube effect 的做法）：旧图当正面、新图当右侧面，
   容器绕 Y 轴转 90° 把新图转到面前，带透视和两侧暗角，翻完移除覆盖层。 */
function playCubeRotate(imgEl) {
  try {
    if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) return false;
    var box = $("hero"), oldImg = $("heroPrev");
    if (!box || !oldImg || !oldImg.getAttribute("src")) return false;
    if (!oldImg.complete || !imgEl.complete) return false;
    if ($("heroCube")) return true;
    var w = box.clientWidth, h = box.clientHeight;
    if (!w || !h) return false;
    var oUrl = oldImg.getAttribute("src"), nUrl = imgEl.getAttribute("src");
    var ov = document.createElement("div"); ov.id = "heroCube";
    var cube = document.createElement("div"); cube.className = "cb3";
    var fOld = document.createElement("div"); fOld.className = "face f-old";
    fOld.style.backgroundImage = "url(" + oUrl + ")";
    fOld.style.transform = "translateZ(" + (w / 2) + "px)";
    var fNew = document.createElement("div"); fNew.className = "face f-new";
    fNew.style.backgroundImage = "url(" + nUrl + ")";
    fNew.style.transform = "rotateY(90deg) translateZ(" + (w / 2) + "px)";
    cube.appendChild(fOld); cube.appendChild(fNew);
    ov.appendChild(cube); box.appendChild(ov);
    void ov.offsetWidth;
    cube.style.transform = "rotateY(-90deg)";
    setTimeout(function () {
      if (ov.parentNode) { ov.parentNode.removeChild(ov); }
      if (oldImg) { oldImg.style.opacity = "0"; }
    }, 950);
    return true;
  } catch (e) { return false; }
}
/* 统一入口：想换风格改这一行即可 —— cube(整幅立方体) / tiles(小方块翻面) / ""(纯淡入) */
var BW_HERO_FX = "blinds";
/* 2026-11-07 用户「还是采用第一种百叶窗」：旧图垫在下面，新图加 .blinds 用 12 条横叶片拉开。
   动画本身在 CSS 里（--bo 0%→8.3333%），这里只负责挂类名和收尾。 */
function playBlinds(imgEl) {
  try {
    var oldImg = $("heroPrev");
    if (!oldImg || !oldImg.getAttribute("src") || !oldImg.complete) return false;
    if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) return false;
    imgEl.classList.add("blinds");
    setTimeout(function () {
      imgEl.classList.remove("blinds");
      if (oldImg) { oldImg.style.opacity = "0"; }
    }, 1000);
    return true;
  } catch (e) { return false; }
}
function playHeroFx(imgEl) {
  try {
    if (BW_HERO_FX === "blinds") { playBlinds(imgEl); return; }
    if (BW_HERO_FX === "cube" && playCubeRotate(imgEl)) return;
    if (BW_HERO_FX === "tiles") {
      if (playCubeFlipGL(imgEl)) return;
      playCubeFlip(imgEl); return;
    }
  } catch (e) {}
}
function playCubeFlipGL(imgEl) {
  var box = $("hero"), oldImg = $("heroPrev");
  if (!box || !oldImg) return false;
  if (!oldImg.getAttribute("src") || !oldImg.complete || !imgEl.complete) return false;
  var w = box.clientWidth, h = box.clientHeight;
  if (!w || !h) return false;
  var cv = document.createElement("canvas");
  cv.width = w; cv.height = h;
  cv.style.cssText = "position:absolute;inset:0;width:100%;height:100%;z-index:4;pointer-events:none";
  box.appendChild(cv);
  var gl = null;
  try { gl = cv.getContext("webgl") || cv.getContext("experimental-webgl"); } catch (e) { gl = null; }
  if (!gl) { box.removeChild(cv); return false; }
  function sh(type, src) {
    var s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s);
    if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) return null;
    return s;
  }
  var vs = sh(gl.VERTEX_SHADER, BW_CUBE_GL.vs), fs = sh(gl.FRAGMENT_SHADER, BW_CUBE_GL.fs);
  if (!vs || !fs) { box.removeChild(cv); return false; }
  var pr = gl.createProgram();
  gl.attachShader(pr, vs); gl.attachShader(pr, fs); gl.linkProgram(pr);
  if (!gl.getProgramParameter(pr, gl.LINK_STATUS)) { box.removeChild(cv); return false; }
  gl.useProgram(pr);
  var buf = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 1,-1, -1,1, 1,1]), gl.STATIC_DRAW);
  var aPos = gl.getAttribLocation(pr, "aPos");
  gl.enableVertexAttribArray(aPos);
  gl.vertexAttribPointer(aPos, 2, gl.FLOAT, false, 0, 0);
  function tex(im, unit) {
    var tx = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0 + unit);
    gl.bindTexture(gl.TEXTURE_2D, tx);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    try { gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, im); } catch (e) { return null; }
    return tx;
  }
  var t0 = tex(oldImg, 0), t1 = tex(imgEl, 1);
  if (!t0 || !t1) { box.removeChild(cv); return false; }
  gl.uniform1i(gl.getUniformLocation(pr, "uOld"), 0);
  gl.uniform1i(gl.getUniformLocation(pr, "uNew"), 1);
  var cell = 34;
  gl.uniform2f(gl.getUniformLocation(pr, "uGrid"), Math.ceil(w / cell), Math.ceil(h / cell));
  gl.uniform1f(gl.getUniformLocation(pr, "uStagger"), 0.55);
  var uP = gl.getUniformLocation(pr, "uP");
  var t0clock = performance.now(), DUR = 900;
  function frame(now) {
    var p = Math.min(1, (now - t0clock) / DUR);
    gl.uniform1f(uP, p);
    gl.clearColor(0, 0, 0, 0);
    gl.clear(gl.COLOR_BUFFER_BIT);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    if (p < 1) { requestAnimationFrame(frame); return; }
    setTimeout(function () {
      if (cv.parentNode) { cv.parentNode.removeChild(cv); }
      if (oldImg) { oldImg.style.opacity = "0"; }
    }, 120);
  }
  requestAnimationFrame(frame);
  return true;
}
function playCubeFlip(imgEl) {
  try {
    if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    var box = $("hero"), oldImg = $("heroPrev");
    if (!box || !oldImg) return;
    if (!oldImg.getAttribute("src") || !oldImg.complete || !imgEl.complete) return;
    if ($("heroFlip")) return;
    var w = box.clientWidth, h = box.clientHeight;
    if (!w || !h) return;
    var oUrl = oldImg.getAttribute("src");
    var nUrl = imgEl.getAttribute("src");
    var cell = 34;
    var cols = Math.ceil(w / cell), rows = Math.ceil(h / cell);
    var ov = document.createElement("div");
    ov.id = "heroFlip";
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < cols; x++) {
        var px = x * cell, py = y * cell;
        var cw = Math.min(cell, w - px), ch = Math.min(cell, h - py);
        if (cw <= 0 || ch <= 0) continue;
        var d = ((x / cols) * 0.5 + (y / rows) * 0.15 + Math.random() * 0.35) * 0.85;
        var t = document.createElement("div");
        t.className = "ft";
        t.style.left = px + "px"; t.style.top = py + "px";
        t.style.width = cw + "px"; t.style.height = ch + "px";
        t.style.setProperty("--d", d.toFixed(3) + "s");
        var f = document.createElement("div");
        f.className = "fc ff";
        f.style.backgroundImage = "url(" + oUrl + ")";
        f.style.backgroundSize = w + "px " + h + "px";
        f.style.backgroundPosition = (-px) + "px " + (-py) + "px";
        var b = document.createElement("div");
        b.className = "fc fb";
        b.style.backgroundImage = "url(" + nUrl + ")";
        b.style.backgroundSize = w + "px " + h + "px";
        b.style.backgroundPosition = (-px) + "px " + (-py) + "px";
        t.appendChild(f); t.appendChild(b);
        ov.appendChild(t);
      }
    }
    box.appendChild(ov);
    void ov.offsetWidth;
    var tiles = ov.querySelectorAll(".ft");
    for (var i = 0; i < tiles.length; i++) { tiles[i].classList.add("on"); }
    setTimeout(function () {
      if (ov.parentNode) { ov.parentNode.removeChild(ov); }
      if (oldImg) { oldImg.style.opacity = "0"; }
    }, 1800);
  } catch (e) {}
}
function camBrand(t){
  var s = String(t || "").toLowerCase();
  if (/nikon/.test(s)) return "nikon";
  if (/sony|slt-|ilce-|dsc-|alpha|nex-/.test(s)) return "sony";
  if (/canon/.test(s)) return "canon";
  if (/xiaomi|redmi|poco|iphone|apple|samsung|galaxy|huawei|honor|oneplus|oppo|vivo|pixel|motorola|nokia|realme/.test(s)) return "phone";
  if (/panasonic|lumix|dmc-/.test(s)) return "lumix";
  if (/fujifilm|finepix|x-t\d|x100|x-pro/.test(s)) return "fuji";
  if (/olympus|om-d|e-pl\d|e-m\d/.test(s)) return "olympus";
  return "";
}
/* 2026-11-06 用户「摄影器材没有按照品牌字体优化」：真机身上品牌字标与型号是两段排法
   （NIKON 宽字距 + D750 紧排）。这里把 "NIKON D750" / "OLYMPUS E-M1" 拆成两段；
   拆不出来（只有型号的 "ILCE-7M3"、"E-M1"）就整串当型号，不硬套品牌字距。 */
var CAM_CANON = { nikon:"Nikon", canon:"Canon", sony:"SONY", leica:"LEICA", olympus:"OLYMPUS",
  "om-d":"OM-D", panasonic:"Panasonic", lumix:"LUMIX", fujifilm:"FUJIFILM", fuji:"FUJIFILM",
  ricoh:"RICOH", pentax:"PENTAX", hasselblad:"HASSELBLAD", dji:"DJI", gopro:"GoPro",
  sigma:"SIGMA", samsung:"SAMSUNG", apple:"Apple", iphone:"iPhone", google:"Google",
  pixel:"Pixel", xiaomi:"Xiaomi", huawei:"HUAWEI", honor:"HONOR", oneplus:"OnePlus",
  oppo:"OPPO", vivo:"vivo", realme:"realme", motorola:"motorola", nokia:"Nokia" };
var CAM_BRAND_RE = /^(nikon|canon|sony|leica|olympus|om-d|panasonic|lumix|fujifilm|fuji|ricoh|pentax|hasselblad|dji|gopro|sigma|samsung|apple|iphone|google|pixel|xiaomi|huawei|honor|oneplus|oppo|vivo|realme|motorola|nokia)\b[\s\-–—·]*/i;
function splitCamName(txt){
  var t = String(txt || "").trim();
  var m = t.match(CAM_BRAND_RE);
  if (!m) { return { brand: "", model: t }; }
  var model = t.slice(m[0].length).trim();
  if (!model) { return { brand: "", model: t }; }
  var key = m[1].toLowerCase();
  return { brand: (CAM_CANON[key] || m[1]), model: model };
}
function camSpan(txt){
  var s = document.createElement("span");
  s.className = "cam" + (camBrand(txt) ? " " + camBrand(txt) : "");
  s.textContent = txt;
  return s;
}
/* state.json 里存的名字有的带扩展名、有的不带 —— 比"是不是同一张"时统一去扩展名小写 */
function sameName(a, b){
  var sa = String(a || "").replace(/\.[a-z0-9]+$/i, "").toLowerCase();
  var sb = String(b || "").replace(/\.[a-z0-9]+$/i, "").toLowerCase();
  return !!sa && sa === sb;
}
/* 文件名形如 2026-10-22_标题_地点.jpg —— 拆成日期 / 标题 / 地点 */
function parseName(name){
  var out = { date: "", title: name || "", place: "" };
  if (!name) return out;
  var core = String(name).replace(/\.[a-z0-9]+$/i, "");
  var m = core.match(/^(\d{4}-\d{2}-\d{2})_(.*)$/);
  if (!m) return out;
  out.date = m[1];
  var rest = m[2].split("_").filter(function(x){ return x; });
  out.title = rest[0] || "";
  out.place = rest.length > 1 ? rest.slice(1).join("，") : "";
  if (!out.title) out.title = core;
  return out;
}
function parseTime(s){
  if (!s) return 0;
  var t = Date.parse(String(s).replace(/-/g, "/"));
  return isNaN(t) ? 0 : t;
}
function pad2(n){ return (n < 10 ? "0" : "") + n; }
function hhmm(ms){
  var d = new Date(ms);
  return pad2(d.getHours()) + ":" + pad2(d.getMinutes());
}
function fmtLeft(minutes){
  if (minutes < 1) return "0";
  if (minutes < 60) return String(Math.round(minutes));
  var h = minutes / 60;
  return (h >= 10 ? String(Math.round(h)) : (Math.round(h * 10) / 10).toFixed(1));
}
function fmtLeftUnit(minutes){
  return minutes < 60 ? "分" : "小时";
}
function fmtCycle(m){
  if (!m || m <= 0) return "—";
  if (m % 1440 === 0) return (m / 1440) + " 天";
  if (m % 60 === 0) return (m / 60) + " 小时";
  return m + " 分钟";
}
/* 2026-11-09: 倒计时统一格式 HH:MM:SS，所有模式、所有间隔档位都用它。 */
function fmtCountdown(ms){
  var s = Math.max(0, Math.floor(ms / 1000));
  return pad2(Math.floor(s / 3600)) + ":" + pad2(Math.floor((s % 3600) / 60)) + ":" + pad2(s % 60);
}

/* ── 主题: 默认跟随系统; 手动切换后记住; URL 上 ?theme=light 可强制(截图用) ──
   【2026-10-24 修 主题两个键打架】右下角「外观」面板存 ui-theme-mode（auto|light|dark），
   右上角那个旧按钮存 bw-theme（dark|light）。原来两边各写各的，旧键会被面板那套忽略：
   手动选过的观感刷新后失效。现在读的时候新键优先、写的时候两个键一起写。
   【2026-10-25 换持久层】面板端口每次开机都是现抢的随机口，换个口就是另一个 origin，
   localStorage 里的选择跟着一起没了 —— 所以口径统一收到页首的 window.__BWUI 一处：
   本次点击 > 服务端下发的 seed(config.json) > 本机 localStorage > 跟随系统。
   这两个函数只保留给右上角那个已经隐藏的旧按钮，行为跟面板一致。 */
function themeMode(){
  try {
    if (window.__BWUI) return __BWUI.mode();
    var m = localStorage.getItem("ui-theme-mode");
    var old = localStorage.getItem("bw-theme");
    /* 只有旧键（右上角老按钮切过主题）的人，在这里一次性搬到新键：
       页尾"外观"面板只认 ui-theme-mode，不搬的话面板会把旧键的选择当没有、按系统重来一遍。 */
    if (!m && (old === "dark" || old === "light")) {
      localStorage.setItem("ui-theme-mode", old);
      return old;
    }
    return m || old || "auto";
  }
  catch (e) { return "auto"; }
}
function sysTheme(){
  var dark = true;
  try { dark = !(window.matchMedia && window.matchMedia("(prefers-color-scheme: light)").matches); } catch (e) {}
  return dark ? "dark" : "light";
}
function applyTheme(t, remember){
  document.documentElement.setAttribute("data-theme", t);
  try{ var mm=document.querySelector('meta[name="color-scheme"]'); if(mm) mm.content=(t==="dark")?"dark":"light"; }catch(e){}
  if (remember){
    try {
      localStorage.setItem("bw-theme", t);
      localStorage.setItem("ui-theme-mode", t);
    } catch (e) {}
    /* 老键也搬进 config.json, 否则换次开机这条线又只剩 localStorage */
    try { if (window.__BWUI) __BWUI.persist("panel_theme", t); } catch (e) {}
  }
  var icon = $("themeIcon");
  if (icon && t === "light"){
    icon.innerHTML = '<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M2 12h2M20 12h2M5 5l1.5 1.5M17.5 17.5L19 19M19 5l-1.5 1.5M6.5 17.5L5 19"/>';
  } else if (icon){
    icon.innerHTML = '<path d="M20 14.5A8.5 8.5 0 0 1 9.5 4a8.5 8.5 0 1 0 10.5 10.5z"/>';
  }
}
function initTheme(){
  var m = String(location.search || "").match(/[?&]theme=(dark|light)\b/);
  if (m){ applyTheme(m[1], false); return; }
  var mode = themeMode();
  if (mode === "dark" || mode === "light"){ applyTheme(mode, false); return; }
  applyTheme(sysTheme(), false);
}
$("themeBtn").addEventListener("click", function(){
  var cur = document.documentElement.getAttribute("data-theme");
  applyTheme(cur === "light" ? "dark" : "light", true);
});

/* ── 视图切换(单页, 不路由) ── */
function showTab(name){
  var btns = document.querySelectorAll(".seg-btn");
  for (var i = 0; i < btns.length; i++){
    var on = btns[i].getAttribute("data-screen") === name;
    btns[i].classList.toggle("on", on);
    btns[i].setAttribute("aria-selected", on ? "true" : "false");
  }
  var screens = { now: "s-now", lib: "s-lib", set: "s-set" };
  for (var k in screens){
    var el = $(screens[k]);
    if (el) el.classList.toggle("on", k === name);
  }
  if (name === "lib") {
    /* 首次进入, 或名字白名单改过导致快照过期, 都重新拉一次(否则图库显示旧名)。 */
    if (!G.loaded || G.stale) { G.stale = false; loadGallery(true); }
  }
  /* 刚切到「设置」屏才量得到日志框（其它屏时 display:none 全是 0），顺手把框高补齐 */
  if (name === "set") fitLog();
  if (name === "now") tick();
}
Array.prototype.forEach.call(document.querySelectorAll(".seg-btn"), function(b){
  b.addEventListener("click", function(){ showTab(b.getAttribute("data-screen")); });
});
var _gs=$("btnGoSet"); if(_gs) _gs.addEventListener("click", function(){ showTab("set"); });
$("btnAll").addEventListener("click", function(){ showTab("lib"); });

/* ── 倒计时环: 完全前端计时, 不发任何请求 ── */
function computeNext(){
  nextAt = 0;
  /* 2026-11-09: 优先用后台守护落盘的权威时刻（含空闲暂停/失败退避/当日图等偏移）。
     前端不再自己按 lastSwap+间隔估算 —— 以前两边不是同一个时间源，会出现
     「倒计时归零却还要等」。只有老版本服务没给这个字段时才回退估算。 */
  if (S && Number(S.nextSwapAt) > 0){ nextAt = Number(S.nextSwapAt); return; }
  if (!S || !S.st || !S.st.lastSwap) return;
  var t = parseTime(S.st.lastSwap);
  if (!t) return;
  if (!cycMin || cycMin <= 0) return;
  nextAt = t + cycMin * 60000;
}
/* 2026-11-09 用户「所有模式、所有时间段都要倒计时，且到点必须换、不能等」：
   必应模式不再写死"明天开机"，与其它模式共用后台给出的同一个 nextSwapAt。 */
function tick(){
  var meter = $("cycMeter");
  var cfg = (S && S.cfg) || {};
  /* 2026-12-23 用户「每天开机第一次」「没切换下次开机必须接换」:
     必应模式不是"上次换上 + 24 小时"的滚动倒计时, 继续显示 HH:MM:SS 只会让人
     以为要等满 24 小时才换。这里改成直说当日图是否已换上; 没换上就明确标"待补换"。 */
  if (curMode() === "bing"){
    if (meter) meter.style.width = "100%";
    var d0 = new Date();
    var ts = d0.getFullYear() + "-" + ("0" + (d0.getMonth()+1)).slice(-2) + "-" + ("0" + d0.getDate()).slice(-2);
    var bd = (S && S.st && S.st.lastBingDate) ? String(S.st.lastBingDate).slice(0,10) : "";
    if (cfg.auto_fetch === false) setText("cycPill", "已暂停");
    else if (S && S.auto && S.auto.daemon === false) setText("cycPill", "后台未运行");
    else setText("cycPill", bd === ts ? "今日已换" : "待补换");
    return;
  }
  if (!nextAt){
    if (meter) meter.style.width = "0%";
    setText("cycPill", (cfg.auto_fetch === false) ? "已暂停" : "—");
    return;
  }
  var total = cycMin * 60000;
  var left = nextAt - Date.now();
  var pct = 100 - (left / total) * 100;
  if (pct < 0) pct = 0;
  if (pct > 100) pct = 100;
  var leftMin = Math.max(0, left / 60000);
  var txt = fmtLeft(leftMin);
  var unit = fmtLeftUnit(leftMin);
  if (left <= 0){ txt = "即将"; unit = ""; }
  if (meter) meter.style.width = Math.round(pct) + "%";
  /* 胶囊就是倒计时本体：所有模式、所有间隔档位都显示同一套 HH:MM:SS */
  if (cfg.auto_fetch === false) setText("cycPill", "已暂停");
  else if (S && S.auto && S.auto.daemon === false) setText("cycPill", "后台未运行");
  else if (left <= 0) setText("cycPill", "00:00:00");
  else setText("cycPill", fmtCountdown(left));
  /* 2026-11-09 用户「这个自动更换，要么不要」：顶栏状态胶囊已整体移除。
     正常状态不再重复显示；异常状态由「更换节奏」胶囊（已暂停 / 后台未运行）、
     toast 与内容区横幅承担，倒计时只在下面的卡片里显示一处。 */
  /* 【2026-10-25】倒计时走到零的那一刻补拉一次状态 —— 后台换完图, 「当前壁纸」大卡
     才会跟着换成真在桌面上的那一张。按 nextAt 记名, 一轮换图只补拉一次,
     机器一直开着也不会变成每分钟打一遍服务。 */
  if (S && left <= 0 && CROSS_AT !== nextAt){
    CROSS_AT = nextAt;
    URGENT_UNTIL = Date.now() + 20000;   /* 归零后 20 秒内每秒探测桌面变化，不再盲等 15 秒 */
    refresh(false);
  }
}

/* ── 渲染 ── */
function render(s){
  if (!s || s.ok === false) return;
  S = s;
  var cfg = s.cfg || {}, st = s.st || {}, au = s.auto || {}, cnt = s.counts || {};
  /* 2026-11-09 「当前图片名字和图库里的名字怎么不一样」: 图库是前端一次性加载的快照,
     主页标题却每次 refresh 都实时重算。改了名字(approved_names.tsv)之后, 主页变了、
     图库还挂着旧名。这里用服务端下发的 nameVer 判版本: 变了就把图库标成过期;
     正停在图库页就立刻重拉, 否则等切过去再拉 —— 不然后台白生成 48 张缩略图反而更卡。 */
  var _nv = String(s.nameVer || "0");
  if (G.nameVer && _nv !== G.nameVer) {
    G.stale = true;
    var _libOn = $("s-lib") && $("s-lib").classList.contains("on");
    if (_libOn) { G.stale = false; loadGallery(true); }
  }
  G.nameVer = _nv;

  /* 顶栏状态 */
  var mode = curMode();
  var isBing = (mode === "bing");
  var modeLabel = MODE_NAME[mode] || "聚焦模式";
  /* 顶栏状态胶囊已移除；版本与后台状态由 segInfo 一行显示。 */
  setText("segInfo", "脚本 v" + (s.scriptVer || "?") + " · 主程序 v" + (s.launcherVer || "?")
    + (au.daemon ? " · 后台在跑" : " · 后台没在跑"));

  /* 当前壁纸 */
  var p = st.lastWall || "";
  var bn = parseName(baseName(p));
  var img = $("heroImg");
  var prevImg = $("heroPrev");
  if (p){
    var src = wallUrl(p);
    if (img.getAttribute("src") !== src){
      /* 2026-11-07 百叶窗换图：旧图先垫在下面，新图加载好后按 12 条横百叶拉开。
      /* 2026-11-07 用户「马赛克效果」：旧图垫在下面，新图从大块马赛克逐级变细、最后落到清晰图。
         首次进入（还没有旧图）不播，避免开场闪一下。 */
      var oldSrc = img.getAttribute("src") || "";
      img.classList.remove("ready");
      if (prevImg && oldSrc) { prevImg.src = oldSrc; prevImg.style.opacity = "1"; }
      img.onload = function(){
        img.classList.add("ready");
        $("heroEmpty").style.display = "none";
        if (prevImg && prevImg.getAttribute("src")) { playHeroFx(img); }
      };
      img.onerror = function(){
        img.classList.remove("ready");
        $("heroEmpty").style.display = "grid";
        setText("heroEmpty", "这张图打不开了（可能刚被清理）");
      };
      img.src = src;
    }
    /* 主标题优先用当前图 display；仅新版 metadata 的 zhname 可作次选。
       悬停仍给完整文件名，便于和资源管理器里的图片对照。 */
    var _fname = baseName(p), _cr = s.credit || {};
    var _display = safeDisplay(st.lastDisplay) || (_cr.caption_version >= 2 ? _cr.zhname : "");
    setText("heroTitle", displayName({ name: _fname, display: _display }));
    var _ht = $("heroTitle");
    if (_ht) { _ht.title = "图片名字：" + _fname; }
    /* 日期始终叠在图片底部：万象/随拍是 EXIF 拍摄日期写「摄于」，必应/聚焦是原生日期只写日期。 */
    /* 2026-11-16 用户「该有的图片信息一样不能少」: 判断依据改成**这张图实际来自哪个库**，
       自动换源后模式还写着聚焦时也能正确写「摄于」；同时把图片真实像素一并显示出来。 */
    var _csrcNow = (s && s.curSrc) ? String(s.curSrc) : "";
    var _shotMode = (_csrcNow === "commons" || _csrcNow === "picsum") || ((!_csrcNow) && (mode === "commons" || mode === "picsum"));
    var _imgInfo = (s && s.img) ? s.img : {};
    var _pxTxt = (Number(_imgInfo.w) > 0 && Number(_imgInfo.h) > 0) ? (Number(_imgInfo.w) + "×" + Number(_imgInfo.h)) : "";
    var _imgDay = bn.date ? (_shotMode ? ("摄于 " + bn.date) : bn.date) : "";
    /* 2026-11-06 用户「把图片上时间安排在更换节奏卡」：换上时间归「更换节奏」卡,
       副行只写图片自己的日期; 没有日期就整行隐藏, 不再挂一个孤零零的「—」。 */
    var _sub = $("heroSub");
    var _subTxt = [];
    if (_imgDay) { _subTxt.push(_imgDay); }
    if (_pxTxt) { _subTxt.push(_pxTxt); }
    if (_subTxt.length) { setText("heroSub", _subTxt.join(" · ")); _sub.style.display = ""; }
    else { setText("heroSub", ""); _sub.style.display = "none"; }
    /* 2026-11-06 用户「尊重作者」: 完整作者名 + 拍摄日 + 许可 + 来源链接, 一行小字。
       不用首字母缩写 —— CC BY / CC BY-SA 要求完整署名标识; 来源只认 Commons 官方域名。
       作者名来自 Commons 元数据, 用 textContent 写入, 不拼 HTML。 */
  var _cel = $("heroCredit");
  if (_cel) {
    if (_shotMode && _cr.author) {
      /* 2026-11-06 用户「还是按照没有改之前的样子排版」：恢复成最初的两行「标签 + 值」——
         第一行 摄影 / 摄于 / 机型 / 许可 / 来源，第二行 参数 / 位置；
         不再分舱、不加外壳边框。机型保留用户选定的粗 grotesque（Helvetica/Arial），
         品牌大小写按官方写法（Nikon 不变 NIKON），型号原样照抄。 */
      function _ci(label, val, cls) {
        var s = document.createElement("span");
        s.className = "ci";
        if (label) {
          var l = document.createElement("span");
          l.className = "cl"; l.textContent = label;
          s.appendChild(l);
        }
        var v = document.createElement("span");
        v.className = "cv" + (cls ? " " + cls : "");
        v.textContent = val;
        s.appendChild(v);
        return s;
      }
      function _sep() {
        var i = document.createElement("i");
        i.className = "cs";
        return i;
      }
      function _add(row, item) {
        if (row.childNodes.length) { row.appendChild(_sep()); }
        row.appendChild(item);
      }
      _cel.textContent = "";
      _cel.removeAttribute("title");
      var _r1 = document.createElement("div");
      _r1.className = "crd1";
      _add(_r1, _ci("摄影", _cr.author));
      if (_cr.cam) {
        var _cn = splitCamName(_cr.cam);
        _add(_r1, _ci("", (_cn.brand ? (_cn.brand + " ") : "") + (_cn.model || _cr.cam), "camfg"));
      }
      if (_cr.lic) { _add(_r1, _ci("", _cr.lic)); }
      /* 获奖 / 年度图片标识：值来自图片自己 Categories 里的真实分类名，
         POTY 冠军写「年度最佳」、finalist 如实写「决赛入围」，没有就不占位。 */
      if (_cr.honor) { _add(_r1, _ci("", _cr.honor, "honor")); }
      if (_cr.link && /^https:\/\/commons\.wikimedia\.org\//i.test(_cr.link)) {
        var _lk = document.createElement("a");
        _lk.href = _cr.link; _lk.target = "_blank"; _lk.rel = "noopener noreferrer";
        _lk.textContent = "来源";
        var _ciLk = document.createElement("span");
        _ciLk.className = "ci"; _ciLk.appendChild(_lk);
        _add(_r1, _ciLk);
      }
      _cel.appendChild(_r1);
      if (_cr.expo || _cr.gps || _cr.place) {
        var _r2 = document.createElement("div");
        _r2.className = "crd2";
        if (_cr.expo) { _add(_r2, _ci("参数", _cr.expo, "tec")); }
        /* 2026-11-06 用户「位置的经纬度还是加入你的元素，可以复制的那种样式」：
           坐标走 DIN 读数、带虚线可点、点一下复制到剪贴板（纯本地，不联网、不跳地图）。
           大部分照片没有 GPS（库里 47/72），这时退回页面原文里的「国家·城市」，
           别让这一项凭空消失；两样都没有才不显示。 */
        /* 2026-11-16 用户「该有的图片信息一样不能少」：有中文地名就**先写地名**，坐标跟在后面
           （可点击复制）。以前是 if(gps)…else if(place)，只有坐标的照片会把"瑞典·斯德哥尔摩"
           这种地名整条吞掉，界面上只剩一串经纬度。 */
        if (_cr.place) { _add(_r2, _ci("位置", _cr.place)); }
        if (_cr.gps) {
          var _ciG = document.createElement("span"); _ciG.className = "ci";
          var _gl = document.createElement("span"); _gl.className = "cl"; _gl.textContent = "坐标";
          var _gv = document.createElement("span"); _gv.className = "cv coordm"; _gv.textContent = _cr.gps;
          _gv.title = "点击复制坐标：" + _cr.gps;
          _gv.addEventListener("click", function(){ copyText(String(_cr.gps).replace(/^\s*≈\s*/, "")); });
          _ciG.appendChild(_gl); _ciG.appendChild(_gv);
          _add(_r2, _ciG);
        }
        _cel.appendChild(_r2);
      }
      _cel.style.display = "";
    } else {
      _cel.textContent = ""; _cel.title = ""; _cel.style.display = "none";
    }
  }
    /* 2026-11-06 用户「这些不要」：原始作品名/原始介绍/分类/上传时间一律去掉，
       悬停只保留拍摄地点、设备、参数。 */
    var _tip = [];
    if (_cr.gps) { _tip.push("位置：" + _cr.gps + "（WGS-84）"); }
    if (_cr.cam) { _tip.push("拍摄设备：" + _cr.cam); }
    if (_cr.expo) { _tip.push("参数：" + _cr.expo); }
    var _him = $("heroImg");
    if (_him) {
      if (_tip.length) { _him.title = _tip.join("\n"); } else { _him.removeAttribute("title"); }
    }
    /* 2026-11-06 用户「留着吧，有些介绍的蛮详细的」：只保留页面介绍（中文译文），
       没有译文就不显示这块。 */
    /* 2026-11-16 用户「既然切换到万象，就还是按万象模式走」+「该有的图片信息一样不能少」：
       角标一律写**这张图真正来自哪个库**；是程序自动切过去的，再补一句"自动切换 · 明天回XX"，
       用户手动切的就不带这句。 */
    var _cs = (s && s.curSrc) ? String(s.curSrc) : "";
    /* 2026-11-16 用户「聚焦的图片，面板还是显示自动切换」：这句只在**当前模式仍是被
       自动切过去的那个源**时才成立。用户手动切回原模式、或手动点图设壁纸之后，标记
       就算残留在 config 里，也不能再挂"自动切换 · 明天回XX"——那是给用户看错状态。 */
    var _asw = (s && s.autoSwitch && String(s.autoSwitch.by || "") === "auto"
                && String(s.autoSwitch.to || "") === String(mode || "")) ? s.autoSwitch : null;
    /* 2026-11-16 体检截图抓到：直接拿 MODE_NAME 拼会出「只换随拍 · 自动切换（明天回只换聚焦）」，
       读起来绕。角标一律用短名（聚焦/必应/万象/随拍）。 */
    function _srcShort(k) {
      if (!k) { return ""; }
      var n = String(MODE_NAME[k] || k).replace(/^只换/, "");
      /* 2026-11-16 用户「不是只换万象，应该是万象模式」：角标一律叫"XX模式"。 */
      return n ? n + "模式" : "";
    }
    var _srcName = _srcShort(_cs) || _srcShort(mode);
    if (_asw && _srcName) {
      var _back = _srcShort(String(_asw.from || ""));
      setText("heroBadge", _srcName + " · 自动切换" + (_back ? "（明天回" + _back + "）" : ""));
    } else if (_cs && _cs !== mode && MODE_NAME[_cs]) {
      setText("heroBadge", _srcShort(_cs) + " · 自动换源");
    } else {
      /* 角标一律短名：这里原来直接用 MODE_NAME，会显示"只换万象 · 当前壁纸"，读着绕（2026-11-16）。 */
      setText("heroBadge", (_srcShort(mode) || MODE_NAME[mode]) + " · 当前壁纸");
    }
    $("btnOpenImg").style.display = "";
  } else {
    img.classList.remove("ready");
    img.removeAttribute("src");
    $("heroEmpty").style.display = "grid";
    setText("heroEmpty", "还没有设置过壁纸，点「立即换一张」");
    setText("heroTitle", "—");
    setText("heroSub", "");
    $("heroSub").style.display = "none";
    setText("heroBadge", "当前壁纸");
    if (_cel) { _cel.textContent = ""; _cel.title = ""; _cel.style.display = "none"; }
    var _him0 = $("heroImg"); if (_him0) { _him0.removeAttribute("title"); }
    $("btnOpenImg").style.display = "none";
  }

  /* 显示器: 2026-12-15 起把每块屏都报出来; 选图按每块屏的宽高比合闸, 不再只认主屏 */
  var scr = s.screen || {};
  var scrList = s.screens || [];
  var scrTxt = (scr.w && scr.h) ? ("主屏 " + scr.w + "×" + scr.h) : "主屏";
  if (scrList.length > 1) { scrTxt = scrList.length + " 屏 · " + scrTxt; }
  setText("chipScreen", scrTxt);
  setText("chipScreen2", scrTxt);
  var scrMore = "单屏";
  if (scrList.length > 1) {
    var scrTail = [];
    for (var _si = 0; _si < scrList.length; _si++) {
      if (scrList[_si] && !scrList[_si].primary) { scrTail.push(scrList[_si].w + "×" + scrList[_si].h); }
    }
    scrMore = scrTail.length ? ("另有 " + scrTail.join(" / ")) : "多屏";
  }
  setText("chipScreenMore", scrMore);
  /* 上次换上 / 累计换到桌面：这两个数一直在 state 里，只是以前哪都没露 */
  setText("lastSwapLine", st.lastSwap ? String(st.lastSwap).slice(0, 19) : "还没换过");
  setText("shownNum", (st.shown == null ? "—" : st.shown + " 次"));

  /* 节奏 */
  var cyc = parseInt(cfg.cycle_minutes, 10);
  if (!isNaN(cyc) && cyc > 0) cycMin = cyc;
  computeNext();
  /* 【2026-10-25 用户「这个描述应该是明天第一次开机切换」】
     必应模式下别再显示"24 小时" —— 那不是真的"下次换图点", 后台按天走:
     明天第一次开机(开机后第一轮巡检)才换成当天的新图。 */
  /* 胶囊改成倒计时，由 tick() 每秒刷新；当前档位值移到下面的说明里。 */
  setText("cycPill", "…");
  tick();
  /* 2026-11-06 用户「把图片上时间安排在这里」：上次换上时间显示在「更换节奏」卡。 */
  setText("cycLastSwap", st.lastSwap ? ("上次换上 " + String(st.lastSwap).slice(0, 16)) : "还没换过");
  setText("setCycNum", fmtCycle(cycMin));
  var chips = document.querySelectorAll(".cyc-chip");
  for (var i = 0; i < chips.length; i++){
    /* 必应模式下**一个档位都不高亮**: 高亮 24 小时会让人以为"下次就是 24 小时后" */
    chips[i].classList.toggle("on", !isBing
      && parseInt(chips[i].getAttribute("data-v"), 10) === cycMin);
  }
  var slider = $("setCyc");
  if (slider){
    slider.value = String(Math.min(240, Math.max(5, cycMin)));
    slider.disabled = isBing;
  }
  var cycRow = $("setCycChips");
  if (cycRow) cycRow.classList.toggle("locked", isBing);
  /* 【2026-10-25 用户「必应模式，时间没有锁死」】上面两行只锁了「设置」页那一排
     (setCycChips), 首页「更换节奏」卡片里那排(#cycChips, 10分/30分/1小时/4小时/12小时/24小时)
     从来没被锁 —— 必应模式下它照样能点, 点完还弹一句"间隔已改成 10 分"。
     服务端其实钉住了(core.ps1 把 cycle_minutes 强制写回 1440), 所以刷新一下又跳回 24 小时,
     看着就是"锁了个寂寞"。这里把首页那排一起灰掉, 下面点击处理里再加一道拒收。 */
  var cycRow2 = $("cycChips");
  if (cycRow2) cycRow2.classList.toggle("locked", isBing);
  var hint = isBing
    ? "必应模式：每天开机第一次换当天新图；没换成不记账，下次开机第一件事继续补换（切回聚焦模式会还原原来的间隔）"
    : "每 " + fmtCycle(cycMin) + " 换一张 · 点一下直接切；滑块到 4 小时，更长用上面的档位";
  /* 2026-12-15: 全屏程序在前台 / 用电池时后台会按着不换, 这里必须说清,
     否则用户看到倒计时归零却不动, 只会以为"又坏了"。 */
  if (s.pause && s.pause.why) {
    hint = "暂缓换图：" + s.pause.why + "（不扣库存，退出后第一轮立刻补换）· " + hint;
  }
  setText("cycHint", hint);
  setText("setCycHint", isBing ? "每天开机第一次换当天新图，没换成下次开机补换" : "每多少分钟自动换一张");
  /* 2026-11-05 用户定死: 「图库显示的张数应该在哪个模式就显示哪个模式的图片数量」。
     原来 focus / bing 都端 bing+spotlight 合计(截图里的 349), 与四个模式各管一库的口径不符。
     现在一律只报当前模式那个库的张数, 描述也写明是哪个库。 */
  var libNum = (mode === "commons") ? (cnt.commons || 0)
             : (mode === "picsum") ? (cnt.picsum || 0)
             : (mode === "bing") ? (cnt.bing || 0)
             : (cnt.spotlight || 0);
  var LIB_NAME = { focus:"聚焦库", bing:"必应库", commons:"万象库", picsum:"随拍库", wallhaven:"精选库" };
  setText("nextSub", "每 " + fmtCycle(cycMin) + " · 图库 " + libNum + " 张 · 收藏"
    + (s.favCount || 0) + " 张" + (s.local && s.local.count ? (" · 本地 " + s.local.count + " 张") : ""));

  /* 开关类 */
  $("swAuto").className = "sw" + (cfg.auto_fetch === false ? "" : " on");
  $("swFav").className = "sw" + (cfg.fav_only ? " on" : "");
  /* 2026-12-18 (GitHub #10 / #11): 跨库打散开关 + 图库密度档位 */
  if ($("swMix")) { $("swMix").className = "sw" + (cfg.mix_pool ? " on" : ""); }
  applyDensity(cfg.gallery_density);
  ["standard", "large"].forEach(function (d) {
    var el = $("den" + (d === "large" ? "Large" : "Std"));
    if (el) el.classList.toggle("on", (cfg.gallery_density || "standard") === d);
  });
  $("swFit").className = "sw" + (cfg.art_fit_mode === "off" ? "" : " on");
  /* 2026-12-15: 这两个开关默认开, 只有明确写 off 才算关 */
  if ($("swPauseFull")) { $("swPauseFull").className = "sw" + (cfg.pause_fullscreen === "off" ? "" : " on"); }
  if ($("swPauseBatt")) { $("swPauseBatt").className = "sw" + (cfg.pause_battery === "off" ? "" : " on"); }
  var dkOn = cfg.desktop_shortcut !== "off";
  var dk = s.desktop || {};
  $("swDesk").className = "sw" + (dkOn ? " on" : "");
  setText("deskHint", !dkOn
    ? "当前：没有桌面图标（打开会在原来的位置重建）"
    : (dk.exists ? ("当前：图标在 " + (dk.path || "")) : "配置是开，但桌面上找不到图标 —— 关一次再开就会重建"));
  $("swAutoStart").className = "sw" + (au.startup ? " on" : "");
  setText("autoHint", au.startup
    ? (au.daemon ? "开着 · 后台正在跑" : "开着 · 这次开机没跑起来，点一下会拉起来")
    : "关 = 登录后不会自己换");

  /* 模式：四个 chip 按当前 mode 高亮 */
  ["focus", "bing", "commons", "picsum"].forEach(function (m) {
    var el = $("mode" + (m.charAt(0).toUpperCase() + m.slice(1)));
    if (el) el.classList.toggle("on", mode === m);
  });
  var modeHintTxt = {
    focus:   "当前是「只换聚焦」：只换 Windows 聚焦图，不掺必应、万象、随拍；按间隔自动轮换",
    bing:    "当前是必应模式：每天开机第一次换当天必应图，没换成下次开机补换；不抓聚焦、不按间隔轮换",
    commons: "当前是万象模式：只在万象图库里独立循环，按间隔自动轮换",
    picsum:  "当前是随拍模式：只在随拍图库里独立循环，按间隔自动轮换"
  }[mode] || "";
  setText("modeHint", modeHintTxt);

  /* 下拉 / 数字 */
  $("selRes").value = (cfg.resolution_mode === "uhd") ? "uhd" : "auto";
  $("selStyle").value = cfg.wallpaper_style || "fill";
  /* 还原原值那条: 有没有记录由后端说, 页面不自己猜 (2026-10-25 补入口) */
  var sty = s.style || {};
  setText("origHint", sty.hasOrig
    ? ("记着的原值：" + (sty.orig || "（读不出来）") + " —— 还原后以后换图不再动它")
    : "程序还没改过这个值，没什么要还原的");
  var brs = $("btnRestoreStyle");
  if (brs) brs.disabled = !sty.hasOrig;
  setNum("numLib", cfg.lib_cap == null ? 200 : cfg.lib_cap);
  setNum("numBing", cfg.bing_cap == null ? 200 : cfg.bing_cap);
  setNum("numRound", cfg.spotlight_per_cycle == null ? 6 : cfg.spotlight_per_cycle);
  setNum("numTimeout", cfg.src_timeout_sec == null ? 90 : cfg.src_timeout_sec);
  setNum("numRoundCap", cfg.fetch_round_cap == null ? 6 : cfg.fetch_round_cap);
  setNum("numDayCap", cfg.fetch_day_cap == null ? 20 : cfg.fetch_day_cap);
  setNum("numRecycle", cfg.recycle_min_days == null ? 30 : cfg.recycle_min_days);

  /* 统计: 图库那张卡按当前模式显示"正在轮的那个库", 独立模式别再端必应+聚焦的数字 */
  setText("statLib", libNum);
  setText("statLibDesc", LIB_NAME[mode] || "聚焦库");
  setText("statFav", (s.favCount || 0));
  setText("statQueue", (st.queue == null ? "—" : st.queue));
  setText("statDl", (au.dlTotal || 0));
  setText("queueNum", (st.queue == null ? "—" : (st.queue + " 张")));
  /* 2026-11-06: 「库里有多少」那一行已删 —— 当前模式张数在顶部统计卡、副标题里各报一次，
     库容条又全列一遍，三处重复。这里不再单独报一遍。 */
  setText("poolLine", (s.pool && s.pool.line) ? s.pool.line : "—");
  setText("dlTotal", (au.dlTotal || 0) + " 张");
  setText("strangers", (au.strangers || 0) + " 张");

  /* 本地文件夹图源 */
  var local = s.local || {};
  /* 2026-11-06 用户截着「未启用 —」问「怎么启用」：入口就在下一行的「选目录…」，
     光写「未启用」看不出下一步。未启用时直接把动作写在这行上。 */
  setText("localDir", local.dir ? local.dir : "未启用 · 点下面「选目录…」启用");
  setText("localCount", local.dir ? (local.count + " 张") : "—");
  var lc = $("libLocalChip");
  if (lc) lc.style.display = local.dir ? "" : "none";

  /* 库容五条：把上面「图库上限 / 必应库上限」两个输入框和实际张数画成看得见的进度。
     上限填 0 是不限，画一小截灰条而不是空条，免得看着像"没数据"。
     2026-11-06 补齐万象 / 随拍：HTML 里两行早就加了，后端 Get-BwPanelState 也一直回
     counts.commons / counts.picsum 与 srcCaps(上限统一跟随图库上限，0=不限)，
     但这里漏了两次调用，面板上就一直显示「—」。四个图源必须同口径。 */
  function capLine(barId, numId, used, cap, off){
    var b = $(barId), n = $(numId);
    if (!b || !n) return;
    var u = +used || 0, c = +cap || 0;
    b.className = "";
    if (off) { b.style.width = "0%"; n.textContent = "未启用"; return; }
    if (!c) { b.style.width = "10%"; n.textContent = u + " 张 · 不限"; return; }
    b.style.width = Math.max(2, Math.min(100, Math.round(u * 100 / c))) + "%";
    if (u >= c) b.className = "full";
    n.textContent = u + " / " + c + " 张";
  }
  capLine("capBingBar", "capBing", cnt.bing, cfg.bing_cap, false);
  capLine("capSpotBar", "capSpot", cnt.spotlight, cfg.lib_cap, false);
  var sc = s.srcCaps || {};
  /* 2026-11-06 上限统一: 两个新源跟随「图库上限」(lib_cap), 兜底也用同一个值,
     不再写死 100 —— 老后端没回 srcCaps 时也不会显示成和聚焦不一样的数字。 */
  var capFallback = (cfg.lib_cap == null ? 200 : cfg.lib_cap);
  capLine("capCommonsBar", "capCommons", cnt.commons, (sc.commons == null ? capFallback : sc.commons), false);
  capLine("capPicsumBar",  "capPicsum",  cnt.picsum,  (sc.picsum  == null ? capFallback : sc.picsum),  false);
  capLine("capWallhavenBar", "capWallhaven", cnt.wallhaven, (sc.wallhaven == null ? capFallback : sc.wallhaven), false);
  capLine("capLocalBar", "capLocal", local.count, 0, !local.dir);
  /* 当前模式那一行高亮：接替被删掉的「库里有多少」，指明正在轮的是哪个库 */
  var capRows = { bing:"capRowBing", focus:"capRowSpot", commons:"capRowCommons", picsum:"capRowPicsum", wallhaven:"capRowWallhaven" };
  for (var ck in capRows) {
    var cel = $(capRows[ck]);
    if (cel) cel.className = "capline" + (ck === mode ? " cur" : "");
  }

  /* 版本 / 目录 */
  setText("versionLine", "脚本 v" + (s.scriptVer || "?") + " / 主程序 v" + (s.launcherVer || "?"));
  setText("dirsLine", s.dataDir || (s.dirs && s.dirs.base) || "—");
  setText("libCount", "已显示 " + G.items.length + " 张" + (G.fav ? " · 只看收藏" : ""));

  /* 收藏按钮状态 */
  var favNames = (s.favorites || []).map(function(x){ return x.name; });
  var curName = baseName(p);
  var isFav = favNames.indexOf(curName) >= 0;
  setText("btnFav", isFav ? "已收藏 ✓" : "收藏");
  $("btnFav").classList.toggle("on", isFav);

  /* 最近换过 */
  renderHistory(s.history || [], curName);

  /* 日志 */
  renderLog(s.log || []);

  /* 出处清单展开着、模式却切了: 自动换成新库那一批, 不留着上一个库的清单 */

  tick();
}

/* 「最近动作」的框只有 7 行高，服务端一次给 30 条日志、长行还要折行 —— 内容比框高是常态。
   以前渲染完停在顶部，等于把最新那条藏在滚动条下面：用户想看「刚刚发生了什么」得自己滚，
   而截图里被横切半截的正是最新那条。所以填完把滚动条钉到底；用户往上翻旧行时不抢他的位置
   （滚回底部就恢复跟随）。 */
var LOG_FOLLOW = true;
function renderLog(lines){
  var lg = $("logBox");
  if (!lg) return;
  lg.replaceChildren();
  (lines || []).forEach(function(line){
    var d = document.createElement("div");
    d.textContent = line;
    lg.appendChild(d);
  });
  if (!lines || !lines.length) lg.textContent = "—";
  if (LOG_FOLLOW) lg.scrollTop = lg.scrollHeight;
  fitLog();
  /* 网格等高是这一帧之后才最终定下来的，再量一次才吃得满 */
  if (window.requestAnimationFrame) window.requestAnimationFrame(function(){ fitLog(); });
}
/* 日志框高度 = 卡片里剩下的空间，但**只能按整行(18px)取整**：
   一旦底边落在行中间，最后一条又被横切半截（见 .log 那段注释，别再走回头路）。
   卡片在等高网格里会被邻居撑高，这块空白与其留着，不如给日志多看几行。
   2026-10-25（用户："日志框再往下拉"）：上一版只写 maxHeight，而 max-height 只能**封顶**、
   不能把内容少的框撑大 —— 于是框一直是 8 行（内容自己就那么高），卡片下面空出一截。
   改成写真实 height，并且量之前先把框压回最小值（见函数里那段注释）。 */
function fitLog(){
  var lg = $("logBox");
  if (!lg || !lg.closest) return;
  var card = lg.closest(".card");
  if (!card || !card.offsetWidth) return;   /* 不在「设置」屏时全是 0，量了也白量 */
  var row = lg.parentElement;
  var head = row && row.querySelector(".txt");
  if (!head) return;
  var MIN = 7, MAX = 20;
  /* 先退到"最小框"再量，不能退 auto：退 auto 时卡片按 30 条日志的完整高度把自己撑到一千多
     像素，等高网格的行高跟着涨，量出来的"剩余空间"永远大于上限 —— 空白只是从这张卡挪到
     隔壁那张卡。退到最小值量到的才是邻居真正给得起的空间，一次填平，也不会自增。 */
  lg.style.maxHeight = "none";
  lg.style.height = (MIN * 18 + 2) + "px";
  var cs = getComputedStyle(card);
  var rs = getComputedStyle(row);
  var pad = (parseFloat(cs.paddingBottom) || 0) + (parseFloat(rs.paddingBottom) || 0);
  var avail = card.getBoundingClientRect().bottom - pad - head.getBoundingClientRect().bottom - 4;
  var n = Math.floor((avail - 2) / 18);
  if (!(n >= MIN)) n = MIN;
  if (n > MAX) n = MAX;
  var h = (n * 18 + 2) + "px";
  lg.style.height = h;
  lg.style.maxHeight = h;
  if (LOG_FOLLOW) lg.scrollTop = lg.scrollHeight;
}
window.addEventListener("resize", function(){ fitLog(); });
(function(){
  var lg = $("logBox");
  if (!lg) return;
  lg.addEventListener("scroll", function(){
    LOG_FOLLOW = (lg.scrollHeight - lg.scrollTop - lg.clientHeight) < 8;
  }, {passive: true});
})();
function setNum(id, v){
  var e = $(id);
  if (!e) return;
  if (document.activeElement === e) return;
  e.value = v;
}

/* ── 缩略图 ── */
function mkBtn(text, cls, onClick){
  var b = document.createElement("button");
  b.type = "button";
  b.className = "btn " + (cls || "");
  b.textContent = text;
  b.addEventListener("click", function(e){ e.stopPropagation(); onClick(); });
  return b;
}
/* 「今天」的 yyyy-MM-dd，用来判断换图角标该显示时间还是日期 */
function todayKey(){
  var n = new Date();
  var p = function(x){ return (x < 10 ? "0" : "") + x; };
  return n.getFullYear() + "-" + p(n.getMonth() + 1) + "-" + p(n.getDate());
}
function tileFor(it, opt){
  var f = document.createElement("figure");
  var cur = (opt && opt.currentName) || "";
  var isSel = !!(cur && sameName(it.name, cur));
  f.className = "tile" + (isSel ? " sel" : "");
  f.title = it.name || "";
  f.setAttribute("data-name", it.name || "");
  var im = document.createElement("img");
  im.loading = "lazy";
  im.decoding = "async";
  im.alt = "";
  im.src = it.thumb || wallUrl(it.path);
  /* 2026-10-24 用户要求：加载不出来的（文件已不在库里）直接过滤掉，不留灰块 */
  im.onerror = function(){ if (f.parentNode) f.parentNode.removeChild(f); };
  f.appendChild(im);
  var bn = parseName(it.name);
  var d = document.createElement("span");
  d.className = "tile-d";
  // 【2026-10-25 用户「描述显示不一致」】「最近换过」这一排的角标原来取的是**文件名里的日期**
  // （聚焦图 = 微软那张图自己的发布日期），于是标题写"最近换过"、角标却是"这图是哪年的"，
  // 两个口径混在一排里看着就是错的。现在：有"换上时间"(it.at，服务端从 hist_at 带出来)
  // 就角标写换上的月-日、悬停 tooltip 补一句完整时间；没有才退回图片日期。
  // 图库/收藏那两排没有"换上时间"这个概念，仍然显示图片自己的日期，不受影响。
  if (it.at && /^\d{4}-\d{2}-\d{2}/.test(String(it.at))) {
    var at = String(it.at);
    // 【2026-10-25 收尾】角标先做成"换上的月-日"，但这一排天天都是当天换的几张，
    // 四个格子全写"10-25"等于没写、看不出先后。改成：今天的显"时:分"，
    // 更早的显"月-日"，悬停 tooltip 仍是完整的"换上于 yyyy-MM-dd HH:mm"。
    d.textContent = (at.slice(0, 10) === todayKey()) ? at.slice(11, 16) : at.slice(5, 10);
    f.title = (it.name || "") + " · 换上于 " + at.slice(0, 16);
  } else {
    d.textContent = bn.date ? bn.date.slice(5) : displayName(it).slice(0, 12);
  }
  f.appendChild(d);
  /* 2026-11-05: 图片名字直接写在缩略图上, 不用把鼠标挪上去等 tooltip */
  var nmEl = document.createElement("span");
  nmEl.className = "tile-n";
  nmEl.textContent = displayName(it);
  f.appendChild(nmEl);
  if (it.fav){
    var star = document.createElement("span");
    star.className = "tile-star";
    star.textContent = "★";
    f.appendChild(star);
  }
  /* 2026-11-06 用户「动作全交给按钮」: 缩略图本身不再点一下就换壁纸,
     也不再可聚焦/回车触发; 三个安全动作(设为壁纸/收藏/原图)只走下方按钮。 */
  var acts = document.createElement("div");
  acts.className = "tile-acts";
  acts.appendChild(mkBtn("设为壁纸", "primary", function(){ useItem(it); }));
  acts.appendChild(mkBtn(it.fav ? "取消收藏" : "收藏", "", function(){ toggleFav(it); }));
  acts.appendChild(mkBtn("原图", "ghost", function(){ openOriginal(it); }));
  f.appendChild(acts);
  return f;
}
/* 【2026-10-25 用户「必应模式下 最近换过 浏览框也应该切换到必应图库」】
   这一排原来不分库: 切到必应模式以后, 名单里压着的还是上一阵子按间隔轮下来的聚焦图,
   看着就是"必应模式却给我看聚焦的旧图"。
   现在的口径:
     · 必应模式 —— **必应图库里最近的几张**(按文件名日期, 当前这张排第一并带换上时刻),
       一张聚焦图都不混进来; 历史只用来给同名条目补"换上时间"(见 renderHistory)。
     · 聚焦模式 —— 本来就是两库混着轮, 照旧按换上时间给 4 张。
   必应图库那份 60 秒最多拉一次(拉回来只重画这一排, 不整页刷新)。 */
var BING_FILL = { at: 0, rows: [], busy: false };
/* 必应图库按**文件名里的日期**排 —— 这是"必应哪天发的图", 用户认的就是这个。
   服务端给的是按文件修改时间, 补回来的老存档(下载于今天)会把 2023 年那些顶到前面,
   用户截图里 2023-01 的归档图排在最前就是这个原因。 */
function bingNameDate(n){
  var m = String(n || "").match(/^(\d{4}-\d{2}-\d{2})/);
  return m ? m[1] : "";
}
function bingGalleryOrdered(arr){
  var list = (arr || []).slice();
  list.sort(function(a, b){
    var da = bingNameDate(a && a.name), db = bingNameDate(b && b.name);
    if (da && db && da !== db) return da < db ? 1 : -1;
    if (da && !db) return -1;
    if (!da && db) return 1;
    return (Number(b && b.ts) || 0) - (Number(a && a.ts) || 0);
  });
  return list;
}
function bingFillRows(){
  var now = Date.now();
  if (BING_FILL.busy || (now - BING_FILL.at) < 60000) return BING_FILL.rows;
  BING_FILL.busy = true;
  BING_FILL.at = now;
  /* 40 张: 排序在页面上做, 取太少(原来 8 张)的话, 一次补档就能把最近几天的图挤出窗口。 */
  fetch("/?panel=gallery&src=bing&take=40", { cache: "no-store" })
    .then(function(r){ return r.ok ? r.json() : []; })
    .then(function(arr){
      BING_FILL.busy = false;
      if (arr && arr.length){
        BING_FILL.rows = bingGalleryOrdered(arr);
        if (S) renderHistory(S.history || [], baseName((S.st && S.st.lastWall) || ""));
      }
    })
    .catch(function(){ BING_FILL.busy = false; });
  return BING_FILL.rows;
}
function renderHistory(list, curName){
  var box = $("hist");
  if (!box) return;
  list = list || [];
  var mode = curMode();
  var isBing = (mode === "bing");
  var rows = [], seen = {};
  /* 【2026-10-25 二次修正 · 用户截图】必应模式下把"过去 30 分钟轮换记下的必应条目"端上来还不够:
     他截图里那四张(企鹅/圣丹斯/白沙/树木)确实是必应库里的图, 但都是 2023 年的**归档**,
     是聚焦模式轮换时被换过的, 看着跟必应每日一图完全不是一回事。
     现在的口径: 这一排 = **必应图库里最近的几张**(按文件名日期), 当前这张带换上时间;
     历史只用来给同名条目补"换上时间", 以及图库清单还没回来时先顶一格不空白。 */
  function add(it, at){
    /* 去扩展名再比: state.json 的"看过"名单记的是不带扩展名的名字, 图库清单带 .jpg,
       不去掉就永远对不上 —— 当前这张换上的时刻(20:42)就补不到角标上。 */
    var k = String((it && it.name) || "").replace(/\.[a-z0-9]+$/i, "").toLowerCase();
    if (!k || seen[k] || rows.length >= 4) return;
    seen[k] = 1;
    rows.push({ name: it.name, display: it.display, path: it.path || "", thumb: it.thumb || "", src: it.src || "", at: at || "" });
  }
  var atMap = {};
  for (var i = 0; i < list.length; i++){
    var h = list[i];
    if (h && h.src === "bing") {
      atMap[String(h.name || "").replace(/\.[a-z0-9]+$/i, "").toLowerCase()] = (h.at || "");
    }
  }
  /* 独立模式: 「最近换过」也只看自己那个库, 不串别的模式的图 */
  if (mode === "commons" || mode === "picsum"){
    for (var k5 = 0; k5 < list.length; k5++){
      var h5 = list[k5];
      if (h5 && h5.src === mode) add(h5, h5.at);
    }
  } else if (isBing){
    var fill = bingFillRows();
    for (var j = 0; j < fill.length; j++){
      var f = fill[j];
      var fk = String(f.name || "").replace(/\.[a-z0-9]+$/i, "").toLowerCase();
      add(f, atMap[fk] || "");
    }
    if (rows.length < 4){
      /* 图库清单是异步来的: 首次打开这一下先用必应历史顶住(有内容就不闪空),
         清单回来后 bingFillRows 会重画这一排。 */
      for (var k2 = 0; k2 < list.length; k2++){
        var h2 = list[k2];
        if (h2 && h2.src === "bing") add(h2, h2.at);
      }
    }
  } else {
    for (var k3 = 0; k3 < list.length; k3++){ add(list[k3], list[k3] && list[k3].at); }
  }
  // 【2026-10-25】服务端已改成"从最新的一条往前给"，这里只取一行（4 张）。
  // 原来一行 6 张：单张只有 112px 宽，悬停那排「设为壁纸/收藏/原图」按钮塞不下、
  // 直接溢出到隔壁格，用户截图反馈"文字比例不和谐"。改成 4 张后单张约 170px，
  // 与下方图库 .gallery 的格子（minmax(152px)）同一量级，按钮和图的比例就顺了。
  box.replaceChildren();
  rows.forEach(function(it){
    // 有"换上时间"就角标写换上的时刻/月日；没有(图库里最近但本机没换过)就退回图片日期。
    // src 带上这张图真正的归属库, 后端 use/fav/del 才能"指哪打哪"; 不能再写死成 hist。
    var f = tileFor({ name: it.name, display: it.display, path: it.path || "", thumb: it.thumb || "",
                      fav: false, src: it.src || "", at: it.at || "" },
                    { currentName: curName });
    box.appendChild(f);
  });
  $("histEmpty").style.display = rows.length ? "none" : "";
  if (!rows.length) setText("histEmpty",
    isBing ? "必应图库还是空的 —— 补几张新图之后这里就有了"
    : ((mode === "commons" || mode === "picsum") ? (MODE_NAME[mode] + "图库还是空的 —— 换几张之后这里就有了") : "还没有换过图"));
}

/* ── 动作 ── */
/* 2026-11-05 用户「图库里的图片，不管任何模式都能当壁纸，应该划分开」:
   模式与图库口径对齐 —— 手动切模式、或从图库点一张别的库的图(后端自动归模式),
   图库筛选都跟着切到那个库, 不让"随拍模式里翻着万象的图"这种混搭出现。 */
function setLibSrcForMode(m){
  var want = ({ focus:"spotlight", bing:"bing", commons:"commons", picsum:"picsum", wallhaven:"wallhaven" })[m] || m;
  var chips = document.querySelectorAll(".lib-chip[data-src]");
  var hit = null;
  Array.prototype.forEach.call(chips, function(c){ if (c.getAttribute("data-src") === want) hit = c; });
  if (!hit) return;
  Array.prototype.forEach.call(chips, function(c){ c.classList.remove("on"); });
  hit.classList.add("on");
  G.src = want;
  loadGallery(true);
}
function useItem(it){
  if (busy) return;
  busy = true;
  api("use", { name: it.name, src: it.src }).then(function(j){
    busy = false;
    var sw = j && j.modeSwitched;
    var shown = displayName(it);
    toast(j && j.ok
      ? ((sw ? ("已切到" + MODE_NAME[sw] + "，并设为壁纸：") : "已设为壁纸：") + shown)
      : "没设上，稍后再点一次", !(j && j.ok));
    if (j && j.ok){
      if (sw) setLibSrcForMode(sw);
      markCurrent(it.name);
      /* 【2026-10-25】markCurrent 只挪了格子的选中框, 上面那张「当前壁纸」大卡还是旧图 ——
         用户报的"预览图没锁定当前壁纸"有一半是这个。拉一次状态, 大卡/角标/最近换过一起对上。 */
      refresh(false);
    }
  }, function(){ busy = false; });
}
function toggleFav(it){
  if (busy) return;
  busy = true;
  api(it.fav ? "unfav" : "fav", { name: it.name, src: it.src }).then(function(j){
    busy = false;
    if (j && j.ok === false) return;
    toast(it.fav ? "已取消收藏" : "已收藏");
    if (G.fav) loadGallery(true);
    else { it.fav = !it.fav; refreshTileStars(); }
  }, function(){ busy = false; });
}
/* 2026-11-05 用户「收藏的图片，删除不了」: 图库里给每张图一个删除入口。
   收藏过的图以前被库容淘汰逻辑保护, 又没有任何手动删除按钮 —— 现在统一走后端 del,
   移进回收站(可还原), 收藏 / 队列 / 看过名单一起清掉。 */
function delItem(it){
  if (busy) return;
  if (!window.confirm("把这张图移进回收站？\n可以在「已看过」文件夹里找回。")) return;
  busy = true;
  api("del", { name: it.name, src: it.src }).then(function(j){
    busy = false;
    if (j && j.ok === false) { toast("删不掉：" + (j.msg || "稍后再试"), true); return; }
    toast("已移进回收站，可在「已看过」里找回");
    refresh(false);
    loadGallery(true);
  }, function(){ busy = false; toast("删除失败，稍后再试", true); });
}
function openOriginal(it){
  /* 2026-11-06 用户「三个按钮必须指哪打开哪里，不能指向图片缩略图」:
     「原图」只认磁盘上那张真图(带令牌的 /api/wall, 服务端还有目录白名单)。
     列表里的 <img> 才用缩略图地址显示; 按钮一律不碰它, 取不到路径就明说,
     绝不静默改成打开一张缩放图糊弄过去。 */
  if (it.path) { window.open(wallUrl(it.path), "_blank", "noopener"); return; }
  /* 最近换过 / 收藏那几排只带文件名: 走带令牌的原图直链(同样回磁盘真图字节),
     不退回缩略图地址, 也不让按钮点了没反应。 */
  if (it.name) {
    window.open("/?panel=orig&t=" + encodeURIComponent(TOKEN) + "&name=" + encodeURIComponent(it.name)
      + "&src=" + encodeURIComponent(it.src || ""), "_blank", "noopener");
    return;
  }
  toast("这张图找不到原文件，刷新下图库再试", true);
}
function markCurrent(name){
  var tiles = document.querySelectorAll(".gallery .tile, .thumbs .tile");
  for (var i = 0; i < tiles.length; i++){
    tiles[i].classList.toggle("sel", sameName(tiles[i].getAttribute("data-name"), name));
  }
}
function refreshTileStars(){
  /* 只更新星标, 不重拉列表 */
  var box = $("lib");
  var tiles = box.querySelectorAll(".tile");
  for (var i = 0; i < tiles.length; i++){
    var nm = tiles[i].getAttribute("data-name");
    var it = null;
    for (var k = 0; k < G.items.length; k++){ if (G.items[k].name === nm){ it = G.items[k]; break; } }
    if (!it) continue;
    var star = tiles[i].querySelector(".tile-star");
    if (it.fav && !star){
      var s = document.createElement("span");
      s.className = "tile-star";
      s.textContent = "★";
      tiles[i].appendChild(s);
    } else if (!it.fav && star){
      tiles[i].removeChild(star);
    }
    var fb = tiles[i].querySelector(".tile-acts .btn:not(.primary):not(.ghost)");
    if (fb) fb.textContent = it.fav ? "取消收藏" : "收藏";
  }
}

/* ── 图库 ── */
function galleryUrl(){
  /* 2026-11-06: 带上令牌, 服务端才回每张图的真实路径(免令牌调用照旧不回路径)。
     有了路径, 「原图」直接打开磁盘真图, 不再指向缩略图地址。 */
  var q = "/?panel=gallery&t=" + encodeURIComponent(TOKEN) + "&src=" + encodeURIComponent(G.src) + "&skip=" + G.skip + "&take=48";
  if (G.fav) q += "&fav=1";
  return q;
}
function loadGallery(reset){
  if (reset){ G.skip = 0; G.items = []; $("lib").replaceChildren(); }
  G.more = false;
  /* 2026-11-06 用户截图(万象"空库"): 切库那一瞬间, 旧库的计数还挂在头上
     (「已显示 25 张」其实是随拍库的), 格子已清空, 空态提示又被原来这行 hide 藏掉
     —— 一整块空白看着就像坏了。其实数据马上就到(日志为证: 截图 10 秒后用户就
     点中了万象的图设成壁纸)。现在一进加载先摆出「正在读取」的姿态: 计数改读取中、
     空态框显示"正在读取图库…"(只在重读时), 「加载更多」先藏掉免得上一库的按钮
     残留; 读完立刻被真实内容覆盖, 出错仍走原来的错误提示。 */
  setText("libCount", "正在读取…");
  if (reset){
    $("libEmptyText").textContent = "正在读取图库…";
    $("libEmpty").style.display = "";
    $("libMoreWrap").style.display = "none";
  }
  return fetch(galleryUrl(), { cache: "no-store" })
    .then(function(r){
      if (!r.ok) throw new Error("HTTP " + r.status);
      return r.json();
    })
    .then(function(arr){
      if (!arr || !arr.length) {
        G.loaded = true;
        G.more = false;
        if (!G.items.length){
          $("libEmpty").style.display = "";
          setText("libEmptyText", G.fav ? "还没有收藏。在当前页点「收藏」，或者在这里的缩略图上点「收藏」"
                                        : "这个库还没有图（自动换图或点「补几张新图」之后就会有了）");
        }
      } else {
        G.loaded = true;
        arr.forEach(function(it){ G.items.push(it); });
        G.skip += arr.length;
        G.more = arr.length >= 48;
        $("libEmpty").style.display = "none";
        var box = $("lib");
        var cur = baseName(S && S.st ? S.st.lastWall : "");
        arr.forEach(function(it){ box.appendChild(tileFor(it, { currentName: cur })); });
      }
      var shown = G.items.length;
      setText("libCount", "已显示 " + shown + " 张" + (G.fav ? " · 只看收藏" : "")
        + (G.src === "all" ? "" : " · " + ({ bing:"必应库", spotlight:"聚焦库", commons:"万象库", picsum:"随拍库", local:"本地文件夹" }[G.src] || G.src)));
      $("libMoreWrap").style.display = G.more ? "" : "none";
    })
    .catch(function(e){
      $("libEmpty").style.display = "";
      setText("libEmptyText", "图库读不出来：" + e.message + "（可以点下面重新读一次）");
      $("libMoreWrap").style.display = "none";
    });
}
Array.prototype.forEach.call(document.querySelectorAll(".lib-chip"), function(chip){
  chip.addEventListener("click", function(){
    Array.prototype.forEach.call(document.querySelectorAll(".lib-chip"), function(c){ c.classList.remove("on"); });
    chip.classList.add("on");
    G.src = chip.getAttribute("data-src");
    loadGallery(true);
  });
});
$("libFav").addEventListener("click", function(){
  G.fav = !G.fav;
  $("libFav").classList.toggle("on", G.fav);
  setText("libFav", G.fav ? "只看收藏 ✓" : "只看收藏");
  loadGallery(true);
});
$("libReload").addEventListener("click", function(){ loadGallery(true); });
$("libOpenDir").addEventListener("click", function(){
  /* 按图库当前筛的源打开它自己的文件夹；「全部」打开四个库共同的上级目录。
     原来这里只认 聚焦/本地/必应, 切到万象或随拍会误开必应库。 */
  var src = G.src;
  if (src === "all") src = "base";
  api("openDir", { name: src }).then(function(j){ if(j && j.ok) toast("已打开：" + (j.path || "?") + "（端口 " + location.port + "）"); else if(j && j.error) toast(j.error, true); });
});
$("libMore").addEventListener("click", function(){ loadGallery(false); });
$("libEmptyBtn").addEventListener("click", function(){ loadGallery(true); });

/* ── 设置项绑定 ── */
function run(fn){
  if (busy) return;
  busy = true;
  fn().then(function(){ busy = false; }, function(){ busy = false; });
}
function bindSw(id, key, getVal){
  var e = $(id);
  e.addEventListener("click", function(){
    run(function(){ return api("set", { key: key, value: getVal() }).then(function(){ toast("已保存"); }); });
  });
}
bindSw("swAuto", "auto_fetch", function(){ return S && S.cfg && S.cfg.auto_fetch === false ? "true" : "false"; });
bindSw("swFav", "fav_only", function(){ return S && S.cfg && S.cfg.fav_only ? "false" : "true"; });
/* 2026-12-18: 跨库打散(收藏 + 必应 + 各图源混着随机轮), 当前是关就写成开, 反之写关 */
bindSw("swMix", "mix_pool", function(){ return S && S.cfg && S.cfg.mix_pool ? "false" : "true"; });
bindSw("swFit", "art_fit_mode", function(){ return S && S.cfg && S.cfg.art_fit_mode === "off" ? "on" : "off"; });
/* 2026-12-15: 全屏 / 电池两条省资源开关, 与上面的写法一致: 当前不是 off 就写成 off */
bindSw("swPauseFull", "pause_fullscreen", function(){ return S && S.cfg && S.cfg.pause_fullscreen === "off" ? "on" : "off"; });
bindSw("swPauseBatt", "pause_battery", function(){ return S && S.cfg && S.cfg.pause_battery === "off" ? "on" : "off"; });

/* 桌面快捷方式: 真建 / 真删, 所以关之前问一句 */
$("swDesk").addEventListener("click", function(){
  var on = !!(S && S.cfg && S.cfg.desktop_shortcut !== "off");
  var dk = (S && S.desktop) || {};
  if (on){
    var where = dk.path ? dk.path : "桌面";
    if (!confirm("关掉桌面快捷方式会把文件删掉：\n\n" + where +
      "\n\n如果你把这个文件夹挂在任务栏的「工具栏」上，那个入口也会一起消失。\n确定要关吗？")) return;
  }
  run(function(){
    return api("set", { key: "desktop_shortcut", value: on ? "off" : "on" }).then(function(j){
      toast((j && j.note) ? j.note : (on ? "已关闭桌面快捷方式" : "已打开桌面快捷方式"), !(j && j.ok));
    });
  });
});
$("swAutoStart").addEventListener("click", function(){
  var on = !!(S && S.auto && S.auto.startup);
  run(function(){
    return api("autostart", { value: on ? "off" : "on" }).then(function(j){
      toast((j && j.note) || "已处理", !(j && j.ok));
    });
  });
});

$("selRes").addEventListener("change", function(){
  var v = this.value;
  run(function(){ return api("set", { key: "resolution_mode", value: v }).then(function(){ toast("画质档已保存"); }); });
});
$("selStyle").addEventListener("change", function(){
  var v = this.value;
  run(function(){ return api("set", { key: "wallpaper_style", value: v }).then(function(){ toast("填充方式已保存"); }); });
});
/* 2026-10-25 补：把「还原我原来的填充方式」接上后端。
   后端 Restore-BwStyleOrig 会写回注册表那两个值、把设置里那一档对齐, 再把当前这张重设一次立刻生效。
   没记录时按钮是灰的, 这里再挡一道 —— 老标签页 / 状态还没刷新过来的情况下也不至于白点一次。 */
$("btnRestoreStyle").addEventListener("click", function(){
  var sty = (S && S.style) || {};
  if (!sty.hasOrig) { toast("程序还没改过这个值，没什么要还原的", true); return; }
  if (!confirm("要把桌面的「填充方式」还原成你原来的值：\n\n" + (sty.orig || "") +
               "\n\n还原以后换图不会再动它（除非你在上面自己重新选一档）。")) return;
  run(function(){
    return api("restore_style").then(function(j){
      toast((j && j.note) ? j.note : (j && j.ok ? "已还原" : "没还原成功"), !(j && j.ok));
    });
  });
});
function bindNum(id, key){
  $(id).addEventListener("change", function(){
    var v = $(id).value;
    run(function(){ return api("set", { key: key, value: v }).then(function(){ toast("已保存"); }); });
  });
}
bindNum("numLib", "lib_cap");
bindNum("numBing", "bing_cap");
bindNum("numRound", "spotlight_per_cycle");
bindNum("numTimeout", "src_timeout_sec");
bindNum("numRoundCap", "fetch_round_cap");
bindNum("numDayCap", "fetch_day_cap");
bindNum("numRecycle", "recycle_min_days");

/* 节奏: 滑块 + 档位 */
/* 必应模式下"间隔"这一组控件的统一拒收: 界面已经整排置灰点不动了, 这里再兜一层,
   是因为旧标签页(数据是几分钟前那一份)或者刚点完还没刷新的瞬间仍可能发出去,
   而服务端只会钉回 1440 —— 前端要是还弹一句"间隔已改成 10 分", 就是骗人。 */
function bingLocked(){
  if (curMode() !== "bing") return false;
  toast("必应模式每天开机第一次换当天新图，不按间隔轮换；先切回「只换聚焦」才能改间隔", true);
  refresh(false);
  return true;
}
$("setCyc").addEventListener("input", function(){ setText("setCycNum", fmtCycle(parseInt(this.value, 10))); });
$("setCyc").addEventListener("change", function(){
  if (bingLocked()) return;
  var v = this.value;
  run(function(){ return api("set", { key: "cycle_minutes", value: v }).then(function(){ toast("间隔已改成 " + fmtCycle(parseInt(v, 10))); refresh(false); }); });
});
Array.prototype.forEach.call(document.querySelectorAll(".cyc-chip"), function(chip){
  chip.addEventListener("click", function(){
    if (bingLocked()) return;
    var v = chip.getAttribute("data-v");
    run(function(){ return api("set", { key: "cycle_minutes", value: v }).then(function(){ toast("间隔已改成 " + fmtCycle(parseInt(v, 10))); refresh(false); }); });
  });
});

/* 当前轮换模式: 显式 wallpaper_mode 优先, 老配置只有 bing_only 时推导 */
function curMode(){
  var cfg = (S && S.cfg) || {};
  if (cfg.wallpaper_mode){
    var m = ("" + cfg.wallpaper_mode).toLowerCase();
    if (m === "focus" || m === "bing" || m === "commons" || m === "picsum" || m === "wallhaven") return m;
  }
  return cfg.bing_only ? "bing" : "focus";
}
var MODE_NAME = { focus:"只换聚焦", bing:"只换必应", commons:"只换万象", picsum:"只换随拍", wallhaven:"只换精选" };
/* 更换模式: 切过去后端会清空旧队列、按新模式重洗, 并当场换一张 */
function setMode(m){
  var cur = curMode();
  if (cur === m){ toast("已经是" + MODE_NAME[m]); return; }
  run(function(){
    return api("set", { key: "wallpaper_mode", value: m }).then(function(){
      setLibSrcForMode(m);
      toast("已切到" + MODE_NAME[m] + "：正在换一张…");
      /* 换图是后台那一轮干的, 前端这一刻拉状态还来不及。
         有上限地补拉两次(4 秒 / 12 秒), 只为把「当前壁纸」大卡对上桌面真正那张 ——
         不做持续轮询: 服务是单线程 TcpListener, 而且这一页的设计就是打开时拉一次。 */
      setTimeout(function(){ refresh(false); }, 4000);
      setTimeout(function(){ refresh(false); }, 12000);
    });
  });
}
["focus","bing","commons","picsum","wallhaven"].forEach(function(m){
  var el = $("mode" + m.charAt(0).toUpperCase() + m.slice(1));
  if (el) el.addEventListener("click", function(){ setMode(m); });
});

/* 2026-12-18 (GitHub #11): 图库密度。只切 #lib 上的 class —— 不动数据、不重拉列表、不碰换图。 */
function applyDensity(v){
  var box = $("lib");
  if (!box) return;
  box.classList.toggle("large", ("" + (v || "standard")).toLowerCase() === "large");
}
function setDensity(d){
  run(function(){
    return api("set", { key: "gallery_density", value: d }).then(function(){
      if (S && S.cfg) S.cfg.gallery_density = d;
      applyDensity(d);
      ["standard","large"].forEach(function(x){
        var el = $("den" + (x === "large" ? "Large" : "Std"));
        if (el) el.classList.toggle("on", x === d);
      });
      toast(d === "large" ? "图库换成大图，一行三四张" : "图库换回标准密度");
    });
  });
}
$("denStd").addEventListener("click", function(){ setDensity("standard"); });
$("denLarge").addEventListener("click", function(){ setDensity("large"); });

/* 补货 / 补齐 / 重置 / 换位置 */
function startJob(name, arg, tip){
  return api("job", { name: name, value: arg }).then(function(){
    toast(tip || "已在后台开始，进度看「最近动作」");
  });
}
$("jobRefill").addEventListener("click", function(){ startJob("refill", "", "开始补新图（后台）"); });
$("jobBackfill").addEventListener("click", function(){ startJob("backfill", "", "开始补漏必应（后台）"); });
$("jobArchive").addEventListener("click", function(){
  var ym = prompt("补齐哪个月？写成 2024-08 这种样子", "");
  if (!ym) return;
  if (!/^\d{4}-\d{2}$/.test(ym.trim())){ toast("年月格式不对，要 2024-08 这样", true); return; }
  startJob("archive", ym.trim(), "开始补齐 " + ym.trim() + "（后台）");
});
$("jobReset").addEventListener("click", function(){
  if (!confirm("只清下载记录，不动图片文件。\n之后可能重复下到以前看过的图，确定吗？")) return;
  startJob("resetpool", "", "已清空源池记录");
});
$("btnMoveBase").addEventListener("click", function(){
  var p = prompt("要搬到哪个目录？（会把「必应」「聚焦」两个库搬过去）\n例如 D:\\我的图片\\壁纸", "");
  if (!p) return;
  if (!confirm("确定搬到：\n" + p + "\n\n图多的时候会跑一会儿，搬完看日志确认。")) return;
  startJob("setbase", p, "开始迁移库（后台）");
});

/* 本地文件夹图源 */
$("btnLocalPick").addEventListener("click", function(){
  var p = prompt("把哪个文件夹当图源？\n（只记文件名，不搬、不复制、不删你的照片）\n例如 D:\\我的照片\\风景", "");
  if (!p) return;
  run(function(){
    return api("set", { key: "local_src_dir", value: p }).then(function(j){
      toast((j && j.ok === false) ? "这个目录没设上" : ("已接入：" + p), !(j && j.ok !== false));
    });
  });
});
$("btnLocalScan").addEventListener("click", function(){
  run(function(){
    return api("localscan").then(function(j){
      toast("扫完了" + (j && j.added != null ? ("：" + j.added + " 张进了轮换队列") : ""));
    });
  });
});
$("btnLocalOff").addEventListener("click", function(){
  if (!confirm("关掉本地文件夹图源？\n（只是不再从那个文件夹取图，你的照片一张都不会被删）")) return;
  run(function(){
    return api("set", { key: "local_src_dir", value: "" }).then(function(){ toast("已关掉本地文件夹图源"); });
  });
});
$("btnLocalOpen").addEventListener("click", function(){ api("openDir", { name: "local" }).then(function(j){ if(j && j.ok) toast("已打开：" + (j.path || "?") + "（端口 " + location.port + "）"); else if(j && j.error) toast(j.error, true); }); });

/* 顶栏与「当前」页的动作 */
$("btnSwap").addEventListener("click", function(){
  run(function(){
    var b = $("btnSwap");
    b.disabled = true;
    return api("swap").then(function(j){
      b.disabled = false;
      toast(j && j.ok ? "换好了" : "这一轮没换成，稍后再试", !(j && j.ok));
    }, function(){ b.disabled = false; });
  });
});
$("btnFav").addEventListener("click", function(){
  run(function(){
    var isFav = $("btnFav").classList.contains("on");
    return api(isFav ? "unfav" : "fav").then(function(){ toast(isFav ? "已取消收藏" : "已收藏"); });
  });
});
$("btnOpenImg").addEventListener("click", function(){
  if (S && S.st && S.st.lastWall) window.open(wallUrl(S.st.lastWall), "_blank", "noopener");
});
var od1 = $("btnOpenDir"); if (od1) od1.addEventListener("click", function(){ api("openDir", { name: "data" }).then(function(j){ if(j && j.ok) toast("已打开：" + (j.path || "?") + "（端口 " + location.port + "）"); else if(j && j.error) toast(j.error, true); }); });
$("btnOpenDir2").addEventListener("click", function(){ api("openDir", { name: "data" }); });
$("btnCheckUpd").addEventListener("click", function(){
  run(function(){
    toast("正在检查更新…");
    return api("update").then(function(j){
      toast(j && j.updated ? "已升级，重新打开控制台生效" : "已是最新版");
    });
  });
});
$("btnRefresh").addEventListener("click", function(){ refresh(true); });
/* 2026-11-06 用户「点退出控制台没反应 / 要整个程序退出后台运行」。
   后端现在写 daemon.stop 让后台守护进程一起收工, 网页服务随即关闭,
   所以这里不依赖响应(连接可能被自己关掉): 请求一发出就给明确反馈,
   并打上 BW_EXITED, 让下面的补拉/轮询别再对着已经关掉的服务发请求。 */
var BW_EXITED = false;
$("btnQuit").addEventListener("click", function(){
  BW_EXITED = true;
  toast("正在退出…");
  fetch("/api/do?t=" + encodeURIComponent(TOKEN) + "&do=quit", { cache: "no-store" })
    .then(function(){ toast("程序已退出（含后台），可以直接关掉这个标签页"); })
    .catch(function(){ toast("程序已退出（含后台），可以直接关掉这个标签页"); });
});

/* 键盘: Space 换一张 / F 收藏 / 1 2 3 切视图(Esc 从输入框退出) */
document.addEventListener("keydown", function(e){
  var tag = (e.target && e.target.tagName) ? e.target.tagName.toLowerCase() : "";
  if (tag === "input" || tag === "select" || tag === "textarea"){
    if (e.key === "Escape" && e.target.blur) e.target.blur();
    return;
  }
  if (e.key === " " || e.code === "Space"){ e.preventDefault(); $("btnSwap").click(); }
  else if (e.key === "f" || e.key === "F"){ e.preventDefault(); $("btnFav").click(); }
  else if (e.key === "1"){ showTab("now"); }
  else if (e.key === "2"){ showTab("lib"); }
  else if (e.key === "3"){ showTab("set"); }
});

/* 状态: 只在页面自己需要时拉一次, **不轮询**(服务是单线程手写 TcpListener) */
function setOffline(on, why){
  var n = $("offNote");
  if (!n) return;
  n.hidden = !on;
  var w = $("offWhy");
  if (w) w.textContent = on ? ("（" + (why || "无响应") + "）") : "";
}
function refresh(showTip){
  if (BW_EXITED) return Promise.resolve(null);   /* 退出后别再对已关的服务发请求 */
  LAST_STATE_AT = Date.now();
  return fetch("/api/state?t=" + encodeURIComponent(TOKEN), { cache: "no-store" })
    .then(function(r){ return r.json(); })
    .then(function(j){
      if (j && j.error && !j.cfg) throw new Error(j.error);
      if (!j || j.ok === false) throw new Error((j && j.error) || "服务返回了空状态");
      render(j);
      setOffline(false);
      if (showTip) toast("已刷新");
      return j;
    })
    .catch(function(e){
      /* 顶栏状态胶囊已移除；连不上服务时由内容区横幅 + toast 提示。 */
      setOffline(true, e.message);
      if (showTip) toast("刷新失败：" + e.message, true);
    });
}
try { $("offRetry").addEventListener("click", function(){ refresh(true); }); } catch (e) {}

/* 启动 */
initTheme();
refresh(false);
/* ?tab=lib / ?tab=set 可以直接打开某个视图(截图与"贴个链接给用户"都用得上) */
var mTab = String(location.search || "").match(/[?&]tab=(now|lib|set)\b/);
if (mTab) showTab(mTab[1]);
setInterval(tick, 1000);      /* 只有前端计时, 不发请求 */
/* 【2026-10-25 用户「当前预览图没有锁定当前壁纸的图像，关闭窗口[重开]才恢复」】
   这一页原来只在"打开 / 倒计时归零 / 切回前台"时拉一次状态。必应模式的倒计时是 24 小时,
   后台换图根本不看它 —— 页面上的大卡能一直停在旧图, 重开窗口才对上。
   现在每 15 秒问一次 /api/now: 服务端只 stat 一下 state.json(不读目录、不带日志),
   桌面上的图真变了才整页补拉; 没变就回几百字节。服务是单线程手写 TcpListener,
   所以只在**页面可见**时问, 两次之间至少隔 12 秒。 */
var NOW_AT = 0;
var URGENT_UNTIL = 0;
function watchCurrent(){
  if (BW_EXITED || !S || document.hidden) return;
  var now = Date.now();
  var wait = (URGENT_UNTIL > now) ? 1000 : 12000;
  if (now - NOW_AT < wait) return;
  NOW_AT = now;
  fetch("/api/now?t=" + encodeURIComponent(TOKEN), { cache: "no-store" })
    .then(function(r){ return r.ok ? r.json() : null; })
    .then(function(j){
      if (!j || j.ok !== true) return;
      var st = (S && S.st) || {};
      /* 名字白名单改了也要刷新: 否则桌面没换图时探针一直回旧值, 图库快照不会更新。 */
      /* 2026-11-09 「手动选图后还延续上一张的更换节奏」: 权威时刻变了也要重拉状态。 */
      if ((j.wall && j.wall !== (st.lastWall || "")) ||
          (j.swap && j.swap !== (st.lastSwap || "")) ||
          (j.nameVer && String(j.nameVer) !== String((S && S.nameVer) || "0")) ||
          (Number(j.nextAt || 0) !== Number((S && S.nextSwapAt) || 0))) refresh(false);
    })
    .catch(function(){});
}
setInterval(watchCurrent, 1000);      /* 归零后 1 秒粒度探测，桌面一换立刻反映 */
var LAST_BLIND_RETRY = 0;
document.addEventListener("visibilitychange", function(){
  if (document.hidden) return;
  var now = Date.now();
  /* 【2026-10-25 用户「当前预览图没锁定当前壁纸」】原来切回前台时, 只要页面上已经有数据
     就只重跑前端计时 —— 人离开这段时间后台换过的图就一直不反映到大卡上。
     现在切回来补拉一次(距上次拉取不足 8 秒就不重复拉, 免得来回切标签压服务)。 */
  if (S){
    if (now - LAST_STATE_AT >= REVEAL_MIN_GAP) refresh(false);
    else tick();
    return;
  }
  /* 2026-10-25（用户截图：整页「—」）：这一页从没拿到过数据（多半是旧标签页连的是
     上一次会话的随机端口），切回来时再试一次，能连上就自愈。只在没有数据时试，
     并且隔 5 秒才试一次——服务是单线程 TcpListener，别把切换标签变成压测。 */
  if (now - LAST_BLIND_RETRY < 5000) return;
  LAST_BLIND_RETRY = now;
  refresh(false);
});
</script>
<!-- ===== 外观：主题三档 + 主色（2026-10-24 四款统一组件） ===== -->
<style>
#apFab{z-index:70;width:30px;height:30px;border-radius:50%;flex:none;margin-left:6px;border:1px solid var(--line);background:transparent;color:var(--txt-2);display:grid;place-items:center;cursor:pointer;font-size:13px;padding:0}
#apFab:hover{color:var(--accent);border-color:var(--accent)}
#apPop{position:fixed;z-index:71;width:250px;background:var(--card);border:1px solid var(--line-2);
  border-radius:12px;box-shadow:var(--shadow-2);padding:12px;display:none}
#apPop.on{display:block}
.ap-row{display:flex;align-items:center;gap:10px;margin-bottom:10px}
.ap-lab{font-size:11px;color:var(--txt-3);width:30px;flex:none}
.ap-seg{display:flex;gap:4px;flex:1}
.ap-seg button{flex:1;height:26px;border-radius:7px;border:1px solid var(--line);background:transparent;
  color:var(--txt-2);font-size:11px;cursor:pointer;padding:0}
.ap-seg button.on{background:color-mix(in srgb,var(--accent) 15%,transparent);border-color:var(--accent);color:var(--accent);font-weight:600}
.ap-sw{display:flex;gap:8px;flex:1}
.ap-sw button{width:20px;height:20px;border-radius:50%;border:2px solid transparent;cursor:pointer;padding:0;flex:none}
.ap-sw button.on{border-color:var(--txt)}
.ap-hint{font-size:10px;color:var(--txt-3);line-height:1.5;margin-top:9px}
#btnTheme,#themeBtn{display:none!important}
html[data-accent="blue"]{--accent:#4f8cff;--accent-ink:#04122e}
html[data-accent="green"]{--accent:#3ecf8e;--accent-ink:#062016}
html[data-accent="violet"]{--accent:#a78bfa;--accent-ink:#1a1030}
html[data-accent="amber"]{--accent:#f0b429;--accent-ink:#221603}
html[data-theme="light"][data-accent="blue"]{--accent:#1a5fd0;--accent-ink:#fff}
html[data-theme="light"][data-accent="green"]{--accent:#0f9d58;--accent-ink:#fff}
html[data-theme="light"][data-accent="violet"]{--accent:#6d28d9;--accent-ink:#fff}
html[data-theme="light"][data-accent="amber"]{--accent:#a86f00;--accent-ink:#fff}
html[data-accent]{--accent-soft:color-mix(in srgb,var(--accent) 14%,transparent);--accent-line:color-mix(in srgb,var(--accent) 45%,transparent)}
/* ===== 苹果手感（§12.8）：按下即缩、松手弹簧、焦点环；版式与工业风署名一律不动 ===== */
:root{--ease-spring:cubic-bezier(.32,1.55,.5,1)}
.btn,.tile,.card,button,.seg button,.tab{transition:transform 150ms var(--ease-spring),background-color 150ms var(--ease),border-color 150ms var(--ease),color 150ms var(--ease),box-shadow 200ms var(--ease)}
.btn:active,.tile:active,button:active,.seg button:active{transform:scale(.975)}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px}
</style>
<button id="apFab" title="外观：主题与主色" aria-label="外观">◐</button>
<div id="apPop" role="dialog" aria-label="外观设置">
  <div class="ap-row"><span class="ap-lab">主题</span><div class="ap-seg" id="apMode">
    <button type="button" data-m="auto">跟随系统</button><button type="button" data-m="light">亮色</button><button type="button" data-m="dark">暗色</button>
  </div></div>
  <div class="ap-row"><span class="ap-lab">主色</span><div class="ap-sw" id="apAcc">
    <button type="button" data-a="default" title="品牌色"></button><button type="button" data-a="blue" title="蓝" style="background:#4f8cff"></button><button type="button" data-a="green" title="绿" style="background:#3ecf8e"></button><button type="button" data-a="violet" title="紫" style="background:#a78bfa"></button><button type="button" data-a="amber" title="琥珀" style="background:#f0b429"></button>
  </div></div>
  <div class="ap-hint">「跟随系统」随 Windows 亮/暗模式自动切换；选择存进程序配置，换端口、重开、换浏览器都在。</div>
</div>
<script>
(function(){
  var R=document.documentElement, K='ui-theme-mode', A='ui-accent';
  var media=window.matchMedia?window.matchMedia('(prefers-color-scheme: light)'):null;
  /* 品牌色给「主色-默认」那颗小方块用。页首现在会提前写 data-accent(防主色闪)，
     所以读之前先把属性摘掉、读完挂回去 —— 不然量到的是用户选的主色、不是品牌色。 */
  var savedAcc=R.getAttribute('data-accent'); if(savedAcc) R.removeAttribute('data-accent');
  var brand=(getComputedStyle(R).getPropertyValue('--accent')||'').trim()||'#888';
  if(savedAcc) R.setAttribute('data-accent',savedAcc);
  /* 口径只在页首 __BWUI 一处定义（本次点击 > 服务端 seed > localStorage > 跟随系统）。
     万一这段被单文件拆开跑在页首之前，回落成原来的 localStorage 读法。 */
  var U=window.__BWUI||null;
  function mode(){ try{return (U?U.mode():localStorage.getItem(K)||'auto')}catch(e){return 'auto'} }
  function acc(){ try{return (U?U.accent():localStorage.getItem(A)||'default')}catch(e){return 'default'} }
  function apply(){
    var m=mode();
    var dark = m==='dark' || (m==='auto' && !(media&&media.matches));
    R.setAttribute('data-theme', dark?'dark':'light');
    var a=acc();
    if(a==='default'){ R.removeAttribute('data-accent'); } else { R.setAttribute('data-accent',a); }
    sync(m,a);
  }
  function sync(m,a){
    var mb=document.querySelectorAll('#apMode button');
    for(var i=0;i<mb.length;i++) mb[i].classList.toggle('on', mb[i].getAttribute('data-m')===m);
    var ab=document.querySelectorAll('#apAcc button');
    for(var j=0;j<ab.length;j++) ab[j].classList.toggle('on', ab[j].getAttribute('data-a')===a);
    var fab=document.getElementById('apFab');
    if(fab) fab.textContent = R.getAttribute('data-theme')==='dark' ? '◐' : '◑';
  }
  function setMode(m){
    if(U){ U.setLS({'ui-theme-mode':m}); U.persist('panel_theme',m); }
    else { try{localStorage.setItem(K,m)}catch(e){} }
    apply();
  }
  function setAcc(a){
    if(U){ U.setLS({'ui-accent':a}); U.persist('panel_accent',a); }
    else { try{localStorage.setItem(A,a)}catch(e){} }
    apply();
  }
  var fab=document.getElementById('apFab'), pop=document.getElementById('apPop');
  var holder=document.querySelector('.top-r')||document.querySelector('.hbar')||document.querySelector('header');
  if(holder && fab){ holder.appendChild(fab); if(holder.tagName==='HEADER'){ fab.style.position='fixed'; fab.style.top='10px'; fab.style.right='12px'; } }
  if(fab) fab.addEventListener('click',function(e){ e.stopPropagation();
    if(!pop.classList.contains('on')){ var r=fab.getBoundingClientRect();
      pop.style.right='12px'; pop.style.left='auto'; pop.style.top=(r.bottom+8)+'px'; }
    pop.classList.toggle('on'); });
  document.addEventListener('click',function(e){ if(pop && !pop.contains(e.target) && e.target!==fab) pop.classList.remove('on'); });
  document.addEventListener('keydown',function(e){
    if(e.key==='Escape'){ pop && pop.classList.remove('on'); }
    if((e.key==='t'||e.key==='T') && !/^(INPUT|TEXTAREA|SELECT)$/.test((e.target.tagName||''))){
      e.stopImmediatePropagation(); e.preventDefault();
      setMode(R.getAttribute('data-theme')==='dark'?'light':'dark');
    }
  }, true);
  document.getElementById('apMode').addEventListener('click',function(e){
    var b=e.target.closest?e.target.closest('button'):null; if(!b) return; setMode(b.getAttribute('data-m'));
  });
  document.getElementById('apAcc').addEventListener('click',function(e){
    var b=e.target.closest?e.target.closest('button'):null; if(!b) return; setAcc(b.getAttribute('data-a'));
  });
  var d=document.querySelector('#apAcc button[data-a="default"]'); if(d) d.style.background=brand;
  if(media && media.addEventListener) media.addEventListener('change',function(){ if(mode()==='auto') apply(); });
  else if(media && media.addListener) media.addListener(function(){ if(mode()==='auto') apply(); });
  var forced=null; try{ forced=new URLSearchParams(location.search).get('theme'); }catch(e){}
  if(forced==='light'||forced==='dark'){ R.setAttribute('data-theme',forced); sync(mode(),acc()); } else { apply(); }
  window.__uiTheme={mode:mode,accent:acc,setMode:setMode,setAccent:setAcc};
})();
</script>


<script id="wxScript">
/* 图标：Meteocons（monochrome，MIT，bas.dev/meteocons）内联，颜色随 currentColor */
var WX_ICONS={
  "clear-day": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><circle cx=\"64\" cy=\"63.9999\" r=\"18\" stroke=\"currentColor\" stroke-width=\"4\"/><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M64 16C65.1046 16 66 16.8954 66 18V30C66 31.1046 65.1046 32 64 32C62.8954 32 62 31.1046 62 30V18C62 16.8954 62.8954 16 64 16ZM30.0589 30.0589C30.8399 29.2778 32.1062 29.2778 32.8873 30.0589L41.3726 38.5442C42.1536 39.3252 42.1536 40.5915 41.3726 41.3726C40.5915 42.1536 39.3252 42.1536 38.5441 41.3726L30.0589 32.8873C29.2778 32.1062 29.2778 30.8399 30.0589 30.0589ZM97.9411 30.0589C98.7222 30.8399 98.7222 32.1062 97.9411 32.8873L89.4558 41.3726C88.6748 42.1536 87.4085 42.1536 86.6274 41.3726C85.8464 40.5915 85.8464 39.3252 86.6274 38.5442L95.1127 30.0589C95.8937 29.2778 97.1601 29.2778 97.9411 30.0589ZM16 64C16 62.8954 16.8954 62 18 62H30C31.1046 62 32 62.8954 32 64C32 65.1046 31.1046 66 30 66H18C16.8954 66 16 65.1046 16 64ZM96 64C96 62.8954 96.8954 62 98 62H110C111.105 62 112 62.8954 112 64C112 65.1046 111.105 66 110 66H98C96.8954 66 96 65.1046 96 64ZM41.3726 86.6274C42.1536 87.4085 42.1536 88.6748 41.3726 89.4558L32.8873 97.9411C32.1062 98.7222 30.8399 98.7222 30.0589 97.9411C29.2778 97.1601 29.2778 95.8937 30.0589 95.1127L38.5441 86.6274C39.3252 85.8464 40.5915 85.8464 41.3726 86.6274ZM86.6274 86.6274C87.4085 85.8464 88.6748 85.8464 89.4558 86.6274L97.9411 95.1127C98.7222 95.8937 98.7222 97.1601 97.9411 97.9411C97.1601 98.7222 95.8937 98.7222 95.1127 97.9411L86.6274 89.4558C85.8464 88.6748 85.8464 87.4085 86.6274 86.6274ZM64 96C65.1046 96 66 96.8954 66 98V110C66 111.105 65.1046 112 64 112C62.8954 112 62 111.105 62 110V98C62 96.8954 62.8954 96 64 96Z\" fill=\"currentColor\"></path></g></g></svg>",
  "clear-night": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><path d=\"M58.4004 34.416C54.9191 55.2254 72.5264 74.4529 93.2227 74.1201C88.98 85.6985 77.7637 93.9998 64.5361 94C47.6469 94 34.0001 80.497 34 63.8984C34 49.3677 44.4604 37.2181 58.4004 34.416Z\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/></g></g></svg>",
  "partly-cloudy-day": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><mask style=\"mask-type:alpha\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"128\" height=\"128\"><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M128 0H0V128H128V0ZM37.9519 93H90.9752C100.227 93 107.998 85.353 107.998 76.0281C107.998 68.0217 102.305 61.3501 94.9248 59.5512C95.3619 49.9005 89.6744 40.6093 80.5509 36.7922C71.1071 32.8411 60.0664 35.6119 53.5305 43.2384C48.5702 41.5956 42.9815 42.2957 38.5741 45.2907C34.1459 48.2998 31.4305 53.2809 31.1846 58.5379C24.0633 61.463 19.3278 68.8506 20.0776 76.7839C20.942 85.9295 28.8285 93.0018 37.9519 93Z\" fill=\"currentColor\"/></g></mask><g mask=\"url(#mask0_2038_14012)\"><g><circle cx=\"39\" cy=\"51\" r=\"9\" fill=\"currentColor\"/><g><path d=\"M37.6875 31.3125C37.6875 30.5876 38.2751 30 39 30C39.7249 30 40.3125 30.5876 40.3125 31.3125V37.4375C40.3125 38.1624 39.7249 38.75 39 38.75C38.2751 38.75 37.6875 38.1624 37.6875 37.4375V31.3125Z\" fill=\"currentColor\"/><path d=\"M51.9931 36.1508C52.5056 35.6382 53.3367 35.6382 53.8492 36.1508C54.3618 36.6633 54.3618 37.4943 53.8492 38.0069L49.5182 42.3379C49.0056 42.8505 48.1746 42.8505 47.6621 42.3379C47.1495 41.8254 47.1495 40.9944 47.6621 40.4818L51.9931 36.1508Z\" fill=\"currentColor\"/><path d=\"M58.6875 49.6875C59.4124 49.6875 60 50.2751 60 51C60 51.7249 59.4124 52.3125 58.6875 52.3125H52.5625C51.8376 52.3125 51.25 51.7249 51.25 51C51.25 50.2751 51.8376 49.6875 52.5625 49.6875H58.6875Z\" fill=\"currentColor\"/><path d=\"M53.8492 63.9931C54.3618 64.5057 54.3618 65.3367 53.8492 65.8492C53.3367 66.3618 52.5056 66.3618 51.9931 65.8492L47.6621 61.5182C47.1495 61.0057 47.1495 60.1746 47.6621 59.6621C48.1746 59.1495 49.0057 59.1495 49.5182 59.6621L53.8492 63.9931Z\" fill=\"currentColor\"/><path d=\"M37.6875 64.5625C37.6875 63.8376 38.2751 63.25 39 63.25C39.7249 63.25 40.3125 63.8376 40.3125 64.5625V70.6875C40.3125 71.4124 39.7249 72 39 72C38.2751 72 37.6875 71.4124 37.6875 70.6875V64.5625Z\" fill=\"currentColor\"/><path d=\"M28.4818 59.6621C28.9943 59.1495 29.8254 59.1495 30.3379 59.6621C30.8505 60.1746 30.8505 61.0056 30.3379 61.5182L26.0069 65.8492C25.4943 66.3618 24.6633 66.3618 24.1508 65.8492C23.6382 65.3367 23.6382 64.5056 24.1508 63.9931L28.4818 59.6621Z\" fill=\"currentColor\"/><path d=\"M25.4375 49.6875C26.1624 49.6875 26.75 50.2751 26.75 51C26.75 51.7249 26.1624 52.3125 25.4375 52.3125H19.3125C18.5876 52.3125 18 51.7249 18 51C18 50.2751 18.5876 49.6875 19.3125 49.6875H25.4375Z\" fill=\"currentColor\"/><path d=\"M30.3379 40.4818C30.8505 40.9944 30.8505 41.8254 30.3379 42.3379C29.8254 42.8505 28.9944 42.8505 28.4818 42.3379L24.1508 38.0069C23.6382 37.4944 23.6382 36.6633 24.1508 36.1508C24.6633 35.6382 25.4944 35.6382 26.0069 36.1508L30.3379 40.4818Z\" fill=\"currentColor\"/></g></g></g></g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C51.0739 45.9483 46.3457 45.7826 42.4415 47.6664C41.8837 47.9355 41.3428 48.2465 40.8239 48.5991C36.6826 51.4133 34.4998 56.5151 35.3499 61.454C28.3907 62.7689 23.3936 69.3412 24.0614 76.4076C24.7293 83.474 30.8678 89.0011 37.9519 89C37.9516 89 37.9522 89 37.9519 89H90.9767C91.8608 89 92.7273 88.908 93.5669 88.7333C95.0531 88.4239 96.4547 87.855 97.7196 87.0774C99.3131 86.0979 100.689 84.787 101.744 83.2465C102.32 82.4049 102.801 81.4947 103.168 80.5324C103.705 79.125 104 77.6063 104 76.0281C104 75.9138 103.998 75.7997 103.995 75.6861C103.84 69.9006 99.7434 65.0366 94.3906 63.5447C93.1158 63.1894 91.7697 63.0253 90.3886 63.0856C90.7211 61.752 90.9017 60.4069 90.9409 59.0706C91.1716 51.1861 86.4764 43.6067 79.0085 40.4823C70.2648 36.824 59.8274 40.138 54.8371 48.2115ZM90.9767 84.9973C95.8649 84.9973 100 80.8788 100 76.0281C100 71.6531 96.6498 67.9178 92.4216 67.2003C92.1196 67.1491 91.8131 67.1132 91.503 67.0937C91.1929 67.0741 90.8793 67.0708 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C86.6209 61.6622 86.7117 61.206 86.7808 60.7491C87.8172 53.8959 83.9585 46.8917 77.4656 44.1752C70.5246 41.2712 62.1884 43.9274 58.239 50.3171L57.2003 51.9975C57.2001 51.998 57.1998 51.9984 57.1995 51.9989C56.6234 52.9294 55.4069 53.2241 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C42.7147 52.1526 42.3793 52.4199 42.0664 52.7088C39.8756 54.7312 38.7824 57.8152 39.2918 60.7745L39.6259 62.7154C39.626 62.7158 39.626 62.7162 39.6261 62.7166C39.8107 63.7928 39.0991 64.8185 38.0269 65.0216C38.0266 65.0217 38.0271 65.0216 38.0269 65.0216L36.092 65.3872C31.1413 66.3226 27.5724 71.0449 28.0437 76.0307C28.5152 81.0199 32.9092 84.9983 37.9519 84.9973H90.9767Z\" fill=\"currentColor\"/></g></g></g></g></svg>",
  "partly-cloudy-night": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><mask style=\"mask-type:alpha\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"128\" height=\"128\"><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M128 0H0V128H128V0ZM37.9519 93H90.9752C100.227 93 107.998 85.353 107.998 76.0281C107.998 68.0217 102.305 61.3501 94.9248 59.5512C95.3619 49.9005 89.6744 40.6093 80.5509 36.7922C71.1071 32.8411 60.0664 35.6119 53.5305 43.2384C48.5702 41.5956 42.9815 42.2957 38.5741 45.2907C34.1459 48.2998 31.4305 53.2809 31.1846 58.5379C24.0633 61.463 19.3278 68.8506 20.0776 76.7839C20.942 85.9295 28.8285 93.0018 37.9519 93Z\" fill=\"currentColor\"/></g></mask><g mask=\"url(#mask0_2038_14014)\"><g><path d=\"M35.766 34C29.1498 34.714 24 40.241 24 46.9586C24 54.1608 29.918 60 37.2177 60C43.371 60 48.5267 55.8459 50 50.2293C41.2173 51.171 33.4773 42.7199 35.766 34Z\" fill=\"currentColor\"/></g></g></g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C51.0739 45.9483 46.3457 45.7826 42.4415 47.6664C41.8837 47.9355 41.3428 48.2465 40.8239 48.5991C36.6826 51.4133 34.4998 56.5151 35.3499 61.454C28.3907 62.7689 23.3936 69.3412 24.0614 76.4076C24.7293 83.474 30.8678 89.0011 37.9519 89C37.9516 89 37.9522 89 37.9519 89H90.9767C91.8608 89 92.7273 88.908 93.5669 88.7333C95.0531 88.4239 96.4547 87.855 97.7196 87.0774C99.3131 86.0979 100.689 84.787 101.744 83.2465C102.32 82.4049 102.801 81.4947 103.168 80.5324C103.705 79.125 104 77.6063 104 76.0281C104 75.9138 103.998 75.7997 103.995 75.6861C103.84 69.9006 99.7434 65.0366 94.3906 63.5447C93.1158 63.1894 91.7697 63.0253 90.3886 63.0856C90.7211 61.752 90.9017 60.4069 90.9409 59.0706C91.1716 51.1861 86.4764 43.6067 79.0085 40.4823C70.2648 36.824 59.8274 40.138 54.8371 48.2115ZM90.9767 84.9973C95.8649 84.9973 100 80.8788 100 76.0281C100 71.6531 96.6498 67.9178 92.4216 67.2003C92.1196 67.1491 91.8131 67.1132 91.503 67.0937C91.1929 67.0741 90.8793 67.0708 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C86.6209 61.6622 86.7117 61.206 86.7808 60.7491C87.8172 53.8959 83.9585 46.8917 77.4656 44.1752C70.5246 41.2712 62.1884 43.9274 58.239 50.3171L57.2003 51.9975C57.2001 51.998 57.1998 51.9984 57.1995 51.9989C56.6234 52.9294 55.4069 53.2241 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C42.7147 52.1526 42.3793 52.4199 42.0664 52.7088C39.8756 54.7312 38.7824 57.8152 39.2918 60.7745L39.6259 62.7154C39.626 62.7158 39.626 62.7162 39.6261 62.7166C39.8107 63.7928 39.0991 64.8185 38.0269 65.0216C38.0266 65.0217 38.0271 65.0216 38.0269 65.0216L36.092 65.3872C31.1413 66.3226 27.5724 71.0449 28.0437 76.0307C28.5152 81.0199 32.9092 84.9983 37.9519 84.9973H90.9767Z\" fill=\"currentColor\"/></g></g></g></g></svg>",
  "overcast": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><g><mask style=\"mask-type:alpha\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"128\" height=\"128\"><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M128 0H0V128H128V0ZM37.9519 93H90.9752C100.227 93 107.998 85.353 107.998 76.0281C107.998 68.0217 102.305 61.3501 94.9248 59.5512C95.3619 49.9005 89.6744 40.6093 80.5509 36.7922C71.1071 32.8411 60.0664 35.6119 53.5305 43.2384C48.5702 41.5956 42.9815 42.2957 38.5741 45.2907C34.1459 48.2998 31.4305 53.2809 31.1846 58.5379C24.0633 61.463 19.3278 68.8506 20.0776 76.7839C20.942 85.9295 28.8285 93.0018 37.9519 93Z\" fill=\"currentColor\"></path></g></mask><g mask=\"url(#mask0_2038_14016)\"><g><path d=\"M101.194 55.5696C102.367 51.0603 99.7602 46.4356 95.5043 44.7274C91.1919 42.9965 85.9612 44.4886 83.4186 48.4349C81.2648 47.1923 78.496 47.2622 76.4119 48.6208C74.3808 49.945 73.2434 52.3815 73.675 54.7869C70.2998 55.3987 67.6874 58.4746 68.0307 61.9597C68.3748 65.4526 71.5394 68.0008 74.9767 68C83.8126 68 92.6514 67.9924 101.488 68C104.911 68 108 65.2865 108 61.7777C108 58.1488 104.721 55.4219 101.194 55.5696Z\" fill=\"currentColor\"/></g></g></g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C51.0739 45.9483 46.3457 45.7826 42.4415 47.6664C41.8837 47.9355 41.3428 48.2465 40.8239 48.5991C36.6826 51.4133 34.4998 56.5151 35.3499 61.454C28.3907 62.7689 23.3936 69.3412 24.0614 76.4076C24.7293 83.474 30.8678 89.0011 37.9519 89C37.9516 89 37.9522 89 37.9519 89H90.9767C91.8608 89 92.7273 88.908 93.5669 88.7333C95.0531 88.4239 96.4547 87.855 97.7196 87.0774C99.3131 86.0979 100.689 84.787 101.744 83.2465C102.32 82.4049 102.801 81.4947 103.168 80.5324C103.705 79.125 104 77.6063 104 76.0281C104 75.9138 103.998 75.7997 103.995 75.6861C103.84 69.9006 99.7434 65.0366 94.3906 63.5447C93.1158 63.1894 91.7697 63.0253 90.3886 63.0856C90.7211 61.752 90.9017 60.4069 90.9409 59.0706C91.1716 51.1861 86.4764 43.6067 79.0085 40.4823C70.2648 36.824 59.8274 40.138 54.8371 48.2115ZM90.9767 84.9973C95.8649 84.9973 100 80.8788 100 76.0281C100 71.6531 96.6498 67.9178 92.4216 67.2003C92.1196 67.1491 91.8131 67.1132 91.503 67.0937C91.1929 67.0741 90.8793 67.0708 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C86.6209 61.6622 86.7117 61.206 86.7808 60.7491C87.8172 53.8959 83.9585 46.8917 77.4656 44.1752C70.5246 41.2712 62.1884 43.9274 58.239 50.3171L57.2003 51.9975C57.2001 51.998 57.1998 51.9984 57.1995 51.9989C56.6234 52.9294 55.4069 53.2241 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C42.7147 52.1526 42.3793 52.4199 42.0664 52.7088C39.8756 54.7312 38.7824 57.8152 39.2918 60.7745L39.6259 62.7154C39.626 62.7158 39.626 62.7162 39.6261 62.7166C39.8107 63.7928 39.0991 64.8185 38.0269 65.0216C38.0266 65.0217 38.0271 65.0216 38.0269 65.0216L36.092 65.3872C31.1413 66.3226 27.5724 71.0449 28.0437 76.0307C28.5152 81.0199 32.9092 84.9983 37.9519 84.9973H90.9767Z\" fill=\"currentColor\"/></g></g></g></g></svg>",
  "fog": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C59.8274 40.138 70.2648 36.824 79.0085 40.4823C87.7416 44.136 92.6836 53.8827 90.3886 63.0856C97.6828 62.7671 104 68.7067 104 76.0281C104 83.1158 98.0476 89 90.9767 89C89.8721 89 88.9767 88.104 88.9767 86.9986C88.9767 85.8933 89.8721 84.9973 90.9767 84.9973C95.8637 84.9973 100 80.8799 100 76.0281C100 71.0262 95.6222 66.8637 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C88.3201 54.8484 84.391 47.0727 77.4656 44.1752C70.5248 41.2713 62.1886 43.9272 58.239 50.3171L57.2003 51.9975C56.6245 52.9291 55.4074 53.2244 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C40.2208 53.8474 38.7096 57.3922 39.2918 60.7745L39.6259 62.7154C39.8113 63.7924 39.0991 64.819 38.026 65.0218L36.092 65.3872C31.1421 66.3225 27.5723 71.0441 28.0437 76.0307C28.5153 81.0207 32.91 84.9983 37.9519 84.9973C39.0565 84.997 39.9521 85.8929 39.9524 86.9982C39.9526 88.1035 39.0573 88.9998 37.9528 89C30.8695 89.0015 24.7294 83.4755 24.0614 76.4076C23.3936 69.3412 28.3907 62.7689 35.3499 61.454C34.4997 56.5148 36.6828 51.4131 40.8239 48.5991C44.9752 45.7781 50.5363 45.625 54.8371 48.2115Z\" fill=\"currentColor\"/></g></g></g><g><path d=\"M40 95H88\" stroke=\"currentColor\" stroke-width=\"3\" stroke-miterlimit=\"10\" stroke-linecap=\"round\"></path><path d=\"M40 103H88\" stroke=\"currentColor\" stroke-width=\"3\" stroke-miterlimit=\"10\" stroke-linecap=\"round\"></path></g></g></svg>",
  "drizzle": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C59.8274 40.138 70.2648 36.824 79.0085 40.4823C87.7416 44.136 92.6836 53.8827 90.3886 63.0856C97.6828 62.7671 104 68.7067 104 76.0281C104 83.1158 98.0476 89 90.9767 89C89.8721 89 88.9767 88.104 88.9767 86.9986C88.9767 85.8933 89.8721 84.9973 90.9767 84.9973C95.8637 84.9973 100 80.8799 100 76.0281C100 71.0262 95.6222 66.8637 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C88.3201 54.8484 84.391 47.0727 77.4656 44.1752C70.5248 41.2713 62.1886 43.9272 58.239 50.3171L57.2003 51.9975C56.6245 52.9291 55.4074 53.2244 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C40.2208 53.8474 38.7096 57.3922 39.2918 60.7745L39.6259 62.7154C39.8113 63.7924 39.0991 64.819 38.026 65.0218L36.092 65.3872C31.1421 66.3225 27.5723 71.0441 28.0437 76.0307C28.5153 81.0207 32.91 84.9983 37.9519 84.9973C39.0565 84.997 39.9521 85.8929 39.9524 86.9982C39.9526 88.1035 39.0573 88.9998 37.9528 89C30.8695 89.0015 24.7294 83.4755 24.0614 76.4076C23.3936 69.3412 28.3907 62.7689 35.3499 61.454C34.4997 56.5148 36.6828 51.4131 40.8239 48.5991C44.9752 45.7781 50.5363 45.625 54.8371 48.2115Z\" fill=\"currentColor\"/></g></g></g><g><g><path d=\"M52 87V90\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\"></path><path d=\"M64 87V90\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\" opacity=\"0\"></path><path d=\"M76 87V90\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\" opacity=\"0\"></path></g></g></g></svg>",
  "rain": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C59.8274 40.138 70.2648 36.824 79.0085 40.4823C87.7416 44.136 92.6836 53.8827 90.3886 63.0856C97.6828 62.7671 104 68.7067 104 76.0281C104 83.1158 98.0476 89 90.9767 89C89.8721 89 88.9767 88.104 88.9767 86.9986C88.9767 85.8933 89.8721 84.9973 90.9767 84.9973C95.8637 84.9973 100 80.8799 100 76.0281C100 71.0262 95.6222 66.8637 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C88.3201 54.8484 84.391 47.0727 77.4656 44.1752C70.5248 41.2713 62.1886 43.9272 58.239 50.3171L57.2003 51.9975C56.6245 52.9291 55.4074 53.2244 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C40.2208 53.8474 38.7096 57.3922 39.2918 60.7745L39.6259 62.7154C39.8113 63.7924 39.0991 64.819 38.026 65.0218L36.092 65.3872C31.1421 66.3225 27.5723 71.0441 28.0437 76.0307C28.5153 81.0207 32.91 84.9983 37.9519 84.9973C39.0565 84.997 39.9521 85.8929 39.9524 86.9982C39.9526 88.1035 39.0573 88.9998 37.9528 89C30.8695 89.0015 24.7294 83.4755 24.0614 76.4076C23.3936 69.3412 28.3907 62.7689 35.3499 61.454C34.4997 56.5148 36.6828 51.4131 40.8239 48.5991C44.9752 45.7781 50.5363 45.625 54.8371 48.2115Z\" fill=\"currentColor\"/></g></g></g><g><g><path d=\"M52 83V95\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\"></path><path d=\"M64 83V95\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\" opacity=\"0\"></path><path d=\"M76 83V95\" stroke=\"currentColor\" stroke-width=\"4\" stroke-linecap=\"round\" opacity=\"0\"></path></g></g></g></svg>",
  "snow": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.8371 48.2115C59.8274 40.138 70.2648 36.824 79.0085 40.4823C87.7416 44.136 92.6836 53.8827 90.3886 63.0856C97.6828 62.7671 104 68.7067 104 76.0281C104 83.1158 98.0476 89 90.9767 89C89.8721 89 88.9767 88.104 88.9767 86.9986C88.9767 85.8933 89.8721 84.9973 90.9767 84.9973C95.8637 84.9973 100 80.8799 100 76.0281C100 71.0262 95.6222 66.8637 90.5629 67.0846L87.8866 67.2014C87.2562 67.229 86.6497 66.9571 86.2505 66.4681C85.8513 65.979 85.7062 65.3301 85.859 64.7174L86.5076 62.1165C88.3201 54.8484 84.391 47.0727 77.4656 44.1752C70.5248 41.2713 62.1886 43.9272 58.239 50.3171L57.2003 51.9975C56.6245 52.9291 55.4074 53.2244 54.4692 52.6602L52.7767 51.6424C49.8116 49.8592 45.9319 49.9664 43.071 51.9105C40.2208 53.8474 38.7096 57.3922 39.2918 60.7745L39.6259 62.7154C39.8113 63.7924 39.0991 64.819 38.026 65.0218L36.092 65.3872C31.1421 66.3225 27.5723 71.0441 28.0437 76.0307C28.5153 81.0207 32.91 84.9983 37.9519 84.9973C39.0565 84.997 39.9521 85.8929 39.9524 86.9982C39.9526 88.1035 39.0573 88.9998 37.9528 89C30.8695 89.0015 24.7294 83.4755 24.0614 76.4076C23.3936 69.3412 28.3907 62.7689 35.3499 61.454C34.4997 56.5148 36.6828 51.4131 40.8239 48.5991C44.9752 45.7781 50.5363 45.625 54.8371 48.2115Z\" fill=\"currentColor\"/></g></g></g><g><g><path d=\"M52.5781 90.366L51.3735 89.6775C51.4794 89.2326 51.4786 88.7687 51.3708 88.3241L52.5781 87.6345C52.6738 87.5805 52.7577 87.5079 52.8252 87.421C52.8926 87.3342 52.9423 87.2347 52.9711 87.1284C52.9998 87.0221 53.0071 86.9112 52.9926 86.802C52.9782 86.6928 52.9422 86.5876 52.8868 86.4926C52.7732 86.2998 52.5886 86.1597 52.3728 86.1025C52.157 86.0452 51.9276 86.0754 51.7339 86.1866L50.5278 86.8763C50.1931 86.5586 49.7868 86.3264 49.3437 86.1995V84.8202C49.3368 84.6003 49.245 84.3918 49.0875 84.2387C48.93 84.0856 48.7192 84 48.4998 84C48.2805 84 48.0699 84.0856 47.9124 84.2387C47.7548 84.3918 47.6628 84.6003 47.656 84.8202V86.1995C47.214 86.3289 46.8081 86.5598 46.4706 86.874L45.2662 86.1853C45.0724 86.0742 44.8428 86.044 44.627 86.1013C44.4113 86.1585 44.2267 86.2986 44.113 86.4913C44.0576 86.5864 44.0217 86.6916 44.0072 86.8007C43.9928 86.9099 44 87.0209 44.0288 87.1271C44.0575 87.2334 44.1072 87.3329 44.1747 87.4198C44.2421 87.5067 44.326 87.5792 44.4217 87.6332L45.6264 88.3216C45.5204 88.7666 45.5213 89.2305 45.629 89.675L44.4217 90.3647C44.326 90.4187 44.2421 90.4912 44.1747 90.5781C44.1072 90.665 44.0575 90.7645 44.0288 90.8708C44 90.9771 43.9928 91.088 44.0072 91.1972C44.0217 91.3063 44.0576 91.4115 44.113 91.5066C44.2267 91.6992 44.4113 91.8392 44.627 91.8965C44.8428 91.9537 45.0724 91.9236 45.2662 91.8126L46.4721 91.1229C46.8063 91.4409 47.2128 91.6726 47.6562 91.7979V93.1798C47.6631 93.3997 47.755 93.6082 47.9126 93.7613C48.0701 93.9144 48.2807 94 48.5 94C48.7194 94 48.9302 93.9144 49.0877 93.7613C49.2452 93.6082 49.337 93.3997 49.3439 93.1798V91.7975C49.7853 91.6683 50.1907 91.4378 50.5278 91.1242L51.7341 91.8138C51.9278 91.9248 52.1573 91.955 52.373 91.8977C52.5888 91.8405 52.7733 91.7005 52.887 91.5079C52.9424 91.4128 52.9784 91.3076 52.9928 91.1984C53.0073 91.0892 52.9998 90.9783 52.9711 90.872C52.9423 90.7657 52.8929 90.6662 52.8254 90.5793C52.7579 90.4925 52.6738 90.4199 52.5781 90.366ZM47.8664 90.0861C47.7229 90.005 47.5968 89.8961 47.4956 89.7657C47.3944 89.6353 47.3202 89.486 47.2771 89.3266C47.2339 89.1671 47.2228 89.0007 47.2443 88.8369C47.2658 88.6731 47.3197 88.5152 47.4026 88.3724C47.5735 88.084 47.8503 87.8743 48.1736 87.7883C48.497 87.7023 48.8411 87.747 49.1321 87.9126C49.2756 87.9938 49.4016 88.1027 49.5028 88.2331C49.604 88.3635 49.6782 88.5127 49.7214 88.6722C49.7645 88.8316 49.7757 88.9981 49.7541 89.1619C49.7326 89.3257 49.6787 89.4836 49.5958 89.6263C49.425 89.9149 49.1482 90.1247 48.8248 90.2108C48.5014 90.2969 48.1574 90.2523 47.8664 90.0867V90.0861Z\" fill=\"currentColor\" opacity=\"0\"></path><path d=\"M67.5781 90.366L66.3735 89.6775C66.4794 89.2326 66.4786 88.7687 66.3708 88.3241L67.5781 87.6345C67.6738 87.5805 67.7577 87.5079 67.8252 87.421C67.8926 87.3342 67.9423 87.2347 67.9711 87.1284C67.9998 87.0221 68.0071 86.9112 67.9926 86.802C67.9782 86.6928 67.9422 86.5876 67.8868 86.4926C67.7732 86.2998 67.5886 86.1597 67.3728 86.1025C67.157 86.0452 66.9276 86.0754 66.7339 86.1866L65.5278 86.8763C65.1931 86.5586 64.7868 86.3264 64.3437 86.1995V84.8202C64.3368 84.6003 64.245 84.3918 64.0875 84.2387C63.93 84.0856 63.7192 84 63.4998 84C63.2805 84 63.0699 84.0856 62.9124 84.2387C62.7548 84.3918 62.6628 84.6003 62.656 84.8202V86.1995C62.214 86.3289 61.8081 86.5598 61.4706 86.874L60.2662 86.1853C60.0724 86.0742 59.8428 86.044 59.627 86.1013C59.4113 86.1585 59.2267 86.2986 59.113 86.4913C59.0576 86.5864 59.0217 86.6916 59.0072 86.8007C58.9928 86.9099 59 87.0209 59.0288 87.1271C59.0575 87.2334 59.1072 87.3329 59.1747 87.4198C59.2421 87.5067 59.326 87.5792 59.4217 87.6332L60.6264 88.3216C60.5204 88.7666 60.5213 89.2305 60.629 89.675L59.4217 90.3647C59.326 90.4187 59.2421 90.4912 59.1747 90.5781C59.1072 90.665 59.0575 90.7645 59.0288 90.8708C59 90.9771 58.9928 91.088 59.0072 91.1972C59.0217 91.3063 59.0576 91.4115 59.113 91.5066C59.2267 91.6992 59.4113 91.8392 59.627 91.8965C59.8428 91.9537 60.0724 91.9236 60.2662 91.8126L61.4721 91.1229C61.8063 91.4409 62.2128 91.6726 62.6562 91.7979V93.1798C62.6631 93.3997 62.755 93.6082 62.9126 93.7613C63.0701 93.9144 63.2807 94 63.5 94C63.7194 94 63.9302 93.9144 64.0877 93.7613C64.2452 93.6082 64.337 93.3997 64.3439 93.1798V91.7975C64.7853 91.6683 65.1907 91.4378 65.5278 91.1242L66.7341 91.8138C66.9278 91.9248 67.1573 91.955 67.373 91.8977C67.5888 91.8405 67.7733 91.7005 67.887 91.5079C67.9424 91.4128 67.9784 91.3076 67.9928 91.1984C68.0073 91.0892 67.9998 90.9783 67.9711 90.872C67.9423 90.7657 67.8929 90.6662 67.8254 90.5793C67.7579 90.4925 67.6738 90.4199 67.5781 90.366ZM62.8664 90.0861C62.7229 90.005 62.5968 89.8961 62.4956 89.7657C62.3944 89.6353 62.3202 89.486 62.2771 89.3266C62.2339 89.1671 62.2228 89.0007 62.2443 88.8369C62.2658 88.6731 62.3197 88.5152 62.4026 88.3724C62.5735 88.084 62.8503 87.8743 63.1736 87.7883C63.497 87.7023 63.8411 87.747 64.1321 87.9126C64.2756 87.9938 64.4016 88.1027 64.5028 88.2331C64.604 88.3635 64.6782 88.5127 64.7214 88.6722C64.7645 88.8316 64.7757 88.9981 64.7541 89.1619C64.7326 89.3257 64.6787 89.4836 64.5958 89.6263C64.425 89.9149 64.1482 90.1247 63.8248 90.2108C63.5014 90.2969 63.1574 90.2523 62.8664 90.0867V90.0861Z\" fill=\"currentColor\" opacity=\"0\"></path><path d=\"M82.5781 90.366L81.3735 89.6775C81.4794 89.2326 81.4786 88.7687 81.3708 88.3241L82.5781 87.6345C82.6738 87.5805 82.7577 87.5079 82.8252 87.421C82.8926 87.3342 82.9423 87.2347 82.9711 87.1284C82.9998 87.0221 83.0071 86.9112 82.9926 86.802C82.9782 86.6928 82.9422 86.5876 82.8868 86.4926C82.7732 86.2998 82.5886 86.1597 82.3728 86.1025C82.157 86.0452 81.9276 86.0754 81.7339 86.1866L80.5278 86.8763C80.1931 86.5586 79.7868 86.3264 79.3437 86.1995V84.8202C79.3368 84.6003 79.245 84.3918 79.0875 84.2387C78.93 84.0856 78.7192 84 78.4998 84C78.2805 84 78.0699 84.0856 77.9124 84.2387C77.7548 84.3918 77.6628 84.6003 77.656 84.8202V86.1995C77.214 86.3289 76.8081 86.5598 76.4706 86.874L75.2662 86.1853C75.0724 86.0742 74.8428 86.044 74.627 86.1013C74.4113 86.1585 74.2267 86.2986 74.113 86.4913C74.0576 86.5864 74.0217 86.6916 74.0072 86.8007C73.9928 86.9099 74 87.0209 74.0288 87.1271C74.0575 87.2334 74.1072 87.3329 74.1747 87.4198C74.2421 87.5067 74.326 87.5792 74.4217 87.6332L75.6264 88.3216C75.5204 88.7666 75.5213 89.2305 75.629 89.675L74.4217 90.3647C74.326 90.4187 74.2421 90.4912 74.1747 90.5781C74.1072 90.665 74.0575 90.7645 74.0288 90.8708C74 90.9771 73.9928 91.088 74.0072 91.1972C74.0217 91.3063 74.0576 91.4115 74.113 91.5066C74.2267 91.6992 74.4113 91.8392 74.627 91.8965C74.8428 91.9537 75.0724 91.9236 75.2662 91.8126L76.4721 91.1229C76.8063 91.4409 77.2128 91.6726 77.6562 91.7979V93.1798C77.6631 93.3997 77.755 93.6082 77.9126 93.7613C78.0701 93.9144 78.2807 94 78.5 94C78.7194 94 78.9302 93.9144 79.0877 93.7613C79.2452 93.6082 79.337 93.3997 79.3439 93.1798V91.7975C79.7853 91.6683 80.1907 91.4378 80.5278 91.1242L81.7341 91.8138C81.9278 91.9248 82.1573 91.955 82.373 91.8977C82.5888 91.8405 82.7733 91.7005 82.887 91.5079C82.9424 91.4128 82.9784 91.3076 82.9928 91.1984C83.0073 91.0892 82.9998 90.9783 82.9711 90.872C82.9423 90.7657 82.8929 90.6662 82.8254 90.5793C82.7579 90.4925 82.6738 90.4199 82.5781 90.366ZM77.8664 90.0861C77.7229 90.005 77.5968 89.8961 77.4956 89.7657C77.3944 89.6353 77.3202 89.486 77.2771 89.3266C77.2339 89.1671 77.2228 89.0007 77.2443 88.8369C77.2658 88.6731 77.3197 88.5152 77.4026 88.3724C77.5735 88.084 77.8503 87.8743 78.1736 87.7883C78.497 87.7023 78.8411 87.747 79.1321 87.9126C79.2756 87.9938 79.4016 88.1027 79.5028 88.2331C79.604 88.3635 79.6782 88.5127 79.7214 88.6722C79.7645 88.8316 79.7757 88.9981 79.7541 89.1619C79.7326 89.3257 79.6787 89.4836 79.5958 89.6263C79.425 89.9149 79.1482 90.1247 78.8248 90.2108C78.5014 90.2969 78.1574 90.2523 77.8664 90.0867V90.0861Z\" fill=\"currentColor\" opacity=\"0\"></path></g></g></g></svg>",
  "thunderstorms": "<svg viewBox=\"0 0 128 128\" fill=\"none\" xmlns=\"http://www.w3.org/2000/svg\"><g><g><g><g><path fill-rule=\"evenodd\" clip-rule=\"evenodd\" d=\"M54.837 48.2115C59.8272 40.138 70.2646 36.824 79.0084 40.4823C87.7415 44.136 92.6835 53.8827 90.3884 63.0856C97.6827 62.7671 104 68.7067 104 76.0281C104 83.1158 98.0475 89 90.9766 89C89.872 89 88.9766 88.104 88.9766 86.9986C88.9766 85.8933 89.872 84.9973 90.9766 84.9973C95.8636 84.9973 99.9999 80.8799 99.9999 76.0281C99.9999 71.0262 95.6221 66.8637 90.5628 67.0846L87.8865 67.2014C87.2561 67.229 86.6496 66.9571 86.2504 66.4681C85.8512 65.979 85.706 65.3301 85.8588 64.7174L86.5075 62.1165C88.32 54.8484 84.3908 47.0727 77.4654 44.1752C70.5247 41.2713 62.1884 43.9272 58.2389 50.3171L57.2002 51.9975C56.6244 52.9291 55.4073 53.2244 54.4691 52.6602L52.7766 51.6424C49.8115 49.8592 45.9317 49.9664 43.0709 51.9105C40.2206 53.8474 38.7095 57.3922 39.2917 60.7745L39.6258 62.7154C39.8112 63.7924 39.099 64.819 38.0259 65.0218L36.0919 65.3872C31.142 66.3225 27.5722 71.0441 28.0435 76.0307C28.5152 81.0207 32.9099 84.9983 37.9518 84.9973C39.0564 84.997 39.952 85.8929 39.9522 86.9982C39.9525 88.1035 39.0572 88.9998 37.9527 89C30.8694 89.0015 24.7293 83.4755 24.0613 76.4076C23.3934 69.3412 28.3905 62.7689 35.3498 61.454C34.4996 56.5148 36.6827 51.4131 40.8237 48.5991C44.975 45.7781 50.5361 45.625 54.837 48.2115Z\" fill=\"currentColor\"/></g></g></g><g><path d=\"M60.0003 68L52 90.9092H60.0003L55.9995 110L76 83.2728H63.9996L71.9999 68H60.0003Z\" fill=\"currentColor\"></path></g></g></svg>"
};
/* 顶栏天气逻辑：Open-Meteo（免 key）取数。地区按「本机服务端直连查到的真实网络位置」判定
   （/api/geo，不走代理，开代理也不会跑到东京）；服务端给不出中文市名时退回浏览器直问 + Nominatim 反查。
   定位或取数失败就整条隐藏，不占位、不动页面其它功能。图标：Meteocons（MIT）。 */
(function(){
  var CARD=document.getElementById('wxCard')||document.getElementById('wx'); if(!CARD) return;
  var K_PIN='bw.wx.pin.v3', K_LOC='bw.wx.loc.v3', K_DATA='bw.wx.data.v3';
  var TTL_LOC=6*3600*1000, TTL_DATA=30*60*1000;
  var COND={0:'晴',1:'晴间多云',2:'多云',3:'阴',45:'雾',48:'雾凇',51:'毛毛雨',53:'毛毛雨',55:'毛毛雨',
            56:'冻雨',57:'冻雨',61:'小雨',63:'中雨',65:'大雨',66:'冻雨',67:'冻雨',71:'小雪',73:'中雪',
            75:'大雪',77:'米雪',80:'阵雨',81:'阵雨',82:'强阵雨',85:'阵雪',86:'阵雪',95:'雷阵雨',
            96:'雷阵雨',99:'雷暴冰雹'};
  var WK=['周日','周一','周二','周三','周四','周五','周六'];
  function condName(c){ return COND[c]||'—'; }
  function iconKey(c,day){
    if(c===0) return day?'clear-day':'clear-night';
    if(c===1||c===2) return day?'partly-cloudy-day':'partly-cloudy-night';
    if(c===3) return 'overcast';
    if(c===45||c===48) return 'fog';
    if(c>=51&&c<=57) return 'drizzle';
    if((c>=61&&c<=67)||(c>=80&&c<=82)) return 'rain';
    if((c>=71&&c<=77)||c===85||c===86) return 'snow';
    if(c>=95) return 'thunderstorms';
    return day?'partly-cloudy-day':'partly-cloudy-night';
  }
  function ico(k){ return (window.WX_ICONS&&WX_ICONS[k])||''; }
  function aqiWord(v){ return v<=50?'优':(v<=100?'良':(v<=150?'轻度污染':(v<=200?'中度污染':'重度污染'))); }
  function aqiCls(v){ return v<=100?'':(v<=200?'warn':'bad'); }
  function ls(k,v){ try{ if(v===undefined) return JSON.parse(localStorage.getItem(k)||'null'); localStorage.setItem(k,JSON.stringify(v)); }catch(e){} }
  function two(n){ return (n<10?'0':'')+n; }
  function hhmm(ts){ var d=new Date(ts); return two(d.getHours())+':'+two(d.getMinutes()); }
  function get(url,ms){
    return new Promise(function(res,rej){
      var ctl=('AbortController' in window)?new AbortController():null;
      var t=setTimeout(function(){ if(ctl){try{ctl.abort();}catch(e){}} rej(new Error('timeout')); },ms||9000);
      fetch(url,{signal:ctl?ctl.signal:undefined,cache:'no-store'}).then(function(r){
        clearTimeout(t); if(!r.ok) throw new Error('http '+r.status); return r.json();
      }).then(res).catch(function(e){ clearTimeout(t); rej(e); });
    });
  }
  function zhName(lat,lon,fallback){
    return get('https://nominatim.openstreetmap.org/reverse?format=json&accept-language=zh&zoom=8&lat='+lat+'&lon='+lon,8000)
      .then(function(r){
        var a=(r&&r.address)||{};
        var n=a.city||a.town||a.county||a.state_district||a.province||a.state||fallback||'';
        n=String(n).split('/')[0].replace(/(都|府)$/,'');
        return n;
      }).catch(function(){ return fallback||''; });
  }
  function byIP(){
    return get('https://ipwho.is/',8000).then(function(j){
      if(!j||j.success===false||j.latitude==null) throw new Error('ipwho');
      return {lat:j.latitude,lon:j.longitude,city:j.city||'',cc:j.country_code||''};
    }).catch(function(){
      return get('https://ipapi.co/json/',8000).then(function(j){
        if(!j||j.latitude==null) throw new Error('ipapi');
        return {lat:j.latitude,lon:j.longitude,city:j.city||'',cc:j.country_code||''};
      });
    });
  }
  function byServer(ms){
    return new Promise(function(res,rej){
      if(location.protocol==='file:') return rej(new Error('file'));
      var ctl=('AbortController' in window)?new AbortController():null;
      var t=setTimeout(function(){ if(ctl){try{ctl.abort();}catch(e){}} rej(new Error('timeout')); },ms||7000);
      fetch('/api/geo',{signal:ctl?ctl.signal:undefined,cache:'no-store'}).then(function(r){
        clearTimeout(t); if(!r.ok) throw new Error('http '+r.status); return r.json();
      }).then(function(j){
        clearTimeout(t);
        if(!j||j.lat==null) return rej(new Error('nogeo'));
        res(j);
      }).catch(function(e){ clearTimeout(t); rej(e); });
    });
  }
  function locate(){
    var pin=ls(K_PIN);
    if(pin&&pin.lat!=null) return Promise.resolve({city:pin.city,lat:pin.lat,lon:pin.lon,src:'pin',basis:'已固定'});
    var c=ls(K_LOC);
    if(c&&c.lat!=null&&(Date.now()-(c.t||0))<TTL_LOC)
      return Promise.resolve({city:c.city,lat:c.lat,lon:c.lon,src:c.src||'net',basis:c.basis});
    /* 先问本机服务端（直连，绕开代理，拿到的是真实网络位置）；拿不到才退回浏览器直问（会跟着代理走） */
    return byServer().then(function(j){
      var cc=(j.cc||'').toUpperCase(), basis='网络位置'+(cc?(' · '+cc):'');
      var mk=function(city,lat,lon){ return {city:city||j.city||'',lat:lat,lon:lon,src:'net',basis:basis}; };
      var done=function(loc){ ls(K_LOC,{t:Date.now(),src:'net',city:loc.city,lat:loc.lat,lon:loc.lon,basis:basis}); return loc; };
      if(j.precise&&j.lat!=null) return done(mk(j.city,j.lat,j.lon)); /* 服务端已按中文市名校正过坐标，直接采信 */
      if(j.city){
        /* 服务端给的中文市名比 IP 粗略坐标准（IP 常落到省会），按市名再反查一次坐标 */
        var u='https://nominatim.openstreetmap.org/search?format=json&limit=1&accept-language=zh&q='+encodeURIComponent(j.city);
        return get(u,9000).then(function(r){
          if(r&&r[0]) return done(mk(r[0].name||j.city,parseFloat(r[0].lat),parseFloat(r[0].lon)));
          return zhName(j.lat,j.lon,j.city).then(function(city){ return done(mk(city,j.lat,j.lon)); });
        }).catch(function(){ return done(mk(j.city,j.lat,j.lon)); });
      }
      return zhName(j.lat,j.lon,'').then(function(city){ return done(mk(city,j.lat,j.lon)); });
    }).catch(function(){
      return byIP().then(function(p){
        var basis='IP 定位（可能经代理）'+(p.cc?(' · '+p.cc):'');
        return zhName(p.lat,p.lon,p.city).then(function(city){
          return {city:city||p.city,lat:p.lat,lon:p.lon,src:'ip',basis:basis};
        });
      }).catch(function(){
        if(c&&c.lat!=null) return {city:c.city,lat:c.lat,lon:c.lon,src:c.src||'net',basis:(c.basis||'网络位置')+'（旧）'};
        return null;
      });
    });
  }
  function weather(lat,lon){
    var q='latitude='+lat+'&longitude='+lon+'&timezone=Asia%2FShanghai';
    var W='https://api.open-meteo.com/v1/forecast?'+q+
      '&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,is_day'+
      '&daily=weather_code,temperature_2m_max,temperature_2m_min&forecast_days=3';
    var A='https://air-quality-api.open-meteo.com/v1/air-quality?'+q+'&current=us_aqi,pm2_5';
    return get(W,9000).then(function(w){
      var c=w.current||{},dy=w.daily||{},tt=dy.time||[],o={t:Date.now(),cur:{},daily:[]};
      o.cur={t:c.temperature_2m,feel:c.apparent_temperature,rh:c.relative_humidity_2m,
             code:c.weather_code,wind:c.wind_speed_10m,day:c.is_day!==0};
      for(var i=0;i<tt.length;i++) o.daily.push({d:tt[i],min:dy.temperature_2m_min[i],max:dy.temperature_2m_max[i],code:dy.weather_code[i]});
      return get(A,9000).then(function(a){ var x=(a&&a.current)||{}; o.aqi=x.us_aqi; o.pm25=x.pm_2_5!=null?x.pm_2_5:x.pm25; return o; })
                     .catch(function(){ return o; });
    });
  }
  function $(id){ return document.getElementById(id); }
  function setTxt(id,v){ var e=$(id); if(e) e.textContent=v; }
  function render(loc,o){
    if(!loc||!o||!o.cur||o.cur.t==null) return;
    var c=o.cur;
    var ic=$('wxIco'); if(ic) ic.innerHTML=ico(iconKey(c.code,c.day));
    setTxt('wxTemp',Math.round(c.t));
    setTxt('wxDesc',condName(c.code));
    setTxt('wxCity',loc.city||'—');
    setTxt('wxSrc',loc.basis||'IP 定位');
    setTxt('wxFeel',Math.round(c.feel)+'°');
    setTxt('wxRh',Math.round(c.rh)+'%');
    setTxt('wxWind',Math.round(c.wind)+' km/h');

    var air=$('wxAir');
    if(air){
      if(typeof o.aqi==='number'&&isFinite(o.aqi)){
        var dot=$('wxDot'); if(dot) dot.className='wx-dot '+aqiCls(o.aqi);
        setTxt('wxAirTxt','空气 '+Math.round(o.aqi)+' · '+aqiWord(o.aqi)+(o.pm25!=null?(' · PM2.5 '+o.pm25):''));
        air.hidden=false;
      } else { air.hidden=true; }
    }

    var ul=$('wxDays');
    if(ul){
      var days=o.daily||[], lo=Math.min.apply(null,days.map(function(d){return d.min;})),
          hi=Math.max.apply(null,days.map(function(d){return d.max;})), span=(hi-lo)||1;
      ul.innerHTML='';
      days.forEach(function(d,i){
        var dt=new Date(d.d+'T00:00:00'), label=i===0?'今天':(i===1?'明天':WK[dt.getDay()]);
        var l=Math.round((d.min-lo)/span*100), w=Math.max(8,Math.round((d.max-d.min)/span*100));
        var li=document.createElement('li');
        li.className='wx-day'+(i===0?' today':'');
        li.innerHTML='<span class="d">'+label+'</span>'+
          '<span class="ico" aria-hidden="true">'+ico(iconKey(d.code,true))+'</span>'+
          '<span class="lo">'+Math.round(d.min)+'°</span>'+
          '<span class="bar"><i style="left:'+l+'%;width:'+w+'%"></i></span>'+
          '<span class="hi">'+Math.round(d.max)+'°</span>';
        ul.appendChild(li);
      });
    }
    setTxt('wxWhen','更新 '+hhmm(o.t));
    var basisTip=loc.src==='pin'?'依据：手动固定的城市'
      :(loc.src==='net'?'依据：本机服务端直连查到的真实网络位置，按城市校正过（开代理也不会跟着跑）'
      :'依据：按出口 IP 判定，开代理时会跟着代理地区走');
    var tip=[(loc.city||'')+'（'+loc.basis+'）', basisTip,
             '现在 '+Math.round(c.t)+'°，体感 '+Math.round(c.feel)+'°，'+condName(c.code)+
             '，湿度 '+Math.round(c.rh)+'%，风 '+Math.round(c.wind)+' km/h'];
    (o.daily||[]).forEach(function(d){
      tip.push(d.d+'　'+Math.round(d.min)+'~'+Math.round(d.max)+'°　'+condName(d.code));
    });
    if(typeof o.aqi==='number'&&isFinite(o.aqi))
      tip.push('空气 '+Math.round(o.aqi)+'（'+aqiWord(o.aqi)+'）'+(o.pm25!=null?('　PM2.5 '+o.pm25):''));
    tip.push('数据：Open-Meteo　更新 '+hhmm(o.t));
    CARD.title=tip.join('\n');
    CARD.hidden=false;
  }
  function load(){
    locate().then(function(loc){
      if(!loc){ CARD.hidden=true; return; }
      var cache=ls(K_DATA), key=Number(loc.lat).toFixed(2)+','+Number(loc.lon).toFixed(2);
      if(cache&&cache.key===key&&cache.o&&(Date.now()-(cache.o.t||0))<TTL_DATA) render(loc,cache.o);
      weather(loc.lat,loc.lon).then(function(o){
        ls(K_DATA,{key:key,o:o}); render(loc,o);
      }).catch(function(){ if(cache&&cache.key===key&&cache.o) render(loc,cache.o); });
    }).catch(function(){ CARD.hidden=true; });
  }
  var btn=$('wxPinBtn'), box=$('wxPres'),
      inp=$('wxCityInput'), ok=$('wxCityOk');
  if(btn&&box&&inp&&ok){
    if(ls(K_PIN)) btn.textContent='恢复自动';
    btn.addEventListener('click',function(){
      box.hidden=!box.hidden;
      if(!box.hidden){ inp.value=''; inp.placeholder='城市名，如 曲靖 / 大阪'; inp.focus(); }
    });
    var apply=function(){
      var name=(inp.value||'').trim();
      if(!name){ ls(K_PIN,null); ls(K_LOC,null); box.hidden=true; btn.textContent='换城市'; load(); return; }
      var u='https://nominatim.openstreetmap.org/search?format=json&limit=1&accept-language=zh&q='+encodeURIComponent(name);
      get(u,10000).then(function(j){
        var r=(j&&j[0])||null;
        if(!r) throw new Error('not found');
        var city=r.name||String(r.display_name||'').split(',')[0];
        ls(K_PIN,{city:city,lat:parseFloat(r.lat),lon:parseFloat(r.lon)});
        ls(K_LOC,null); ls(K_DATA,null); box.hidden=true; btn.textContent='恢复自动'; load();
      }).catch(function(){ inp.value=''; inp.placeholder='没找到，换个写法再试'; inp.focus(); });
    };
    ok.addEventListener('click',apply);
    inp.addEventListener('keydown',function(e){ if(e.key==='Enter'){ e.preventDefault(); apply(); } });
    box.addEventListener('submit',function(e){ e.preventDefault(); apply(); });
  }
  load();
  setInterval(load,TTL_DATA);
})();
</script>
<!-- ===WX-JS-END=== -->
</body>
</html>

'@
# <<< PANEL_HTML_END

# 把内嵌的面板 HTML 释放成真文件。不带 BOM: 浏览器读 HTML 不需要它。
function Write-BwPanelHtml([string]$path) {
  if (-not $path) { return $false }
  try {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($path, [string]$global:BwPanelHtml, $enc)
    return $true
  } catch { return $false }
}

# ---- 快捷方式与开机自启（V2.4.0 从 menu.ps1 搬来） ----
# 为什么搬: 界面改成网页控制台之后, 「开机自动换」和「桌面快捷方式」要由面板通过接口改,
# 而它们以前写在 menu.ps1 里。menu.ps1 现在只剩"起服务 + 开浏览器"几十行。
# 这几个全局常量原来也定义在 menu.ps1, 一并搬过来(注意: 这里**不放**版本号常量,
# 版本只在 launcher.py 与 menu.ps1 定义 —— 发版自检会查这一点)。
$global:BWLnkName       = '桌面壁纸.lnk'
$global:BWLnkNameLegacy = '微软壁纸助手.lnk'
# 【2026-10-25 文件名更正】主程序文件名从「壁纸助手.exe」改成「桌面壁纸.exe」——
# 和显示名、快捷方式名、以及另外三款程序（LIVE直播源.exe / 热点新闻.exe）的口径对齐。
# 更早的「微软壁纸助手.exe」带着别人的商标，v2.1.0 起就不该出现在任何地方。
#
# 为什么**不**强行把老用户那份改名: 改名要动正在跑的进程、启动项、升级路径三处，
# 任何一步失手就是"升级之后程序起不来"那类事故。老名字照样是固定名，一律认，
# 原地覆盖升级会保持它自己的文件名不变；只有新下载的人拿到的是新名。
# 顺序即优先级：目录里同时存在多份时，取排在前面的那份。
$global:BWExeName        = '桌面壁纸.exe'
$global:BWExeNamesFixed  = @('桌面壁纸.exe', '壁纸助手.exe', '微软壁纸助手.exe')
$global:BWExeNameLegacy  = '微软壁纸助手.exe'

# ---------- 开机自动换壁纸 (绿色做法: 往「启动」文件夹放个快捷方式, 不需要管理员) ----------
# 快捷方式指向固定名 exe(桌面壁纸.exe, 老用户原地保留旧名) --daemon。exe 是 GUI 子系统程序, 后台模式
# 一个控制台都不建, 所以开机拉起时不会闪任何窗口。
function Get-BwStartupLnk {
  # MWA_STARTUP_DIR: 只给自检/演练用（把启动项目录指到临时目录），
  # 免得测试往用户真正的「启动」文件夹里放/删快捷方式。
  $d = [string]$env:MWA_STARTUP_DIR
  if (-not $d) { $d = [Environment]::GetFolderPath('Startup') }
  return (Join-Path $d $global:BWLnkName)
}
# 老名字的启动项(从旧版升上来的用户那儿还留着)。只用来"搬一次家":
# 存在就把它改成新名字, 不让新旧两份同时躺在启动文件夹里。
function Get-BwStartupLnkLegacy {
  $d = [string]$env:MWA_STARTUP_DIR
  if (-not $d) { $d = [Environment]::GetFolderPath('Startup') }
  return (Join-Path $d $global:BWLnkNameLegacy)
}
# 快捷方式要指向**固定名**那份 exe (桌面壁纸.exe, 老用户原地保留旧名), 而不是 桌面壁纸-v2.2.1.exe。
# 指到带版本号的名字上, 下一次升级换了文件名, 开机自动换就无声失效了 ——
# 用户不打开菜单根本看不出来 (v1.3.0 就是这么断的: CHANGELOG 说了要用固定名,
# 但部署时只拷了带版本号的那份, 于是建快捷方式时直接用了当前 exe 路径)。
# 所以: 固定名存在就用它; 不存在就自己复制一份出来, 再不行才退回当前 exe。
function Get-BwFixedExe {
  $cur = ''
  $p = Join-Path $global:BWRoot 'launcher.txt'
  if (Test-Path -LiteralPath $p) { $cur = (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim() }
  if (-not $cur) { return '' }
  if (-not (Test-Path -LiteralPath $cur)) { return '' }
  # 2026-10-12 改名双名兼容: 老用户原位覆盖后文件名还是老名, 新装是新名 ——
  # 哪个真实存在用哪个; 都不在(当前 exe 是带版本号的名字)就回新名, 由 Ensure 复制出一份。
  $dir = Split-Path $cur -Parent
  foreach ($nm in $global:BWExeNamesFixed) {
    $cand = Join-Path $dir $nm
    if (Test-Path -LiteralPath $cand) { return $cand }
  }
  return (Join-Path $dir $global:BWExeName)
}
function Ensure-BwFixedExe {
  $fixed = Get-BwFixedExe
  if (-not $fixed) { return '' }
  if (Test-Path -LiteralPath $fixed) { return $fixed }
  # 固定名那份还没拷过来 —— 从当前 exe 复制一份, 内容一模一样。
  # 只在本程序自己所在目录里操作, 不碰系统, 复制失败也无所谓(下面会退回当前 exe)。
  $cur = (Get-Content -LiteralPath (Join-Path $global:BWRoot 'launcher.txt') -Raw -Encoding UTF8).Trim()
  try { Copy-Item -LiteralPath $cur -Destination $fixed -Force; return $fixed } catch { return '' }
}
function Get-BwLauncherPath {
  $fixed = Ensure-BwFixedExe
  if ($fixed -and (Test-Path -LiteralPath $fixed)) { return $fixed }
  $p = Join-Path $global:BWRoot 'launcher.txt'
  if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8).Trim() }
  return ''
}
# exe 换个地方放之后, 启动文件夹里的快捷方式还指着老位置 ——
# 菜单上却照样显示"开", 用户根本看不出来开机后其实什么都没拉起来。
# 所以每次进菜单都核对一下, 指错了就重新指到当前这份 exe。
# 顺带把老版本"指向带版本号文件名"的快捷方式也修正成固定名。
function Repair-BwAutoStart {
  # 老名字的启动项(旧版留下的)先搬成新名字, 再照原来的逻辑核对指向
  $legacyLnk = Get-BwStartupLnkLegacy
  if (Test-Path -LiteralPath $legacyLnk) { [void](Move-BwLnkToNewName $legacyLnk) }
  $lnk = Get-BwStartupLnk
  if (-not (Test-Path -LiteralPath $lnk)) { return $false }
  $want = Get-BwLauncherPath
  if ((-not $want) -or (-not (Test-Path -LiteralPath $want))) { return $false }
  $sh = $null
  $cur = ''
  try {
    $sh = New-Object -ComObject WScript.Shell
    $cur = $sh.CreateShortcut($lnk).TargetPath
  } catch { return $false }
  if ($cur -and (Test-Path -LiteralPath $cur) -and ($cur -eq $want)) { return $false }
  try {
    $sc = $sh.CreateShortcut($lnk)
    $sc.TargetPath       = $want
    $sc.Arguments        = '--daemon'
    $sc.WorkingDirectory = (Split-Path $want -Parent)
    $sc.Description      = '桌面壁纸 - 开机自动换壁纸'
    $sc.IconLocation     = (Get-BwIconLocation $want)
    $sc.Save()
    Log ('开机自动换: 快捷方式原先指向 [' + $cur + '], 已改指 [' + $want + ']')
    return $true
  } catch { return $false }
}
# ---------- 桌面快捷方式 ----------
# 桌面上要一直有一个能双击打开菜单的快捷方式, 不用用户自己动手建:
# 在设置 [6] 里关掉之后就完全不动, 也不再自动建。
#   · 没有 -> 建一个, **只建这一次** (首次运行就会有)
#   · exe 换了地方 -> 改指过去 (挪到哪个盘都跟着)
#   · exe 被新版本覆盖过 (文件比快捷方式新) -> 重写一遍, 顺带把图标刷新成新版的
#
# 关键一条: **它建在哪儿, 以后就认哪儿**。
# 用户把快捷方式收进桌面上的文件夹 (比如「图标」) 是常事, 不能因为他挪了一下,
# 程序就在桌面根再冒一个出来 —— 那样每次打开菜单桌面上都会多一个。
# 所以位置记在 config.json 里; 记的位置没了, 先去桌面和一层子目录里找,
# 找不着且从来没建过才建; 建过又被删掉的, 就不建了 (尊重用户删掉它的决定)。
# 想重建: 设置 [6] 里关一次再开。
# 快捷方式的"建在哪儿 / 建没建过"单独存一个小文件, **不写进 config.json**。
# 理由: 主菜单靠"config.json 在不在"来判断要不要走首次运行向导。
# 要是建快捷方式时顺手把 config.json 也写了, 用户还没选保存目录, 向导就被跳过,
# 壁纸会默默存到默认位置 —— 那是替用户做了决定, 不能这么干。
function Get-BwDeskInfo {
  $p = Join-Path $global:BWRoot 'desktop_shortcut.json'
  $o = $null
  if (Test-Path -LiteralPath $p) {
    try { $o = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $o = $null }
  }
  if (-not $o) { $o = New-Object PSObject }
  if (-not $o.PSObject.Properties['path'])    { Add-Member -InputObject $o NoteProperty path '' -Force }
  if (-not $o.PSObject.Properties['created']) { Add-Member -InputObject $o NoteProperty created '' -Force }
  return $o
}
function Save-BwDeskInfo($o) {
  $p = Join-Path $global:BWRoot 'desktop_shortcut.json'
  try { [System.IO.File]::WriteAllText($p, ($o | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false))) } catch {}
}
function Get-BwDesktopLnk {
  $i = Get-BwDeskInfo
  if ($i.path) { return $i.path }
  return (Join-Path (Get-BwDesktopDir) $global:BWLnkName)
}
# 桌面在哪。抽成一个函数是因为测试要能把它换成临时目录 ——
# 不然"首次自动建快捷方式"那条分支只能往真桌面上建, 测试就没法隔离了。
function Get-BwDesktopDir {
  # MWA_DESKTOP_DIR: 只给自检/演练用。
  # 2026-10-23 真事故: 自检的"关掉桌面快捷方式"这一步, 找的是**真桌面**,
  # 把用户放在「桌面\桌面图标」里的快捷方式删掉了(已按原样重建)。
  # 有了这个环境变量, 演练就只在自己造的假桌面里动。
  $d = [string]$env:MWA_DESKTOP_DIR
  if ($d) { return $d }
  return ([Environment]::GetFolderPath('Desktop'))
}
# 桌面根目录找不到时, 再往桌面上的一层子目录里找一遍 (用户收进文件夹的情况)
function Find-BwDesktopLnk {
  $desk = Get-BwDesktopDir
  # 新名字优先; 老名字也认(升级上来的用户桌面上留着的还是旧名字那份)
  foreach ($nm in @($global:BWLnkName, $global:BWLnkNameLegacy)) {
    $hit = @()
    try { $hit = @(Get-ChildItem -LiteralPath $desk -File -Filter $nm -ErrorAction SilentlyContinue) } catch { $hit = @() }
    if ($hit.Count -eq 0) {
      try {
        $subs = @(Get-ChildItem -LiteralPath $desk -Directory -ErrorAction SilentlyContinue)
        foreach ($s in $subs) {
          $f = @(Get-ChildItem -LiteralPath $s.FullName -File -Filter $nm -ErrorAction SilentlyContinue)
          if ($f.Count -gt 0) { $hit = @($f[0]); break }
        }
      } catch {}
    }
    if ($hit.Count -gt 0) { return $hit[0].FullName }
  }
  return ''
}
# 快捷方式的图标从哪取: 优先数据目录里那份独立的 .ico 文件, 没有才退回 exe 自己。
#
# 为什么不直接用 exe: Windows 的图标缓存是按「exe 的完整路径」记的。老版本 exe 占着
# 同一个路径时 (比如 D:\Program Files\微软壁纸助手.exe), 即使文件已经换成新版,
# 缓存里存的还是旧图标 —— 表现为"放桌面一个样、拖进文件夹又一个样"。
# 独立的 .ico 是另一条路径, 没被旧版本污染过, 显示出来的始终是这张图。
function Get-BwIconLocation([string]$exe) {
  # 2026-10-12 改名: 数据目录里的图标, 新装是「壁纸助手.ico」; 老用户热更上来的
  # 还是「微软壁纸助手.ico」(payload 只补缺失不覆盖同名旧物) —— 两个名都认, 新名优先。
  foreach ($nm in @('壁纸助手.ico', '微软壁纸助手.ico')) {
    $ico = Join-Path $global:BWRoot $nm
    if (Test-Path -LiteralPath $ico) { return ('{0},0' -f $ico) }
  }
  return ('{0},0' -f $exe)
}
# 真正写盘的那一步: 返回 create / update / ok / fail
function Write-BwShortcut($sh, [string]$lnk, [string]$want) {
  $need = 'create'
  if (Test-Path -LiteralPath $lnk) {
    $need = ''
    $cur = ''
    try { $cur = [string]$sh.CreateShortcut($lnk).TargetPath } catch { return 'fail' }
    if ($cur -ne $want) {
      $need = 'update'      # 指错地方了 (挪过/换过版本)
    } else {
      # 指向没变, 但 exe 文件本身更新过 -> 重存一次, 让图标跟着新版刷新
      $tw = (Get-Item -LiteralPath $want).LastWriteTime
      $tl = (Get-Item -LiteralPath $lnk).LastWriteTime
      if ($tw -gt $tl) { $need = 'update' }
    }
  }
  if (-not $need) { return 'ok' }
  try {
    $sc = $sh.CreateShortcut($lnk)
    $sc.TargetPath       = $want
    $sc.Arguments        = ''
    $sc.WorkingDirectory = (Split-Path $want -Parent)
    $ver = ''
    try { $ver = [string]$global:BWVersion } catch {}
    $sc.Description      = ('桌面壁纸 v' + $ver + ' - 双击打开控制台')
    $sc.IconLocation     = (Get-BwIconLocation $want)
    $sc.Save()
    if ($need -eq 'create') { Log ('桌面快捷方式: 已创建 -> ' + $lnk) }
    else { Log ('桌面快捷方式: 已更新, 指向 [' + $want + ']') }
    return $need
  } catch { return 'fail' }
}
# 返回: create / update / ok / gone / off / fail
#   gone = 以前建过, 现在没了 (被用户删了) —— 不再自动建
# 老名字的快捷方式 -> 新名字(同一个文件夹里改个名), 返回改完之后的路径。
# 为什么要搬: 显示名改了以后老 lnk 留着就是桌面上一个"旧名字"的空壳;
# 启动项里要是新旧并存, 还会变成两个开机自启。
function Move-BwLnkToNewName([string]$lnk) {
  if (-not $lnk) { return '' }
  $leaf = ''
  try { $leaf = Split-Path $lnk -Leaf } catch { return $lnk }
  if ($leaf -ne $global:BWLnkNameLegacy) { return $lnk }
  $dst = Join-Path (Split-Path $lnk -Parent) $global:BWLnkName
  if (Test-Path -LiteralPath $dst) {
    # 新名字那份已经在 -> 老的删掉(内容一样, 留着只会变成两个入口)
    try { Remove-Item -LiteralPath $lnk -Force -ErrorAction SilentlyContinue } catch {}
    return $dst
  }
  try {
    Move-Item -LiteralPath $lnk -Destination $dst -Force -ErrorAction Stop
    Log ('快捷方式改名: ' + $leaf + ' -> ' + $global:BWLnkName)
    return $dst
  } catch { return $lnk }
}
function Ensure-BwDesktopShortcut {
  $c = Get-BwConfig
  if ([string]$c.desktop_shortcut -eq 'off') { return 'off' }
  $want = Get-BwLauncherPath
  if ((-not $want) -or (-not (Test-Path -LiteralPath $want))) { return 'fail' }
  $sh = $null
  try { $sh = New-Object -ComObject WScript.Shell } catch { return 'fail' }
  $info = Get-BwDeskInfo

  # 1) 记住的位置还在 -> 就地更新 (用户挪进文件夹也跟着走, 不在桌面根另建)
  #    顺手补上"已经建过"的记号: 老版本留下的 desktop_shortcut.json 只有 path 没有
  #    created, 不补的话以后这个快捷方式一旦被删, 会被当成"从来没建过"又在桌面根新建一个。
  if ($info.path -and (Test-Path -LiteralPath $info.path)) {
    # 老名字的快捷方式: 先就地改成新名字, 再按新路径继续维护
    $newLnk = Move-BwLnkToNewName $info.path
    if ($newLnk -ne $info.path) { $info.path = $newLnk; Save-BwDeskInfo $info }
    if ([string]$info.created -ne 'yes') { $info.created = 'yes'; Save-BwDeskInfo $info }
    return (Write-BwShortcut $sh $info.path $want)
  }

  # 2) 记的位置没了 (被删/被挪) -> 桌面根和一层子目录里找, 找到了就接着用那个
  #    找着的要是还叫老名字, 一样就地改名 (用户把它收进文件夹时, 上面那条分支走不到,
  #    不改名的话桌面上就永远留着一个旧名字的壳)。
  $found = Move-BwLnkToNewName (Find-BwDesktopLnk)
  if ($found) {
    $info.path = $found
    $info.created = 'yes'   # 找着了就说明确实建过, 别再当成"从来没建过"
    Save-BwDeskInfo $info
    return (Write-BwShortcut $sh $found $want)
  }

  # 3) 从来没自动建过 -> 建这一次
  if ([string]$info.created -ne 'yes') {
    $target = Join-Path (Get-BwDesktopDir) $global:BWLnkName
    $r = Write-BwShortcut $sh $target $want
    if ($r -eq 'create') {
      $info.path = $target
      $info.created = 'yes'
      Save-BwDeskInfo $info
    }
    return $r
  }

  # 4) 建过, 但被删了 -> 不再打扰
  return 'gone'
}
function Test-BwAutoStart {
  # 老名字的启动项也算"开着" —— 否则升级上来的用户会看到"开机自动换: 关"而其实是开的
  return ((Test-Path -LiteralPath (Get-BwStartupLnk)) -or (Test-Path -LiteralPath (Get-BwStartupLnkLegacy)))
}
# 后台到底有没有在跑? 只看"开机自动换开了没"是不够的 ——
# 那个开关只是往启动文件夹放了个快捷方式, **本次开机**并不会自己跑起来。
# 所以客户会看到「开机自动换: 开」+「下次自动换: 15:52」, 以为程序在换,
# 其实这次开机压根没后台进程, 那个 15:52 永远不会兑现 —— 这就是「时间不会变」的由来。
# 认进程命令行里带 --daemon 的那个, 那是真正在按节拍换图的那个。
function Test-BwDaemonRunning {
  # 2026-10-20 提速: 原来用 Get-CimInstance Win32_Process 扫命令行, 每进一次菜单要 ~500ms
  # (WMI 查询本来就慢, 机器上 WMI 再慢一点就是一秒)。守护进程 mode_daemon 启动时会
  # 一直持有命名互斥体 Local\MSWallpaperAssistantDaemon (launcher.py 的 MUTEX_NAME),
  # 直接探测它在不在就行 —— 实测 14ms, 判定结果与原来一致。
  try {
    $mtx = [System.Threading.Mutex]::OpenExisting('Local\MSWallpaperAssistantDaemon')
    $mtx.Dispose()
    return $true
  } catch [System.Threading.WaitHandleCannotBeOpenedException] {
    return $false
  } catch [System.UnauthorizedAccessException] {
    # 名字存在、只是打不开 —— 说明确实有人持有它
    return $true
  } catch {
    # 兜底: 互斥体探测意外失败时退回老办法, 宁可慢也别误报"后台没跑"
    try {
      $flt = 'Name=' + ((@($global:BWExeNamesFixed) | ForEach-Object { "'" + $_ + "'" }) -join ' OR Name=')
      $ps = @(Get-CimInstance Win32_Process -Filter $flt -ErrorAction SilentlyContinue |
              Where-Object { $_.CommandLine -and ($_.CommandLine -like '*--daemon*') })
      return ($ps.Count -gt 0)
    } catch { return $false }
  }
}
# 立刻把后台拉起来(不等下次开机)。开机自启的快捷方式照建, 两件事一起办。
function Start-BwDaemonNow([string]$exe) {
  if ((-not $exe) -or (-not (Test-Path -LiteralPath $exe))) { return $false }
  try {
    Start-Process -FilePath $exe -ArgumentList '--daemon' -WorkingDirectory (Split-Path $exe -Parent) -WindowStyle Hidden
    return $true
  } catch { return $false }
}

# 开机自动换做成**两个按钮**, 不是一个会翻面的开关。
# 一个开关两面翻的问题是: 客户只看到「[A] 开机自动换壁纸 开/关」, 按下去到底是开还是关
# 得先记住现在是什么状态; 记反了就正好按成自己不想要的那一下 —— 而且后台进程会立刻停,
# 下次开机不换图, 他只会觉得"这软件不灵了"。
# 所以菜单上只摆当前**能做**的那一个动作: 关着就只显示 [A] 打开, 开着就只显示 [B] 关闭。
function Enable-BwAutoStart {
  # 老名字的启动项还在的话先搬成新名字, 免得启动文件夹里新旧两份并存(两个开机自启)
  $legacyLnk = Get-BwStartupLnkLegacy
  if (Test-Path -LiteralPath $legacyLnk) { [void](Move-BwLnkToNewName $legacyLnk) }
  $lnk = Get-BwStartupLnk
  $exe = Get-BwLauncherPath
  if ((-not $exe) -or (-not (Test-Path -LiteralPath $exe))) {
    Write-Host ('  找不到主程序「' + $global:BWExeName + '」(旧版文件名也行)。')
    Write-Host '  请直接双击那个 exe 打开本菜单, 再来开这个开关。'
    return $false
  }
  try {
    # 清掉可能残留的 daemon.stop —— 不清的话刚拉起来的后台会立刻自己退掉
    $sf = Join-Path $global:BWRoot 'daemon.stop'
    if (Test-Path -LiteralPath $sf) { Remove-Item -LiteralPath $sf -Force -ErrorAction SilentlyContinue }
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($lnk)
    $sc.TargetPath       = $exe
    $sc.Arguments        = '--daemon'
    $sc.WorkingDirectory = (Split-Path $exe -Parent)
    $sc.Description      = '桌面壁纸 - 开机自动换壁纸'
    $sc.IconLocation     = (Get-BwIconLocation $exe)
    $sc.Save()
    # 关键: 光放快捷方式, 本次开机不会自己跑起来。要等下一次开机才换图,
    # 客户当场看不到效果, 只会以为"按了没用"。所以顺手把后台立刻拉起来。
    $started = Start-BwDaemonNow $exe
    Write-Host '  已开启。下次登录后会在后台自动换壁纸, 一个窗口都不会闪。'
    Write-Host ('  启动项位置: ' + $lnk)
    Write-Host ('  指向: ' + $exe)
    if ($started) { Write-Host '  后台已经现在就跑起来了, 不用等下次开机 —— 到点就换。' -ForegroundColor Green }
    else { Write-Host '  (后台这次没拉起来, 下次开机才会自动跑)' -ForegroundColor DarkYellow }
    if ($global:BWExeNamesFixed -notcontains (Split-Path $exe -Leaf)) {
      Write-Host '  (这份 exe 名字里带版本号, 以后换新版本要重开一次本开关)' -ForegroundColor DarkYellow
    }
    return $true
  } catch { Write-Host ('  开启失败: ' + $_.Exception.Message); return $false }
}
function Disable-BwAutoStart {
  $lnk = Get-BwStartupLnk
  $legacyLnk = Get-BwStartupLnkLegacy
  if ((-not (Test-Path -LiteralPath $lnk)) -and (-not (Test-Path -LiteralPath $legacyLnk))) {
    Write-Host '  开机自动换本来就是关着的, 不用关。'
    return $false
  }
  # 新老名字都清掉 —— 只删一个的话, 另一个还会在开机时把后台拉起来
  foreach ($p in @($lnk, $legacyLnk)) {
    if (Test-Path -LiteralPath $p) { try { Remove-Item -LiteralPath $p -Force } catch {} }
  }
  # 告诉还在后台跑的 daemon 收工
  try { Set-Content -LiteralPath (Join-Path $global:BWRoot 'daemon.stop') -Value 'stop' -Encoding ASCII } catch {}
  Write-Host '  已关闭开机自动换壁纸。想再开, 回来按 [A] 就行。'
  return $true
}

# 用户在面板上**主动**打开「桌面快捷方式」时用这个。
# 为什么不能直接用 Ensure-BwDesktopShortcut: 它有一条"用户删过就不再自动建"的保护
# （尊重用户删掉图标的决定），于是"你主动点开"也会被它挡回来，表现为"点了没反应"。
function New-BwDesktopShortcutForce {
  $info = Get-BwDeskInfo
  $want = Get-BwLauncherPath
  if ((-not $want) -or (-not (Test-Path -LiteralPath $want))) { return 'fail' }
  # 2026-10-23 用户要求：「开 -> 桌面有图标」。
  # 原来会沿用记录里的路径，而那个路径是桌面里的子文件夹（…\桌面\桌面图标\），
  # 资源管理器桌面上根本不显示子文件夹里的东西 —— 用户看到的就是"开了没变化"。
  # 所以主动打开时一律建在**桌面根目录**，并把记录改成这个位置。
  $target = Join-Path (Get-BwDesktopDir) $global:BWLnkName
  $dir = Split-Path $target -Parent
  if ($dir -and -not (Test-Path -LiteralPath $dir)) {
    try { [void][System.IO.Directory]::CreateDirectory($dir) } catch {}
  }
  $sh = $null
  try { $sh = New-Object -ComObject WScript.Shell } catch { return 'fail' }
  $r = Write-BwShortcut $sh $target $want
  if ($r -ne 'fail') {
    $info.path = $target
    $info.created = 'yes'
    Save-BwDeskInfo $info
    Log ('桌面快捷方式: 已按用户操作重建 -> ' + $target)
  }
  return $r
}

# 面板里把「桌面快捷方式」关掉时, 要把桌面上那个 lnk 真删掉 ——
# 只改 config 不删文件, 用户会看到"关了但图标还在"。
function Remove-BwDesktopShortcut {
  $paths = @()
  try { $info = Get-BwDeskInfo; if ($info.path) { $paths += [string]$info.path } } catch {}
  # 桌面根那份也要删（主动打开时是建在这里的）
  try { $paths += (Join-Path (Get-BwDesktopDir) $global:BWLnkName) } catch {}
  try { $p = Find-BwDesktopLnk; if ($p) { $paths += [string]$p } } catch {}
  $n = 0
  foreach ($p in $paths) {
    if ($p -and (Test-Path -LiteralPath $p)) {
      try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop; $n++ } catch {}
    }
  }
  if ($n -gt 0) {
    try { $info2 = Get-BwDeskInfo; $info2.path = ''; $info2.created = 'yes'; Save-BwDeskInfo $info2 } catch {}
  }
  Log ('桌面快捷方式: 已按设置删掉 ' + $n + ' 个')
  return $n
}

# ---------- [F] 收藏当前这张壁纸 ----------
# 取当前壁纸: 优先用 state 里程序自己记的那张, 读不到再回退注册表
# (用户可能自己手动换过壁纸, 那张也一样该能收藏)。

# ---- 面板用的 JSON 输出 ----
# 为什么不用 ConvertTo-Json: 实测(2026-10-23) 它把从 Get-Content 拿到的两行日志
# 序列化成了 6 万多字符(PSObject 包装被当成对象全量展开), 整个 state 拼完就不返回了。
# 这里只处理我们真正会输出的几种形状: 字典 / 数组 / 字符串 / 数字 / 布尔 / 普通对象。
function ConvertTo-BwPanelJsonStr([string]$s) {
  if ($null -eq $s) { $s = '' }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('"')
  foreach ($ch in $s.ToCharArray()) {
    $c = [int][char]$ch
    if ($ch -eq '"') { [void]$sb.Append('\"') }
    elseif ($ch -eq '\') { [void]$sb.Append('\\') }
    elseif ($c -eq 10) { [void]$sb.Append('\n') }
    elseif ($c -eq 13) { [void]$sb.Append('\r') }
    elseif ($c -eq 9) { [void]$sb.Append('\t') }
    elseif ($c -lt 32) { [void]$sb.Append(('\u{0:x4}' -f $c)) }
    else { [void]$sb.Append($ch) }
  }
  [void]$sb.Append('"')
  return $sb.ToString()
}

function Add-BwPanelJson($sb, $v) {
  if ($null -eq $v) { [void]$sb.Append('null'); return }
  if ($v -is [string]) { [void]$sb.Append((ConvertTo-BwPanelJsonStr $v)); return }
  if ($v -is [bool]) { if ($v) { [void]$sb.Append('true') } else { [void]$sb.Append('false') }; return }
  if (($v -is [int]) -or ($v -is [long]) -or ($v -is [double]) -or ($v -is [decimal])) {
    [void]$sb.Append(([string]$v)); return
  }
  if ($v -is [System.Collections.IDictionary]) {
    [void]$sb.Append('{')
    $first = $true
    foreach ($k in $v.Keys) {
      if (-not $first) { [void]$sb.Append(',') }
      $first = $false
      [void]$sb.Append((ConvertTo-BwPanelJsonStr ([string]$k)))
      [void]$sb.Append(':')
      Add-BwPanelJson $sb $v[$k]
    }
    [void]$sb.Append('}')
    return
  }
  if ($v -is [System.Collections.IEnumerable]) {
    [void]$sb.Append('[')
    $first = $true
    foreach ($x in $v) {
      if (-not $first) { [void]$sb.Append(',') }
      $first = $false
      Add-BwPanelJson $sb $x
    }
    [void]$sb.Append(']')
    return
  }
  # 普通对象: 按属性逐个输出(这里只有 PSCustomObject, 不会有循环引用)
  [void]$sb.Append('{')
  $first = $true
  foreach ($p in $v.PSObject.Properties) {
    if (-not $first) { [void]$sb.Append(',') }
    $first = $false
    [void]$sb.Append((ConvertTo-BwPanelJsonStr ([string]$p.Name)))
    [void]$sb.Append(':')
    Add-BwPanelJson $sb $p.Value
  }
  [void]$sb.Append('}')
}

function ConvertTo-BwPanelJson($v) {
  $sb = New-Object System.Text.StringBuilder
  Add-BwPanelJson $sb $v
  return $sb.ToString()
}

# ---- 本地服务 ----
# 为什么手写最小 HTTP 而不用 HttpListener:
#   HttpListener 在部分机器上需要 URL 保留(要管理员), 换台机器就可能起不来;
#   TcpListener 只要绑 127.0.0.1, 普通用户一定开得起来。这里只服务一个本地页面,
#   不需要完整 HTTP 实现 —— 读到空行就够, 只处理 GET。
# 【2026-10-26 修】浏览器自己有一张「不安全端口」禁行表：Firefox 在
#   netwerk/base/nsIOService.cpp 的 kRestrictedPorts（83 项），Chromium/Edge 在
#   net/base/port_util.cc（79 项，是前者的子集，只少 4190/6679）。**撞上就直接
#   ERR_UNSAFE_PORT，浏览器连请求都不发** —— 服务端完全不知道有人来过。
#   现场：本机 11:33 系统随机发到 6666（IRC 备选端口），日志「面板: 本地服务已启动
#   -> http://127.0.0.1:6666/」，我用脚本取同一地址能拿到完整 108,934 B 页面、
#   /api/state 也 200，用户点图标却「控制台打不开」，连点三次全被「已经在跑, 直接复用」
#   指回这个死端口。所以端口不能全交给系统随机发。
# 这张表取两家并集，另外把 1024 以下一并排除（特权段，也容易撞上别人的服务）。
$global:BwBannedBrowserPorts = @(
  0, 1, 7, 9, 11, 13, 15, 17, 19, 20, 21, 22, 23, 25, 37, 42, 43, 53, 69, 77, 79, 87, 95,
  101, 102, 103, 104, 109, 110, 111, 113, 115, 117, 119, 123, 135, 137, 139, 143, 161, 179,
  389, 427, 465, 512, 513, 514, 515, 526, 530, 531, 532, 540, 548, 554, 556, 563, 587, 601,
  636, 989, 990, 993, 995, 1719, 1720, 1723, 2049, 3659, 4045, 4190, 5060, 5061, 6000, 6566,
  6665, 6666, 6667, 6668, 6669, 6679, 6697, 10080
)

function Test-BwBrowserSafePort {
  param([int]$Port)
  if ($Port -lt 1024) { return $false }
  if ($global:BwBannedBrowserPorts -contains $Port) { return $false }
  return $true
}

# 系统随机发一个端口（发不到就回 0）。单独拆出来是为了能被测试替换掉：
# 「系统发到禁行端口时到底会不会绕开」这件事，本机动态端口段会变（今天压到 1254–1453，
# 过一会儿又跳到 52000+），拿真机运气当判据的测试必然时灵时不灵，不如把这里做成可注入的桩。
function Get-BwPanelOsPort {
  try {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start()
    $p = ([System.Net.IPEndPoint]$l.LocalEndpoint).Port
    $l.Stop()
    return $p
  } catch {
    return 0
  }
}

function Get-BwPanelPort {
  # 1) 先让系统发几次 —— 它一般给 49152+ 的动态私有段，既快又不会撞已在听的端口。
  for ($i = 0; $i -lt 8; $i++) {
    $p = Get-BwPanelOsPort
    if ((Test-BwBrowserSafePort $p)) { return $p }
    Log ('面板: 系统发到 ' + $p + ' 是浏览器禁行端口, 换一个再试')
  }
  # 2) 连着 8 次都不走运（本机就被 Hyper-V 的端口保留段挤到过低端口）：
  #    自己在 49153–65534 里挑一个当场试开一次，开得了才用。
  for ($i = 0; $i -lt 40; $i++) {
    $p = Get-Random -Minimum 49153 -Maximum 65535
    if (-not (Test-BwBrowserSafePort $p)) { continue }
    $free = $false
    try {
      $l2 = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $p)
      $l2.Start(); $l2.Stop(); $free = $true
    } catch { $free = $false }
    if ($free) { return $p }
  }
  return 0
}

function Send-BwPanelResponse($stream, [int]$code, [string]$type, [byte[]]$body, [string]$cache = 'no-store',
                              [string]$etag = '', [string]$lastMod = '') {
  $reason = 'OK'
  if ($code -eq 304) { $reason = 'Not Modified' }
  elseif ($code -eq 403) { $reason = 'Forbidden' }
  elseif ($code -eq 404) { $reason = 'Not Found' }
  elseif ($code -eq 500) { $reason = 'Server Error' }
  if ($null -eq $body) { $body = New-Object byte[] 0 }
  $head = ("HTTP/1.1 {0} {1}`r`nContent-Type: {2}`r`nContent-Length: {3}`r`nCache-Control: {4}`r`nConnection: close`r`n" -f $code, $reason, $type, $body.Length, $cache)
  # 2026-10-24: 图库缩略图要能缓存/304(网格里几十张图, 每次重开面板都重下太浪费)。
  if ($etag) { $head = $head + 'ETag: ' + $etag + "`r`n" }
  if ($lastMod) { $head = $head + 'Last-Modified: ' + $lastMod + "`r`n" }
  $head = $head + "`r`n"
  $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($hb, 0, $hb.Length)
  if ($body.Length -gt 0) { $stream.Write($body, 0, $body.Length) }
  $stream.Flush()
}

# ---- 图库只读接口 (2026-10-24 UI 整改新增) ----
# 为什么要单开两个接口:
#   原来面板只能按「必应库 / 聚焦库」分页拿 60 张、而且**看图必须带令牌**(/api/wall);
#   新图库页要一次拿到"文件名 / 时间 / 是否收藏 / 缩略图地址", 还要能 304 缓存,
#   否则网格里几十张 4K 图每次重开面板都重下一遍, 单线程服务会被拖住。
# 两个接口都是**只读**、只回数据目录内的图片、只认图片扩展名; 不返回任何绝对路径。
function Get-BwPanelGalleryItems {
  # 2026-11-06 用户「三个按钮必须指哪打哪」: -WithPath 只在请求带正确令牌时才开,
  # 免令牌调用照旧不返回任何绝对路径(原安全口径不变)。带了 path, 图库的「原图」才能
  # 走 /api/wall 拿磁盘上的真图, 而不是退回 ?panel=thumb 那个缩略图地址。
  param([string]$src = 'all', [switch]$FavOnly, [int]$Skip = 0, [int]$Take = 48, [switch]$WithPath)
  if ($Take -le 0) { $Take = 48 }
  if ($Take -gt 200) { $Take = 200 }
  if ($Skip -lt 0) { $Skip = 0 }
  $c = Get-BwConfig
  $s = Get-BwState
  # 收藏名单里存的是"不带扩展名的名字"(也兼容带扩展名的老数据), 统一折算成 Get-BwNameKey 再比
  $favKeys = @{}
  try {
    foreach ($f in (Get-BwFav $s)) {
      $k = Get-BwNameKey ([string]$f)
      if ($k) { $favKeys[$k] = $true }
    }
  } catch {}
  $srcL = ([string]$src).Trim().ToLower()
  if (-not $srcL) { $srcL = 'all' }
  $dirs = @()
  if (($srcL -eq 'all') -or ($srcL -eq 'bing')) {
    $dirs += [PSCustomObject]@{ key = 'bing'; dir = [string]$c.bing_save_dir }
  }
  if (($srcL -eq 'all') -or ($srcL -eq 'spotlight')) {
    $dirs += [PSCustomObject]@{ key = 'spotlight'; dir = [string]$c.spotlight_save_dir }
  }
  if (($srcL -eq 'all') -or ($srcL -eq 'local')) {
    $ld = Get-BwLocalDir $c
    if ($ld) { $dirs += [PSCustomObject]@{ key = 'local'; dir = $ld } }
  }
  # 万象 / 随拍两个独立图库也能在「浏览图库」里按库筛选。
  foreach ($sdef in @(Get-BwSourceDefs)) {
    if (($srcL -eq 'all') -or ($srcL -eq [string]$sdef.Key)) {
      $sd = Get-BwSrcDir $c $sdef.Key
      if ($sd) { $dirs += [PSCustomObject]@{ key = [string]$sdef.Key; dir = $sd } }
    }
  }
  $files = @()
  foreach ($dd in $dirs) {
    $d = [string]$dd.dir
    if (-not $d) { continue }
    try { if (-not (Test-Path -LiteralPath $d)) { continue } } catch { continue }
    try {
      foreach ($f in @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue |
                       Where-Object { Test-BwImgFile $_.Name })) {
        $files += [PSCustomObject]@{ File = $f; Src = [string]$dd.key }
      }
    } catch {}
  }
  # 新的排前面(和原来"浏览图库"按文件名倒序一致); 时间相同再按名字倒序, 保证每次顺序一样。
  $files = @($files | Sort-Object -Property @{ Expression = { $_.File.LastWriteTimeUtc }; Descending = $true },
                                          @{ Expression = { $_.File.Name }; Descending = $true })
  $out = @()
  $seen = 0
  foreach ($it in $files) {
    $nm = [string]$it.File.Name
    $isFav = $false
    try { if ($favKeys.ContainsKey([string](Get-BwNameKey $nm))) { $isFav = $true } } catch {}
    if ($FavOnly -and (-not $isFav)) { continue }
    if ($seen -lt $Skip) { $seen++; continue }
    if ($out.Count -ge $Take) { break }
    $seen++
    # src 是这张图归属的库, 后端 use/del 靠它把查找范围钉死在这一个目录,
    # 不再全库按名字找第一个命中(跨库万一重名就会指错图)。
    $row = [ordered]@{
      name  = $nm
      src   = [string]$it.Src
      display = ''
      time  = $it.File.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
      ts    = [long]([DateTimeOffset]::new($it.File.LastWriteTimeUtc.ToUniversalTime()).ToUnixTimeSeconds())
      fav   = $isFav
      thumb = ('/?panel=thumb&name=' + [System.Uri]::EscapeDataString($nm) +
               '&v=' + [string]$it.File.LastWriteTimeUtc.Ticks)
    }
    # 只有万象/随拍带中文译名; 必应/聚焦/本地不读文件头, 免得每次翻页白读 48 x 64KB。
    if (([string]$it.Src -eq 'commons') -or ([string]$it.Src -eq 'picsum') -or ([string]$it.Src -eq 'wallhaven')) {
      try { $row['display'] = Get-BwDisplayMeta ([string]$it.File.FullName) } catch { $row['display'] = '' }
    }
    if ($WithPath) { $row['path'] = [string]$it.File.FullName }
    $out += $row
  }
  return $out
}
# 2026-11-06 「所有图片的出处都集中在主页上反映」: 每张图只读文件头 64KB,
# 从 JPEG 自己的 COM 注释段里取署名元数据。绝不 ReadAllBytes 整张 4K 图 ——
# 一个库最多 200 张, 全量读(单张 3~8 MB)会把单线程的本机服务拖住。
function Get-BwFileCredit([string]$path) {
  $n = 0; $buf = $null
  try {
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      $n = [int][Math]::Min(65536, $fs.Length)
      $buf = New-Object byte[] $n
      [void]$fs.Read($buf, 0, $n)
    } finally { $fs.Dispose() }
  } catch { return $null }
  if ($n -lt 4 -or -not $buf -or $buf[0] -ne 0xFF -or $buf[1] -ne 0xD8) { return $null }
  $i = 2
  while ($i -lt ($n - 3)) {
    if ($buf[$i] -ne 0xFF) { break }
    $mk = $buf[$i + 1]
    if ($mk -eq 0xDA) { break }
    if ((($mk -ge 0xD0) -and ($mk -le 0xD7)) -or ($mk -eq 0x01)) { $i += 2; continue }
    $len = ([int]$buf[$i + 2]) * 256 + ([int]$buf[$i + 3])
    if ($len -lt 2) { break }
    if ($mk -eq 0xFE) {
      $payLen = $len - 2
      if (($i + 4 + $payLen) -le $n) {
        $s = ''
        try { $s = [System.Text.Encoding]::UTF8.GetString($buf, ($i + 4), $payLen) } catch {}
        if ($s.StartsWith('{') -and ($s -match '桌面壁纸|微软壁纸助手')) {
          try { return ($s | ConvertFrom-Json) } catch { return $null }
        }
      }
    }
    $i += 2 + $len
  }
  return $null
}
# ===== 2026-11-09 用户「命名要读图片的页面意思」: 显示名质量闸门 + 人工核定名 =====
# 背景: 旧版管线把整句英文 desc 机翻直译落进 zhname(如「美国在曼哈顿片岩基岩露头的冰川
# 条纹可见冬季夜间与…中央公园纽约纽约」), 虽标 cv=2 却不是「地点+场景」的干净短名;
# Get-BwDisplayMeta 原来见 cv=2 就无条件取 zhname, 于是机翻长串一直挂在界面上。
# 两道治理: ① approved_names.tsv 的人工核定名优先(用户逐张核定, 可逆, 零联网零积分);
# ② cv=2 的 zhname 必须过「干净短名」检查, 不合格才走本地管线派生, 且派生名只有确实更短
#   更干净才采用 —— 全库 31 张实测: 粗暴全量重跑会把「德国北莱茵-…圣保罗大教堂」改成
#   「德国的广场」、「美国纽约洛克菲勒中心远眺帝国大厦」改成「美国纽约落日时分的广场」,
#   所以只治明显机翻腔长串, 通顺名一律不动。
function Test-BwCleanZhName([string]$name) {
  $n = ([string]$name).Trim()
  if (-not $n) { return $false }
  if ($n.Length -lt 4 -or $n.Length -gt 26) { return $false }
  if ($n -match '[A-Za-z<>\\]|…') { return $false }
  # 机翻套话 / 直译整句特征
  if ($n -match '来自的照片|拍摄于的照片|审核来自|图像由可信|唯一盛开|当时唯一|可见.{0,20}为背景|可以追溯到|起源于年') { return $false }
  # 2026-11-09 二次加强: 长度合格但「还是之前的味道」的机翻句式。
  # 典型: 「…的一部分」「从…看到的…」「…景色。利托克洛，马其顿中部」
  #      「…年的路易斯号桥的波尔图」——都是把英文整句直译后硬拼成名字。
  # 刻意不查 '-' / '·', 也不查「远眺」: 「德国北莱茵-威斯特法伦明斯特圣保罗大教堂」
  # 「美国纽约洛克菲勒中心远眺帝国大厦」这类已核定/通顺的好名必须原样保留。
  if ($n -match '的一部分$|看到的|从[^，。]{1,16}(看|望|眺)|[，,。;；]|年的.{0,8}的|景色。|号桥.{0,8}号桥') { return $false }
  # 尾部连续重复(纽约纽约 / 照片照片)
  if ($n -match '(.{2,4})\1$') { return $false }
  # 半截话标点收尾
  if ($n -match '[，,。\.；;：:、]$') { return $false }
  if (([regex]::Matches($n, '[\u4e00-\u9fa5]')).Count -lt 2) { return $false }
  return $true
}
# 人工核定名: 先按页面原题(origname)精确匹配, 再退到作品名(title)。
function Get-BwApprovedDisplayName($m) {
  if (-not $m) { return '' }
  $a = ''
  try { $a = Get-BwApprovedName ([string]$m.origname) } catch {}
  if (-not $a) { try { $a = Get-BwApprovedName ([string]$m.title) } catch {} }
  return [string]$a
}
# 面板显示名: 人工核定名 > 干净的内嵌译名 > 本地派生的更优短名 > 原样。按 文件改动时刻+大小 缓存。
# 面板 GET 绝不在这一步联网翻译 —— 翻译只在后台补货里做, 这里只读文件头 64KB。
function Get-BwDisplayMeta([string]$path) {
  if (-not $path) { return '' }
  if (-not $global:BwDisplayCache) { $global:BwDisplayCache = @{} }
  $fi = $null
  try { $fi = Get-Item -LiteralPath $path -ErrorAction Stop } catch { return '' }
  # 2026-11-09: 缓存键必须带上 approved_names.tsv 的改动时刻 —— 否则用户改了白名单,
  # 面板因命中旧缓存仍显示旧名字, 又是「逻辑有了却不采纳」。带上后改 tsv 即刻生效, 无需重启。
  $apTick = '0'
  try {
    $apFile = Join-Path ([string]$global:BWRoot) 'approved_names.tsv'
    if (Test-Path -LiteralPath $apFile) { $apTick = [string]((Get-Item -LiteralPath $apFile).LastWriteTimeUtc.Ticks) }
  } catch {}
  # 2026-11-12: 命名逻辑(core.ps1)变了也要让本进程内的显示缓存失效 —— 与 nameVer 同理。
  $coreTick = '0'
  try {
    $cpFile = Join-Path ([string]$global:BWRoot) 'core.ps1'
    if (Test-Path -LiteralPath $cpFile) { $coreTick = [string]((Get-Item -LiteralPath $cpFile).LastWriteTimeUtc.Ticks) }
  } catch {}
  $k = ([string]$fi.LastWriteTimeUtc.Ticks) + '|' + ([string]$fi.Length) + '|' + $apTick + '|' + $coreTick
  if ($global:BwDisplayCache.ContainsKey($path)) {
    $hit = $global:BwDisplayCache[$path]
    if ($hit -and ([string]$hit.Key -eq $k)) { return [string]$hit.Display }
  }
  $d = ''
  $m = Get-BwFileCredit $path
  if ($m) {
    # ① 人工核定名(approved_names.tsv)优先 —— 用户逐张核定的「地点+场景」短名。
    $d = Get-BwApprovedDisplayName $m
    if (-not $d) {
      $old = [string]$m.zhname
      $cv  = [string]$m.caption_version
      # 2026-11-12 用户「都变成我审核了」真正根因: 旧代码只要「cv=2 且干净短名」就把内嵌旧名
      # 直接上界面, 从不过三要素闸 —— 于是「安吉利斯港码头」这种没国家的名字一直挂在面板上,
      # 只能靠人工逐张核定。现在对 Commons 四源: 页面地理能认出时, 旧名必须过三要素才沿用;
      # 过不了就强制进 ③ 派生线自动重算(认出的地理已补进词典/坐标表), 不再等人审。
      $srcIsCommons = ([string]$m.source_type) -in @('万象','随拍','维基共享','真实摄影')
      $forceRedrive = $false
      if ($srcIsCommons -and $old) {
        try {
          $geoOld = [string](Get-BwGeoLabel (([string]$m.desc) + ' ' + ([string]$m.origname) + ' ' + ([string]$m.cats)))
          if (-not $geoOld -and $m.gps) { $geoOld = [string](Get-BwGeoFromCoord ([string]$m.gps)) }
          $countryOld = Get-BwGeoCountry $geoOld
          # 只在「识别出了国家、旧名却不以这个国家开头」时重算 —— 即纯粹的「缺国家」病。
          # 不用「过不了三要素」做触发: 那会把「西班牙托尔拉韦斯卡」这种带具体地名、
          # 只是主体词不在词表里的合格名, 重算成「西班牙的河流」这种更差的泛名。
          if ($countryOld -and -not $old.StartsWith($countryOld, [StringComparison]::Ordinal)) { $forceRedrive = $true }
        } catch {}
      }
      # ② 内嵌译名「cv=2 + 干净短名 + (非Commons源 或 过三要素)」才直接上界面。
      if ($cv -eq '2' -and (Test-BwCleanZhName $old) -and -not $forceRedrive) { $d = $old }
      else {
        # ③ 机翻长串/空名: 走本地地理+主题词典派生(纯离线), 但只有派生名确实更干净才采用。
        $derived = ''
        if (([string]$m.source_type) -in @('万象','随拍','维基共享','真实摄影')) {
          try { $derived = [string](Get-BwPendingSrcName $m) } catch {}
        }
        # 2026-11-09 二次修复「还是之前的味道」: Get-BwPendingSrcName 在词典给不出新名时
        # 会「原样返回旧长名」(line 5043: if (-not $pick) { return $old })，于是派生结果 == 不合格旧名,
        # 上面的「更短更干净」判断永远不成立, 长串又被 elseif($old) 原样放回界面。
        # 这里加一条独立兜底: 直接调离线主题词典成句(不经过会回吐旧名的那条路径)。
        if ((-not (Test-BwCleanZhName $derived)) -or $derived -eq $old) {
          try {
            $stxt = ([string]$m.desc) + ' ' + ([string]$m.origname) + ' ' + ([string]$m.cats)
            $sub = [string](Get-BwSubjectName $stxt 'urban')
            if (Test-BwCleanZhName $sub) { $derived = $sub }
          } catch {}
        }
        # 2026-11-12: forceRedrive(旧名缺国家/三要素不合格)时, 派生名带国家更长也要采用,
        # 不再被「必须更短」挡住 —— 这正是「安吉利斯港码头 -> 美国安吉利斯港的码头」的关键。
        if ((Test-BwCleanZhName $derived) -and
            ($forceRedrive -or -not (Test-BwCleanZhName $old) -or $derived.Length -lt $old.Length)) {
          $d = $derived
        } elseif ($old -and (Test-BwCleanZhName $old)) { $d = $old }
        # ④ 最后防线: 词典连地名都认不出的极少数(德文页面等), 退到「国家·城市」短标签,
        #   绝不把机翻长串放回界面; 精确名一律由 approved_names.tsv 核定(改文本即刻生效)。
        if (-not $d) {
          try {
            $g2 = [string](Get-BwGeoLabel (([string]$m.desc) + ' ' + ([string]$m.origname) + ' ' + ([string]$m.cats)))
            if ($g2) { $d = ($g2 -replace '·','') + '风光' }
          } catch {}
        }
        if (-not $d -and $old) { $d = $old }
      }
    }
  }
  $global:BwDisplayCache[$path] = [PSCustomObject]@{ Key = $k; Display = $d }
  return $d
}
# 主页「图片出处」清单的数据源: 当前模式那个库里每张图一行。
# 出处只认图片自身元数据和 Commons / 必应官方域名: 不编作者、不把微软版权串当摄影署名。
function Get-BwPanelCredits([string]$src) {
  $sl = ([string]$src).Trim().ToLower()
  if (-not $sl -or $sl -eq 'all') { $sl = 'spotlight' }
  if (-not $global:BwCreditCache) { $global:BwCreditCache = @{} }
  # 同一份清单 60 秒内复用, 免得反复展开 / 切模式重读 200 个文件头。
  # 2026-11-09: 但 approved_names.tsv 一改就立刻失效 —— 人工核定名不能等 60 秒才上界面。
  $apTick2 = '0'
  try {
    $apF2 = Join-Path ([string]$global:BWRoot) 'approved_names.tsv'
    if (Test-Path -LiteralPath $apF2) { $apTick2 = [string]((Get-Item -LiteralPath $apF2).LastWriteTimeUtc.Ticks) }
  } catch {}
  if ($global:BwCreditCache.ContainsKey($sl)) {
    $hit = $global:BwCreditCache[$sl]
    if ($hit -and (((Get-Date) - [datetime]$hit.At).TotalSeconds -lt 60) -and
        ([string]$hit.ApTick -eq $apTick2)) { return @($hit.Rows) }
  }
  $c = Get-BwConfig
  $dir = ''
  switch ($sl) {
    'bing'      { $dir = [string]$c.bing_save_dir }
    'spotlight' { $dir = [string]$c.spotlight_save_dir }
    'commons'   { $dir = Get-BwSrcDir $c 'commons' }
    'picsum'    { $dir = Get-BwSrcDir $c 'picsum' }
    'wallhaven' { $dir = Get-BwSrcDir $c 'wallhaven' }
  }
  $rows = @()
  if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { return $rows }
  $files = @()
  try {
    $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
               Where-Object { Test-BwImgFile $_.Name } | Sort-Object -Property Name)
  } catch {}
  foreach ($f in $files) {
    $nm = [string]$f.Name
    $fdate = ''
    if ($nm -match '^(\d{4}-\d{2}-\d{2})') { $fdate = $Matches[1] }
    $author = ''; $lic = ''; $link = ''; $note = ''; $shot = $fdate; $cam = ''
    $m = Get-BwFileCredit $f.FullName
    if ($m) {
      $cp = [string]$m.copyright
      $bits = @($cp -split '\s+·\s+')
      $sd = [string]$m.shot_date
      if ($sd -match '^\d{4}-\d{2}-\d{2}') { $shot = $sd.Substring(0, 10) }
      if (($sl -eq 'commons') -or ($sl -eq 'picsum') -or ($sl -eq 'wallhaven')) {
        if ($bits.Count -ge 2) { $lic = [string]$bits[0] }
        $author = [string]$m.author
        if (-not $author -and $bits.Count -ge 3) { $author = [string]$bits[1] }
        $cam = [string]$m.camera
        $lk = [string]$m.source_link
        if ($lk -like 'https://commons.wikimedia.org/*') { $link = $lk }
      } elseif ($sl -eq 'spotlight') {
        if ($cp) { $author = $cp }   # © 作者 / 图库 / Getty Images, 原样保留, 不改写成"摄影"
        $note = 'Windows 聚焦'
      } else {
        if ($cp) { $note = $cp }     # 必应的 copyright 其实是中文图片说明
        $link = 'https://www.bing.com'
      }
    } else {
      if ($sl -eq 'spotlight') { $note = 'Windows 聚焦' }
      elseif ($sl -eq 'bing') { $link = 'https://www.bing.com'; $note = '必应每日一图' }
      else { $note = '维基共享' }
    }
    # 2026-11-09: 名字统一走 Get-BwDisplayMeta(人工核定名 > 干净译名 > 本地派生),
    # 不再直接读 $m.zhname —— 原来这里绕过白名单和质量闸门, 与图库/主页三条口径不一致。
    $disp = ''
    try { $disp = [string](Get-BwDisplayMeta $f.FullName) } catch { $disp = '' }
    $rows += [ordered]@{ name = $nm; display = $disp; src = $sl; date = $shot; author = $author; lic = $lic; link = $link; note = $note; cam = $cam }
    if ($rows.Count -ge 500) { break }
  }
  $global:BwCreditCache[$sl] = [PSCustomObject]@{ At = (Get-Date); Rows = $rows; ApTick = $apTick2 }
  return $rows
}
# 缩略图: 目前**直接回原图字节**(在浏览器里按网格缩放), 不引 GDI+ 缩放 ——
# 这个服务是单线程手写 TcpListener, 现场解码 4K 图会把整页卡住;
# 真正的代价(几 MB 的下载)被 ETag/304 + 浏览器缓存 + loading="lazy" 兜住了。
function Send-BwPanelThumb($stream, [string]$name, [string]$ifNoneMatch, $utf8, [string]$src = '') {
  $name = [string]$name
  # 只接受"一个纯文件名": 带路径分隔符、带 ..、带盘符冒号、非图片扩展名, 一律 403。
  $bad = $false
  if (-not $name) { $bad = $true }
  elseif ($name.Length -gt 260) { $bad = $true }
  elseif ($name -match '[\\/]') { $bad = $true }
  elseif ($name -match '\.\.') { $bad = $true }
  elseif ($name -match '[:*?"<>|]') { $bad = $true }
  elseif (-not (Test-BwImgFile $name)) { $bad = $true }
  if ($bad) {
    Send-BwPanelResponse $stream 403 'text/plain; charset=utf-8' $utf8.GetBytes('只允许图库目录里的图片文件')
    return
  }
  $full = ''
  try { $full = Get-BwPanelResolve $name $src } catch { $full = '' }
  # 再兜一道: 解析出来的绝对路径必须真落在允许的目录里(防"解析函数之外的意外")
  $okPath = $false
  if ($full) {
    try {
      $fp = [System.IO.Path]::GetFullPath($full)
      $c = Get-BwConfig
      $roots = @([string]$c.bing_save_dir, [string]$c.spotlight_save_dir)
      $ld = Get-BwLocalDir $c
      if ($ld) { $roots += $ld }
      foreach ($sdef in @(Get-BwSourceDefs)) {
        $sd = Get-BwSrcDir $c $sdef.Key
        if ($sd) { $roots += $sd }
      }
      foreach ($d in $roots) {
        if (-not $d) { continue }
        $dd = ([System.IO.Path]::GetFullPath($d)).TrimEnd('\') + '\'
        if ($fp.StartsWith($dd, [System.StringComparison]::OrdinalIgnoreCase)) { $okPath = $true; break }
      }
    } catch { $okPath = $false }
  }
  if (-not ($full -and $okPath -and (Test-Path -LiteralPath $full))) {
    Send-BwPanelResponse $stream 404 'text/plain; charset=utf-8' $utf8.GetBytes('这张图不在了')
    return
  }
  $fi = $null
  try { $fi = Get-Item -LiteralPath $full -ErrorAction Stop } catch { $fi = $null }
  if (-not $fi) {
    Send-BwPanelResponse $stream 404 'text/plain; charset=utf-8' $utf8.GetBytes('这张图不在了')
    return
  }
  # 2026-11-09 修「控制面板卡顿」: ETag 加 t2 前缀, 让浏览器里缓存的「整张 4K 原图」
  # 全部失效一次, 改成拿下面的小缩略图; 之后按文件时刻稳定命中 304, 不再反复传输。
  $etag = '"' + (Get-BwHash ('t2|' + $name + '|' + [string]$fi.Length + '|' + [string]$fi.LastWriteTimeUtc.Ticks)) + '"'
  $lm = $fi.LastWriteTimeUtc.ToString('r')
  $cache = 'private, max-age=86400'
  $inm = ([string]$ifNoneMatch).Trim()
  if ($inm -and ($inm -eq $etag)) {
    Send-BwPanelResponse $stream 304 'image/jpeg' ([byte[]]@()) $cache $etag $lm
    return
  }
  $mt = 'image/jpeg'
  $ext = ''
  try { $ext = [System.IO.Path]::GetExtension($full).ToLower() } catch { $ext = '' }
  if ($ext -eq '.png') { $mt = 'image/png' }
  elseif ($ext -eq '.webp') { $mt = 'image/webp' }
  elseif ($ext -eq '.bmp') { $mt = 'image/bmp' }
  elseif ($ext -eq '.gif') { $mt = 'image/gif' }
  elseif ($ext -eq '.tif' -or $ext -eq '.tiff') { $mt = 'image/tiff' }
  # 2026-11-09 卡顿根因: 原来直接 ReadAllBytes 把 3~8MB 的 4K 原图整张发给浏览器,
  # 图库一页 48 张 = 上百 MB 串行过单线程 TcpListener, 浏览器再缩小成 152px 格子 ——
  # 打开/切库必然假死。这里改成服务端生成 360px 宽 JPEG(约 20~40KB), 内存 + 磁盘双层缓存,
  # 同一张图只在首次生成一次; 命中后只发几十 KB, 且带 ETag/304。
  $cacheKey = Get-BwHash ($name + '|' + [string]$fi.Length + '|' + [string]$fi.LastWriteTimeUtc.Ticks)
  $thumbBytes = $null
  if (-not $global:BwThumbCache) { $global:BwThumbCache = @{} }
  if ($global:BwThumbCache.ContainsKey($cacheKey)) {
    $thumbBytes = $global:BwThumbCache[$cacheKey]
  } else {
    $cacheFile = ''
    try {
      $cacheDir = Join-Path ([string]$global:BWRoot) 'thumbs'
      if (-not (Test-Path -LiteralPath $cacheDir)) { [void](New-Item -ItemType Directory -Path $cacheDir -Force) }
      $cacheFile = Join-Path $cacheDir ($cacheKey + '.jpg')
      if (Test-Path -LiteralPath $cacheFile) { $thumbBytes = [System.IO.File]::ReadAllBytes($cacheFile) }
    } catch {}
    if (-not $thumbBytes) {
      try {
        Add-Type -AssemblyName System.Drawing
        $srcImg = [System.Drawing.Image]::FromFile($full)
        try {
          $tw = 360
          $th = [int][math]::Round([double]$srcImg.Height * $tw / [double]$srcImg.Width)
          if ($th -lt 1) { $th = 1 }
          $bmp = New-Object System.Drawing.Bitmap($tw, $th)
          try {
            $gfx = [System.Drawing.Graphics]::FromImage($bmp)
            try {
              # PNG 透明底不能变黑: 先铺白底再画
              $gfx.Clear([System.Drawing.Color]::White)
              $gfx.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
              $gfx.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
              $gfx.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
              $gfx.DrawImage($srcImg, 0, 0, $tw, $th)
            } finally { $gfx.Dispose() }
            $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
                     Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
            $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
            $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]78)
            $ms = New-Object System.IO.MemoryStream
            try {
              $bmp.Save($ms, $codec, $ep)
              $thumbBytes = $ms.ToArray()
            } finally { $ms.Dispose() }
            $ep.Dispose()
          } finally { $bmp.Dispose() }
        } finally { $srcImg.Dispose() }
        if ($thumbBytes -and $cacheFile) {
          try { [System.IO.File]::WriteAllBytes($cacheFile, $thumbBytes) } catch {}
        }
      } catch { $thumbBytes = $null }
    }
    if ($thumbBytes) {
      # 内存缓存封顶 ~24MB, 超了就清空重来, 不让长驻服务越吃越多
      if ($global:BwThumbCache.Count -gt 400) { $global:BwThumbCache = @{} }
      $global:BwThumbCache[$cacheKey] = $thumbBytes
    }
  }
  if ($thumbBytes -and $thumbBytes.Length -gt 0) {
    Send-BwPanelResponse $stream 200 'image/jpeg' $thumbBytes $cache $etag $lm
    return
  }
  # 生成失败(异常格式 / 无 GDI+)时兜底发原图, 保证图库不空, 只是这一张仍是大图。
  $bytes = $null
  try { $bytes = [System.IO.File]::ReadAllBytes($full) } catch { $bytes = $null }
  if (-not $bytes) {
    Send-BwPanelResponse $stream 404 'text/plain; charset=utf-8' $utf8.GetBytes('这张图读不出来')
    return
  }
  Send-BwPanelResponse $stream 200 $mt $bytes $cache $etag $lm
}

# 只绑回环地址; 令牌每启动一次换一个, 页面里的 {{BWPANEL_TOKEN}} 会被替换掉。
# IdleMinutes: 一直没人访问就自己退出, 不在后台永久驻留。
# 2026-10-23: 已经有一个控制台服务在跑? 有就直接把浏览器指过去, 不新起进程。
# 判据三样都对才复用: 记录文件在 / 那个进程还活着 / 那个端口真在监听。
function Open-BwExistingPanel {
  param([switch]$NoBrowser)
  $f = Join-Path $global:BWRoot 'panel.serve.json'
  if (-not (Test-Path -LiteralPath $f)) { return $false }
  $rec = $null
  try { $rec = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $false }
  if (-not $rec) { return $false }
  $port = 0
  try { $port = [int]$rec.port } catch { return $false }
  if ($port -le 0) { return $false }
  $alive = $false
  try { $alive = [bool](Get-Process -Id ([int]$rec.pid) -ErrorAction Stop) } catch { $alive = $false }
  if (-not $alive) { try { Remove-Item -LiteralPath $f -Force } catch {}; return $false }
  # 【2026-10-25 热更后面板还是旧界面】
  # 服务进程在启动时就把 core.ps1 里的整页 HTML 读进内存了。更新/热换 core.ps1 之后,
  # 旧的窗口服务还活着、端口也还通 —— 用户点图标时被"复用"到那一个, 看到的仍是
  # 更新前的页面, 会以为"改了跟没改一样"(本轮必应模式就是这么撞上的)。
  # 所以记录里带上 core.ps1 的时间戳指纹: 对不上 = 那是上一版脚本起的服务,
  # **只关我们自己那个进程**(命令行必须指向本目录的 menu.ps1/core.ps1, 防止 PID 被系统复用误杀),
  # 然后让本次调用者重新起一个。
  $mine = 0
  try { $mine = (Get-Item -LiteralPath (Join-Path $global:BWRoot 'core.ps1')).LastWriteTimeUtc.Ticks } catch {}
  $theirs = 0
  try { if ($rec.PSObject.Properties['core']) { $theirs = [long]$rec.core } } catch { $theirs = 0 }
  if ($mine -gt 0 -and ($theirs -ne $mine)) {
    $killed = $false
    try {
      $p0 = Get-CimInstance Win32_Process -Filter ('ProcessId = ' + [int]$rec.pid) -ErrorAction Stop
      $cmd = ''
      if ($p0) { $cmd = [string]$p0.CommandLine }
      if ($cmd -and (($cmd.IndexOf('menu.ps1') -ge 0) -or ($cmd.IndexOf('core.ps1') -ge 0))) {
        Stop-Process -Id ([int]$rec.pid) -Force -ErrorAction Stop
        $killed = $true
      }
    } catch {}
    try { Remove-Item -LiteralPath $f -Force } catch {}
    Log ('面板: 上次那个窗口服务是旧一版脚本起的(' + $(if ($killed) { '已关掉' } else { '没能关掉, 交给闲置退出' }) + '), 这次重新起一个')
    return $false
  }
  $listening = $false
  try {
    $cli = New-Object System.Net.Sockets.TcpClient
    $ar = $cli.BeginConnect('127.0.0.1', $port, $null, $null)
    if ($ar.AsyncWaitHandle.WaitOne(1500)) { $cli.EndConnect($ar); $listening = $true }
    $cli.Close()
  } catch { $listening = $false }
  if (-not $listening) { return $false }
  $url = ('http://127.0.0.1:{0}/' -f $port)
  if (-not $NoBrowser) {
    if (-not (Open-BwBrowser $url)) {
      Log ('面板: 服务在跑, 但打不开浏览器(关联/直启/cmd 都失败) -> ' + $url) 'WARN'
      [void](Write-BwReportEvent '控制面板打不开' '复用已在跑的面板时浏览器也起不来')
    }
  }
  Log ('面板: 已经在跑, 直接复用 -> ' + $url)
  return $true
}

# 2026-11-06 用户「刷新一下就要重开控制台」：以前每次重启服务都换随机端口 + 换令牌，
# 已经开着的标签页当场失效，地址也跟着变。现在优先复用上一次的端口与令牌（同一个
# 本机文件里本来就存着，权限没变），重启后同一个地址刷新就还能用。
function Test-BwPortFree([int]$p) {
  if ($p -le 0) { return $false }
  try {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $p)
    $l.Start(); $l.Stop(); return $true
  } catch { return $false }
}

# 2026-12-21 用户「控制台一打开就是整页「—」，说没连上本机服务」：
#   以前端口是每次现抢的随机口，服务闲置退出时又把 panel.serve.json 删掉，下次打开必然
#   换一个新端口 + 新令牌 —— 已经开着的标签页是另一个 origin、拿着旧令牌，永远连不回去，
#   主题/配色那些存在 localStorage 里的东西也一起丢（换端口 = 换 origin）。
#   现在把「上次真正用过的端口 + 令牌」单独记进 panel.sticky.json，**这个文件谁也不删**：
#   服务重启时优先沿用同一个端口和同一个令牌，旧标签页切回前台自己就重连上了，
#   地址也永远不变。端口被别的程序占了 / 落在浏览器禁行表里才退回现抢一个。
function Get-BwPanelSticky {
  $o = [ordered]@{ port = 0; token = '' }
  try {
    $f = Join-Path $global:BWRoot 'panel.sticky.json'
    if (Test-Path -LiteralPath $f) {
      $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
      if ($null -ne $j) {
        if ($j.PSObject.Properties['port']) { try { $o.port = [int]$j.port } catch {} }
        if ($j.PSObject.Properties['token']) { $o.token = [string]$j.token }
      }
    }
  } catch {}
  return $o
}

function Set-BwPanelSticky([int]$p, [string]$tk) {
  try {
    $f = Join-Path $global:BWRoot 'panel.sticky.json'
    $rec = [ordered]@{ port = $p; token = $tk; since = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    [System.IO.File]::WriteAllText($f, ($rec | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
}
function Get-BwReportStatus {
  # 2026-12-01: 读 Python 启动器写进数据目录的 错误上报状态.json（只读）。
  # 只给 /api/diag 与 /api/report/test 用；文件不在就回"未初始化"。
  # 绝不回显 key / URL / 上报字段内容。
  $o = [ordered]@{ 已开启 = $false; 状态 = '未初始化'; 时间 = ''; 队列 = 0; 预览 = $null }
  try {
    $f = Join-Path $global:BWRoot '错误上报状态.json'
    if (Test-Path -LiteralPath $f) {
      $j = Get-Content -LiteralPath $f -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
      if ($null -ne $j) {
        if ($j.PSObject.Properties['已开启']) { $o.已开启 = [bool]$j.已开启 }
        if ($j.PSObject.Properties['状态']) { $o.状态 = [string]$j.状态 }
        if ($j.PSObject.Properties['时间']) { $o.时间 = [string]$j.时间 }
        if ($j.PSObject.Properties['队列']) { $o.队列 = [int]$j.队列 }
        if ($j.PSObject.Properties['预览']) { $o.预览 = $j.预览 }
      }
    }
  } catch {}
  return $o
}


function Start-BwPanelServer {
  param([int]$Port = 0, [int]$IdleMinutes = 5, [switch]$NoBrowser)

  $prevServe = $null
  try {
    $pf = Join-Path $global:BWRoot 'panel.serve.json'
    if (Test-Path -LiteralPath $pf) { $prevServe = [IO.File]::ReadAllText($pf) | ConvertFrom-Json }
  } catch {}

  # 2026-12-21: 端口顺序 = 还活着的那次记录 → 固定沿用的 sticky → 才现抢一个。
  $sticky = Get-BwPanelSticky
  if ($Port -le 0) {
    if ($prevServe -and [int]$prevServe.port -ge 1024 -and (Test-BwPortFree ([int]$prevServe.port))) {
      $Port = [int]$prevServe.port
    } elseif (([int]$sticky.port -ge 1024) -and (Test-BwBrowserSafePort ([int]$sticky.port)) -and (Test-BwPortFree ([int]$sticky.port))) {
      $Port = [int]$sticky.port
    } else {
      $Port = Get-BwPanelPort
    }
  }
  if ($Port -le 0) { throw '挑不出可用的本地端口' }

  $token = [guid]::NewGuid().ToString('N')
  if ($prevServe -and ([string]$prevServe.token) -match '^[0-9a-f]{32}$') { $token = [string]$prevServe.token }
  elseif (([string]$sticky.token) -match '^[0-9a-f]{32}$') { $token = [string]$sticky.token }
  $utf8 = New-Object System.Text.UTF8Encoding($false)
  $listener = $null
  try {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
    $listener.Start()
  } catch {
    throw ('本地端口打不开: ' + $_.Exception.Message)
  }
  # 端口确实起来了才记 sticky（起不来就别把这个端口写死）
  Set-BwPanelSticky $Port $token

  # 2026-11-07: 面板一启动就把桌面百叶窗要用的 WPF 程序集与 P/Invoke 类型热好，
  # 之后点「立即换一张」立刻开始动画，不会先愣一下。
  try { [void](Initialize-BwDesktopFx) } catch {}

  # 2026-10-24 用户要求：地址栏要干净，不要 ?t= 令牌（令牌已嵌在页面里，页面照常能操作）
  $url = ('http://127.0.0.1:{0}/' -f $Port)
  # 2026-10-23: 把"正在服务"记下来, 下次点图标时直接复用这个服务,
  # 不再每点一次就多起一个进程(以前旧的要等 30 分钟闲置才退, 同时挂好几个, 每个约 140MB)。
  $serveFile = Join-Path $global:BWRoot 'panel.serve.json'
  try {
    # core 指纹: 见 Open-BwExistingPanel 里的说明 —— 升级/热换脚本后旧服务不再被复用
    $coreTicks = 0
    try { $coreTicks = (Get-Item -LiteralPath (Join-Path $global:BWRoot 'core.ps1')).LastWriteTimeUtc.Ticks } catch {}
    $rec0 = [ordered]@{ port = $Port; token = $token; pid = $PID; core = $coreTicks
                        url = $url; since = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    [System.IO.File]::WriteAllText($serveFile, ($rec0 | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
  } catch {}
  Log ('面板: 本地服务已启动 -> ' + $url)

  $last = Get-Date
  $running = $true

  # 2026-12-21: 关窗口时由 launcher(panel_gui) 写 panel.stop, 这里看到就干净收摊:
  # 只停面板服务、由 finally 删掉自己那份 serve.json, 后台守护照旧到点换图, 不连坐。
  # 起服务前先把上次残留的信号清掉 —— 否则"刚起来就看到旧信号", 一次都服务不了。
  $stopFile = Join-Path $global:BWRoot 'panel.stop'
  try { if (Test-Path -LiteralPath $stopFile) { Remove-Item -LiteralPath $stopFile -Force } } catch {}

  if (-not $NoBrowser) {
    if (-not (Open-BwBrowser $url)) {
      Log ('面板: 打不开浏览器(关联/直启/cmd 都失败) -> ' + $url) 'WARN'
      [void](Write-BwReportEvent '控制面板打不开' '面板服务已起但关联/直启/cmd 三路全失败')
    }
  }

  try {
    while ($running) {
      if (-not $listener.Pending()) {
        # 2026-10-24: 原来是 120ms —— 每个请求都可能白等一个睡眠周期（面板所有请求都慢 100ms+）。
        # 改成 15ms：空转成本可以忽略，但页面/状态请求明显更快。
        Start-Sleep -Milliseconds 15
        if (Test-Path -LiteralPath $stopFile) {
          try { Remove-Item -LiteralPath $stopFile -Force } catch {}
          Log '面板: 收到关闭信号, 面板服务退出(后台守护照旧换图)'
          break
        }
        if (($IdleMinutes -gt 0) -and (((Get-Date) - $last).TotalMinutes -ge $IdleMinutes)) {
          Log '面板: 闲置太久, 自动退出'
          break
        }
        continue
      }

      $client = $listener.AcceptTcpClient()
      try {
        $client.ReceiveTimeout = 3000
        $stream = $client.GetStream()
        $buf = New-Object byte[] 8192
        $sb = New-Object System.Text.StringBuilder
        while ($true) {
          $n = $stream.Read($buf, 0, $buf.Length)
          if ($n -le 0) { break }
          [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($buf, 0, $n))
          if ($sb.Length -gt 16384) { break }
          $t = $sb.ToString()
          if ($t.Contains("`r`n`r`n") -or $t.Contains("`n`n")) { break }
        }

        $line = ''
        $inm = ''
        foreach ($ln in ($sb.ToString() -split "`r?`n")) {
          if (-not $line) { if ($ln.Trim()) { $line = $ln.Trim() }; continue }
          # 图库缩略图要支持 304: 记下浏览器的 If-None-Match（就是上次我们发的 ETag）
          if ($ln -match '^(?i)If-None-Match:\s*(.+)$') { $inm = $matches[1].Trim(); break }
        }
        # 2026-10-25 收边（日志里那条假报错）: 面板的"你还活着吗"探针是一次裸 TCP 连接
        # (见上面复用判断里的 TcpClient), 连上就关、一个字节都不发。以前这种空请求也会
        # 一路往下走 —— 给一个已经关掉的 socket 现拼 74KB 页面再写出去, 写失败被外层
        # catch 记成 "[WARN] 面板: 处理请求出错: …无法将数据写入传输连接…"。
        # 用户每次从菜单进面板, 日志尾巴上就多一条这种吓人的假故障。
        # 现在空请求直接静默断开(外层 finally 负责关 socket), 既不生成页面也不记 WARN,
        # 也**不**刷新 $last —— 探针不该让闲置自动退出被续命。
        if (-not $line) { continue }
        $target = '/'
        if ($line -match '^([A-Za-z]+)\s+(\S+)') { $target = $matches[2] }
        $last = Get-Date

        $u = $null
        try { $u = New-Object System.Uri(('http://127.0.0.1:' + $Port + $target)) } catch { $u = $null }
        $path = '/'
        if ($u) { $path = $u.AbsolutePath }
        if ($env:BWPANEL_DEBUG -eq '1') { Log ('面板调试: ' + $line) }

        $q = @{}
        if ($u) {
          $qs = [string]$u.Query
          if ($qs.StartsWith('?')) { $qs = $qs.Substring(1) }
          foreach ($kv in ($qs -split '&')) {
            if (-not $kv) { continue }
            $i = $kv.IndexOf('=')
            if ($i -lt 0) { $q[$kv] = '' }
            else {
              $k = [System.Uri]::UnescapeDataString($kv.Substring(0, $i))
              $v = [System.Uri]::UnescapeDataString($kv.Substring($i + 1))
              $q[$k] = $v
            }
          }
        }

        # 2026-10-24: 图库的两个只读接口挂在根路径的 ?panel= 上(与原来 /api/* 并存, 一个都没改):
        #   ?panel=gallery[&src=all|bing|spotlight|local][&fav=1][&skip=N][&take=N]  -> 裸数组
        #   ?panel=thumb&name=<文件名>                                                -> 图片字节 + ETag/304
        #   ?panel=state[&t=<令牌>]                                                   -> 与 /api/state 同一份 JSON
        # 其中 gallery / thumb **不需要令牌**: 只读、只回数据目录里的图片、不返回绝对路径, 服务本身也只绑 127.0.0.1。
        # state 里有目录路径和日志尾巴, 所以照旧要令牌(它只是 /api/state 的别名)。
        $panelView = ''
        if ($q.ContainsKey('panel')) { $panelView = ([string]$q['panel']).Trim().ToLower() }

        if (($panelView -ne '') -and (($path -eq '/') -or ($path -eq '/index.html') -or ($path -eq '/panel.html'))) {
          if (($panelView -eq 'state') -and (([string]$q['t']) -ne $token)) {
            # 2026-10-24 修正: 这份 JSON 里有 dataDir / dirs.* / desktop.path /
            # local.dir / 最近动作(日志尾巴) —— 免令牌时本机任何进程都能把
            # 用户的目录结构和日志尾巴读走。页面本身走的是 /api/state?t=(见 panel.html),
            # 这个别名只是同一份东西, 所以一样要令牌; gallery/thumb 仍按原口径免令牌。
            Send-BwPanelResponse $stream 403 'text/plain; charset=utf-8' $utf8.GetBytes('令牌不对')
          }
          elseif ($panelView -eq 'state') {
            # 只读状态: 和 /api/state 是同一份 JSON。
            # 旧的 /api/state 一点没改(仍然要令牌), 这里只是多一个只读别名, 给图库和自检用。
            # 2026-10-24: 2 秒内重复请求直接回缓存（页面刷新/自检脚本会连打两次）。
            $nowSt = [DateTime]::UtcNow
            if ($global:BwPanelStateCache -and (($nowSt - $global:BwPanelStateAt).TotalMilliseconds -lt 2000)) {
              $stxt = $global:BwPanelStateCache
            } else {
              $stj = $null
              try { $stj = Get-BwPanelState } catch { $stj = [ordered]@{ ok = $false; error = $_.Exception.Message } }
              $stxt = '{"ok":false,"error":"状态读不出来"}'
              try { $stxt = ConvertTo-BwPanelJson $stj } catch {}
              $global:BwPanelStateCache = $stxt
              $global:BwPanelStateAt = [DateTime]::UtcNow
            }
            Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($stxt) 'no-store'
          }
          elseif ($panelView -eq 'gallery') {
            $gsrc = 'all'; $gskip = 0; $gtake = 48; $gfav = $false
            try { if ($q.ContainsKey('src')) { $gsrc = [string]$q['src'] } } catch {}
            try { if ($q.ContainsKey('skip')) { $gskip = [int]$q['skip'] } } catch { $gskip = 0 }
            try { if ($q.ContainsKey('take')) { $gtake = [int]$q['take'] } } catch { $gtake = 48 }
            try {
              $fv = ([string]$q['fav']).Trim().ToLower()
              if (@('1','true','on','yes') -contains $fv) { $gfav = $true }
            } catch { $gfav = $false }
            $gWithPath = $false
            try { if ($q.ContainsKey('t') -and ([string]$q['t'] -eq $token)) { $gWithPath = $true } } catch {}
            $items = @()
            try { $items = @(Get-BwPanelGalleryItems -src $gsrc -FavOnly:$gfav -Skip $gskip -Take $gtake -WithPath:$gWithPath) }
            catch { Log ('面板: 图库清单出错: ' + $_.Exception.Message) 'WARN' }
            # 手写拼接(不走 ConvertTo-BwPanelJson): 空数组也必须是合法的 []
            $gjs = New-Object System.Text.StringBuilder
            [void]$gjs.Append('[')
            $gfirst = $true
            foreach ($it in $items) {
              if (-not $gfirst) { [void]$gjs.Append(',') }
              $gfirst = $false
              Add-BwPanelJson $gjs $it
            }
            [void]$gjs.Append(']')
            Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($gjs.ToString()) 'no-store'
          }
          elseif ($panelView -eq 'credits') {
            # 主页「图片出处」清单: 要令牌(state 同口径), 只读文件头, 不回绝对路径。
            if ([string]$q['t'] -ne $token) {
              Send-BwPanelResponse $stream 403 'text/plain; charset=utf-8' $utf8.GetBytes('令牌不对')
            } else {
              $csrc = 'spotlight'
              try { if ($q.ContainsKey('src')) { $csrc = [string]$q['src'] } } catch {}
              $rows = @()
              try { $rows = @(Get-BwPanelCredits $csrc) }
              catch { Log ('面板: 出处清单出错: ' + $_.Exception.Message) 'WARN' }
              $cjs = New-Object System.Text.StringBuilder
              [void]$cjs.Append('[')
              $cfirst = $true
              foreach ($cit in $rows) {
                if (-not $cfirst) { [void]$cjs.Append(',') }
                $cfirst = $false
                Add-BwPanelJson $cjs $cit
              }
              [void]$cjs.Append(']')
              Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($cjs.ToString()) 'no-store'
            }
          }
          elseif ($panelView -eq 'orig') {
            # 「原图」按钮的直链: 要令牌、只认图库里的图片名, 回磁盘上那张真图的字节。
            # 图库格子用 path 走 /api/wall; 最近换过 / 收藏那几排只有文件名时走这里。
            # 两条路都指向真图, 按钮不再退回 ?panel=thumb 那个缩略图地址。
            if ([string]$q['t'] -ne $token) {
              Send-BwPanelResponse $stream 403 'text/plain; charset=utf-8' $utf8.GetBytes('令牌不对')
            } else {
              $on = ''; $osrc = ''
              try { if ($q.ContainsKey('name')) { $on = [string]$q['name'] } } catch { $on = '' }
              try { if ($q.ContainsKey('src')) { $osrc = [string]$q['src'] } } catch { $osrc = '' }
              Send-BwPanelThumb $stream $on $inm $utf8 $osrc
            }
          }
          elseif ($panelView -eq 'thumb') {
            $tn = ''
            try { if ($q.ContainsKey('name')) { $tn = [string]$q['name'] } } catch { $tn = '' }
            Send-BwPanelThumb $stream $tn $inm $utf8
          }
          else {
            Send-BwPanelResponse $stream 404 'text/plain; charset=utf-8' $utf8.GetBytes('没有这个面板视图')
          }
        }
        elseif (($path -eq '/') -or ($path -eq '/index.html') -or ($path -eq '/panel.html')) {
          $html = [string]$global:BwPanelHtml
          $html = $html.Replace('{{BWPANEL_TOKEN}}', $token)
          # 2026-10-25 修「主题/配色换次开机就丢」: 面板端口是 Get-BwPanelPort 现抢的随机端口
          # (TcpListener 回环 0 号口, 实测同一台机器 10845 -> 38919), 于是每次开机
          # http://127.0.0.1:<另一个端口> 就是另一个 origin, localStorage 里存的观感设置
          # 再也看不见 —— 用户选过的明暗/主色等于静默丢失。现在观感落在 config.json,
          # 出页面时把当前值注入进去, 页面 bootstrap 先读它、再回落 localStorage。
          # 取值一律过白名单: 字段不存在或值不认识 -> 注入空串, 让页面回落到浏览器里
          # 存的老观感(升级那一刻不变样)。绝不把任意字符串塞进页面。
          $uiT = ''
          $uiA = ''
          try {
            $cui = Get-BwConfig
            if ($cui.PSObject.Properties['panel_theme']) {
              $vt = ([string]$cui.panel_theme).Trim().ToLower()
              if (@('auto', 'light', 'dark') -contains $vt) { $uiT = $vt }
            }
            if ($cui.PSObject.Properties['panel_accent']) {
              $va = ([string]$cui.panel_accent).Trim().ToLower()
              if (@('default', 'blue', 'green', 'violet', 'amber') -contains $va) { $uiA = $va }
            }
          } catch {}
          $html = $html.Replace('{{BWUI_THEME}}', $uiT)
          $html = $html.Replace('{{BWUI_ACCENT}}', $uiA)
          Send-BwPanelResponse $stream 200 'text/html; charset=utf-8' $utf8.GetBytes($html)
        }
        elseif ($path -eq '/api/geo') {
          # 2026-12-19 天气定位：面板直连外网问「真实网络位置」，绕开系统代理。
          # 【修「天气和本地差太多」】GeoIP 对电信 IPv6 常只落到省会（昆明），
          # 实际在曲靖差 7 度。所以先取中文市名（ipip -> pconline），再按市名
          # 用 photon 查经纬度；查到了 precise=true，前端就直接采信、不再二次反查。
          # 只回城市/坐标/国家码，缓存 6 小时，失败回 {}，页面据此整条隐藏。
          $gtxt = '{}'
          try {
            $nowT = [DateTime]::UtcNow
            if ($global:BwGeoCache -and $global:BwGeoAt -and (($nowT - $global:BwGeoAt).TotalSeconds -lt 21600)) {
              $gtxt = [string]$global:BwGeoCache
            } else {
              $u8e = [Text.Encoding]::UTF8
              $gbke = [Text.Encoding]::GetEncoding(936)
              $fetch = {
                param($u, $enc, $ms)
                $rq = [System.Net.HttpWebRequest]::Create($u)
                $rq.Proxy = $null
                $rq.Timeout = $ms
                $rq.ReadWriteTimeout = $ms
                $rq.UserAgent = 'ms-wallpaper-assistant/2.5.8'
                $rs = $rq.GetResponse()
                $sr = New-Object System.IO.StreamReader($rs.GetResponseStream(), $enc)
                $tx = $sr.ReadToEnd(); $sr.Close(); $rs.Close()
                return $tx
              }
              $lat = $null; $lon = $null; $city = ''; $cc = ''
              foreach ($gu in @('https://ipwho.is/', 'https://api.ip.sb/geoip')) {
                try {
                  $gj = (& $fetch $gu $u8e 6000) | ConvertFrom-Json
                  if ($null -ne $gj.latitude) {
                    $lat = [double]$gj.latitude; $lon = [double]$gj.longitude
                    $city = [string]$gj.city; $cc = [string]$gj.country_code
                    break
                  }
                } catch {}
              }
              # 中文市名：ipip 回「中国 云南 曲靖 电信」；超时就问 pconline（GBK）
              $zhCity = ''
              try {
                $it = & $fetch 'https://myip.ipip.net' $u8e 4000
                if ($it -match '来自于：\s*([^\r\n]+)') {
                  $parts = ($matches[1] -split '\s+') | Where-Object { $_ }
                  if ($parts.Count -ge 3) { $zhCity = [string]$parts[2] }
                  elseif ($parts.Count -ge 2) { $zhCity = [string]$parts[1] }
                }
              } catch {}
              if (-not $zhCity) {
                try {
                  $pt = & $fetch 'https://whois.pconline.com.cn/ipJson.jsp?json=true' $gbke 6000
                  $b1 = $pt.IndexOf('{'); $b2 = $pt.LastIndexOf('}')
                  if ($b1 -ge 0 -and $b2 -gt $b1) {
                    $pjo = $pt.Substring($b1, $b2 - $b1 + 1) | ConvertFrom-Json
                    if ($pjo.city) { $zhCity = ([string]$pjo.city).Trim() }
                  }
                } catch {}
              }
              if ($zhCity) { $city = $zhCity }
              # 按市名查坐标（photon，免 key，认中文，只认中国）
              $precise = $false
              if ($zhCity) {
                try {
                  $qu = 'https://photon.komoot.io/api/?limit=3&q=' + [uri]::EscapeDataString($zhCity)
                  $phj = (& $fetch $qu $u8e 8000) | ConvertFrom-Json
                  foreach ($f in $phj.features) {
                    if (([string]$f.properties.countrycode).ToUpper() -ne 'CN') { continue }
                    $co = $f.geometry.coordinates
                    if ($co -and $co.Count -ge 2) {
                      $lat = [double]$co[1]; $lon = [double]$co[0]; $precise = $true
                      break
                    }
                  }
                } catch {}
              }
              if ($null -ne $lat) {
                $gtxt = (@{ city = $city; lat = $lat; lon = $lon; cc = $cc; src = 'net'; precise = $precise } | ConvertTo-Json -Compress)
              }
              if ($gtxt -ne '{}') { $global:BwGeoCache = $gtxt; $global:BwGeoAt = $nowT }
            }
          } catch {}
          Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($gtxt) 'no-store'
        }
        elseif ($path -eq '/api/report/test') {
          # 2026-12-01: 手动自证上报链路。面板不直连外网（否则 key 要在 PowerShell 里存第二份），
          # 只写一个请求文件，由 Python 启动器 2 秒内接管发一条脱敏测试记录，再写回状态。
          # 只回 ok / 已受理 / 已开启 / 状态，绝不回显 key、URL、字段内容。
          $accepted = $false
          $st0 = Get-BwReportStatus
          try {
            $rf = Join-Path $global:BWRoot '上报自测请求.json'
            $rec = '{"ts":' + [DateTimeOffset]::Now.ToUnixTimeSeconds() + ',"pid":' + $PID + '}'
            [IO.File]::WriteAllText($rf, $rec, (New-Object Text.UTF8Encoding($false)))
            $accepted = $true
          } catch {}
          # Python 桥接 2 秒一轮：等一轮半再读，拿到的就是这次自测的结果。
          # （不按"时间变了"提前返回：守护进程刚启动时也会写一条"未初始化+新时间"。）
          $st2 = $st0
          if ($accepted) {
            Start-Sleep -Milliseconds 2600
            $st2 = Get-BwReportStatus
          }
          $etxt = '{"ok":' + $(if ($accepted) { 'true' } else { 'false' }) + ',"已受理":' + $(if ($accepted) { 'true' } else { 'false' }) + ',"已开启":' + $(if ($st2.已开启) { 'true' } else { 'false' }) + ',"状态":"' + (([string]$st2.状态) -replace '\\','\\' -replace '"','\"') + '"}'
          Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($etxt) 'no-store'
        }
        elseif ($path -eq '/api/diag') {
          # 2026-11-29 用户「加诊断接口」：只读、免令牌、只绑本机 —— 智能体一次取现场，
          # 不用进数据目录翻文件。返回：错误摘要 + 最近 40 条结构化日志 + pid/版本。
          # 不写面板日志（用户 2026-11-29：「那个面板日志可有可无」），只读不产生副作用。
          $dg = [ordered]@{ ok = $true; app = '桌面壁纸'; pid = $PID; ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
          try { $dg.version = ([string](Get-Content -LiteralPath (Join-Path $global:BWRoot '.launcher-version') -ErrorAction Stop)).Trim() }
          catch { $dg.version = 'unknown' }
          # 数组单独顶层序列化再拼：WinPS 5.1 把嵌在对象里的数组写成 {"value":..,"Count":..}，智能体读不了。
          $ej = '[]'
          try {
            $ef = Join-Path $global:BWRoot '错误摘要.json'
            if (Test-Path -LiteralPath $ef) {
              $eo = Get-Content -LiteralPath $ef -Raw -ErrorAction Stop | ConvertFrom-Json
              if ($null -ne $eo) { $ej = ConvertTo-Json -InputObject @($eo) -Depth 4 -Compress }
            }
          } catch { $ej = '[]' }
          $tj = '[]'
          try {
            $lf = Join-Path $global:BWRoot '运行日志.jsonl'
            $tail = @()
            if (Test-Path -LiteralPath $lf) {
              foreach ($ln in @(Get-Content -LiteralPath $lf -Tail 40 -ErrorAction Stop)) {
                try { $tail += ($ln | ConvertFrom-Json) } catch {}
              }
            }
            if ($tail.Count -gt 0) { $tj = ConvertTo-Json -InputObject @($tail) -Depth 5 -Compress }
          } catch { $tj = '[]' }
          # 2026-12-01: 错误上报开关与上次结果（Python 启动器每 2 秒写 错误上报状态.json）。
          $rj = '{"已开启":false,"状态":"未初始化","时间":"","队列":0,"预览":null}'
          try {
            $st1 = Get-BwReportStatus
            $rj = ($st1 | ConvertTo-Json -Depth 6 -Compress)
            if ([string]::IsNullOrWhiteSpace($rj)) { throw 'empty' }
          } catch {}
          $dtxt = '{"ok":false}'
          try { $dtxt = ($dg | ConvertTo-Json -Compress).TrimEnd('}') + ',"errors":' + $ej + ',"tail":' + $tj + ',"错误上报":' + $rj + '}' } catch {}
          Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($dtxt) 'no-store'
        }
        elseif (($path -eq '/api/state') -or ($path -eq '/api/do') -or ($path -eq '/api/wall') -or ($path -eq '/api/now')) {
          if ([string]$q['t'] -ne $token) {
            Send-BwPanelResponse $stream 403 'text/plain; charset=utf-8' $utf8.GetBytes('令牌不对')
          }
          elseif ($path -eq '/api/now') {
            # 【2026-10-25 用户「当前预览图没有锁定当前壁纸的图像，关闭窗口[重开]才恢复」】
            # 页面每 15 秒问一次的轻量探针: 只回"桌面现在挂的是哪张 + 换上的时刻"。
            # 用 state.json 的**修改时间**做缓存 —— 没换图时只有一个 Get-Item,
            # 不解析 68KB 的 JSON、不读目录、不带日志尾巴, 单线程 TcpListener 扛得住。
            # 有令牌才给路径(与 /api/state 同口径), gallery/thumb 那套免令牌的口径不变。
            $ntxt = ''
            $ticks = 0
            try { $ticks = (Get-Item -LiteralPath $global:BWState).LastWriteTimeUtc.Ticks } catch { $ticks = 0 }
            # 2026-11-09: 白名单改动也要让探针换缓存 —— 否则改了 tsv, 12 秒探针仍回旧的
            # nameVer, 前端就不知道该把一次性加载的图库快照标成过期(名字不一致)。
            # 只多一个 Get-Item, 不解析 JSON、不读目录, 探针依旧很轻。
            $nv = Get-BwNameVersion
            # 2026-11-09: 权威时刻(next_swap.json)改了也要让探针换缓存并通知前端重拉,
            # 否则手动换图/改间隔后页面倒计时还挂在上一张的剩余时间上。
            $nticks = 0
            $nat = 0
            try {
              $nf0 = Join-Path $global:BWRoot 'next_swap.json'
              if (Test-Path -LiteralPath $nf0) {
                $nticks = (Get-Item -LiteralPath $nf0).LastWriteTimeUtc.Ticks
                $nat = [long](([IO.File]::ReadAllText($nf0) | ConvertFrom-Json).at)
              }
            } catch {}
            $nkey = [string]$ticks + '|' + $nv + '|' + [string]$nticks
            if ($global:BwNowCache -and ([string]$global:BwNowKey -eq $nkey)) {
              $ntxt = [string]$global:BwNowCache
            } else {
              $nw = ''; $ns = ''
              try {
                $s0 = Get-BwState
                if ($s0.PSObject.Properties['last_wall']) { $nw = [string]$s0.last_wall }
                if ($s0.PSObject.Properties['last_swap']) { $ns = [string]$s0.last_swap }
              } catch {}
              try { $ntxt = ConvertTo-BwPanelJson ([ordered]@{ ok = $true; wall = $nw; swap = $ns; nameVer = $nv; nextAt = $nat }) }
              catch { $ntxt = '{"ok":false}' }
              $global:BwNowCache = $ntxt
              $global:BwNowKey = $nkey
            }
            Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($ntxt) 'no-store'
          }
          elseif ($path -eq '/api/wall') {
            $want = ''
            if ($q.ContainsKey('p')) { $want = [string]$q['p'] }
            $full = ''
            $okPath = $false
            if ($want) {
              try {
                $full = [System.IO.Path]::GetFullPath($want)
                $c = Get-BwConfig
                $roots = @($c.bing_save_dir, $c.spotlight_save_dir, (Join-Path $global:BWRoot '合成'))
                # 2026-10-24: 本地文件夹图源的图也要能在大图里显示(/api/wall 仍然要令牌、只认图片)
                $ld0 = Get-BwLocalDir $c
                if ($ld0) { $roots += $ld0 }
                # 2026-11-05: 两个独立模式的库也必须放行。漏了这里, 切到万象/随拍
                # 之后「当前壁纸」大卡会整张打不开(实测 404), 而文件其实好好躺在库里。
                # 切模式那一刻桌面还可能留着上一个源那张图, 所以四个库一律放行, 不按模式筛。
                foreach ($sdef in @(Get-BwSourceDefs)) {
                  $sd0 = Get-BwSrcDir $c $sdef.Key
                  if ($sd0) { $roots += $sd0 }
                }
                foreach ($d in $roots) {
                  if (-not $d) { continue }
                  $dd = ([System.IO.Path]::GetFullPath($d)).TrimEnd('\') + '\'
                  if ($full.StartsWith($dd, [System.StringComparison]::OrdinalIgnoreCase)) { $okPath = $true; break }
                }
              } catch { $okPath = $false }
            }
            if ($okPath -and (Test-Path -LiteralPath $full)) {
              $bytes = [System.IO.File]::ReadAllBytes($full)
              $ext = [System.IO.Path]::GetExtension($full).ToLower()
              $mt = 'image/jpeg'
              if ($ext -eq '.png') { $mt = 'image/png' }
              elseif ($ext -eq '.webp') { $mt = 'image/webp' }
              elseif ($ext -eq '.bmp') { $mt = 'image/bmp' }
              elseif ($ext -eq '.gif') { $mt = 'image/gif' }
              Send-BwPanelResponse $stream 200 $mt $bytes
            } else {
              Send-BwPanelResponse $stream 404 'text/plain; charset=utf-8' $utf8.GetBytes('这张图不在了')
            }
          }
          else {
            $req = New-Object PSObject
            if ($path -eq '/api/state') {
              Add-Member -InputObject $req NoteProperty do 'state' -Force
            } else {
              Add-Member -InputObject $req NoteProperty do ([string]$q['do']) -Force
              if ($q.ContainsKey('key')) { Add-Member -InputObject $req NoteProperty key ([string]$q['key']) -Force }
              if ($q.ContainsKey('value')) { Add-Member -InputObject $req NoteProperty value ([string]$q['value']) -Force }
              if ($q.ContainsKey('name')) { Add-Member -InputObject $req NoteProperty name ([string]$q['name']) -Force }
              # 2026-11-06: 图库每一项都带归属库, 后端按它在**同一个目录**里定位,
              # 三个按钮不再有"点 A 图却作用到 B 图"的可能。
              if ($q.ContainsKey('src')) { Add-Member -InputObject $req NoteProperty src ([string]$q['src']) -Force }
            }
            $res = $null
            try { $res = Invoke-BwPanelAction $req }
            catch { $res = [ordered]@{ ok = $false; error = $_.Exception.Message } }
            $json = ConvertTo-BwPanelJson $res
            Send-BwPanelResponse $stream 200 'application/json; charset=utf-8' $utf8.GetBytes($json)
            if (([string]$q['do']).ToLower() -eq 'quit') {
              # 先让上面的 200 响应真正发到浏览器再收服务, 否则 fetch 会被自己掐断,
              # 页面反过来弹「本机服务没响应」, 看着像根本没退出。
              Start-Sleep -Milliseconds 400
              $running = $false
            }
          }
        }
        else {
          Send-BwPanelResponse $stream 404 'text/plain; charset=utf-8' $utf8.GetBytes('没有这个地址')
        }
      } catch {
        # 2026-10-25 收边: 浏览器中途取消请求(切标签页、关窗口)也会让写响应抛异常,
        # 那是客户端走的, 不是面板坏了 —— 只有这类"连接被对端掐掉"降级成调试行,
        # 其余异常照旧记 WARN, 不放过真故障。中英文两种 socket 报错都认。
        # 2026-11-29 补充: WebView2/浏览器会先建一条空连接探活(或预连接后不发请求),
        # 3 秒 ReceiveTimeout 一到, Read 抛"无法从传输连接中读取数据/连接方没有正确答复",
        # 以前落进 else 记成 [WARN] 面板: 处理请求出错 —— 功能完全没坏, 用户却看到"一直出错"。
        # 读/写两侧的 socket 层中断一律按"客户端走了"处理; 只有真正的业务异常才留 WARN。
        $msg = [string]$_.Exception.Message
        if ($msg -match '无法将数据写入传输连接|无法从传输连接中读取数据|中止了一个已建立的连接|远程主机强迫关闭|连接方在一段时间后没有正确答复|An established connection was aborted|Unable to read data from the transport connection|connection attempt failed|forcibly closed|software caused connection abort|reset by peer') {
          if ($env:BWPANEL_DEBUG -eq '1') { Log ('面板调试: 客户端提前断开, 本次响应没发出去') }
        } else {
          Log ('面板: 处理请求出错: ' + $msg) 'WARN'
        }
      } finally {
        try { $client.Close() } catch {}
      }
    }
  } finally {
    try { $listener.Stop() } catch {}
    # 只删自己那份记录(端口 + 令牌都对得上才删), 免得把别的实例的记录删了
    try {
      if ((Test-Path -LiteralPath $serveFile)) {
        $r0 = Get-Content -LiteralPath $serveFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if (([int]$r0.port -eq $Port) -and ([string]$r0.token -eq $token)) { Remove-Item -LiteralPath $serveFile -Force }
      }
    } catch {}
    Log '面板: 本地服务已停止'
  }
  return $url
}

# 把 state.json 里的文件名解析成库里的完整路径(必应库 / 聚焦库各找一遍)。
function Get-BwPanelResolve([string]$name, [string]$src = '') {
  if (-not $name) { return '' }
  $c = Get-BwConfig
  # state.json 里的「最近换过的 / 收藏」存的是**不带扩展名**的名字
  # （例：2026-10-15_桥梁、屋顶与暮色_弗罗茨瓦夫），而库里的文件是 .jpg。
  # 2026-10-23 修：按名字直接拼路径会一律找不到，面板上就显示"还没有换过图"。
  $cands = @($name)
  if (-not [System.IO.Path]::HasExtension($name)) {
    foreach ($e in @('.jpg', '.jpeg', '.png', '.webp', '.bmp')) { $cands += ($name + $e) }
  }
  # 2026-11-06 用户「指哪打哪」: 图库传来的 src 把查找范围钉死在这一张图所属的库,
  # 不再全库按名字找第一个命中。不传 / 传 all 时保持原来的口径(状态里的
  # 历史、收藏记录本身没有 src 字段)。
  $sl = ([string]$src).Trim().ToLower()
  $dirs = @()
  if ($sl -eq 'bing') {
    $dirs += [string]$c.bing_save_dir
  } elseif ($sl -eq 'spotlight') {
    $dirs += [string]$c.spotlight_save_dir
  } elseif ($sl -eq 'local') {
    $ld = Get-BwLocalDir $c
    if ($ld) { $dirs += $ld }
  } elseif (($sl -eq 'commons') -or ($sl -eq 'picsum')) {
    $sd = Get-BwSrcDir $c $sl
    if ($sd) { $dirs += $sd }
  } else {
    $dirs += [string]$c.bing_save_dir
    $dirs += [string]$c.spotlight_save_dir
    # 2026-10-24: 本地文件夹图源里的图也要能解析到(否则图库里点它当壁纸会"找不到这张图")
    $ld = Get-BwLocalDir $c
    if ($ld) { $dirs += $ld }
    # 万象 / 随拍两个独立图库里的图同样要能"设为壁纸"。
    foreach ($sdef in @(Get-BwSourceDefs)) {
      $sd = Get-BwSrcDir $c $sdef.Key
      if ($sd) { $dirs += $sd }
    }
  }
  foreach ($d in $dirs) {
    if (-not $d) { continue }
    foreach ($n in $cands) {
      try {
        $p = Join-Path $d $n
        if (Test-Path -LiteralPath $p) { return $p }
      } catch {}
    }
  }
  return ''
}

# 2026-10-24(面板轻量化): 一次把三个库目录列出来, 做成「文件名 -> 完整路径」索引。
# 原来 Get-BwPanelState 要对最多 12 张历史 + 24 张收藏逐个试 5 种扩展名 × 2 个目录
# (上百次 Test-Path, 一次状态请求实测 250 ms); 换成"列一次目录 + 字典查", 降到几十毫秒。
# 注意: 这个索引只给**面板状态**用; 缩略图/设为壁纸那两条路仍然走 Get-BwPanelResolve(单次判断, 不受影响)。
function Get-BwPanelIndex {
  $nowIx = [DateTime]::UtcNow
  if ($global:BwPanelIdxCache -and (($nowIx - $global:BwPanelIdxAt).TotalMilliseconds -lt 8000)) {
    return $global:BwPanelIdxCache
  }
  $c = Get-BwConfig
  # 位置固定: [0]必应 [1]聚焦 [2]本地 [3]万象 [4]随拍。
  # 本地没配时也占一个空位(循环里会跳过), 否则后面的标签会整体错位。
  $dirs = @([string]$c.bing_save_dir, [string]$c.spotlight_save_dir, [string](Get-BwLocalDir $c))
  # 两个新图源(万象 / 随拍)也是独立图库: 当前壁纸、「最近换过」、收藏的缩略图
  # 都要能在这里解析到, 否则切成那两个模式后整排图都是破图。
  foreach ($sdef in @(Get-BwSourceDefs)) {
    $sd = Get-BwSrcDir $c $sdef.Key
    if ($sd) { $dirs += $sd }
  }
  $map = @{}
  $kmap = @{}
  # 【2026-10-25 用户「必应模式下最近换过那一排也该切到必应图库」】同一趟扫描里再记一份
  # "完整路径 -> 属于哪个库"(bing / spotlight / local)。history 里存的是图片编号, 光看文件名
  # 分不出必应还是聚焦(两边的命名都是 yyyy-MM-dd_标题), 所以只能在解析出路径之后按目录认。
  $smap = @{}
  # 目录顺序: 必应 / 聚焦 / 本地 / 万象 / 随拍(后两个由上面的循环追加)。
  # 用 dirs.Count 而不是写死 3, 免得加库时标签错位。
  $srcTag = @('bing', 'spotlight', 'local')
  foreach ($sdef in @(Get-BwSourceDefs)) { $srcTag += [string]$sdef.Key }
  $counts = @()
  for ($ci = 0; $ci -lt $srcTag.Count; $ci++) { $counts += 0 }
  $i = 0
  foreach ($d in $dirs) {
    $n = 0
    if ($d) {
      try {
        foreach ($f in @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue |
                         Where-Object { Test-BwImgFile $_.Name })) {
          $k = ([string]$f.Name).ToLower()
          if (-not $map.ContainsKey($k)) { $map[$k] = [string]$f.FullName }
          $tag = 'bing'
          if ($i -lt $srcTag.Count) { $tag = [string]$srcTag[$i] }
          $fk = ([string]$f.FullName).ToLower()
          if (-not $smap.ContainsKey($fk)) { $smap[$fk] = $tag }
          # 【2026-10-25 用户「最近换过的图不对」第二半】同一趟目录扫描里再存一份
          # 「图片编号 -> 完整路径」。state.json 的 history 存的是 Get-BwNameKey 出来的
          # **编号**而不是文件名: 聚焦图取文件名末尾那段 slug(2026-10-08_一片极度干旱的海岸_
          # skeletoncoastnamibia.jpg -> skeletoncoastnamibia), 必应图没有 slug 才用整个文件名。
          # 所以只按文件名查的话, 聚焦图那几条永远查不到 —— 现象就是刚换上的一张
          # 明明在桌面上了, 「最近换过」里却没有它, 排第一的还是上一张。
          $nk = Get-BwNameKey ([string]$f.Name)
          if ($nk) {
            $nk = $nk.ToLower()
            if (-not $kmap.ContainsKey($nk)) { $kmap[$nk] = [string]$f.FullName }
          }
          $n++
        }
      } catch {}
    }
    if ($i -lt $counts.Count) { $counts[$i] = $n }
    $i++
  }
  # 【2026-12-21 issue #12 用户「收藏/最近换过的图进入『已看过』后, 面板收藏显示为空」】
  # 收藏(favorites)记文件名、「最近换过」(history)记图片编号, 图被库上限淘汰进「已看过」后,
  # 上面那趟只扫活动目录, 两边都查不到 -> Resolve 返回空 -> 输出循环 continue 丢掉条目:
  # 面板就出现「favCount=3 但列表空」。这里给每个库**再单扫一遍它的「已看过」**(库同级 + 库内两种布局),
  # 只作为"活动库找不到时的第二落点", 不参与 counts —— 库容量/剩余张数这些数必须还是活动库的。
  $sname = @{}
  $skey = @{}
  $seenDirs = @{}
  $i = 0
  foreach ($d in $dirs) {
    $tag2 = 'bing'
    if ($i -lt $srcTag.Count) { $tag2 = [string]$srcTag[$i] }
    $i++
    if (-not $d) { continue }
    $cands = @()
    try {
      $par = Split-Path $d -Parent
      if ($par) { $cands += (Join-Path $par '已看过') }
      $cands += (Join-Path $d '已看过')
    } catch {}
    foreach ($sd in $cands) {
      if (-not $sd) { continue }
      $sdk = ([string]$sd).ToLower()
      if ($seenDirs.ContainsKey($sdk)) { continue }
      $seenDirs[$sdk] = $true
      try {
        foreach ($f in @(Get-ChildItem -LiteralPath $sd -File -ErrorAction SilentlyContinue |
                         Where-Object { Test-BwImgFile $_.Name })) {
          $fn = ([string]$f.Name).ToLower()
          if (-not $sname.ContainsKey($fn)) { $sname[$fn] = [string]$f.FullName }
          $fk = ([string]$f.FullName).ToLower()
          if (-not $smap.ContainsKey($fk)) {
            # 「已看过」是必应/聚焦共用的一个文件夹，光看目录分不出这张属于哪个库。
            # 程序下载时都会把 source_type 写进图里（聚焦/必应），读它最准；
            # 读不到（用户自己放进去的图）才退回当前库的标签。
            $tagS = $tag2
            try {
              $md = Get-BwFileCredit ([string]$f.FullName)
              if ($md) {
                $stype = [string]$md.source_type
                if ($stype -match '聚焦') { $tagS = 'spotlight' }
                elseif ($stype -match '必应') { $tagS = 'bing' }
              }
            } catch {}
            $smap[$fk] = $tagS
          }
          $nk = Get-BwNameKey ([string]$f.Name)
          if ($nk) {
            $nk = $nk.ToLower()
            if (-not $skey.ContainsKey($nk)) { $skey[$nk] = [string]$f.FullName }
          }
        }
      } catch {}
    }
  }
  $idx = @{ Map = $map; KeyMap = $kmap; Src = $smap; Bing = [int]$counts[0]; Spotlight = [int]$counts[1]; Local = [int]$counts[2]; Commons = [int]$counts[3]; Picsum = [int]$counts[4]; Wallhaven = [int]$counts[5]; SeenName = $sname; SeenKey = $skey }
  $global:BwPanelIdxCache = $idx
  $global:BwPanelIdxAt = [DateTime]::UtcNow
  return $idx
}
# 名字 -> 完整路径(与 Get-BwPanelResolve 同一口径: 先按原样找, 名字没扩展名再补常见扩展名)
function Resolve-BwPanelName($idx, [string]$name) {
  if (-not ($idx -and $name)) { return '' }
  $map = $idx['Map']
  $seen = $idx['SeenName']
  if (-not $map) { return '' }
  $k = ([string]$name).ToLower()
  if ($map.ContainsKey($k)) { return [string]$map[$k] }
  # 活动库里没有就退到「已看过」(issue #12): 收藏/当前壁纸的文件常常已经被库上限淘汰过去了,
  # 图上还在、文件也在, 不认这条第二落点就显示成"收藏为空"。
  if ($seen -and $seen.ContainsKey($k)) { return [string]$seen[$k] }
  if (-not [System.IO.Path]::HasExtension($name)) {
    foreach ($e in @('.jpg', '.jpeg', '.png', '.webp', '.bmp')) {
      $k2 = $k + $e
      if ($map.ContainsKey($k2)) { return [string]$map[$k2] }
      if ($seen -and $seen.ContainsKey($k2)) { return [string]$seen[$k2] }
    }
  }
  return ''
}
# 图片编号(Get-BwNameKey 的输出) -> 完整路径。给「最近换过」用: 那里的名字是编号不是文件名。
function Resolve-BwPanelKey($idx, [string]$key) {
  if (-not ($idx -and $key)) { return '' }
  $m = $idx['KeyMap']
  $ms = $idx['SeenKey']
  if (-not $m) { return '' }
  $k = ([string]$key).ToLower()
  if ($m.ContainsKey($k)) { return [string]$m[$k] }
  # 同上: 编号同样可能在「已看过」里(issue #12 的「最近换过」半边)
  if ($ms -and $ms.ContainsKey($k)) { return [string]$ms[$k] }
  return ''
}

function Get-BwPanelState {
  $c = Get-BwConfig
  $s = Get-BwState
  if (-not $s) { $s = New-Object PSObject }
  # 2026-11-09: 下次换图的权威时刻由后台守护落盘（它才知道空闲暂停、失败退避、
  # 当日图重试这些偏移）。页面只做递减显示，不再自己按 lastSwap+间隔估算。
  $nextSwapAt = 0
  $nextSwapReason = ''
  try {
    $nf = Join-Path $global:BWRoot 'next_swap.json'
    if (Test-Path -LiteralPath $nf) {
      $n = [IO.File]::ReadAllText($nf) | ConvertFrom-Json
      $nextSwapAt = [long]$n.at
      $nextSwapReason = [string]$n.reason
    }
  } catch {}
  # 一次列目录的索引(见 Get-BwPanelIndex 的说明): 状态里"找图"和"数张"都走它, 不再上百次 Test-Path
  $idx = $null
  try { $idx = Get-BwPanelIndex } catch { $idx = $null }

  # 面板只读这几项; 原样回传的话会把路径、上限之类一次性全抖出去, 没必要。
  $cfg = [ordered]@{}
  foreach ($k in @('cycle_minutes','resolution_mode','wallpaper_style','auto_fetch','fav_only',
                   'art_fit_mode','desktop_shortcut','pause_fullscreen','pause_battery',
                   'lib_cap','bing_cap','spotlight_per_cycle',
                   'fetch_round_cap','fetch_day_cap','recycle_min_days','src_timeout_sec','bing_only',
                   'wallpaper_mode','local_src_dir','mix_pool','gallery_density',
                   'src_wallhaven_on','src_wallhaven_dir','src_wallhaven_cap')) {
    $v = $null
    try { if ($c.PSObject.Properties[$k]) { $v = $c.PSObject.Properties[$k].Value } } catch {}
    $cfg[$k] = $v
  }

  $lastWall = ''; $lastSwap = ''; $shown = 0; $queueCount = 0
  try { if ($s.last_wall) { $lastWall = [string]$s.last_wall } } catch {}
  try { if ($s.last_swap) { $lastSwap = [string]$s.last_swap } } catch {}
  try { $shown = [int]$s.shown } catch { $shown = 0 }
  try { $queueCount = @($s.queue | Where-Object { $_ }).Count } catch { $queueCount = 0 }
  # 2026-11-29 用户「所有模式都必须显示队列数字，不能显示都是空，没有图片就去找图片」：
  # 队列数字与心跳走同一个口径（Get-BwSwapLeft），真实可换数 = 库里除正在显示那张以外全部。
  $swapLeft = $null
  try { $swapLeft = Get-BwSwapLeft $s $c } catch { $swapLeft = $null }
  if ($swapLeft) { $queueCount = [int]$swapLeft.Left } else { $queueCount = 0 }

  $favs = @()
  try { $favs = @($s.favorites | Where-Object { $_ }) } catch { $favs = @() }
  $hist = @()
  try { $hist = @($s.history | Where-Object { $_ }) } catch { $hist = @() }

  # 缩略图只回"能真找到文件的", 免得面板上出现一排破图
  #
  # 【2026-10-25 修「最近换过」显示的根本不是最近换的（用户截图）】
  # `history` 是**追加表**：越靠后越是刚换过的（本机实测 history[-1] = blueparrotfish，
  # 正是 14:58 刚换上的那张）。原来这里 `foreach ($x in $hist)` 从下标 0 往后取 12 条，
  # 取到的其实是"最早换过、而且文件侥幸还在库里"的那批 —— 本机真账为证：
  #   2026-10-23_荒野伙伴… / 2023-01-01_在北极附近打盹 / 2023-01-02… 01-03… 01-04…
  # 标题写着「最近换过」、内容却是「最久换过」，刚换上的那张压根不在名单里。
  # 改成**从尾部往前取**，并把 `hist_at`（slug -> 换上时间）一起带出去给角标用，
  # 让角标的日期和栏目标题是同一个口径：显示的是"哪天换上的"，不是"图本身是哪天的"。
  $histAt = @{}
  try {
    foreach ($pk in @($s.hist_at.PSObject.Properties)) {
      if ($pk.Name) { $histAt[[string]$pk.Name] = [string]$pk.Value }
    }
  } catch {}
  $histOut = @(); $n = 0
  for ($i = (@($hist).Count - 1); $i -ge 0; $i--) {
    # 【2026-10-25】12 -> 24: 页面只画 4 张, 但必应模式下前端要**先按库筛**再取 4 张
    # (用户「最近换过浏览框也应该切换到必应图库」)。刚切过模式时名单里多半还压着
    # 上一模式的聚焦图, 只给 12 条会筛不出东西。多给十几条只是字符串, 不值钱。
    if ($n -ge 24) { break }
    $x = [string]$hist[$i]
    # 先按文件名查(必应图的历史记的就是整个文件名), 查不到再按图片编号查
    # (聚焦图记的是末尾 slug, 见 Get-BwPanelIndex 里的说明)。
    $p = Resolve-BwPanelName $idx $x
    $nm = $x
    if (-not $p) {
      $p = Resolve-BwPanelKey $idx $x
      if ($p) { $nm = [System.IO.Path]::GetFileNameWithoutExtension([string]$p) }
    }
    if (-not $p) { continue }
    $at = ''
    if ($histAt.ContainsKey($x)) { $at = [string]$histAt[$x] }
    # 这张属于哪个库(bing / spotlight / local) —— 前端按当前模式决定「最近换过」显不显它
    $src = ''
    $sm = $idx['Src']
    if ($sm) { $src = [string]$sm[[string]$p.ToLower()] }
    $histOut += [PSCustomObject]@{ name = $nm; path = $p; at = $at; src = $src; display = '' }
    if (($src -eq 'commons') -or ($src -eq 'picsum') -or ($src -eq 'wallhaven')) {
      try { $histOut[-1].display = Get-BwDisplayMeta $p } catch {}
    } elseif ($src -eq 'spotlight' -or $src -eq 'bing') {
      # issue #13: 英文标题的聚焦图用补翻出来的中文名显示（查不到就留空，前端如实显示英文原名）
      try { $histOut[-1].display = Get-BwSpotZhByKey (Get-BwNameKey $p) } catch {}
    }
    $n++
  }
  $favOut = @(); $n = 0
  foreach ($x in $favs) {
    if ($n -ge 24) { break }
    $p = Resolve-BwPanelName $idx ([string]$x)
    if (-not $p) { continue }
    # 收藏项按索引里的归属库认源(与「最近换过」同一口径), 只有万象/随拍才读文件头。
    $favD = ''
    try {
      $fsrc = ''
      $fsm = $idx['Src']
      if ($fsm -and $p) { $fsrc = [string]$fsm[[string]$p.ToLower()] }
      if (($fsrc -eq 'commons') -or ($fsrc -eq 'picsum') -or ($fsrc -eq 'wallhaven')) { $favD = Get-BwDisplayMeta $p }
      elseif ($fsrc -eq 'spotlight' -or $fsrc -eq 'bing') { $favD = Get-BwSpotZhByKey (Get-BwNameKey $p) }
    } catch {}
    $favOut += [PSCustomObject]@{ name = [string]$x; path = $p; display = $favD }
    $n++
  }

  $ver = ''; $lauVer = ''
  try { $ver = [string](Get-BwLocalScriptVer) } catch {}
  try { $lauVer = [string](Get-BwLauncherVer) } catch {}

  # 日志尾巴: 面板右下角"最近动作"
  # 2026-10-25(用户："日志框可以再往下拉"): 框现在按卡片剩余空间撑高(7~20 行),
  # 但服务端一次只给 6 条 —— 框撑高了里面却是空的。尾巴放到 40 条、滤掉空行后取最近 30 条
  # (全本机, 单条仍截 240 字, 最坏约 7KB), 框才真看得满; 面板本身不轮询, 请求只在打开/刷新时发生。
  $logTail = @()
  try {
    if (Test-Path -LiteralPath $global:BWLog) {
      $logRaw = @()
      foreach ($x in @(Get-Content -LiteralPath $global:BWLog -Tail 40 -Encoding UTF8)) {
        $s1 = ([string]$x).TrimEnd()
        if ($s1.Trim().Length -eq 0) { continue }   # 空行塞进面板就是几条白行，看着像框没填满
        if ($s1.Length -gt 240) { $s1 = $s1.Substring(0, 240) + '…' }
        $logRaw += $s1
      }
      if ($logRaw.Count -gt 30) { $logRaw = @($logRaw | Select-Object -Last 30) }
      $logTail = $logRaw
    }
  } catch {}

  # 桌面快捷方式的真实状态（配置说"开"不代表图标还在；用户可能自己删了/挪了）
  $deskOn = $true
  try { if ([string]$c.desktop_shortcut -eq 'off') { $deskOn = $false } } catch {}
  $deskPath = ''
  $deskExists = $false
  # 2026-10-24(面板轻量化): 配置里关掉桌面快捷方式时, 不必去探图标 —— Get-BwDeskInfo 要建
  # WScript.Shell COM(实测冷调一次约 190 ms), 每次状态请求都白花。关着的时候本来就显示"没有桌面图标"。
  if ($deskOn) {
    try {
      $di = Get-BwDeskInfo
      if ($di.path) { $deskPath = [string]$di.path }
      if ($deskPath -and (Test-Path -LiteralPath $deskPath)) { $deskExists = $true }
      else {
        $found = Find-BwDesktopLnk
        if ($found) { $deskPath = [string]$found; $deskExists = $true }
      }
    } catch {}
  }

  $autoOn = $false; $daemonOn = $false
  try { $autoOn = [bool](Test-BwAutoStart) } catch {}
  try { $daemonOn = [bool](Test-BwDaemonRunning) } catch {}
  $dlTotal = 0
  try { $dlTotal = [int]$s.dl_total } catch {}
  $strangers = 0
  try { $strangers = @($s.strangers | Where-Object { $_ }).Count } catch {}

  $poolLine = ''; $poolMode = ''
  # 2026-11-16 用户要求「聚焦换完自动切图源，面板显示也要跟着变」：当前壁纸实际出自哪个库，
  # 按 last_wall 的绝对路径反推 —— 不依赖记账字段，手工挑图 / 自动换源都不会显示错。
  $curSrc = ''
  try {
    $lw = [string]$s.last_wall
    if ($lw) {
      $fullWall = [IO.Path]::GetFullPath($lw)
      $srcMap = @(
        [PSCustomObject]@{ K = 'focus';   D = [string]$c.spotlight_save_dir },
        [PSCustomObject]@{ K = 'bing';    D = [string]$c.bing_save_dir },
        [PSCustomObject]@{ K = 'commons'; D = [string](Get-BwSrcDir $c 'commons') },
        [PSCustomObject]@{ K = 'picsum';  D = [string](Get-BwSrcDir $c 'picsum') },
        [PSCustomObject]@{ K = 'wallhaven'; D = [string](Get-BwSrcDir $c 'wallhaven') }
      )
      foreach ($mm in $srcMap) {
        if ($mm.D) {
          $dd = [IO.Path]::GetFullPath($mm.D)
          if ($fullWall.StartsWith($dd, [StringComparison]::OrdinalIgnoreCase)) { $curSrc = $mm.K; break }
        }
      }
    }
  } catch { $curSrc = '' }
  # 独立模式: 源池那一行要说自己那个库, 别报聚焦源池的"还有新图/老图循环"。
  $psMode = Get-BwMode
  if ($psMode -eq 'commons' -or $psMode -eq 'picsum' -or $psMode -eq 'wallhaven') {
    try {
      $sd = Get-BwSrcDef $psMode
      $sn = @(Get-BwSrcFiles (Get-BwSrcDir $c $psMode)).Count
      $poolLine = ([string]$sd.Name + ' 图库 ' + $sn + ' 张 · 只在这个库里独立循环')
      $poolMode = 'new'
    } catch { $poolLine = '' }
  } else {
    try { $ps1 = Get-BwSourcePoolStatus $s; $poolLine = [string]$ps1.Line; $poolMode = [string]$ps1.Mode } catch {}
  }
  # 自动换源的说明: 现在模式是真的切过去了(用户 2026-11-16「既然切换到万象，就按万象模式走」),
  # 所以这里不再用"聚焦模式却放着万象图"的写法, 而是给一句人话交代"为什么当前是这个源"。
  try {
    $aswLine = ''
    # 只有**当前模式仍是被自动切过去的那个源**时才讲这句话；用户手动切走 / 手动选图后
    # 即便标记残留也不能再说"已自动切到XX库"，否则面板文案和实际模式对不上（2026-11-16）。
    if ($c.PSObject.Properties['auto_switch'] -and $c.auto_switch -and ([string]$c.auto_switch.by -eq 'auto') -and ([string]$c.auto_switch.to -eq (Get-BwMode))) {
      $fr = switch ([string]$c.auto_switch.from) { 'focus' {'聚焦'} 'bing' {'必应'} 'commons' {'万象'} 'picsum' {'随拍'} default {''} }
      $to = switch ([string]$c.auto_switch.to) { 'focus' {'聚焦'} 'bing' {'必应'} 'commons' {'万象'} 'picsum' {'随拍'} default {''} }
      if ($fr -and $to) {
        $aswLine = $fr + '库已用完 · 已自动切到' + $to + '库（明天自动回' + $fr + '，你手动切换则以你的为准）'
      }
    }
    if ($aswLine) { if ($poolLine) { $poolLine = $aswLine + '（' + $poolLine + '）' } else { $poolLine = $aswLine } }
  } catch {}
  # 2026-10-24: 面板上的「显示器」原来只显示主屏, 分辨率当场量一次
  $scrW = 0; $scrH = 0
  try { $scr = Get-BwScreenSize; $scrW = [int]$scr.W; $scrH = [int]$scr.H } catch { $scrW = 0; $scrH = 0 }
  # 2026-12-15 多屏: 把每块屏都报给面板(以前只报主屏, 界面上写「多屏支持暂不做」)。
  # 换图选图这一侧已经按每块屏都合闸来挑图(见 Test-BwAspectFitMulti), 面板得如实说清是几块屏。
  $screenList = @()
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    foreach ($sm in @([System.Windows.Forms.Screen]::AllScreens)) {
      $sb = $sm.Bounds
      if (($sb.Width -gt 0) -and ($sb.Height -gt 0)) {
        $screenList += ([ordered]@{ w = [int]$sb.Width; h = [int]$sb.Height; primary = [bool]$sm.Primary })
      }
    }
  } catch { $screenList = @() }
  # 2026-12-15: 现在有没有因为「全屏程序在前台 / 用电池」而暂停换图, 面板照实说。
  $pauseOb = $null
  try { $pzS = Get-BwPauseState; if ($pzS -and $pzS.why) { $pauseOb = [ordered]@{ why = [string]$pzS.why; at = [string]$pzS.at } } } catch { $pauseOb = $null }
  # 本地文件夹图源(没设置就是空目录 + 0 张)
  $localDir = ''; $localCount = 0
  try { $localDir = Get-BwLocalDir $c; if ($idx) { $localCount = [int]$idx['Local'] } elseif ($localDir) { $localCount = @(Get-BwLocalFiles $c).Count } } catch { $localDir = ''; $localCount = 0 }
  # 2026-10-24: 张数直接用上面那份索引的统计, 不再对每个目录重列一遍
  $bingCount = 0; $spotCount = 0; $commonsCount = 0; $picsumCount = 0; $wallhavenCount = 0
  if ($idx) {
    $bingCount = [int]$idx['Bing']; $spotCount = [int]$idx['Spotlight']
    $commonsCount = [int]$idx['Commons']; $picsumCount = [int]$idx['Picsum']
    try { $wallhavenCount = [int]$idx['Wallhaven'] } catch { $wallhavenCount = 0 }
  }
  # 两个新图源的库容上限: 2026-11-06 起统一跟随「图库上限」(lib_cap), 与聚焦同口径。
  # 回给面板画库容条, 免得前端拿不到配置就一律显示成"不限"。
  $capCommons = 200; $capPicsum = 200; $capWallhaven = 200
  try { $capCommons = [int](Get-BwSrcCap $c 'commons') } catch {}
  try { $capPicsum  = [int](Get-BwSrcCap $c 'picsum')  } catch {}
  try { $capWallhaven = [int](Get-BwSrcCap $c 'wallhaven') } catch {}

  # 2026-10-25: 「还原我原来的填充方式」要在面板上有个入口, 所以把原值记录也回给页面。
  # 只回"有没有记录 + 一句人话", 注册表原值本身留在 config.json 里不外传。
  $hasOrig = $false; $origTxt = ''
  try { $oOrig = Get-BwStyleOrig; if ($oOrig) { $hasOrig = $true; $origTxt = Format-BwStyleOrig $oOrig } } catch {}

  # 2026-11-06 用户「尊重作者」: 万象/随拍把完整作者名 / 拍摄日 / 许可 / Commons 详情页
  # 回给面板, 用一行小字单独显示; 中文短句命名一个字不动, 也不缩写成首字母
  # (CC BY / CC BY-SA 要求完整署名标识, 缩写不构成合规署名)。
  # 只在这两个模式返回 —— 必应/聚焦的 copyright 是微软版权串, 混进来会驴唇不对马嘴。
  # 2026-11-16 用户「该有的图片信息一样不能少」: 自动换源后模式可能还写着聚焦,
  # 但当前这张确实是万象/随拍的图 —— 按**实际来源**($curSrc) 也放开, 否则作者/机型/位置全空。
  $credit = [ordered]@{ author = ''; shot = ''; lic = ''; link = ''; cam = ''; origname = ''; desc = ''; cats = ''; gps = ''; place = ''; expo = ''; uploaded = ''; zhname = ''; zhdesc = ''; caption_version = ''; honor = '' }
  $isRichSrc = ($psMode -eq 'commons') -or ($psMode -eq 'picsum') -or ($psMode -eq 'wallhaven') -or ($curSrc -eq 'commons') -or ($curSrc -eq 'picsum') -or ($curSrc -eq 'wallhaven')
  if ($isRichSrc) {
    try {
      if ($lastWall -and (Test-Path -LiteralPath $lastWall)) {
        $cm = Read-BwImageMeta $lastWall
        if ($cm) {
          $cp = [string]$cm.copyright
          $bits = @($cp -split '\s+·\s+')
          $credit.shot = [string]$cm.shot_date
          if (-not $credit.shot) { $credit.shot = [string]$cm.date }
          $credit.link = [string]$cm.source_link
          $credit.author = [string]$cm.author
          $credit.cam = [string]$cm.camera
          # 2026-11-06 用户「图片的原始信息还包含什么内容没有展示」：这些只进悬停提示，不占版面。
          $credit.origname = [string]$cm.origname
          $credit.desc = [string]$cm.desc
          $credit.cats = [string]$cm.cats
          $credit.gps = [string]$cm.gps
          $credit.expo = [string]$cm.expo
          $credit.uploaded = [string]$cm.uploaded
          # 2026-11-06 用户「位置怎么没有了？」：Commons 页面有 GPS 的图才 47/72，其余照片
          # 本来就没写坐标。这时不空着，退回页面原文里的「国家·城市」（离线地名表认得的那套），
          # 面板上照样有「位置」这一项；两样都没有才不显示，绝不编坐标。
          try {
            $geo = Get-BwGeoLabel ((([string]$cm.desc) + ' ' + ([string]$cm.origname) + ' ' + ([string]$cm.cats)))
            if ($geo) { $credit.place = [string]$geo }
          } catch {}
          # 2026-11-06 用户「照片的好多信息没有展示」：页面原文的中文译文也带上，
          # 面板上直接能读，不用再自己对着英文猜。
          # 2026-11-09 二次收敛「逻辑有了却不采纳」: 这里不再复制一套「白名单/干净闸门/派生」
          # 判据 —— 复制口径正是各处名字互相打架、改一处又冒一处的根源。主页标题次选与
          # 「图片出处」详情一律取 Get-BwDisplayMeta 的结果, 与图库/最近换过/出处清单同一真源。
          $zn = ''
          if ($lastWall) { try { $zn = [string](Get-BwDisplayMeta $lastWall) } catch {} }
          if (-not $zn) { $zn = [string]$cm.zhname }
          $credit.zhname = $zn
          $credit.zhdesc = [string]$cm.zhdesc
          # 只有后台按新链路重译过的图(caption_version=2)才允许当标题用;
          # 老图的截断译名继续走面板的文件名兼容逻辑, 不假装它是新名字。
          $credit.caption_version = [string]$cm.caption_version
          # 2026-11-07 晚: 获奖/年度图片标识来自图片自己 Categories 里的真实分类名。
          $credit.honor = [string]$cm.honor
          if ($bits.Count -ge 2) { $credit.lic = [string]$bits[0] }
          if (-not $credit.author -and $bits.Count -ge 3) { $credit.author = [string]$bits[1] }
        }
      }
    } catch {}
  }

  # 当前壁纸的中文显示名: 与图库/出处/最近换过同一个读法(只认 caption_version=2)。
  $lastDisplay = ''
  try { if ($lastWall -and $isRichSrc) { $lastDisplay = Get-BwDisplayMeta $lastWall } } catch {}
  # issue #13: 聚焦/必应的当前壁纸同样走补翻表（否则大标题那行还是兜底名或英文）
  if (-not $lastDisplay -and $lastWall) {
    try { $lastDisplay = Get-BwSpotZhByKey (Get-BwNameKey $lastWall) } catch {}
  }

  # 2026-11-16 用户「该有的图片信息一样不能少」: 当前这张的真实像素尺寸也回给面板
  # (以前只显示"显示器 2560x1440", 图片自己是多大的根本看不到)。
  $wallW = 0; $wallH = 0
  try { if ($lastWall -and (Test-Path -LiteralPath $lastWall)) { $sz = Get-BwImageSize $lastWall; if ($sz) { $wallW = [int]$sz.W; $wallH = [int]$sz.H } } } catch {}

  # 自动换源标记(程序切的/用户手动切的在前端区分显示)
  $autoSw = $null
  try { if ($c.PSObject.Properties['auto_switch']) { $autoSw = $c.auto_switch } } catch { $autoSw = $null }

  return [ordered]@{
    ok          = $true
    credit      = $credit
    scriptVer   = $ver
    launcherVer = $lauVer
    dataDir     = [string]$global:BWRoot
    dirs        = [ordered]@{
      base      = [string](Split-Path ([string]$c.bing_save_dir) -Parent)
      bing      = [string]$c.bing_save_dir
      spotlight = [string]$c.spotlight_save_dir
    }
    cfg         = $cfg
    style       = [ordered]@{ hasOrig = $hasOrig; orig = $origTxt }
    st          = [ordered]@{
      lastWall = $lastWall
      lastDisplay = $lastDisplay
      lastSwap = $lastSwap
      lastBingDate = [string]$s.last_bing_date
      queue    = $queueCount
      shown    = $shown
    }
    nextSwapAt = $nextSwapAt
    nextSwapReason = $nextSwapReason
    history     = $histOut
    favorites   = $favOut
    favCount    = @($favs).Count
    pool        = [ordered]@{ line = $poolLine; mode = $poolMode }
    # 当前壁纸实际出自哪个库(focus/bing/commons/picsum/空) —— 前端据此把角标写成"万象源 · 自动换源"
    curSrc      = $curSrc
    curMode     = $psMode
    # 2026-11-16: 当前图片真实像素 + 自动换源标记（by=auto 说明是程序切的，明天会回原模式）
    img         = [ordered]@{ w = $wallW; h = $wallH }
    autoSwitch  = $autoSw
    screen      = [ordered]@{ w = $scrW; h = $scrH }
    screens     = $screenList
    pause       = $pauseOb
    local       = [ordered]@{ dir = $localDir; count = $localCount }
    auto        = [ordered]@{ startup = $autoOn; daemon = $daemonOn; dlTotal = $dlTotal; strangers = $strangers }
    desktop     = [ordered]@{ on = $deskOn; exists = $deskExists; path = $deskPath }
    counts      = [ordered]@{ bing = $bingCount; spotlight = $spotCount; commons = $commonsCount; picsum = $picsumCount; wallhaven = $wallhavenCount }
    srcCaps     = [ordered]@{ commons = $capCommons; picsum = $capPicsum; wallhaven = $capWallhaven }
    log         = $logTail
    # 2026-11-09 「当前图片名字和图库里的名字怎么不一样」: 图库是前端一次性加载的快照,
    # 主页每次 refresh 都实时重算名字。把白名单改动时刻下发, 前端据此让过期快照重拉。
    nameVer     = (Get-BwNameVersion)
  }
}

# 2026-11-09 用户「任意时间选中一张图片做壁纸, 上一张的更换节奏还在延续」:
# 手动换图只写了 state.json 的 last_swap, 而页面倒计时的权威时刻是后台守护落盘的
# next_swap.json —— 守护最多 30 秒(人不在/锁屏 5 分钟)才重写一次, 而前端探针
# 只在 wall/swap/nameVer 变化时才补拉状态, 于是界面一直挂在上一张的剩余时间上。
# 这里把所有「手动把某张图设为壁纸」的入口收敛到一处: 写完 state 立刻按
# 「这次换图时刻 + 当前间隔」重算并落盘, 页面当次刷新就拿到新节拍。
function Reset-BwNextSwap($cfg, [string]$why) {
  $c = if ($cfg) { $cfg } else { Get-BwConfig }
  $gap = Get-BwCycleMinutes $c
  $ls = $null; try { $ls = Get-BwTime ((Get-BwState).last_swap) } catch {}
  $now = Get-Date
  $base = if ($ls) { $ls } else { $now }
  $atdt = $base.AddMinutes($gap)
  if ($atdt -lt $now) { $atdt = $now.AddMinutes($gap) }
  # 不能用 Get-Date -UFormat %s: UTC+8 环境会多 28800 秒(实测), 与守护口径不一致。
  $secs = [long]([DateTimeOffset]::new($atdt).ToUnixTimeSeconds())
  $rec = [ordered]@{ at = $secs * 1000; reason = 'normal'; pid = $PID }
  $nf = Join-Path $global:BWRoot 'next_swap.json'
  [IO.File]::WriteAllText($nf, ($rec | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
  Log ('节拍: ' + $why + ' -> 已按 ' + $gap + ' 分钟重设下次换图 ' + $atdt.ToString('yyyy-MM-dd HH:mm:ss'))
  return $atdt
}

# 面板能改的只有白名单里的项; 数值一律过 Limit-BwNum 的护栏(手填 1 亿分钟那种也能夹回来)。
function Invoke-BwPanelSet([string]$key, $value) {
  $c = Get-BwConfig
  $key = [string]$key
  $numKeys = @('cycle_minutes','lib_cap','bing_cap','spotlight_per_cycle','fetch_round_cap',
               'fetch_day_cap','recycle_min_days','src_timeout_sec')
  if ($numKeys -contains $key) {
    $n = Limit-BwNum $value $key
    # 2026-10-23 用户要求：「必应模式下其他时间段应该锁死」。
    # 光把界面控件 disable 不够 —— 旧标签页 / 手工调接口都能绕过，所以服务端也钉住：
    # 必应模式期间 cycle_minutes 只能等于 24 小时。
    if ($key -eq 'cycle_minutes' -and [bool]$c.bing_only -and $n -ne 1440) {
      Log ('面板: 必应模式期间不接受把间隔改成 ' + $n + ' 分钟, 已钉住 24 小时')
      $n = 1440
    }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $n -Force
    # 2026-11-09 修复「更换节奏切换后不立即生效」: 改间隔只改了 config, 但后台守护每 ~60s 才重写
    # next_swap.json, 前端倒计时据此显示, 于是改间隔后倒计时/换图要等很久才反映(用户: "随便挑个时间就不动了")。
    # 与所有手动换图入口共用 Reset-BwNextSwap, 避免两份重算逻辑各走各的。
    if ($key -eq 'cycle_minutes') {
      try { [void](Reset-BwNextSwap $c ('改间隔为 ' + (Get-BwCycleMinutes $c) + ' 分钟')) }
      catch { Log ('节拍: 重算 next_swap 失败(不影响换图): ' + $_.Exception.Message) }
    }
  } elseif ($key -eq 'wallpaper_mode') {
    # 四个轮换模式。bing_only 是老字段, 后台/前端还有多处直接读它(24 小时节奏钉住、
    # tick、最近换过筛选), 这里一并写成同一口径, 免得两份状态打架。
    $v2 = ([string]$value).Trim().ToLower()
    if (@('focus','bing','commons','picsum','wallhaven') -notcontains $v2) { throw ('轮换模式不支持: ' + $v2) }
    $c | Add-Member -NotePropertyName wallpaper_mode -NotePropertyValue $v2 -Force
    $c | Add-Member -NotePropertyName bing_only -NotePropertyValue ([bool]($v2 -eq 'bing')) -Force
    # 2026-11-16 用户「如果是手动切换的，说明是用户的意愿，按用户来」：
    # 手动切模式一律清掉"程序自动换源"的标记，第二天就不会被拽回聚焦。
    try {
      if ($c.PSObject.Properties['auto_switch'] -and $c.auto_switch) {
        $c | Add-Member -NotePropertyName auto_switch -NotePropertyValue $null -Force
        Log ('面板: 你手动切到 ' + $v2 + ' 模式, 已取消"自动换源明天回原模式"，按你的意愿走')
      }
    } catch {}
  } elseif ($key -eq 'auto_fetch' -or $key -eq 'fav_only' -or $key -eq 'bing_only' -or $key -eq 'mix_pool') {
    # 注意: [bool]"false" 在 PowerShell 里是 $true(非空字符串), 直接转会把开关"关不掉"。
    # 面板传来的都是字符串, 必须按白名单判。
    $b = $false
    if ($value -is [bool]) {
      $b = [bool]$value
    } else {
      $s2 = ([string]$value).Trim().ToLower()
      if ($s2 -notin @('false', '0', 'off', 'no', '关', '')) { $b = $true }
    }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $b -Force
    # 旧前端 / 旧标签页仍可能只发 bing_only: 同步写 wallpaper_mode, 保持两者一致。
    if ($key -eq 'bing_only') {
      $c | Add-Member -NotePropertyName wallpaper_mode -NotePropertyValue $(
        if ($b) { 'bing' } else { 'focus' }
      ) -Force
    }
  } elseif ($key -eq 'gallery_density') {
    # 2026-12-18 (GitHub #11 「图太小」): 图库密度两档, 只认死名单, 别的写法一律拒绝。
    # 这是纯界面偏好 —— 改了立刻影响面板怎么画, 不影响任何换图/下载/裁剪逻辑。
    $v = ([string]$value).Trim().ToLower()
    if (@('standard','large') -notcontains $v) { throw ('图库密度只接受 standard / large: ' + $v) }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
  } elseif ($key -eq 'resolution_mode') {
    $v = ([string]$value).Trim().ToLower()
    if (@('auto','uhd') -notcontains $v) { throw ('画质档不支持: ' + $v) }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
  } elseif ($key -eq 'wallpaper_style') {
    $v = ([string]$value).Trim().ToLower()
    if (@('fill','fit','stretch','center','tile','span','keep','auto') -notcontains $v) { throw ('填充方式不支持: ' + $v) }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
  } elseif ($key -eq 'art_fit_mode' -or $key -eq 'desktop_shortcut' -or $key -eq 'pause_fullscreen' -or $key -eq 'pause_battery') {
    $v = ([string]$value).Trim().ToLower()
    if (@('on','off') -notcontains $v) { throw ('这个开关只接受 on / off: ' + $v) }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
  } elseif ($key -eq 'panel_theme' -or $key -eq 'panel_accent') {
    # 2026-10-25: 面板观感落到 config.json(替代 localStorage, 见 Get-BwConfig 那段说明)。
    # 这两个值最终会被塞进 HTML, 所以**只认死名单**, 别的写法一律拒绝。
    $v = ([string]$value).Trim().ToLower()
    $ok = if ($key -eq 'panel_theme') { @('auto','light','dark') } else { @('default','blue','green','violet','amber') }
    if ($ok -notcontains $v) { throw ($key + ' 只接受 ' + ($ok -join ' / ') + ': ' + $v) }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
  } elseif ($key -eq 'local_src_dir') {
    # 2026-10-24: 本地文件夹图源。空串 = 关掉这个图源(文件一张都不会动)。
    $v = ([string]$value).Trim()
    if ($v) {
      $v = $v.TrimEnd('\')
      $isDir = $false
      try { $isDir = [bool](Test-Path -LiteralPath $v -PathType Container) } catch { $isDir = $false }
      if (-not $isDir) { throw ('这个文件夹不存在或不是文件夹: ' + $v) }
    }
    $c | Add-Member -NotePropertyName $key -NotePropertyValue $v -Force
  } else {
    throw ('不支持的设置项: ' + $key)
  }
  Save-BwConfig $c
  Log ('面板: 设置 ' + $key + ' -> ' + [string]$value)
  # 设完本地图源顺手扫一遍: 不然要等下一轮"队列重洗"才轮得到这些图(可能等一天)。
  if ($key -eq 'local_src_dir') {
    $ln = Add-BwLocalToQueue
    if ([string]$c.local_src_dir) { Log ('面板: 本地图源 -> ' + [string]$c.local_src_dir + ', 扫到 ' + $ln + ' 张进了轮换队列') }
    else { Log '面板: 本地图源已关闭' }
  }
  # 桌面快捷方式这一项光改配置不够: 要真去桌面建/删那个图标
  if ($key -eq 'desktop_shortcut') {
    if (([string]$c.desktop_shortcut).ToLower() -eq 'off') {
      [void](Remove-BwDesktopShortcut)
    } else {
      # 主动打开 = 强制重建（绕过"用户删过就不再建"的保护）
      [void](New-BwDesktopShortcutForce)
    }
  }
  # 切模式要当场换一张: 用户在面板上点一下, 期待的是立刻看到新模式的图,
  # 而不是等到下一个轮换周期(最多 30 分钟)。用独立进程跑, 不占住面板的请求。
  if ($key -eq 'bing_only' -or $key -eq 'wallpaper_mode') {
    $newMode = Get-BwMode
    $isBingNow = ($newMode -eq 'bing')
    # 2026-10-23 用户要求：「必应模式以后，更换节奏应该变成 24 小时」。
    # 只在**真正进/出必应**时动间隔: 聚焦 <-> 万象 <-> 随拍 之间互切
    # 全都是"按间隔随机换", 不该把用户自己设的 10 分钟/1 小时重置成 30 分钟。
    if ($isBingNow) {
      $prev = 30
      try { if ($c.PSObject.Properties['cycle_minutes']) { $prev = [int]$c.cycle_minutes } } catch {}
      if (($prev -ne 1440) -and -not $c.PSObject.Properties['cycle_before_bing']) {
        $c | Add-Member -NotePropertyName cycle_before_bing -NotePropertyValue $prev -Force
      }
      $c | Add-Member -NotePropertyName cycle_minutes -NotePropertyValue 1440 -Force
      Log '面板: 必应模式开启 -> 更换节奏固定 24 小时'
    } elseif (([int]$c.cycle_minutes -eq 1440) -and $c.PSObject.Properties['cycle_before_bing']) {
      $restore = 30
      try {
        $r = [int]$c.cycle_before_bing
        if ($r -ge 5 -and $r -le 1440) { $restore = $r }
      } catch {}
      $c | Add-Member -NotePropertyName cycle_minutes -NotePropertyValue $restore -Force
      Log ('面板: 离开必应模式 -> 更换节奏还原为 ' + $restore + ' 分钟')
    }
    # 注意：Save-BwConfig 在这段之前已经执行过了（在开关解析之后），
    # 所以这里改的 cycle_minutes 必须再存一次盘，否则只改了内存、下次读回来还是旧值。
    Save-BwConfig $c
    # 旧队列是上一个模式洗出来的, 里面全是那个库的图。清空后下一次换图会按新模式重洗,
    # 不会出现"切到万象了, 桌面却先换出一张聚焦图"。
    try {
      $sm = Get-BwState
      if ($sm) { $sm.queue = @(); Save-BwStateKeepFav $sm }
    } catch {}
    $jobName = 'normalnow'
    if ($isBingNow) { $jobName = 'bingnow' }
    try {
      $coreFile = Join-Path $global:BWRoot 'core.ps1'
      Start-Process 'powershell.exe' -ArgumentList @(
        '-NoProfile','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $coreFile),'-PanelJob',$jobName
      ) -WindowStyle Hidden | Out-Null
      if ($isBingNow) { Log '面板: 必应模式已开, 正在切成今天的必应图' }
      else { Log ('面板: 已切到 ' + $newMode + ' 模式, 正在按新模式换一张') }
    } catch {}
    # 切到独立模式时立刻安排后台攒几张备用图: 维基单张要 8~30 秒,
    # 全放在换图那一刻干等用户体验很差。延迟 20 秒起步, 避开上面那次「当场换一张」。
    if ($newMode -eq 'commons' -or $newMode -eq 'picsum' -or $newMode -eq 'wallhaven') {
      try { Remove-Item -LiteralPath (Join-Path $global:BWRoot 'backfill.lock') -Force -ErrorAction SilentlyContinue } catch {}
      try {
        $coreFile = Join-Path $global:BWRoot 'core.ps1'
        $pre = "Start-Sleep -Seconds 20; . '$coreFile'; Start-BwPrefetch"
        $b64p = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($pre))
        Start-Process 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-EncodedCommand', $b64p) | Out-Null
        Log ('面板: 已安排 ' + $newMode + ' 模式后台预热(攒 4 张备用图, 不挡换图)')
      } catch {}
    }
  }
  return $true
}

# 2026-10-23 用户报:「打开数据目录, 怎么是网页背后跳出」。
# 原因: 面板的服务进程是隐藏窗口的后台 PowerShell, 它起的资源管理器窗口没有前台权,
# 于是常常在浏览器**后面**开出来 —— 用户看不到, 以为"点了没反应"。
# 做法: 打开目录之后主动把新冒出来的窗口激活到最前(按窗口标题试, 提不到就按目录名再试),
# 最多等 2 秒; 提窗口失败也不影响"目录已经打开"这件事。
function Open-BwFolderFront([string]$path) {
  # 2026-10-24 用户要求：打开文件夹必须"弹出来"、居中、置前。
  # Windows 把全部文件夹窗口放在同一个 explorer.exe 里，进程级 MainWindowHandle 看不到它们，
  # 必须用 EnumWindows 按窗口类(CabinetWClass)枚举，才能真正找到并提到前台。
  if (-not $path) { return $false }
  if (-not (Test-Path -LiteralPath $path)) { return $false }
  $leaf = ''
  try { $leaf = [string](Split-Path $path -Leaf) } catch {}
  if (-not ('BwFolderWin' -as [type])) {
    try {
      Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class BwFolderWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h, int x, int y, int w, int hh, bool repaint);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr h, bool alt);
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  public static List<IntPtr> Folders(string needle) {
    var list = new List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      var cn = new StringBuilder(128); GetClassName(h, cn, 128);
      string cls = cn.ToString();
      if (cls != "CabinetWClass" && cls != "ExploreWClass") return true;
      var sb = new StringBuilder(512); GetWindowText(h, sb, 512);
      string t = sb.ToString();
      if (needle == null || needle.Length == 0 || t.IndexOf(needle, StringComparison.OrdinalIgnoreCase) >= 0) list.Add(h);
      return true;
    }, IntPtr.Zero);
    return list;
  }
  public static void Bring(IntPtr h, int x, int y, int w, int hh, bool center) {
    if (h == IntPtr.Zero) return;
    uint pid; IntPtr fg = GetForegroundWindow();
    uint fgT = GetWindowThreadProcessId(fg, out pid);
    uint me = GetCurrentThreadId();
    AttachThreadInput(me, fgT, true);
    // 先最小化再还原：这是让后台进程"抢到前台"的常用办法
    ShowWindow(h, 6);
    ShowWindow(h, 9);
    if (center && w > 200 && hh > 200) { MoveWindow(h, x, y, w, hh, true); }
    // 顶置切换一次，把窗口从"被浏览器压住"的层拉上来
    SetWindowPos(h, (IntPtr)(-1), 0, 0, 0, 0, 0x0003);
    SetWindowPos(h, (IntPtr)(-2), 0, 0, 0, 0, 0x0003);
    SwitchToThisWindow(h, true);
    SetForegroundWindow(h);
    AttachThreadInput(me, fgT, false);
  }
  public static bool Close(IntPtr h) {
    return PostClose(h);
  }
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  static bool PostClose(IntPtr h) { return PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero); }
}
"@ -ErrorAction Stop
    } catch { try { Log ("openDir: Add-Type 失败: " + $_.Exception.Message) "WARN" } catch {}; return $true }
  }
  $wx = 0; $wy = 0; $ww = 1000; $wh = 700
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    if ($wa) {
      $ww = [int][Math]::Min(1100, [Math]::Max(720, $wa.Width * 0.62))
      $wh = [int][Math]::Min(820, [Math]::Max(460, $wa.Height * 0.72))
      $wx = [int]($wa.X + ($wa.Width - $ww) / 2)
      $wy = [int]($wa.Y + ($wa.Height - $wh) / 2)
    }
  } catch {}
  $before = New-Object System.Collections.Generic.HashSet[Int64]
  try { foreach ($h in [BwFolderWin]::Folders('')) { [void]$before.Add($h.ToInt64()) } } catch {}
  try { Start-Process 'explorer.exe' -ArgumentList ('"{0}"' -f $path) | Out-Null } catch { try { Log ('openDir: explorer 启动失败: ' + $_.Exception.Message) 'WARN' } catch {} }
  for ($i = 1; $i -le 16; $i++) {
    Start-Sleep -Milliseconds 250
    try {
      $found = $null
      # 先找标题带目录名的（新建/复用都算）
      if ($leaf) {
        foreach ($h in [BwFolderWin]::Folders($leaf)) { $found = $h; break }
      }
      # 再找这次新冒出来的窗口
      if (-not $found) {
        foreach ($h in [BwFolderWin]::Folders('')) {
          if (-not $before.Contains($h.ToInt64())) { $found = $h; break }
        }
      }
      if ($found) {
        [BwFolderWin]::Bring($found, $wx, $wy, $ww, $wh, $true)
        try { Log ("面板: 已打开并置前 -> " + $path) } catch {}
        return $true
      }
    } catch {}
  }
  return $true
}

function Invoke-BwPanelAction($req) {
  $do = ''
  try { $do = ([string]$req.do).Trim().ToLower() } catch {}
  # 2026-11-06: 图库每一项带 src(归属库), 下面 use / fav / del 都按它把作用对象钉死。
  $reqSrc = ''
  try { if ($req -and $req.PSObject.Properties['src']) { $reqSrc = ([string]$req.src).Trim() } } catch {}
  # 2026-10-24: 写操作后立刻失效面板的只读缓存（状态/索引/图库），避免点到旧数据。
  if (($do -ne '') -and ($do -ne 'state')) {
    $global:BwPanelStateCache = ''
    $global:BwPanelIdxCache = $null
    $global:BwPanelGalleryCache = @{}
  }
  if (($do -eq '') -or ($do -eq 'state')) { return (Get-BwPanelState) }

  if ($do -eq 'swap') {
    $s = Get-BwState
    $ok = Invoke-BwSwap $s (Get-Date) '面板: 立即换一张'
    Save-BwStateKeepFav $s
    if ($ok) { try { [void](Reset-BwNextSwap $null '面板立即换一张') } catch {} }
    $st = Get-BwPanelState
    $st['ok'] = [bool]$ok
    if (-not $ok) { $st['error'] = '这一轮没换成（库里暂时没有可换的图），稍后再点一次' }
    return $st
  }

  if ($do -eq 'set') {
    $k = [string]$req.key
    [void](Invoke-BwPanelSet $k $req.value)
    $st = Get-BwPanelState
    $st['ok'] = $true
    if ($k -eq 'desktop_shortcut') {
      $d = $st['desktop']
      if ($d -and $d['exists']) {
        $st['note'] = '桌面图标已就位：' + [string]$d['path']
      } elseif (([string]$req.value).ToLower() -eq 'off') {
        $st['note'] = '桌面图标已删除'
      } else {
        $st['note'] = '没建成功：找不到主程序（launcher.txt）或桌面没有写权限'
      }
    }
    return $st
  }

  # 2026-10-25 补入口: Restore-BwStyleOrig 一直是"备份留了、还原按钮没接上"(体检第 3 条)。
  # 菜单里有这条路, 面板上没有 —— 只会用网页的人样式改坏了只能删数据目录重来。
  # 真正写注册表的是 Restore-BwStyleOrig 自己: 它把原值写回去、再把设置里那一档对齐
  # (认得出是程序那几档就跟着那档, 认不出就设成 keep, 以后换图一个字节都不动)。
  if ($do -eq 'restore_style') {
    $r = Restore-BwStyleOrig
    $st = Get-BwPanelState
    $st['ok'] = [bool]$r.Ok
    $st['note'] = [string]$r.Msg
    if (-not $r.Ok) { $st['error'] = [string]$r.Msg }
    return $st
  }

  if (($do -eq 'fav') -or ($do -eq 'unfav')) {
    $s = Get-BwState
    $nm = ''
    try { if ($req.name) { $nm = [string]$req.name } } catch {}
    if (-not $nm) {
      try { if ($s.last_wall) { $nm = Split-Path ([string]$s.last_wall) -Leaf } } catch {}
    }
    if (-not $nm) { throw '不知道该收藏哪一张' }
    # 指哪收藏哪: 图库来的请求带 src, 必须这张图真的在那个库里, 不接受模糊命中。
    if ($reqSrc -and -not (Get-BwPanelResolve $nm $reqSrc)) { throw '这张图不在当前图库里' }
    $favs = @()
    try { $favs = @($s.favorites | Where-Object { $_ }) } catch { $favs = @() }
    if ($do -eq 'fav') {
      if ($favs -notcontains $nm) { $favs += $nm }
      Log ('面板: 收藏 ' + $nm)
    } else {
      $favs = @($favs | Where-Object { $_ -ne $nm })
      Log ('面板: 取消收藏 ' + $nm)
    }
    $s.favorites = $favs
    # 刚改过 favorites -> 只能用 Save-BwState。KeepFav 以**磁盘上**的 favorites 为准,
    # 在这里用等于把用户刚点的收藏立刻抹掉(menu.ps1 里同样的注释, 2026-09-22 踩过)。
    Save-BwState $s
    $st = Get-BwPanelState
    $st['ok'] = $true
    return $st
  }

  # 2026-11-05 用户「收藏的图片，删除不了」: 图库里手动删除。
  # 移进回收站(可还原), 不永久删; 收藏 / 队列 / 看过名单 / 当前壁纸指针一起清。
  if ($do -eq 'del') {
    $nm = [string]$req.name
    $p = Get-BwPanelResolve $nm $reqSrc
    if (-not $p) { $st0 = Get-BwPanelState; $st0['ok'] = $false; $st0['msg'] = '这张图找不到了'; return $st0 }
    if (-not (Move-BwToRecycle $p)) { $st0 = Get-BwPanelState; $st0['ok'] = $false; $st0['msg'] = '移进回收站失败'; return $st0 }
    $s = Get-BwState
    if ($s) {
      $s.favorites = @(@(Get-BwFav $s) | Where-Object { [string]$_ -ne $nm })
      $s.queue = @(@($s.queue | Where-Object { $_ }) | Where-Object { [string]$_ -ne $nm })
      $dk = Get-BwNameKey $nm
      $s.history = @(@($s.history | Where-Object { $_ }) | Where-Object { [string]$_ -ne $dk })
      if ($s.last_wall -and ([string](Split-Path ([string]$s.last_wall) -Leaf) -eq $nm)) { $s.last_wall = '' }
      Save-BwState $s
    }
    Log ('面板: 删除图片(移进回收站) ' + $nm)
    $st = Get-BwPanelState
    $st['ok'] = $true
    return $st
  }

  if ($do -eq 'use') {
    $nm = [string]$req.name
    $p = Get-BwPanelResolve $nm $reqSrc
    if (-not $p) { throw '这张图找不到了（可能已被自动清理）' }
    # 2026-12-02 用户「切换模式逻辑混乱」：图库点图**只换壁纸，不改模式**。
    # 以前点一张聚焦图就把模式偷偷改到 focus，用户只是想要这张图，模式却变了。
    $switched = ''
    try {
      $idx2 = Get-BwPanelIndex
      $smap2 = $idx2['Src']
      $src2 = ''
      if ($smap2) { $src2 = [string]$smap2[[string]$p.ToLower()] }
      $c2 = Get-BwConfig
      # 2026-11-16 用户「聚焦的图片，面板还是显示自动切换，还是问题一堆」：
      # 图库点图设壁纸是**手动意愿**，一律清掉"程序自动换源"标记（模式本身不动）。
      try {
        if ($c2.PSObject.Properties['auto_switch'] -and $c2.auto_switch) {
          $c2 | Add-Member -NotePropertyName auto_switch -NotePropertyValue $null -Force
          Log ('面板: 你手动用了 ' + $src2 + ' 的图, 已取消"自动换源明天回原模式", 按你的意愿走')
        }
      } catch {}
      Save-BwConfig $c2
      Log ('面板: 图库选了 ' + $src2 + ' 的图设为壁纸, 轮换模式保持 ' + (Get-BwMode) + ' 不变')
    } catch { Log ('面板: 处理图库选图时出错(不影响设壁纸): ' + $_.Exception.Message) 'WARN' }
    $ok = Set-BwWall $p
    $s = Get-BwState
    $s.last_wall = $p
    $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    # 换了模式就把旧队列清空, 下一轮按新库重洗, 不把上一个模式的图混进来
    if ($switched) { $s.queue = @() }
    Add-BwHist $s $nm
    Save-BwStateKeepFav $s
    # 手动挑的这张才是新的节拍起点: 立刻重算 next_swap, 别让界面继续走上一张的剩余时间。
    if ($ok) { try { [void](Reset-BwNextSwap $null ('手动设为壁纸 ' + $nm)) } catch {} }
    Log ('面板: 手动设为壁纸 ' + $nm + ' (ok=' + $ok + ')')
    $st = Get-BwPanelState
    $st['ok'] = [bool]$ok
    if ($switched) { $st['modeSwitched'] = $switched }
    return $st
  }

  if ($do -eq 'update') {
    $changed = $false
    try { $changed = [bool](Invoke-BwScriptUpdate -Quiet -Force) } catch {}
    $st = Get-BwPanelState
    $st['ok'] = $true
    $st['updated'] = $changed
    return $st
  }

  if ($do -eq 'list') {
    $src = 'bing'
    try { if ($req.name) { $src = ([string]$req.name).ToLower() } } catch {}
    $c = Get-BwConfig
    $dir = [string]$c.bing_save_dir
    if ($src -eq 'spotlight') { $dir = [string]$c.spotlight_save_dir }
    $files = @()
    try {
      $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                 Where-Object { Test-BwImgFile $_.Name } | Sort-Object Name -Descending)
    } catch {}
    $skip = 0
    try { if ($req.value) { $skip = [int]([string]$req.value) } } catch { $skip = 0 }
    $out = @()
    $i = 0
    foreach ($f in $files) {
      if ($i -lt $skip) { $i++; continue }
      $out += [PSCustomObject]@{ name = $f.Name; path = $f.FullName }
      if ($out.Count -ge 60) { break }
      $i++
    }
    return [ordered]@{ ok = $true; src = $src; dir = $dir; total = $files.Count; skip = $skip; items = $out }
  }

  if ($do -eq 'job') {
    $name = 'refill'
    $arg = ''
    try { if ($req.name) { $name = ([string]$req.name).ToLower() } } catch {}
    try { if ($req.value) { $arg = [string]$req.value } } catch {}
    $okNames = @('refill','backfill','archive','resetpool','setbase','update','bingnow','normalnow')
    if ($okNames -notcontains $name) { throw ('不支持的任务: ' + $name) }
    if (($name -eq 'archive') -and ($arg -notmatch '^\d{4}-\d{2}$')) { throw '年月要写成 2024-08 这样' }
    if (($name -eq 'setbase') -and (-not $arg)) { throw '要指定一个目标目录' }
    $coreFile = Join-Path $global:BWRoot 'core.ps1'
    $psArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $coreFile),
                '-PanelJob',$name)
    if ($arg) { $psArgs += @('-PanelJobArg', ('"{0}"' -f $arg)) }
    $p = Start-Process 'powershell.exe' -ArgumentList $psArgs -WindowStyle Hidden -PassThru
    Log ('面板: 已起后台任务 ' + $name + ' ' + $arg + ' (PID ' + $p.Id + ')')
    $st = Get-BwPanelState
    $st['ok'] = $true
    $st['job'] = $name
    return $st
  }

  if ($do -eq 'localscan') {
    # 2026-10-24: 本地文件夹图源——重新扫一遍目录, 把新丢进去的图排进队列
    $n = 0
    try { $n = Add-BwLocalToQueue } catch { $n = 0 }
    $st = Get-BwPanelState
    $st['ok'] = $true
    $st['added'] = $n
    return $st
  }

  if ($do -eq 'quit') {
    # 2026-11-06 用户「点退出控制台没反应 / 要整个程序退出后台运行」:
    # 原来这里只回一句 ok, HTTP 循环接着只把面板网页服务关掉, --daemon 后台仍在按节拍换图,
    # 用户看到的就是「点了没反应」。现在写 daemon.stop: launcher.py 的 mode_daemon
    # 每轮开头都查它(分片睡眠也按 1 秒盯着), 最迟 1 秒收工; 面板服务由 HTTP 循环关闭,
    # 两边一起退 = 整个程序退出后台。daemon 下次启动会自己清掉这个标记。
    $sf = Join-Path $global:BWRoot 'daemon.stop'
    try {
      [System.IO.File]::WriteAllText($sf, 'stop', (New-Object System.Text.UTF8Encoding($false)))
      Log '面板: 退出程序 -> 已通知后台守护进程收工'
    } catch {
      Log ('面板: 退出程序 -> 停止信号没写上: ' + $_.Exception.Message) 'WARN'
    }
    return [ordered]@{ ok = $true; exiting = $true; note = '面板和后台都已退出，可以直接关掉这个标签页' }
  }

  if ($do -eq 'autostart') {
    # 三件事: 开(建启动项+立刻拉后台) / 关(删启动项+让后台收工) / 已开着但后台没跑就只拉后台
    $want = 'on'
    try { if ($req.value) { $want = ([string]$req.value).Trim().ToLower() } } catch {}
    $cur = $false
    try { $cur = [bool](Test-BwAutoStart) } catch {}
    $daemon = $false
    try { $daemon = [bool](Test-BwDaemonRunning) } catch {}
    $ok = $true
    $note = ''
    if ($want -eq 'off') {
      if ($cur) { try { [void](Disable-BwAutoStart) } catch { $ok = $false } }
      $note = '已关闭开机自动换'
    } else {
      if (-not $cur) {
        try { $ok = [bool](Enable-BwAutoStart) } catch { $ok = $false }
        if ($ok) { $note = '已开启，下次登录起会自动换' } else { $note = '没开成：找不到主程序（launcher.txt），请直接双击 exe 再试' }
      } elseif (-not $daemon) {
        try { $ok = [bool](Start-BwDaemonNow (Get-BwLauncherPath)) } catch { $ok = $false }
        $note = '启动项本来就是开的，已把后台现在拉起来'
      } else {
        $note = '本来就是开着的'
      }
    }
    Log ('面板: 开机自动换 -> ' + $want + ' (ok=' + $ok + '; ' + $note + ')')
    $st = Get-BwPanelState
    $st['ok'] = [bool]$ok
    $st['note'] = $note
    return $st
  }

  if ($do -eq 'openDir') {
    $c = Get-BwConfig
    $which = 'base'
    try { if ($req.name) { $which = [string]$req.name } } catch {}
    $p = [string]$c.bing_save_dir
    if ($which -eq 'spotlight') { $p = [string]$c.spotlight_save_dir }
    elseif ($which -eq 'local') { $p = Get-BwLocalDir $c }
    elseif ($which -eq 'data') { $p = [string]$global:BWRoot }
    elseif ($which -eq 'base') { try { $p = [string](Split-Path ([string]$c.bing_save_dir) -Parent) } catch { $p = '' } }
    elseif ($which -eq 'commons' -or $which -eq 'picsum') {
      # 图库筛到「万象 / 随拍」时, 打开的是那一个源自己的库, 不是必应库。
      # 目录可能还没建(刚切模式、一张图都没下过), 顺手建出来, 免得退回到必应。
      $p = Get-BwSrcDir $c $which
      if ($p -and -not (Test-Path -LiteralPath $p)) { [void](New-BwDir $p) }
    }
    # 2026-10-24 用户要求：本地源没启用时不要拦着，直接退回到程序默认的壁纸库根目录
    if (-not $p -or -not (Test-Path -LiteralPath $p)) {
      $fallback = ''
      try { $fallback = [string](Split-Path ([string]$c.bing_save_dir) -Parent) } catch {}
      if (-not $fallback -or -not (Test-Path -LiteralPath $fallback)) { $fallback = [string]$global:BWRoot }
      if ($fallback -and (Test-Path -LiteralPath $fallback)) {
        Log ('面板: openDir name=' + $which + ' 没有自己的目录，退回到默认库 -> ' + $fallback)
        $p = $fallback
      } else {
        Log ('面板: openDir 连默认库都找不到 name=' + $which) 'WARN'
        return [ordered]@{ ok = $false; error = '找不到可打开的目录（默认库也不存在）'; path = $p }
      }
    }
    # 2026-10-23: 打开后把窗口提到最前 —— 不然它总在浏览器后面出来, 看着像没反应
    [void](Open-BwFolderFront $p)
    return [ordered]@{ ok = $true; path = $p }
  }

  throw ('未知操作: ' + $do)
}

# 立刻把壁纸换成"今天这一张"必应图（只给必应模式用）。
# 为什么要单独一个函数: 原来的"每天第一次 -> 必应当日图"只在后台轮换跑到时才执行,
# 用户刚把必应模式打开的那一下不会动 —— 看起来像"点了没反应"。
# 这里刻意不走 Invoke-BwCycle: 那个会顺手补漏、抓聚焦, 而必应模式只要一张当天的图。
function Invoke-BwPanelBingNow {
  $c = Get-BwConfig
  $s = Get-BwState
  $meta = $null
  for ($i = 1; $i -le 3; $i++) {
    $meta = Get-BwMeta 0
    if ($meta) { break }
    Start-Sleep -Seconds 5
  }
  if (-not $meta) {
    Log '面板: 切必应当日图失败(取不到元数据), 后台下一轮会再试'
    return $false
  }
  $bday = Get-BwDisplayDate $meta
  $name = Get-BwName $meta
  $path = Get-BwTargetPath $bday $name
  $dir = Split-Path $path -Parent
  [void](New-BwDir $dir)
  if (-not (Test-Path -LiteralPath $path)) {
    $m = @{ date = $bday; title = $meta.title
            copyright = ($meta.copyright -replace '\s*[(（]©.*$', '')
            source_type = '必应'; source_url = ('https://cn.bing.com' + $meta.urlbase)
            source_link = 'https://www.bing.com' }
    if (-not (Save-BwFile (Get-BwCandidates $meta ($c.resolution_mode)) $path $m -OfficialDaily)) { $path = $null }
  }
  if (-not $path) {
    Log '面板: 必应当日图下载失败, 后台下一轮会再试'
    return $false
  }
  $ok = Set-BwWall $path
  $s.last_wall = $path
  $s.last_bing_date = (Get-Date).ToString('yyyy-MM-dd')
  $s.last_swap = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
  Add-BwHist $s $name
  Save-BwStateKeepFav $s
  if ($ok) { try { [void](Reset-BwNextSwap $null '切到必应当日图') } catch {} }
  Log ('面板: 已切到必应当日图 ' + $name + ' (ok=' + $ok + ')')
  return [bool]$ok
}

# 关掉必应模式后立刻回到"默认模式": 按队列换一张普通壁纸。
# 不开这个的话, 关掉开关只是把配置改了, 桌面还停在今天那张必应图上,
# 要等下一个轮换周期(最多 30 分钟)才动 —— 用户会觉得"关了没反应"。
function Invoke-BwPanelNormalNow {
  $s = Get-BwState
  $m = Get-BwMode
  $nm = @{ focus='聚焦'; bing='必应'; commons='万象'; picsum='随拍'; wallhaven='精选' }[$m]
  if (-not $nm) { $nm = '聚焦' }
  $ok = Invoke-BwSwap $s (Get-Date) ('面板: 切到 ' + $nm + ' 模式, 当场换一张')
  Save-BwStateKeepFav $s
  if ($ok) { try { [void](Reset-BwNextSwap $null ('切到 ' + $nm + ' 模式当场换图')) } catch {} }
  if (-not $ok) {
    Log ('面板: ' + $nm + ' 模式当场没换成图(库可能是空的), 后台会补; 也可以点「补几张新图」')
  } else {
    Log ('面板: 已切到 ' + $nm + ' 模式, 并当场换了一张')
  }
  return [bool]$ok
}

# ---- 后台任务 ----
# 补货 / 补漏 / 整月补齐 / 重置源池 / 迁移库 都可能跑几分钟到几十分钟, 绝不能占住
# 本地服务的请求线程(占住了面板就"转圈"), 所以一律起独立进程跑, 进度看 wallpaper.log。
function Invoke-BwPanelRefill {
  $null = Ensure-BwDirs
  $c = Get-BwConfig
  $s = Get-BwState
  $want = 6
  try { $want = [int]$c.spotlight_per_cycle } catch { $want = 6 }
  if ($want -gt 50) { $want = 50 }
  $curMode = Get-BwMode
  if ($curMode -eq 'bing') {
    Log '面板任务: 必应模式只补齐错过的日期, 不抓聚焦或其它图源'
    [void](Invoke-BwBackfill (Get-BwState))
    Log '面板任务: 必应补漏结束'
    return
  }
  $mk = Get-BwModeSrcKey
  if ($mk) {
    # 2026-11-05 修: 原来这个函数无条件抓聚焦, 在万象/随拍模式下点「补新图」时
    # 一张本源的图都不下, 反而把聚焦图插进独立队列(实测日志 22:28~22:31),
    # 用户干等还破坏了「各自独立循环」。独立模式只补自己那一个源。
    Log ('面板任务: 开始补货(' + $mk + ' 独立模式), 本轮最多 ' + $want + ' 张')
    $dir = Get-BwSrcDir $c $mk
    $before = @{}
    foreach ($f in @(Get-BwSrcFiles $dir)) { $before[[string]$f.Name] = $true }
    [void](Invoke-BwSrcFetch -key $mk -count $want -Quiet -Force)
    $names = @()
    foreach ($f in @(Get-BwSrcFiles $dir)) {
      if (-not $before.ContainsKey([string]$f.Name)) { $names += [string]$f.Name }
    }
    if ($names.Count -gt 0) { [void](Add-BwNewToQueue $s $names); Save-BwStateKeepFav $s }
    Log ('面板任务: 补货结束(' + $mk + '), 新下载 ' + $names.Count + ' 张')
    return
  }
  Log ('面板任务: 开始补货, 本轮最多 ' + $want + ' 张')
  $new = @(Invoke-SpotlightFetch -count $want -Quiet -Counter)
  if ($new.Count -gt 0) {
    # 队列里存文件名; 存完整路径会让取图时拼成 "库\F:\库\xxx.jpg", 张张找不到。
    # 2026-10-23: 以前接在**队尾**(等于今天看不到), 改成插到队列前 1/3。
    $names = @($new | ForEach-Object { Split-Path $_ -Leaf })
    [void](Add-BwNewToQueue $s $names)
    Save-BwStateKeepFav $s
  }
  Log ('面板任务: 补货结束, 新下载 ' + $new.Count + ' 张')
}

function Invoke-BwPanelSetBase([string]$target) {
  if (-not $target) { Log '面板任务: 没给目标目录, 放弃'; return }
  $target = $target.Trim().TrimEnd('\')
  if (-not (Test-BwWritable $target)) { Log ('面板任务: 目标写不进去 -> ' + $target); return }
  $c = Get-BwConfig
  $oldBase = ''
  try { $oldBase = [string](Split-Path ([string]$c.bing_save_dir) -Parent) } catch {}
  if ($oldBase -and ($oldBase.TrimEnd('\').ToUpper() -ne $target.ToUpper())) {
    Log ('面板任务: 开始迁移库 ' + $oldBase + ' -> ' + $target)
    $n = Move-BwLibraryFiles $oldBase $target
    Log ('面板任务: 已搬 ' + $n + ' 张图')
  }
  $c.bing_save_dir = Join-Path $target '必应'
  $c.spotlight_save_dir = Join-Path $target '聚焦'
  Save-BwConfig $c
  [void](Ensure-BwDirs)
  Log ('面板任务: 保存位置已改成 ' + $target)
}

# 到点准时换图（守护进程调用）：纯本地、零网络、不删图，退出码 0 = 换成功。
if ($Quick) {
  $script:BwSwapT0 = Get-Date
  # 2026-12-03：这一轮走「总预算」—— 选图/合成/动画加起来超过 25 秒，就不再放动画、直奔设桌面。
  $script:BwQuickBudget = $true
  # 2026-12-22：硬预算。守护等 75 秒（launcher QUICK_TIMEOUT_S），本地兜底那趟只等 45 秒
  # （LOCAL_ONLY_TIMEOUT_S）；这里给 40 / 25 秒，留足设桌面 + 写状态的时间，
  # 绝不让调用方等到超时（超时 = 报「准时换图异常」+ 桌面没换）。
  $script:BwQuickDeadline = (Get-Date).AddSeconds(40)
  if ($env:BW_LOCAL_ONLY -eq '1') { $script:BwQuickDeadline = (Get-Date).AddSeconds(25) }
  # 2026-12-25：交接旧卡死进程这一步以前排在预算之外，它自己要拉全表 Win32_Process（慢机器上
  # 数秒到十几秒），那几秒既不算预算也不留日志 —— 现在挪到预算之后，好让它一起被算进去。
  Stop-BwStaleQuickSwap
  # 整轮最多给 3 张候选做「整图解码」量比例，别再把两百张全解一遍（见 Test-BwImageOkFast 上方注释）。
  $script:BwQuickDecodes = 0
  $rcQ = 1
  if (Wait-BwSwapMutex 2500) {
    try { if (Invoke-BwOnTimeSwap) { $rcQ = 0 } } catch { $rcQ = 1 } finally { Release-BwSwapMutex }
  } else {
    Log ('快速换图: 已有一轮在换（' + [string]((Get-Date) - $script:BwSwapT0).TotalSeconds + ' 秒内没抢到闸），这次不排队，直接交给调用方')
    $rcQ = 0
  }
  # 2026-12-26：每天给云端发一条「脚本版本心跳」，否则脚本热更到没到根本看不见。
  # 只在换图已经做完、且整轮还有余量时发（最坏 +8 秒 HTTP 超时），网络卡就跳过，半小时后再来。
  try {
    $elQ0 = ((Get-Date) - $script:BwSwapT0).TotalSeconds
    if ($elQ0 -lt 20) { Send-BwScriptHeartbeat }
    else { Log ('脚本心跳: 这轮已用 ' + [int]$elQ0 + ' 秒，跳过（下个节拍再发）') }
  } catch {}
  exit $rcQ
}


if ($PanelJob) {
  $jm = ([string]$PanelJob).Trim().ToLower()
  Log ('面板任务开始: ' + $jm + ' ' + [string]$PanelJobArg)
  try {
    if ($jm -eq 'refill') { Invoke-BwPanelRefill }
    elseif ($jm -eq 'backfill') { Invoke-BwBackfill (Get-BwState) }
    elseif ($jm -eq 'archive') { Invoke-BwArchiveBatch ([string]$PanelJobArg) }
    elseif ($jm -eq 'resetpool') { $r = Reset-BwSourceRecords; Log ('面板任务: ' + [string]$r) }
    elseif ($jm -eq 'setbase') { Invoke-BwPanelSetBase ([string]$PanelJobArg) }
    elseif ($jm -eq 'update') { [void](Invoke-BwScriptUpdate -Quiet -Force) }
    elseif ($jm -eq 'bingnow') { [void](Invoke-BwPanelBingNow) }
    elseif ($jm -eq 'normalnow') { [void](Invoke-BwPanelNormalNow) }
    else { Log ('面板任务: 不认识的任务 ' + $jm) 'WARN' }
    Log ('面板任务完成: ' + $jm)
  } catch {
    Log ('面板任务失败: ' + $jm + ' :: ' + $_.Exception.Message) 'ERROR'
  }
  exit 0
}

# 入口: -PanelExport 释放面板文件; -PanelReq 处理一次接口请求。
if ($PanelExport) {
  $ok = Write-BwPanelHtml $PanelExport
  exit ([int](-not $ok))
}
if ($PanelReq) {
  $res = $null
  try {
    $req = $null
    if (Test-Path -LiteralPath $PanelReq) {
      $raw = [System.IO.File]::ReadAllText($PanelReq, [System.Text.Encoding]::UTF8)
      if ($raw) { $req = $raw | ConvertFrom-Json }
    }
    if (-not $req) { throw '请求文件是空的' }
    $res = Invoke-BwPanelAction $req
  } catch {
    $res = [ordered]@{ ok = $false; error = $_.Exception.Message }
  }
  if ($PanelOut) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    try {
      $json = ConvertTo-BwPanelJson $res
      [System.IO.File]::WriteAllText($PanelOut, $json, $enc)
    } catch {
      $err = (@{ ok = $false; error = ('写结果失败: ' + $_.Exception.Message) } | ConvertTo-Json)
      try { [System.IO.File]::WriteAllText($PanelOut, $err, $enc) } catch {}
    }
  }
  exit 0
}

# 注意: -Update 与 -Cycle 走同一套逻辑。
# 老版本的开机自启动作是 -Update; 让 -Update 也进新节奏, 老用户不用重装就能零提权生效。
if ($Cycle -or $Update) { Invoke-BwCycle }
