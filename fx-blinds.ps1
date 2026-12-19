param(
    [string]$Old = '',
    [string]$New = '',
    [int]$BandMs = 640,
    [int]$StaggerMs = 22,
    [int]$Bands = 12,
    [int]$GuardSec = 8
)
# 2026-12-19 方案A：整屏百叶窗动画独立进程。
# 由 core.ps1 的 -Quick 通道 Start-Process 拉起、不等待：主流程只负责设壁纸，
# 这个进程只负责播观感。它自己拉起一个 GuardSec 秒的看门狗按 PID 自杀，
# 万一 WPF 帧循环卡住（PushFrame 在隐藏窗口里偶发永不返回，见 rules/05 §4.12），
# 最多留几秒覆盖窗，不会挡桌面、也不会让换图超时。
$ErrorActionPreference = 'Stop'
$myPid = $PID
try {
    Start-Process powershell.exe -WindowStyle Hidden -ErrorAction SilentlyContinue -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command',
        ("Start-Sleep -Seconds $GuardSec; Stop-Process -Id $myPid -Force -ErrorAction SilentlyContinue")
    ) | Out-Null
} catch {}

if (-not $Old -or -not $New) { exit 0 }
if ($Old -eq $New) { exit 0 }
if (-not (Test-Path -LiteralPath $Old)) { exit 0 }

try {
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName WindowsBase
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -Namespace FxB -Name Win -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true)]
public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hAfter, int x, int y, int cx, int cy, uint flags);
'@

    $scr = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $W = [double]$scr.Width
    $H = [double]$scr.Height
    if ($W -lt 320 -or $H -lt 240) { exit 0 }

    $decW = [int][Math]::Ceiling($W)
    if ($decW -lt 1920) { $decW = 1920 }
    if ($decW -gt 3840) { $decW = 3840 }

    $bmp = New-Object Windows.Media.Imaging.BitmapImage
    $bmp.BeginInit()
    $bmp.CacheOption = [Windows.Media.Imaging.BitmapCacheOption]::OnLoad
    $bmp.DecodePixelWidth = $decW
    $bmp.UriSource = New-Object System.Uri($Old, [System.UriKind]::Absolute)
    $bmp.EndInit()
    $bmp.Freeze()

    $bandH = $H / $Bands
    $totalMs = $BandMs + ($StaggerMs * ($Bands - 1))

    $win = New-Object Windows.Window
    $win.WindowStyle = [Windows.WindowStyle]::None
    $win.ResizeMode = [Windows.ResizeMode]::NoResize
    $win.ShowInTaskbar = $false
    $win.Topmost = $false
    $win.ShowActivated = $false
    $win.Left = 0
    $win.Top = 0
    $win.Width = $W
    $win.Height = $H
    $canvas = New-Object Windows.Controls.Canvas
    $canvas.Background = [Windows.Media.Brushes]::Black
    $win.Content = $canvas

    $ease = New-Object Windows.Media.Animation.QuarticEase
    $ease.EasingMode = [Windows.Media.Animation.EasingMode]::EaseInOut
    $dur = New-Object Windows.Duration([TimeSpan]::FromMilliseconds($BandMs))

    for ($i = 0; $i -lt $Bands; $i++) {
        $rect = New-Object Windows.Shapes.Rectangle
        $rect.Width = $W
        $rect.Height = $bandH
        $brush = New-Object Windows.Media.ImageBrush
        $brush.ImageSource = $bmp
        $brush.Stretch = [Windows.Media.Stretch]::Fill
        $brush.ViewboxUnits = [Windows.Media.BrushMappingMode]::RelativeToBoundingBox
        $brush.Viewbox = New-Object Windows.Rect([double]0, [double]($i / [double]$Bands), [double]1, [double](1 / [double]$Bands))
        $rect.Fill = $brush
        [Windows.Controls.Canvas]::SetLeft($rect, [double]0)
        [Windows.Controls.Canvas]::SetTop($rect, [double]($i * $bandH))
        $st = New-Object Windows.Media.ScaleTransform(1.0, 0.0)
        $rect.RenderTransform = $st
        [void]$canvas.Children.Add($rect)
        $anim = New-Object Windows.Media.Animation.DoubleAnimation(0.0, 1.0, $dur)
        $anim.BeginTime = [TimeSpan]::FromMilliseconds([int]($i * $StaggerMs))
        $anim.EasingFunction = $ease
        $anim.FillBehavior = [Windows.Media.Animation.FillBehavior]::HoldEnd
        $st.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $anim)
    }

    $win.Show()
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($win)).Handle
        # HWND_BOTTOM=1, SWP_NOSIZE|SWP_NOMOVE|SWP_NOACTIVATE=0x0013：只盖桌面，不压任务栏和普通窗口
        [void][FxB.Win]::SetWindowPos($hwnd, [IntPtr]1, 0, 0, 0, 0, 0x0013)
    } catch {}

    $frame = New-Object Windows.Threading.DispatcherFrame
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds($totalMs + 120)
    $timer.Add_Tick({ $frame.Continue = $false })
    $timer.Start()
    [Windows.Threading.Dispatcher]::PushFrame($frame)
    $timer.Stop()

    $win.Hide()
    $win.Close()
} catch {
    try { if ($win) { $win.Hide(); $win.Close() } } catch {}
}
exit 0
