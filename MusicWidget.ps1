# Muse 桌面音乐小组件 v2.3.2（汽水收藏快捷键）
# 读取 Windows 系统媒体会话 (SMTC)，显示 Apple Music / Spotify / 浏览器等正在播放的内容。
# 零依赖：只用 Windows 自带的 PowerShell + WPF + WinRT。
# 封面优先取 SMTC 缩略图；取不到时按歌名+艺人从 Apple iTunes 目录补图并缓存。
# 参考思路：GitHub 上 WindowsMediaController 等项目使用的同一套 SMTC 接口
# (GlobalSystemMediaTransportControlsSessionManager)，本脚本未复制第三方代码。

$ErrorActionPreference = 'Continue'

# ---------- 单实例 ----------
$script:mutex = New-Object System.Threading.Mutex($false, 'MuseMusicWidget')
if (-not $script:mutex.WaitOne(0, $false)) {
    Add-Type -AssemblyName PresentationFramework
    [System.Windows.MessageBox]::Show('音乐小组件已经在运行了，在桌面角落找找看。', 'Muse 音乐小组件') | Out-Null
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
Add-Type -AssemblyName System.Runtime.WindowsRuntime
Add-Type -AssemblyName System.Drawing

# DWM 亚克力毛玻璃（Windows 11 系统级背景模糊，液态玻璃的底）
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class DwmGlass {
    [StructLayout(LayoutKind.Sequential)]
    public struct Margins { public int Left, Right, Top, Bottom; }
    [DllImport("dwmapi.dll")]
    public static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref Margins margins);
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
    [DllImport("gdi32.dll")]
    public static extern IntPtr CreateRoundRectRgn(int left, int top, int right, int bottom, int width, int height);
    [DllImport("user32.dll")]
    public static extern int SetWindowRgn(IntPtr hwnd, IntPtr region, bool redraw);
    public static void RoundCorners(IntPtr hwnd, int width, int height, int radius) {
        try {
            IntPtr region = CreateRoundRectRgn(0, 0, width + 1, height + 1, radius * 2, radius * 2);
            SetWindowRgn(hwnd, region, true);
        } catch { }
    }
    public static bool Apply(IntPtr hwnd) {
        try {
            var margins = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
            DwmExtendFrameIntoClientArea(hwnd, ref margins);
            int backdrop = 3; // DWMSBT_TRANSIENTWINDOW = Acrylic
            int result = DwmSetWindowAttribute(hwnd, 38, ref backdrop, sizeof(int));
            int dark = 1;
            DwmSetWindowAttribute(hwnd, 20, ref dark, sizeof(int));
            int round = 2; // DWMWCP_ROUND
            DwmSetWindowAttribute(hwnd, 33, ref round, sizeof(int));
            return result == 0;
        } catch { return false; }
    }
}
"@

# ---------- 设置 ----------
$script:appDir = Join-Path $env:APPDATA 'MuseMusicWidget'
New-Item -ItemType Directory -Force -Path $script:appDir | Out-Null
$script:cacheDir = Join-Path $script:appDir 'artwork-cache'
New-Item -ItemType Directory -Force -Path $script:cacheDir | Out-Null
$script:logPath = Join-Path $script:appDir 'widget.log'
function Write-Log([string]$message) {
    try {
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message
        Add-Content -Path $script:logPath -Value $line -Encoding UTF8
    } catch { }
}
Write-Log 'widget starting (v2.3.2)'
$script:settingsPath = Join-Path $script:appDir 'settings.json'
$script:settings = [ordered]@{ corner = 'BottomRight'; opacity = 0.82; topmost = $true; left = $null; top = $null; mode = 'Card' }
if (Test-Path $script:settingsPath) {
    try {
        $loaded = Get-Content $script:settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @($script:settings.Keys)) {
            if ($null -ne $loaded.$k) { $script:settings[$k] = $loaded.$k }
        }
    } catch { }
}
if ([double]$script:settings.opacity -gt 0.9) { $script:settings.opacity = 0.82 }
function Save-Settings {
    try { $script:settings | ConvertTo-Json | Set-Content $script:settingsPath -Encoding UTF8 } catch { }
}

# ---------- WinRT SMTC ----------
[Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime] | Out-Null
[Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType = WindowsRuntime] | Out-Null
[Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime] | Out-Null
[Windows.Storage.Streams.DataReader, Windows.Storage.Streams, ContentType = WindowsRuntime] | Out-Null

$script:asTaskGeneric = [System.WindowsRuntimeSystemExtensions].GetMethods() |
    Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
                   $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' } |
    Select-Object -First 1

function Await-WinRT($operation, [type]$resultType) {
    $task = $script:asTaskGeneric.MakeGenericMethod($resultType).Invoke($null, @($operation))
    $task.Wait(-1) | Out-Null
    return $task.Result
}

$script:manager = $null
$script:session = $null
$script:trackKey = ''
$script:isPlaying = $false
$script:artworkReady = $false
$script:artworkAttempts = 0
$script:durationSec = 0
$script:startSec = 0
$script:fallbackDurationSec = 0
$script:positionEstimate = 0
$script:timelineLogged = $false
$script:seeking = $false
$script:basePositionSec = 0
$script:basePositionAt = [DateTime]::Now
$script:prevIsPlaying = $false
$script:forceResync = $true
$script:currentAppId = ''
$script:artworkJobs = @()
$script:artworkFailed = $false
$script:artworkCacheKey = ''
$script:anchorPos = 0
$script:anchorAt = [DateTime]::Now
$script:lastRawPos = -999
$script:lastPosLogAt = [DateTime]::MinValue
$script:uiaPattern = $null
$script:favTracks = @{}

function Get-Session {
    if ($null -eq $script:manager) {
        $script:manager = Await-WinRT `
            ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]::RequestAsync()) `
            ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])
    }
    # 给所有会话打分选最优：正在播放的音乐软件优先，
    # 浏览器那种「一个网站正在播放媒体 / 未知艺人」占位会话垫底
    $best = $null
    $bestScore = -1
    foreach ($s in $script:manager.GetSessions()) {
        try {
            $score = 0
            $status = [string]$s.GetPlaybackInfo().PlaybackStatus
            if ($status -eq 'Playing') { $score += 100 }
            elseif ($status -eq 'Paused') { $score += 30 }
            $appId = [string]$s.SourceAppUserModelId
            if ($appId -match 'AppleMusic|SodaMusic|Spotify|汽水|QQMusic|CloudMusic|KuGou') {
                $score += 50
            }
            $p = Await-WinRT ($s.TryGetMediaPropertiesAsync()) `
                ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
            $t = [string]$p.Title
            $a = [string]$p.Artist
            if ($t -and $t -notmatch '一个网站正在播放媒体|未知|Untitled|正在播放媒体') { $score += 40 }
            if ($a -and $a -ne '未知艺人') { $score += 20 }
            # 粘性：当前歌曲所在软件还在放就不轻易切走，避免来回跳
            if ($appId -eq $script:currentAppId -and $status -eq 'Playing') { $score += 15 }
            if ($score -gt $bestScore) { $bestScore = $score; $best = $s }
        } catch { }
    }
    if ($null -ne $best) { return $best }
    return $script:manager.GetCurrentSession()
}

# ---------- 界面 ----------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="400" Height="164" WindowStyle="None" AllowsTransparency="True"
        Background="Transparent" Topmost="True" ShowInTaskbar="False"
        ResizeMode="NoResize" Title="Muse 音乐小组件">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="36"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" CornerRadius="18" Background="#2EFFFFFF"
                    BorderBrush="#59FFFFFF" BorderThickness="1">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#47FFFFFF"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#59FFFFFF"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="Root" CornerRadius="34" BorderBrush="#14FFFFFF" BorderThickness="1"
          Background="Transparent">
    <Grid>
      <Border x:Name="BgLayer" CornerRadius="34">
        <Border.Background>
          <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#26FFFFFF" Offset="0"/>
            <GradientStop Color="#0DFFFFFF" Offset="0.35"/>
            <GradientStop Color="#33141424" Offset="1"/>
          </LinearGradientBrush>
        </Border.Background>
      </Border>
      <Image x:Name="BgArt" Stretch="UniformToFill" Opacity="0.30"/>
      <Rectangle x:Name="OverlayRect">
        <Rectangle.Fill>
          <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
            <GradientStop Color="#66101018" Offset="0"/>
            <GradientStop Color="#33101018" Offset="0.6"/>
            <GradientStop Color="#08FFFFFF" Offset="1"/>
          </LinearGradientBrush>
        </Rectangle.Fill>
      </Rectangle>
      <!-- 液态玻璃：顶部镜面高光 -->
      <Rectangle Height="40" VerticalAlignment="Top" IsHitTestVisible="False">
        <Rectangle.Fill>
          <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
            <GradientStop Color="#12FFFFFF" Offset="0"/>
            <GradientStop Color="#00FFFFFF" Offset="1"/>
          </LinearGradientBrush>
        </Rectangle.Fill>
      </Rectangle>
      <!-- 液态玻璃：跟随鼠标的光泽 -->
      <Canvas x:Name="SheenCanvas" IsHitTestVisible="False">
        <Ellipse x:Name="Sheen" Width="230" Height="230" Opacity="0">
          <Ellipse.Fill>
            <RadialGradientBrush>
              <GradientStop Color="#26FFFFFF" Offset="0"/>
              <GradientStop Color="#00FFFFFF" Offset="1"/>
            </RadialGradientBrush>
          </Ellipse.Fill>
        </Ellipse>
      </Canvas>

      <Grid x:Name="CardGrid" Margin="14">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="14"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <Border x:Name="ArtBorder" Grid.Column="0" Width="120" Height="120"
                CornerRadius="26" Background="#33FFFFFF"
                BorderBrush="#40FFFFFF" BorderThickness="1" VerticalAlignment="Center">
          <TextBlock x:Name="ArtPlaceholder" Text="&#x266A;" FontSize="40"
                     Foreground="#B3FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>

        <StackPanel Grid.Column="2" VerticalAlignment="Center">
          <TextBlock x:Name="TitleText" Text="未在播放" FontSize="18" FontWeight="Bold" LineHeight="24" Padding="0,1,0,1"
                     Foreground="White" TextTrimming="CharacterEllipsis"
                     FontFamily="Segoe UI Variable Text, Microsoft YaHei UI"/>
          <TextBlock x:Name="ArtistText" Text="在 Apple Music 里放首歌，这里会自动显示"
                     FontSize="13" FontWeight="SemiBold" Foreground="White" Margin="0,1,0,0" LineHeight="18" Padding="0,1,0,1"
                     TextTrimming="CharacterEllipsis"
                     FontFamily="Segoe UI Variable Text, Microsoft YaHei UI"/>

          <Grid x:Name="ProgressGrid" Margin="0,6,0,0" Height="22"
                Background="Transparent" Cursor="Hand" ToolTip="点击或拖动调整进度">
            <Border Height="6" CornerRadius="3" Background="#40FFFFFF" VerticalAlignment="Center"/>
            <Border x:Name="ProgressFill" Height="6" CornerRadius="3" Width="0"
                    HorizontalAlignment="Left" VerticalAlignment="Center">
              <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                  <GradientStop Color="#FA2D48" Offset="0"/>
                  <GradientStop Color="#BF5AF2" Offset="1"/>
                </LinearGradientBrush>
              </Border.Background>
            </Border>
            <Ellipse x:Name="ProgressThumb" Width="15" Height="15" Fill="White"
                     Stroke="#59FFFFFF" StrokeThickness="1"
                     HorizontalAlignment="Left" VerticalAlignment="Center">
              <Ellipse.Effect>
                <DropShadowEffect BlurRadius="8" ShadowDepth="1" Opacity="0.5"/>
              </Ellipse.Effect>
            </Ellipse>
          </Grid>
          <Grid Margin="0,4,0,0">
            <TextBlock x:Name="PosText" Text="0:00" FontSize="11" FontWeight="SemiBold" Foreground="#F2FFFFFF"
                       HorizontalAlignment="Left"/>
            <TextBlock x:Name="DurText" Text="0:00" FontSize="11" FontWeight="SemiBold" Foreground="#F2FFFFFF"
                       HorizontalAlignment="Right"/>
          </Grid>

          <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" Margin="0,0,0,0">
            <Button x:Name="PrevBtn" ToolTip="上一首"/>
            <Button x:Name="PlayBtn" ToolTip="播放 / 暂停" FontSize="20" Width="48"/>
            <Button x:Name="NextBtn" ToolTip="下一首"/>
            <Button x:Name="FavBtn" ToolTip="收藏 / 喜爱" FontFamily="Segoe UI" FontSize="17"/>
          </StackPanel>
        </StackPanel>
      </Grid>

      <!-- 仿汽水音乐任务栏播放条：小封面 + 歌名/歌手 + 控制按钮 -->
      <Grid x:Name="BarGrid" Margin="12,8,12,14" Visibility="Collapsed">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="10"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <Border x:Name="BarArtBorder" Grid.Column="0" Width="42" Height="42"
                CornerRadius="12" Background="#33FFFFFF"
                BorderBrush="#40FFFFFF" BorderThickness="1" VerticalAlignment="Center">
          <TextBlock x:Name="BarArtPlaceholder" Text="&#x266A;" FontSize="18"
                     Foreground="#B3FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Border>
        <StackPanel Grid.Column="2" VerticalAlignment="Center">
          <TextBlock x:Name="BarTitle" Text="未在播放" FontSize="14" FontWeight="Bold" LineHeight="18"
                     Foreground="White" TextTrimming="CharacterEllipsis"
                     FontFamily="Segoe UI Variable Text, Microsoft YaHei UI"/>
          <TextBlock x:Name="BarArtist" Text="汽水音乐 / Apple Music"
                     FontSize="11" FontWeight="SemiBold" Foreground="#E6FFFFFF" LineHeight="15"
                     TextTrimming="CharacterEllipsis"
                     FontFamily="Segoe UI Variable Text, Microsoft YaHei UI"/>
        </StackPanel>
        <StackPanel Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BarPrevBtn" ToolTip="上一首" Width="34" Height="34" FontSize="13"/>
          <Button x:Name="BarPlayBtn" ToolTip="播放 / 暂停" Width="38" Height="38" FontSize="16"/>
          <Button x:Name="BarNextBtn" ToolTip="下一首" Width="34" Height="34" FontSize="13"/>
          <Button x:Name="BarFavBtn" ToolTip="收藏 / 喜爱" Width="34" Height="34" FontFamily="Segoe UI" FontSize="15"/>
        </StackPanel>
      </Grid>
      <!-- 播放条底部细进度线，可点击/拖动 -->
      <Grid x:Name="BarProgressGrid" Height="12" Margin="20,0,20,3"
            VerticalAlignment="Bottom" Background="Transparent" Cursor="Hand"
            Visibility="Collapsed" ToolTip="点击或拖动调整进度">
        <Border Height="3" CornerRadius="1.5" Background="#40FFFFFF" VerticalAlignment="Center"/>
        <Border x:Name="BarProgressFill" Height="3" CornerRadius="1.5" Width="0"
                HorizontalAlignment="Left" VerticalAlignment="Center">
          <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
              <GradientStop Color="#FA2D48" Offset="0"/>
              <GradientStop Color="#BF5AF2" Offset="1"/>
            </LinearGradientBrush>
          </Border.Background>
        </Border>
      </Grid>
    </Grid>
  </Border>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$script:window = [Windows.Markup.XamlReader]::Load($reader)
$ui = @{}
foreach ($name in 'Root','BgLayer','BgArt','OverlayRect','SheenCanvas','Sheen','ArtBorder','ArtPlaceholder','TitleText','ArtistText',
                  'ProgressGrid','ProgressFill','ProgressThumb','PosText','DurText','PrevBtn','PlayBtn','NextBtn',
                  'CardGrid','BarGrid','BarArtBorder','BarArtPlaceholder','BarTitle','BarArtist',
                  'BarPrevBtn','BarPlayBtn','BarNextBtn','FavBtn','BarFavBtn','BarProgressGrid','BarProgressFill') {
    $ui[$name] = $script:window.FindName($name)
}
$ui.PrevBtn.Content = [char]0xE892
$ui.PlayBtn.Content = [char]0xE768
$ui.NextBtn.Content = [char]0xE893
$ui.BarPrevBtn.Content = [char]0xE892
$ui.BarPlayBtn.Content = [char]0xE768
$ui.BarNextBtn.Content = [char]0xE893
$ui.FavBtn.Content = [char]0x2661
$ui.BarFavBtn.Content = [char]0x2661

# 圆角裁剪 + DWM 亚克力液态玻璃底 + 鼠标光泽
$script:window.Add_Loaded({
    $rect = New-Object System.Windows.Media.RectangleGeometry(
        (New-Object System.Windows.Rect(0, 0, $script:window.ActualWidth, $script:window.ActualHeight)), 34, 34)
    $ui.Root.Clip = $rect
    Write-Log 'transparent rounded window (no DWM backdrop)'
})
$ui.Root.Add_MouseMove({
    param($sender, $e)
    $pos = $e.GetPosition($ui.Root)
    [System.Windows.Controls.Canvas]::SetLeft($ui.Sheen, $pos.X - 115)
    [System.Windows.Controls.Canvas]::SetTop($ui.Sheen, $pos.Y - 115)
    $ui.Sheen.Opacity = 0.16
})
$ui.Root.Add_MouseLeave({ $ui.Sheen.Opacity = 0 })

function Set-Position {
    $area = [System.Windows.SystemParameters]::WorkArea
    $m = 22
    if ($script:settings.corner -eq 'Custom' -and $null -ne $script:settings.left) {
        $script:window.Left = [double]$script:settings.left
        $script:window.Top  = [double]$script:settings.top
        return
    }
    switch ($script:settings.corner) {
        'BottomLeft' { $script:window.Left = $area.Left + $m
                       $script:window.Top  = $area.Bottom - $script:window.Height - $m }
        'TopRight'   { $script:window.Left = $area.Right - $script:window.Width - $m
                       $script:window.Top  = $area.Top + $m }
        'TopLeft'    { $script:window.Left = $area.Left + $m
                       $script:window.Top  = $area.Top + $m }
        default      { $script:window.Left = $area.Right - $script:window.Width - $m
                       $script:window.Top  = $area.Bottom - $script:window.Height - $m }
    }
}

# ---------- 更新播放状态 ----------
function Format-Time([double]$seconds) {
    if ($seconds -lt 0) { $seconds = 0 }
    $t = [TimeSpan]::FromSeconds($seconds)
    if ($t.TotalHours -ge 1) { return ('{0}:{1:d2}:{2:d2}' -f [int]$t.TotalHours, $t.Minutes, $t.Seconds) }
    return ('{0}:{1:d2}' -f $t.Minutes, $t.Seconds)
}

function Get-CachePath([string]$key) {
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hash = [BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($key))).Replace('-','').ToLower()
    return Join-Path $script:cacheDir "$hash.jpg"
}


# 从封面提取主色，背景随专辑变色
function Get-DominantColor([byte[]]$bytes) {
    $stream = New-Object System.IO.MemoryStream(,$bytes)
    $image = [System.Drawing.Image]::FromStream($stream)
    $small = New-Object System.Drawing.Bitmap($image, 28, 28)
    $rSum = 0.0; $gSum = 0.0; $bSum = 0.0; $wSum = 0.0
    for ($x = 0; $x -lt 28; $x++) {
        for ($y = 0; $y -lt 28; $y++) {
            $p = $small.GetPixel($x, $y)
            $max = [Math]::Max($p.R, [Math]::Max($p.G, $p.B))
            $min = [Math]::Min($p.R, [Math]::Min($p.G, $p.B))
            $saturation = if ($max -eq 0) { 0 } else { ($max - $min) / $max }
            $brightness = $max / 255.0
            # 偏爱鲜艳且不过暗不过亮的像素
            $weight = 0.25 + $saturation * 2.2
            if ($brightness -lt 0.08 -or $brightness -gt 0.97) { $weight *= 0.25 }
            $rSum += $p.R * $weight; $gSum += $p.G * $weight; $bSum += $p.B * $weight
            $wSum += $weight
        }
    }
    $small.Dispose(); $image.Dispose(); $stream.Dispose()
    $r = $rSum / $wSum; $g = $gSum / $wSum; $b = $bSum / $wSum
    $avg = ($r + $g + $b) / 3
    $boost = 1.65
    $r = [Math]::Min(255.0, [Math]::Max(0.0, $avg + ($r - $avg) * $boost))
    $g = [Math]::Min(255.0, [Math]::Max(0.0, $avg + ($g - $avg) * $boost))
    $b = [Math]::Min(255.0, [Math]::Max(0.0, $avg + ($b - $avg) * $boost))
    return [System.Windows.Media.Color]::FromRgb([byte]$r, [byte]$g, [byte]$b)
}

function Scale-Color($color, [double]$factor, [byte]$alpha) {
    return [System.Windows.Media.Color]::FromArgb($alpha,
        [byte][Math]::Min(255, $color.R * $factor),
        [byte][Math]::Min(255, $color.G * $factor),
        [byte][Math]::Min(255, $color.B * $factor))
}

function Apply-ArtworkColor([byte[]]$bytes) {
    try {
        $color = Get-DominantColor $bytes
        $brush = New-Object System.Windows.Media.LinearGradientBrush
        $brush.StartPoint = New-Object System.Windows.Point(0, 0)
        $brush.EndPoint = New-Object System.Windows.Point(1, 1)
        $brush.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            (Scale-Color $color 0.95 0xF2), 0)))
        $brush.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            (Scale-Color $color 0.62 0xE6), 0.55)))
        $brush.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            (Scale-Color $color 0.34 0xD9), 1)))
        $ui.BgLayer.Background = $brush
        $overlay = New-Object System.Windows.Media.LinearGradientBrush
        $overlay.StartPoint = New-Object System.Windows.Point(0, 0)
        $overlay.EndPoint = New-Object System.Windows.Point(1, 1)
        $overlay.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            (Scale-Color $color 0.85 0x73), 0)))
        $overlay.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            (Scale-Color $color 0.40 0x40), 1)))
        $ui.OverlayRect.Fill = $overlay
        $fill = New-Object System.Windows.Media.LinearGradientBrush
        $fill.StartPoint = New-Object System.Windows.Point(0, 0)
        $fill.EndPoint = New-Object System.Windows.Point(1, 0)
        $fill.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            (Scale-Color $color 1.45 0xFF), 0)))
        $fill.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
            ([System.Windows.Media.Colors]::White), 1)))
        $ui.ProgressFill.Background = $fill
        Write-Log ("album color: #{0:X2}{1:X2}{2:X2}" -f $color.R, $color.G, $color.B)
    } catch {
        Write-Log "album color failed: $($_.Exception.Message)"
    }
}

function Reset-Background {
    $brush = New-Object System.Windows.Media.LinearGradientBrush
    $brush.StartPoint = New-Object System.Windows.Point(0, 0)
    $brush.EndPoint = New-Object System.Windows.Point(1, 1)
    $brush.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
        ([System.Windows.Media.Color]::FromArgb(0x59, 0xFF, 0xFF, 0xFF)), 0)))
    $brush.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
        ([System.Windows.Media.Color]::FromArgb(0x33, 0x14, 0x14, 0x24)), 1)))
    $ui.BgLayer.Background = $brush
    $overlay = New-Object System.Windows.Media.LinearGradientBrush
    $overlay.StartPoint = New-Object System.Windows.Point(0, 0)
    $overlay.EndPoint = New-Object System.Windows.Point(1, 1)
    $overlay.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
        ([System.Windows.Media.Color]::FromArgb(0x66, 0x10, 0x10, 0x18)), 0)))
    $overlay.GradientStops.Add((New-Object System.Windows.Media.GradientStop(
        ([System.Windows.Media.Color]::FromArgb(0x1A, 0xFF, 0xFF, 0xFF)), 1)))
    $ui.OverlayRect.Fill = $overlay
}

function Set-ArtworkFromBytes([byte[]]$bytes) {
    $memory = New-Object System.IO.MemoryStream(,$bytes)
    $bitmap = New-Object System.Windows.Media.Imaging.BitmapImage
    $bitmap.BeginInit()
    $bitmap.CacheOption = 'OnLoad'
    $bitmap.StreamSource = $memory
    $bitmap.EndInit()
    $bitmap.Freeze()
    $brush = New-Object System.Windows.Media.ImageBrush($bitmap)
    $brush.Stretch = 'UniformToFill'
    $ui.ArtBorder.Background = $brush
    $ui.BarArtBorder.Background = $brush
    $ui.BgArt.Source = $bitmap
    $ui.ArtPlaceholder.Visibility = 'Collapsed'
    $ui.BarArtPlaceholder.Visibility = 'Collapsed'
    $script:artworkReady = $true
    Apply-ArtworkColor $bytes
}

function Clear-Artwork {
    Reset-Background
    $ui.ArtBorder.Background = [System.Windows.Media.Brushes]::Transparent
    $ui.BarArtBorder.Background = [System.Windows.Media.Brushes]::Transparent
    $ui.BgArt.Source = $null
    $ui.ArtPlaceholder.Visibility = 'Visible'
    $ui.BarArtPlaceholder.Visibility = 'Visible'
    $script:artworkReady = $false
}

# 1) SMTC 缩略图（用 DataReader 读字节，比流转换更可靠）
function Get-ArtworkFromSmtc($thumbnailRef) {
    if ($null -eq $thumbnailRef) { throw 'SMTC thumbnail is null' }
    $stream = Await-WinRT ($thumbnailRef.OpenReadAsync()) `
        ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
    $size = [uint32]$stream.Size
    if ($size -eq 0) { throw 'SMTC thumbnail stream is empty' }
    $reader = New-Object Windows.Storage.Streams.DataReader($stream.GetInputStreamAt(0))
    Await-WinRT ($reader.LoadAsync($size)) ([uint32]) | Out-Null
    $bytes = New-Object byte[] $size
    $reader.ReadBytes($bytes)
    Write-Log "artwork from SMTC: $size bytes"
    return $bytes
}

# 2) 兜底：Apple Music 的 SMTC 经常不给封面（缩略图为空），多策略补图
function Normalize-Text([string]$text) {
    if (-not $text) { return '' }
    return ($text.ToLower() -replace '[\s\p{P}\p{S}]', '')
}

function Search-ITunes([string]$term, [string]$country, [string]$entity) {
    $encoded = [Uri]::EscapeDataString($term)
    $url = "https://itunes.apple.com/search?term=$encoded&entity=$entity&limit=5&country=$country"
    try {
        $result = Invoke-RestMethod -Uri $url -TimeoutSec 2
        Write-Log "iTunes search [$country/$entity] '$term' -> $($result.resultCount) results"
        if ($result.resultCount -ge 1) { return @($result.results) }
    } catch {
        Write-Log "iTunes search failed [$country/$entity] '$term': $($_.Exception.Message)"
    }
    return @()
}


function Get-ArtworkFromDeezer([string]$cleanTitle, [string]$artistMain, [string]$albumPart) {
    try {
        $normTitle = Normalize-Text $cleanTitle
        $normArtist = Normalize-Text $artistMain
        $normAlbum = Normalize-Text $albumPart
        $term = [Uri]::EscapeDataString("$cleanTitle $artistMain")
        $result = Invoke-RestMethod -TimeoutSec 2 -Uri "https://api.deezer.com/search?q=$term&limit=10"
        $best = $null; $bestScore = 0
        foreach ($r in @($result.data)) {
            $score = 0
            $rTitle = Normalize-Text ([string]$r.title)
            $rArtist = Normalize-Text ([string]$r.artist.name)
            $rAlbum = Normalize-Text ([string]$r.album.title)
            $titleMatch = $rTitle -and $normTitle -and ($rTitle.Contains($normTitle) -or $normTitle.Contains($rTitle))
            $artistMatch = $rArtist -and $normArtist -and ($rArtist.Contains($normArtist) -or $normArtist.Contains($rArtist))
            $albumMatch = $rAlbum -and $normAlbum -and ($rAlbum.Contains($normAlbum) -or $normAlbum.Contains($rAlbum))
            if ($titleMatch) { $score += 3 }
            if ($artistMatch) { $score += 3 }
            if ($albumMatch) { $score += 3 }
            if ($rTitle -eq $normTitle) { $score += 2 }
            if ($rArtist -eq $normArtist) { $score += 2 }
            if ($normAlbum -and $rAlbum -eq $normAlbum) { $score += 3 }
            if ($artistMain -ne '未知艺人' -and -not $artistMatch -and -not $albumMatch) { $score = 0 }
            if ($score -gt $bestScore) { $bestScore = $score; $best = $r }
        }
        Write-Log "Deezer search '$cleanTitle $artistMain' -> best score $bestScore"
        if ($null -ne $best -and $bestScore -ge 6) {
            $coverUrl = if ($best.album.cover_medium) { $best.album.cover_medium } else { $best.album.cover_big }
            if ($coverUrl) {
                $client = New-Object System.Net.WebClient
                $bytes = $client.DownloadData($coverUrl)
                $durationSec = if ($best.duration) { [double]$best.duration } else { 0 }
                Write-Log "artwork from Deezer (score $bestScore): $($bytes.Length) bytes"
                return @{ Bytes = $bytes; Duration = $durationSec }
            }
        }
    } catch {
        Write-Log "Deezer search failed: $($_.Exception.Message)"
    }
    return $null
}


function Get-BestCandidate($candidates, [string]$cleanTitle, [string]$artistMain, [string]$albumPart) {
    $normTitle = Normalize-Text $cleanTitle
    $normArtist = Normalize-Text $artistMain
    $normAlbum = Normalize-Text $albumPart
    $best = $null; $bestScore = 0
    foreach ($r in @($candidates)) {
        $score = 0
        $rTitle = Normalize-Text ([string]$r.Title)
        $rArtist = Normalize-Text ([string]$r.Artist)
        $rAlbum = Normalize-Text ([string]$r.Album)
        $titleMatch = $rTitle -and $normTitle -and ($rTitle.Contains($normTitle) -or $normTitle.Contains($rTitle))
        $artistMatch = $rArtist -and $normArtist -and ($rArtist.Contains($normArtist) -or $normArtist.Contains($rArtist))
        $albumMatch = $rAlbum -and $normAlbum -and ($rAlbum.Contains($normAlbum) -or $normAlbum.Contains($rAlbum))
        if ($titleMatch) { $score += 3 }
        if ($artistMatch) { $score += 3 }
        if ($albumMatch) { $score += 3 }
        if ($rTitle -eq $normTitle) { $score += 2 }
        if ($rArtist -eq $normArtist) { $score += 2 }
        if ($normAlbum -and $rAlbum -eq $normAlbum) { $score += 3 }
        if ($artistMain -ne '未知艺人' -and -not $artistMatch -and -not $albumMatch) { $score = 0 }
        if ($score -gt $bestScore) { $bestScore = $score; $best = $r }
    }
    return @{ Best = $best; Score = $bestScore }
}

function Get-ArtworkFromQQ([string]$cleanTitle, [string]$artistMain, [string]$albumPart) {
    try {
        $term = [Uri]::EscapeDataString("$cleanTitle $artistMain")
        $url = "https://c.y.qq.com/soso/fcgi-bin/client_search_cp?ct=24&qqmusic_ver=1298&new_json=1&remoteplace=txt.yqq.song&t=0&aggr=1&cr=1&catZhida=1&lossless=0&flag_qc=0&p=1&n=10&w=$term&g_tk=5381&loginUin=0&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&notice=0&platform=yqq.json&needNewCode=0"
        $result = Invoke-RestMethod -TimeoutSec 2 -Uri $url -Headers @{ Referer = 'https://y.qq.com/' }
        $candidates = @()
        foreach ($r in @($result.data.song.list)) {
            if (-not $r.albummid) { continue }
            $candidates += @{
                Title = [string]$r.songname
                Artist = (@($r.singer) | ForEach-Object { $_.name }) -join ' '
                Album = [string]$r.albumname
                Cover = "https://y.gtimg.cn/music/photo_new/T002R300x300M000$($r.albummid).jpg"
                Duration = if ($r.interval) { [double]$r.interval } else { 0 }
            }
        }
        $picked = Get-BestCandidate $candidates $cleanTitle $artistMain $albumPart
        Write-Log "QQ search '$cleanTitle $artistMain' -> best score $($picked.Score)"
        if ($null -ne $picked.Best -and $picked.Score -ge 6) {
            $client = New-Object System.Net.WebClient
            $bytes = $client.DownloadData($picked.Best.Cover)
            Write-Log "artwork from QQ (score $($picked.Score)): $($bytes.Length) bytes"
            return @{ Bytes = $bytes; Duration = [double]$picked.Best.Duration }
        }
    } catch {
        Write-Log "QQ search failed: $($_.Exception.Message)"
    }
    return $null
}

function Get-ArtworkFromKugou([string]$cleanTitle, [string]$artistMain, [string]$albumPart) {
    try {
        $term = [Uri]::EscapeDataString("$cleanTitle $artistMain")
        $url = "https://songsearch.kugou.com/song_search_v2?keyword=$term&page=1&pagesize=10&platform=WebFilter"
        $result = Invoke-RestMethod -TimeoutSec 2 -Uri $url
        $candidates = @()
        foreach ($r in @($result.data.lists)) {
            $cover = [string]$r.Image
            if (-not $cover) { continue }
            $candidates += @{
                Title = [string]$r.SongName
                Artist = [string]$r.SingerName
                Album = [string]$r.AlbumName
                Cover = $cover -replace '\{size\}', '240'
                Duration = if ($r.Duration) { [double]$r.Duration } else { 0 }
            }
        }
        $picked = Get-BestCandidate $candidates $cleanTitle $artistMain $albumPart
        Write-Log "Kugou search '$cleanTitle $artistMain' -> best score $($picked.Score)"
        if ($null -ne $picked.Best -and $picked.Score -ge 6) {
            $client = New-Object System.Net.WebClient
            $bytes = $client.DownloadData($picked.Best.Cover)
            Write-Log "artwork from Kugou (score $($picked.Score)): $($bytes.Length) bytes"
            return @{ Bytes = $bytes; Duration = [double]$picked.Best.Duration }
        }
    } catch {
        Write-Log "Kugou search failed: $($_.Exception.Message)"
    }
    return $null
}

function Get-ArtworkFromCatalog([string]$title, [string]$artist, [string]$source = 'All') {
    # Apple Music 把艺人和专辑拼在 Artist 字段里，如「泽野弘之 — 「進撃の巨人」Season3 ...」
    $cleanTitle = ($title -replace '<[^>]*>', '' -replace '\s+', ' ').Trim()
    $parts = $artist -split '\s+[—–-]\s+', 2
    $artistMain = $parts[0].Trim()
    $albumPart = if ($parts.Count -gt 1) { $parts[1].Trim() } else { '' }

    $normTitle = Normalize-Text $cleanTitle
    $normArtist = Normalize-Text $artistMain
    $normAlbum = Normalize-Text $albumPart

    # 中文歌查网易云（覆盖和速度都比 iTunes 中国区好）
    if ($source -in 'All','NetEase' -and "$cleanTitle$artistMain" -match '[\u4e00-\u9fff]') {
        try {
            $body = @{ s = "$cleanTitle $artistMain"; type = 1; offset = 0; total = 'true'; limit = 5; csrf_token = '' }
            $netease = Invoke-RestMethod -Method Post -TimeoutSec 2 `
                -Uri 'https://music.163.com/api/search/get/web?csrf_token=' -Body $body `
                -Headers @{ Referer = 'https://music.163.com/'; 'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)' }
            $bestSong = $null; $bestSongScore = 0
            foreach ($song in @($netease.result.songs)) {
                $score = 0
                $sTitle = Normalize-Text ([string]$song.name)
                if ($sTitle -and $normTitle -and ($sTitle.Contains($normTitle) -or $normTitle.Contains($sTitle))) { $score += 3 }
                $neteaseArtistMatch = $false
                foreach ($a in @($song.artists)) {
                    $sArtist = Normalize-Text ([string]$a.name)
                    if ($sArtist -and $normArtist -and ($sArtist.Contains($normArtist) -or $normArtist.Contains($sArtist))) { $score += 3; $neteaseArtistMatch = $true }
                }
                if ($artistMain -ne '未知艺人' -and -not $neteaseArtistMatch) { $score = 0 }
                if ($score -gt $bestSongScore) { $bestSongScore = $score; $bestSong = $song }
            }
            Write-Log "NetEase search '$cleanTitle $artistMain' -> best score $bestSongScore"
            if ($null -ne $bestSong -and $bestSongScore -ge 6 -and $bestSong.album.picUrl) {
                $client = New-Object System.Net.WebClient
                $bytes = $client.DownloadData("$($bestSong.album.picUrl)?param=250y250")
                $durationSec = if ($bestSong.duration) { [double]$bestSong.duration / 1000 } else { 0 }
                Write-Log "artwork from NetEase (score $bestSongScore): $($bytes.Length) bytes"
                return @{ Bytes = $bytes; Duration = $durationSec }
            }
        } catch {
            Write-Log "NetEase search failed: $($_.Exception.Message)"
        }
    }

    if ($source -in 'All','QQ') {
        $qqArt = Get-ArtworkFromQQ $cleanTitle $artistMain $albumPart
        if ($null -ne $qqArt) { return $qqArt }
        if ($source -eq 'QQ') { throw 'no artwork from QQ' }
    }
    if ($source -in 'All','Kugou') {
        $kugouArt = Get-ArtworkFromKugou $cleanTitle $artistMain $albumPart
        if ($null -ne $kugouArt) { return $kugouArt }
        if ($source -eq 'Kugou') { throw 'no artwork from Kugou' }
    }
    if ($source -in 'All','Deezer') {
        $deezerArt = Get-ArtworkFromDeezer $cleanTitle $artistMain $albumPart
        if ($null -ne $deezerArt) { return $deezerArt }
        if ($source -eq 'Deezer') { throw 'no artwork from Deezer' }
    }
    if ($source -eq 'NetEase') { throw 'no artwork from NetEase' }

    # iTunes 多地区并行查询，不再逐个等
    $isKana = "$cleanTitle$artistMain" -match '[\u3040-\u30ff]'
    $countries = if ($isKana) { @('JP', 'US', 'CN') } else { @('US', 'JP', 'CN') }
    $queries = @()
    foreach ($country in $countries) {
        $queries += @{ Term = "$cleanTitle $artistMain"; Country = $country; Entity = 'song' }
    }
    if ($albumPart) {
        $queries += @{ Term = "$albumPart $artistMain"; Country = $countries[0]; Entity = 'album' }
    }
    $queries += @{ Term = $cleanTitle; Country = $countries[0]; Entity = 'song' }

    $searchScript = {
        param($term, $country, $entity)
        $encoded = [Uri]::EscapeDataString($term)
        $url = "https://itunes.apple.com/search?term=$encoded&entity=$entity&limit=5&country=$country"
        try {
            $result = Invoke-RestMethod -Uri $url -TimeoutSec 2
            return @($result.results)
        } catch { return @() }
    }
    $jobs = @()
    foreach ($q in $queries) {
        $ps = [powershell]::Create()
        $ps.AddScript($searchScript).AddArgument($q.Term).AddArgument($q.Country).AddArgument($q.Entity) | Out-Null
        $jobs += @{ PS = $ps; Handle = $ps.BeginInvoke(); Query = $q }
    }
    $best = $null
    $bestScore = 0
    foreach ($job in $jobs) {
        try {
            $results = $job.PS.EndInvoke($job.Handle)
            Write-Log "iTunes search [$($job.Query.Country)/$($job.Query.Entity)] '$($job.Query.Term)' -> $(@($results).Count) results"
            foreach ($r in @($results)) {
                if (-not $r.artworkUrl100) { continue }
                $score = 0
                $rTitle = Normalize-Text ([string]$r.trackName)
                $rArtist = Normalize-Text ([string]$r.artistName)
                $rAlbum = Normalize-Text ([string]$r.collectionName)
                $titleMatch = $rTitle -and $normTitle -and ($rTitle.Contains($normTitle) -or $normTitle.Contains($rTitle))
                $artistMatch = $rArtist -and $normArtist -and ($rArtist.Contains($normArtist) -or $normArtist.Contains($rArtist))
                $albumMatch = $rAlbum -and $normAlbum -and ($rAlbum.Contains($normAlbum) -or $normAlbum.Contains($rAlbum))
                if ($titleMatch) { $score += 3 }
                if ($artistMatch) { $score += 3 }
                if ($albumMatch) { $score += 3 }
                if ($rTitle -eq $normTitle) { $score += 2 }
                if ($rArtist -eq $normArtist) { $score += 2 }
                if ($normAlbum -and $rAlbum -eq $normAlbum) { $score += 3 }
                # 只对上歌名、艺人和专辑都对不上 = 同名歌，不采信
                $artistKnown = $normArtist -and $artistMain -ne '未知艺人'
                if ($artistKnown -and -not $artistMatch -and -not $albumMatch) { $score = 0 }
                if ($score -gt $bestScore) { $bestScore = $score; $best = $r }
            }
        } catch {
            Write-Log "iTunes parallel search failed: $($_.Exception.Message)"
        } finally {
            try { $job.PS.Dispose() } catch { }
        }
    }

    if ($null -ne $best -and $bestScore -ge 6) {
        $durationSec = if ($best.trackTimeMillis) { [double]$best.trackTimeMillis / 1000 } else { 0 }
        $artUrl = $best.artworkUrl100 -replace '100x100bb', '250x250bb'
        $client = New-Object System.Net.WebClient
        $bytes = $client.DownloadData($artUrl)
        Write-Log "artwork from iTunes catalog (score $bestScore): $($bytes.Length) bytes"
        return @{ Bytes = $bytes; Duration = $durationSec }
    }

    # 最后兜底：MusicBrainz + Cover Art Archive（日系原声带覆盖较好）
    if ($albumPart) {
        try {
            $query = [Uri]::EscapeDataString("release:`"$albumPart`" AND artist:`"$artistMain`"")
            $mb = Invoke-RestMethod -TimeoutSec 5 `
                -Uri "https://musicbrainz.org/ws/2/release/?query=$query&fmt=json&limit=3" `
                -Headers @{ 'User-Agent' = 'MuseMusicWidget/2.3.2 (desktop widget)' }
            foreach ($release in @($mb.releases)) {
                try {
                    $client = New-Object System.Net.WebClient
                    $client.Headers.Add('User-Agent', 'MuseMusicWidget/2.3.2 (desktop widget)')
                    $bytes = $client.DownloadData("https://coverartarchive.org/release/$($release.id)/front-500")
                    if ($bytes.Length -gt 1000) {
                        Write-Log "artwork from Cover Art Archive: $($bytes.Length) bytes"
                        return @{ Bytes = $bytes; Duration = 0 }
                    }
                } catch { }
            }
        } catch {
            Write-Log "MusicBrainz fallback failed: $($_.Exception.Message)"
        }
    }
    throw 'no artwork found in any catalog'
}

# 目录补图放到后台线程，界面和进度条不冻结
function Start-CatalogJob([string]$title, [string]$artist) {
    # 三个封面源并行竞速，谁先查到对的用谁
    $sources = @('QQ', 'Kugou', 'Deezer', 'ITunes')
    if ("$title$artist" -match '[\u4e00-\u9fff]') { $sources = @('NetEase') + $sources }
    foreach ($source in $sources) {
        $jobScript = @"
param(`$title, `$artist, `$logPath, `$source)
function Write-Log([string]`$message) {
    try {
        `$line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), `$message
        Add-Content -Path `$logPath -Value `$line -Encoding UTF8
    } catch { }
}
function Normalize-Text { $((Get-Command Normalize-Text).Definition) }
function Search-ITunes { $((Get-Command Search-ITunes).Definition) }
function Get-ArtworkFromDeezer { $((Get-Command Get-ArtworkFromDeezer).Definition) }
function Get-BestCandidate { $((Get-Command Get-BestCandidate).Definition) }
function Get-ArtworkFromQQ { $((Get-Command Get-ArtworkFromQQ).Definition) }
function Get-ArtworkFromKugou { $((Get-Command Get-ArtworkFromKugou).Definition) }
function Get-ArtworkFromCatalog { $((Get-Command Get-ArtworkFromCatalog).Definition) }
Get-ArtworkFromCatalog `$title `$artist `$source
"@
        $ps = [powershell]::Create()
        $ps.AddScript($jobScript).AddArgument($title).AddArgument($artist).
            AddArgument($script:logPath).AddArgument($source) | Out-Null
        $script:artworkJobs += @{
            PS = $ps; Handle = $ps.BeginInvoke(); Source = $source
            Key = $script:trackKey; CacheKey = $script:artworkCacheKey
        }
    }
    Write-Log "catalog artwork jobs started in parallel: $($sources -join ', ')"
}

function Check-CatalogJob {
    if ($script:artworkJobs.Count -eq 0) { return }
    $remaining = @()
    foreach ($job in $script:artworkJobs) {
        if (-not $job.Handle.IsCompleted) { $remaining += $job; continue }
        try {
            $results = $job.PS.EndInvoke($job.Handle)
            $result = @($results)[0]
            if ($null -ne $result -and $null -ne $result.Bytes) {
                $bytes = [byte[]]$result.Bytes
                try { [IO.File]::WriteAllBytes((Get-CachePath $job.CacheKey), $bytes) } catch { }
                if ($job.Key -eq $script:trackKey -and -not $script:artworkReady) {
                    if ($result.Duration -gt 0) { $script:fallbackDurationSec = [double]$result.Duration }
                    Set-ArtworkFromBytes $bytes
                    Write-Log "catalog artwork applied from $($job.Source)"
                } else {
                    Write-Log "catalog artwork from $($job.Source) cached only"
                }
            }
        } catch {
            Write-Log "catalog job $($job.Source) failed: $($_.Exception.Message)"
        } finally {
            try { $job.PS.Dispose() } catch { }
        }
    }
    $script:artworkJobs = $remaining
    # 当前歌曲的所有来源都失败才放弃
    $pendingForTrack = @($remaining | Where-Object { $_.Key -eq $script:trackKey })
    if (-not $script:artworkReady -and -not $script:artworkFailed -and
        $script:artworkAttempts -gt 0 -and $pendingForTrack.Count -eq 0 -and
        $remaining.Count -eq 0) {
        $script:artworkAttempts = 6
        $script:artworkFailed = $true
        Clear-Artwork
    }
}

function Update-Artwork($props, [string]$title, [string]$artist) {
    Check-CatalogJob
    if ($script:artworkReady -or $script:artworkFailed) { return }
    if (@($script:artworkJobs | Where-Object { $_.Key -eq $script:trackKey }).Count -gt 0) {
        # 后台补图期间继续试系统缩略图，万一播放器补上了就直接用
        try {
            $bytes = Get-ArtworkFromSmtc $props.Thumbnail
            Set-ArtworkFromBytes $bytes
            try { [IO.File]::WriteAllBytes((Get-CachePath $script:artworkCacheKey), $bytes) } catch { }
        } catch { }
        return
    }
    $script:artworkAttempts++
    $cachePath = Get-CachePath $script:artworkCacheKey
    try {
        if (Test-Path $cachePath) {
            Set-ArtworkFromBytes ([IO.File]::ReadAllBytes($cachePath))
            Write-Log 'artwork from cache'
            return
        }
        try {
            $bytes = Get-ArtworkFromSmtc $props.Thumbnail
            Set-ArtworkFromBytes $bytes
            try { [IO.File]::WriteAllBytes($cachePath, $bytes) } catch { }
        } catch {
            Write-Log "SMTC artwork failed (attempt $($script:artworkAttempts)): $($_.Exception.Message)"
            # 实测 Apple Music / 汽水音乐都不给缩略图，不重试，直接后台补图
            Start-CatalogJob $title $artist
        }
    } catch {
        Write-Log "artwork failed: $($_.Exception.Message)"
        if ($script:artworkAttempts -ge 6) { Clear-Artwork }
    }
}

function Show-Idle {
    $script:trackKey = ''
    $script:isPlaying = $false
    $script:artworkReady = $false
    $script:artworkAttempts = 0
    $ui.TitleText.Text = '未在播放'
    $ui.ArtistText.Text = '在 Apple Music 里放首歌，这里会自动显示'
    $ui.BarTitle.Text = '未在播放'
    $ui.BarArtist.Text = '汽水音乐 / Apple Music'
    $ui.PlayBtn.Content = [char]0xE768
    $ui.BarPlayBtn.Content = [char]0xE768
    $ui.ProgressFill.Width = 0
    $ui.BarProgressFill.Width = 0
    $ui.ProgressThumb.Margin = New-Object System.Windows.Thickness(0, 0, 0, 0)
    $script:durationSec = 0
    $ui.PosText.Text = '0:00'
    $ui.DurText.Text = '0:00'
    $ui.BgArt.Source = $null
    $ui.ArtPlaceholder.Visibility = 'Visible'
}

function Update-Widget {
    try {
        $script:session = Get-Session
        if ($null -eq $script:session) { Show-Idle; return }

        $props = Await-WinRT ($script:session.TryGetMediaPropertiesAsync()) `
            ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties])
        $playback = $script:session.GetPlaybackInfo()
        $script:isPlaying = ($playback.PlaybackStatus -eq 'Playing')
        $ui.PlayBtn.Content = if ($script:isPlaying) { [char]0xE769 } else { [char]0xE768 }
        $ui.BarPlayBtn.Content = $ui.PlayBtn.Content

        $title  = if ($props.Title)  { $props.Title }  else { '未知歌曲' }
        $artist = if ($props.Artist) { $props.Artist } else { '未知艺人' }
        $key = "$title|$artist|$($props.AlbumTitle)"
        if ($key -ne $script:trackKey) {
            $script:trackKey = $key
            $script:artworkReady = $false
            $script:artworkAttempts = 0
            $script:artworkFailed = $false
            $albumForCache = if ($props.AlbumTitle) { $props.AlbumTitle } else { ($artist -split '\s+[—–-]\s+', 2)[-1] }
            $artistForCache = ($artist -split '\s+[—–-]\s+', 2)[0]
            $script:artworkCacheKey = if ($albumForCache -and $albumForCache -ne $artist) {
                "album|$artistForCache|$albumForCache"
            } else { "track|$title|$artistForCache" }
            $script:fallbackDurationSec = 0
            $script:positionEstimate = 0
            $script:anchorPos = 0
            $script:anchorAt = [DateTime]::Now
            $script:lastRawPos = -999
            $script:timelineLogged = $false
            $script:forceResync = $true
            $ui.TitleText.Text = $title
            $ui.ArtistText.Text = if ($props.AlbumTitle) { "$artist · $($props.AlbumTitle)" } else { $artist }
            $ui.BarTitle.Text = $title
            $ui.BarArtist.Text = $artist
            Clear-Artwork
            Update-FavButton
            $script:currentAppId = [string]$script:session.SourceAppUserModelId
            if ($artist -eq '未知艺人') { $script:artworkFailed = $true }
            Write-Log "track: $title - $artist (app: $($script:session.SourceAppUserModelId))"
        }
        if (-not $script:artworkReady -and $script:artworkAttempts -lt 6) {
            Update-Artwork $props $title $artist
        } elseif (-not $script:artworkReady) {
            Check-CatalogJob
        }

        $timeline = $script:session.GetTimelineProperties()
        $duration = ($timeline.EndTime - $timeline.StartTime).TotalSeconds
        $position = ($timeline.Position - $timeline.StartTime).TotalSeconds
        if (-not $script:timelineLogged) {
            $script:timelineLogged = $true
            Write-Log ("timeline: start={0}s end={1}s position={2}s maxSeek={3}s" -f `
                $timeline.StartTime.TotalSeconds, $timeline.EndTime.TotalSeconds, `
                $timeline.Position.TotalSeconds, $timeline.MaxSeekTime.TotalSeconds)
        }
        if ($duration -le 0 -and $timeline.MaxSeekTime.TotalSeconds -gt 0) {
            $duration = $timeline.MaxSeekTime.TotalSeconds - $timeline.StartTime.TotalSeconds
        }
        $rawPosition = $position
        if ($script:isPlaying -and $timeline.LastUpdatedTime.Year -gt 2000) {
            $sinceUpdate = ([DateTimeOffset]::Now - $timeline.LastUpdatedTime).TotalSeconds
            if ($sinceUpdate -ge 0 -and $sinceUpdate -lt 3600) { $position += $sinceUpdate }
        }
        if ($duration -le 0 -and $script:fallbackDurationSec -gt 0) {
            $duration = $script:fallbackDurationSec
        }
        # Apple Music 有时位置长时间不更新：用本地时钟锚点推算，位置跳变时重新锚定
        $now = [DateTime]::Now
        if ([Math]::Abs($rawPosition - $script:lastRawPos) -gt 1.5 -or -not $script:isPlaying) {
            $script:anchorPos = $position
            $script:anchorAt = $now
        } elseif ($script:isPlaying) {
            $anchored = $script:anchorPos + ($now - $script:anchorAt).TotalSeconds
            if ($anchored -gt $position) { $position = $anchored }
        }
        $script:lastRawPos = $rawPosition
        if ($duration -gt 0) { $position = [Math]::Min($duration, [Math]::Max(0.0, $position)) }
        $script:positionEstimate = $position
        if (($now - $script:lastPosLogAt).TotalSeconds -ge 10) {
            $script:lastPosLogAt = $now
            Write-Log ("position: raw={0}s shown={1}s duration={2}s playing={3}" -f `
                [Math]::Round($rawPosition,1), [Math]::Round($position,1),
                [Math]::Round($duration,1), $script:isPlaying)
        }
        $script:durationSec = $duration
        $script:startSec = $timeline.StartTime.TotalSeconds
        $estimated = $script:basePositionSec
        if ($script:prevIsPlaying) {
            $estimated += ([DateTime]::Now - $script:basePositionAt).TotalSeconds
        }
        if ($script:forceResync -or $script:isPlaying -ne $script:prevIsPlaying -or
            [Math]::Abs($position - $estimated) -gt 2.5) {
            $script:basePositionSec = $position
            $script:basePositionAt = [DateTime]::Now
            $script:forceResync = $false
        }
        $script:prevIsPlaying = $script:isPlaying
        if ($duration -gt 0 -and -not $script:seeking) {
            $ratio = [Math]::Min(1.0, [Math]::Max(0.0, $position / $duration))
            $trackWidth = $ui.ProgressGrid.ActualWidth
            $ui.ProgressFill.Width = $trackWidth * $ratio
            $ui.BarProgressFill.Width = $ui.BarProgressGrid.ActualWidth * $ratio
            $thumbX = [Math]::Max(0.0, $trackWidth * $ratio - 7.5)
            $ui.ProgressThumb.Margin = New-Object System.Windows.Thickness($thumbX, 0, 0, 0)
            $ui.PosText.Text = Format-Time $position
            $ui.DurText.Text = Format-Time $duration
        } elseif ($duration -le 0) {
            $ui.ProgressFill.Width = 0
            $ui.BarProgressFill.Width = 0
            $ui.PosText.Text = Format-Time $position
            $ui.DurText.Text = '--:--'
        }
    } catch {
        # 会话刚关闭等瞬时错误：下一轮重试，不打扰用户
        $script:manager = $null
    }
}

# ---------- 控制按钮 ----------
function Invoke-MediaCommand([string]$method) {
    try {
        if ($null -eq $script:session) { $script:session = Get-Session }
        if ($null -ne $script:session) {
            Await-WinRT ($script:session.$method()) ([bool]) | Out-Null
            Start-Sleep -Milliseconds 250
            Update-Widget
        }
    } catch { }
}

# 收藏/喜爱：SMTC 没有这个接口，改用 UIA 点播放器窗口里的收藏按钮
function Invoke-Favorite {
    $procName = $null
    if ($script:currentAppId -match 'AppleMusic') { $procName = 'AppleMusic' }
    elseif ($script:currentAppId -match 'SodaMusic|汽水') { $procName = 'Soda|汽水|Qishui' }
    elseif ($script:currentAppId -match 'Spotify') { $procName = 'Spotify' }
    if (-not $procName) {
        Write-Log "favorite: unsupported app $($script:currentAppId)"
        return
    }
    try {
        Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
        Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $window = $null
        $procs = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.ProcessName -match $procName })
        Write-Log "favorite: processes matching $procName : $(($procs | ForEach-Object { $_.ProcessName }) -join ',')"
        foreach ($proc in $procs) {
            $cond = New-Object System.Windows.Automation.PropertyCondition(
                [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $proc.Id)
            $candidate = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
            if ($null -ne $candidate) { $window = $candidate; break }
        }
        if ($null -eq $window) {
            # 兜底：按窗口标题找
            $titlePattern = if ($procName -eq 'SodaMusic') { '汽水' } else { $procName }
            foreach ($child in $root.FindAll([System.Windows.Automation.TreeScope]::Children,
                    [System.Windows.Automation.Condition]::TrueCondition)) {
                if ([string]$child.Current.Name -match $titlePattern) { $window = $child; break }
            }
        }
        if ($null -eq $window) { Write-Log 'favorite: player window not found'; return }
        Write-Log "favorite: window '$($window.Current.Name)'"
        if ($procName -match 'Soda') {
            # 汽水音乐是 Electron 界面，UIA 里没有按钮；用它的收藏快捷键 Ctrl+L
            if (-not ('MuseWin32' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class MuseWin32 {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
}
'@
            }
            $hwnd = [IntPtr]$window.Current.NativeWindowHandle
            if ([MuseWin32]::IsIconic($hwnd)) { [MuseWin32]::ShowWindow($hwnd, 9) | Out-Null }
            [MuseWin32]::SetForegroundWindow($hwnd) | Out-Null
            Start-Sleep -Milliseconds 150
            [System.Windows.Forms.SendKeys]::SendWait('^l')
            Write-Log 'favorite: sent Ctrl+L to SodaMusic'
            $script:favTracks[$script:trackKey] = -not $script:favTracks[$script:trackKey]
            Update-FavButton
            return
        }
        $btnCond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Button)
        $buttons = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
        $pattern = '喜爱|喜欢|收藏|Favorite|Favourite|Like|Add to Library|添加到资料库|加入收藏'
        $names = @()
        foreach ($btn in $buttons) {
            $name = [string]$btn.Current.Name
            $autoId = [string]$btn.Current.AutomationId
            if ($name) { $names += $name }
            if ($name -match $pattern -or $autoId -match 'favorite|like|love') {
                $invoke = $null
                if ($btn.TryGetCurrentPattern(
                        [System.Windows.Automation.InvokePattern]::Pattern, [ref]$invoke)) {
                    $invoke.Invoke()
                    Write-Log "favorite: invoked '$name' ($autoId) in $procName"
                    $script:favTracks[$script:trackKey] = -not $script:favTracks[$script:trackKey]
                    Update-FavButton
                    return
                }
            }
        }
        Write-Log "favorite: no matching button in $procName; buttons: $($names -join ' | ')"
    } catch {
        Write-Log "favorite failed: $($_.Exception.Message)"
    }
}

function Update-FavButton {
    $faved = [bool]$script:favTracks[$script:trackKey]
    $glyph = if ($faved) { [char]0x2665 } else { [char]0x2661 }
    $ui.FavBtn.Content = $glyph
    $ui.BarFavBtn.Content = $glyph
    $color = if ($faved) { '#FF5C8A' } else { 'White' }
    $brush = New-Object System.Windows.Media.BrushConverter
    $ui.FavBtn.Foreground = $brush.ConvertFromString($color)
    $ui.BarFavBtn.Foreground = $brush.ConvertFromString($color)
}

$ui.FavBtn.Add_Click({ Invoke-Favorite })
$ui.BarFavBtn.Add_Click({ Invoke-Favorite })
$ui.PlayBtn.Add_Click({ Invoke-MediaCommand 'TryTogglePlayPauseAsync' })
$ui.NextBtn.Add_Click({ Invoke-MediaCommand 'TrySkipNextAsync' })
$ui.PrevBtn.Add_Click({ Invoke-MediaCommand 'TrySkipPreviousAsync' })
$ui.BarPlayBtn.Add_Click({ Invoke-MediaCommand 'TryTogglePlayPauseAsync' })
$ui.BarNextBtn.Add_Click({ Invoke-MediaCommand 'TrySkipNextAsync' })
$ui.BarPrevBtn.Add_Click({ Invoke-MediaCommand 'TrySkipPreviousAsync' })

# 进度条：点击 / 拖动跳转
function Set-ProgressVisual([double]$ratio) {
    $ratio = [Math]::Min(1.0, [Math]::Max(0.0, $ratio))
    $trackWidth = $ui.ProgressGrid.ActualWidth
    $ui.ProgressFill.Width = $trackWidth * $ratio
    $ui.BarProgressFill.Width = $ui.BarProgressGrid.ActualWidth * $ratio
    $thumbX = [Math]::Max(0.0, $trackWidth * $ratio - 7.5)
    $ui.ProgressThumb.Margin = New-Object System.Windows.Thickness($thumbX, 0, 0, 0)
    if ($script:durationSec -gt 0) {
        $ui.PosText.Text = Format-Time ($ratio * $script:durationSec)
    }
    return $ratio
}

# Apple Music 会假装接受 SMTC 跳转但实际不动：改用 UI Automation 拖它窗口里的播放滑杆
function Seek-ViaAppleUIA([double]$ratio) {
    try {
        if ($null -ne $script:uiaPattern) {
            try {
                $cMin = $script:uiaPattern.Current.Minimum
                $cMax = $script:uiaPattern.Current.Maximum
                $script:uiaPattern.SetValue($cMin + $ratio * ($cMax - $cMin))
                Write-Log 'UIA seek: set cached slider'
                return $true
            } catch {
                $script:uiaPattern = $null
$script:favTracks = @{}
            }
        }
        Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
        Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
        $proc = Get-Process -Name 'AppleMusic' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $proc) {
            Write-Log 'UIA seek: AppleMusic process not found'
            return $false
        }
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $cond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $proc.Id)
        $window = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $cond)
        if ($null -eq $window) {
            Write-Log 'UIA seek: Apple Music window not found (keep its window open)'
            return $false
        }
        $sliderCond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::Slider)
        $sliders = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $sliderCond)
        Write-Log "UIA seek: found $($sliders.Count) sliders in Apple Music window"
        $best = $null; $bestWidth = 0
        foreach ($slider in $sliders) {
            $rect = $slider.Current.BoundingRectangle
            Write-Log ("UIA slider: name='{0}' width={1} x={2} y={3}" -f $slider.Current.Name,
                [Math]::Round($rect.Width), [Math]::Round($rect.X), [Math]::Round($rect.Y))
            if ($rect.Width -gt $bestWidth) { $bestWidth = $rect.Width; $best = $slider }
        }
        if ($null -eq $best) { return $false }
        $pattern = $null
        if (-not $best.TryGetCurrentPattern(
                [System.Windows.Automation.RangeValuePattern]::Pattern, [ref]$pattern)) {
            Write-Log 'UIA seek: slider has no RangeValuePattern'
            return $false
        }
        $min = $pattern.Current.Minimum
        $max = $pattern.Current.Maximum
        $value = $min + $ratio * ($max - $min)
        Write-Log "UIA seek: set slider '$($best.Current.Name)' to $value (range $min-$max)"
        $pattern.SetValue($value)
        $script:uiaPattern = $pattern
        return $true
    } catch {
        Write-Log "UIA seek failed: $($_.Exception.Message)"
        return $false
    }
}

function Seek-ToRatio([double]$ratio) {
    if ($script:durationSec -le 0 -or $null -eq $script:session) {
        Write-Log "seek skipped: duration=$($script:durationSec)"
        return
    }
    $target = $script:startSec + $ratio * $script:durationSec
    try {
        if ($script:currentAppId -like 'AppleInc.AppleMusic*') {
            # Apple 的 SMTC 跳转是假的，直接拖它的播放滑杆，无等待
            Seek-ViaAppleUIA $ratio | Out-Null
            Write-Log "seek to $([Math]::Round($target,1))s via UIA"
        } else {
            $ticks = [int64]($target * 10000000)
            $ok = Await-WinRT ($script:session.TryChangePlaybackPositionAsync($ticks)) ([bool])
            Write-Log "seek to $([Math]::Round($target,1))s -> $ok"
        }
        $script:anchorPos = $ratio * $script:durationSec
        $script:anchorAt = [DateTime]::Now
        $script:lastRawPos = -999
        $script:positionEstimate = $ratio * $script:durationSec
        $script:basePositionSec = $ratio * $script:durationSec
        $script:basePositionAt = [DateTime]::Now
        $script:forceResync = $true
    } catch {
        Write-Log "seek failed: $($_.Exception.Message)"
    }
}

$script:seekRatio = 0
function Add-SeekHandlers($grid) {
    $grid.Add_PreviewMouseLeftButtonDown({
        param($sender, $e)
        $script:seeking = $true
        $sender.CaptureMouse() | Out-Null
        $pos = $e.GetPosition($sender)
        $script:seekRatio = Set-ProgressVisual ($pos.X / $sender.ActualWidth)
        Write-Log ("seek down: x={0} width={1} ratio={2}" -f [Math]::Round($pos.X,1),
            [Math]::Round($sender.ActualWidth,1), [Math]::Round($script:seekRatio,3))
        $e.Handled = $true
    })
    $grid.Add_PreviewMouseMove({
        param($sender, $e)
        if (-not $script:seeking) { return }
        $pos = $e.GetPosition($sender)
        $script:seekRatio = Set-ProgressVisual ($pos.X / $sender.ActualWidth)
    })
    $grid.Add_PreviewMouseLeftButtonUp({
        param($sender, $e)
        if (-not $script:seeking) { return }
        $script:seeking = $false
        $sender.ReleaseMouseCapture()
        Write-Log ("seek up: ratio={0}" -f [Math]::Round($script:seekRatio,3))
        Seek-ToRatio $script:seekRatio
        $e.Handled = $true
    })
}
Add-SeekHandlers $ui.ProgressGrid
Add-SeekHandlers $ui.BarProgressGrid

# 拖动移动（点按钮时不拖）
$ui.Root.Add_MouseLeftButtonDown({
    param($sender, $e)
    if ($script:seeking) { return }
    if ($e.OriginalSource -is [System.Windows.Controls.Button] -or
        $e.OriginalSource -is [System.Windows.Controls.ContentPresenter]) { return }
    $node = $e.OriginalSource
    while ($null -ne $node) {
        if ($node -eq $ui.ProgressGrid -or $node -eq $ui.BarProgressGrid) { return }
        $node = [System.Windows.Media.VisualTreeHelper]::GetParent($node)
    }
    if ($e.ClickCount -eq 2 -and $null -ne $script:session) {
        try { Start-Process "shell:AppsFolder\$($script:session.SourceAppUserModelId)" } catch { }
        return
    }
    $script:window.DragMove()
    $script:settings.corner = 'Custom'
    $script:settings.left = $script:window.Left
    $script:settings.top = $script:window.Top
    Save-Settings
})

# ---------- 右键菜单 ----------
function Get-StartupShortcut {
    Join-Path ([Environment]::GetFolderPath('Startup')) 'Muse音乐小组件.lnk'
}
function Test-Autostart { Test-Path (Get-StartupShortcut) }
function Set-Autostart([bool]$enable) {
    $shortcut = Get-StartupShortcut
    if ($enable) {
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($shortcut)
        $link.TargetPath = "$env:SystemRoot\System32\conhost.exe"
        $link.Arguments = "--headless powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
        $link.WorkingDirectory = Split-Path $PSCommandPath
        $link.Description = 'Muse 桌面音乐小组件'
        $link.Save()
    } elseif (Test-Path $shortcut) {
        Remove-Item $shortcut -Force
    }
}

$menu = New-Object System.Windows.Controls.ContextMenu

$posMenu = New-Object System.Windows.Controls.MenuItem
$posMenu.Header = '停靠位置'
foreach ($pair in @(@('右下角','BottomRight'), @('左下角','BottomLeft'),
                    @('右上角','TopRight'), @('左上角','TopLeft'))) {
    $item = New-Object System.Windows.Controls.MenuItem
    $item.Header = $pair[0]
    $item.Tag = $pair[1]
    $item.Add_Click({
        param($sender, $e)
        $script:settings.corner = $sender.Tag
        Set-Position
        Save-Settings
    })
    $posMenu.Items.Add($item) | Out-Null
}
$menu.Items.Add($posMenu) | Out-Null

$opacityMenu = New-Object System.Windows.Controls.MenuItem
$opacityMenu.Header = '背景不透明度'
foreach ($value in 1.0, 0.85, 0.7, 0.55) {
    $item = New-Object System.Windows.Controls.MenuItem
    $item.Header = ('{0}%' -f [int]($value * 100))
    $item.Tag = $value
    $item.Add_Click({
        param($sender, $e)
        $script:settings.opacity = [double]$sender.Tag
        Apply-BgOpacity
        Save-Settings
    })
    $opacityMenu.Items.Add($item) | Out-Null
}
$menu.Items.Add($opacityMenu) | Out-Null

$topItem = New-Object System.Windows.Controls.MenuItem
$topItem.Header = '始终置顶'
$topItem.IsCheckable = $true
$topItem.IsChecked = [bool]$script:settings.topmost
$topItem.Add_Click({
    param($sender, $e)
    $script:settings.topmost = $sender.IsChecked
    $script:window.Topmost = $sender.IsChecked
    Save-Settings
})
$menu.Items.Add($topItem) | Out-Null

$autoItem = New-Object System.Windows.Controls.MenuItem
$autoItem.Header = '开机自启'
$autoItem.IsCheckable = $true
$autoItem.IsChecked = Test-Autostart
$autoItem.Add_Click({
    param($sender, $e)
    Set-Autostart $sender.IsChecked
})
$menu.Items.Add($autoItem) | Out-Null

$modeMenu = New-Object System.Windows.Controls.MenuItem
$modeMenu.Header = '形态'
foreach ($pair in @(@('卡片','Card'), @('播放条（仿任务栏）','Bar'))) {
    $item = New-Object System.Windows.Controls.MenuItem
    $item.Header = $pair[0]
    $item.Tag = $pair[1]
    $item.Add_Click({
        param($sender, $e)
        $script:settings.mode = $sender.Tag
        Apply-Mode
        Save-Settings
    })
    $modeMenu.Items.Add($item) | Out-Null
}
$menu.Items.Add($modeMenu) | Out-Null

$clearCacheItem = New-Object System.Windows.Controls.MenuItem
$clearCacheItem.Header = '清除封面缓存'
$clearCacheItem.Add_Click({
    try { Get-ChildItem $script:cacheDir -File | Remove-Item -Force } catch { }
    $script:artworkReady = $false
    $script:artworkAttempts = 0
    $script:artworkFailed = $false
    Write-Log 'artwork cache cleared'
    Update-Widget
})
$menu.Items.Add($clearCacheItem) | Out-Null

$menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null

$exitItem = New-Object System.Windows.Controls.MenuItem
$exitItem.Header = '退出小组件'
$exitItem.Add_Click({ $script:window.Close() })
$menu.Items.Add($exitItem) | Out-Null

$ui.Root.ContextMenu = $menu

function Apply-Mode {
    if ($script:settings.mode -eq 'Bar') {
        $script:window.Width = 440
        $script:window.Height = 68
        $ui.Root.CornerRadius = New-Object System.Windows.CornerRadius(34)
        $ui.BgLayer.CornerRadius = New-Object System.Windows.CornerRadius(34)
        $ui.CardGrid.Visibility = 'Collapsed'
        $ui.BarGrid.Visibility = 'Visible'
        $ui.BarProgressGrid.Visibility = 'Visible'
    } else {
        $script:window.Width = 400
        $script:window.Height = 164
        $ui.Root.CornerRadius = New-Object System.Windows.CornerRadius(34)
        $ui.BgLayer.CornerRadius = New-Object System.Windows.CornerRadius(34)
        $ui.CardGrid.Visibility = 'Visible'
        $ui.BarGrid.Visibility = 'Collapsed'
        $ui.BarProgressGrid.Visibility = 'Collapsed'
    }
    $rect = New-Object System.Windows.Media.RectangleGeometry(
        (New-Object System.Windows.Rect(0, 0, $script:window.Width, $script:window.Height)), 34, 34)
    $ui.Root.Clip = $rect
    Set-Position
    Write-Log "mode: $($script:settings.mode)"
}

function Apply-BgOpacity {
    $value = [double]$script:settings.opacity
    $ui.BgLayer.Opacity = $value
    $ui.OverlayRect.Opacity = $value
    $ui.BgArt.Opacity = 0.30 * $value
    # 封面、字体、按钮始终完全不透明
    $script:window.Opacity = 1
}

# ---------- 启动 ----------
$script:window.Topmost = [bool]$script:settings.topmost
$script:window.Opacity = 0
Apply-Mode

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(200)
$timer.Add_Tick({ Update-Widget })

# 100ms 本地插值，让进度条平滑实时移动，不必等播放器汇报
$fastTimer = New-Object System.Windows.Threading.DispatcherTimer
$fastTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$fastTimer.Add_Tick({
    if ($script:seeking -or $script:durationSec -le 0) { return }
    $pos = $script:basePositionSec
    if ($script:isPlaying) {
        $pos += ([DateTime]::Now - $script:basePositionAt).TotalSeconds
    }
    $pos = [Math]::Min($script:durationSec, [Math]::Max(0.0, $pos))
    Set-ProgressVisual ($pos / $script:durationSec) | Out-Null
})

$script:window.Add_Loaded({
    Update-Widget
    $timer.Start()
    $fastTimer.Start()
    Apply-BgOpacity
    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation(
        0, 1, [TimeSpan]::FromMilliseconds(450))
    $script:window.BeginAnimation([System.Windows.Window]::OpacityProperty, $fade)
})
$script:window.Add_Closed({
    $timer.Stop()
    $fastTimer.Stop()
    Save-Settings
    try { $script:mutex.ReleaseMutex() } catch { }
})

$app = New-Object System.Windows.Application
$app.Run($script:window) | Out-Null
