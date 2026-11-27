# YouTube Music taskbar pill (Windows 10 1809+ / Windows 11, Windows PowerShell 5.1)
$ErrorActionPreference = 'Stop'
$logFile = Join-Path $PSScriptRoot 'error.log'

try {

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Runtime.WindowsRuntime

$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'YTMTaskbarPill', [ref]$created)
if (-not $created) { exit }

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class PillNative {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int Size; public RECT Monitor, Work; public int Flags; }
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern int GetWindowLong(IntPtr h, int i);
    [DllImport("user32.dll")] static extern int SetWindowLong(IntPtr h, int i, int v);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr h, uint f);
    [DllImport("user32.dll")] static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO i);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string c, string t);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] static extern IntPtr SetWindowLongPtr(IntPtr h, int i, IntPtr v);

    public static IntPtr Taskbar() { return FindWindow("Shell_TrayWnd", null); }
    // An owned window always stays above its owner, so the taskbar cannot cover the pill
    public static void Attach(IntPtr pill) { SetWindowLongPtr(pill, -8, Taskbar()); }
    // Keeps the pill centred in the taskbar, 'offset' pixels from its left edge. Returns the offset used.
    public static int Dock(IntPtr pill, int offset) {
        RECT t, p;
        if (!GetWindowRect(Taskbar(), out t) || !GetWindowRect(pill, out p)) return offset;
        int w = p.R - p.L, h = p.B - p.T;
        if (t.R - t.L < t.B - t.T) return offset;
        offset = Math.Max(0, Math.Min(offset, t.R - t.L - w));
        int x = t.L + offset, y = t.T + (t.B - t.T - h) / 2;
        if (x != p.L || y != p.T) SetWindowPos(pill, IntPtr.Zero, x, y, 0, 0, 0x15);
        return offset;
    }
    public static int OffsetOf(IntPtr pill) {
        RECT t, p;
        GetWindowRect(Taskbar(), out t); GetWindowRect(pill, out p);
        return p.L - t.L;
    }

    // Tool window + no-activate: hidden from Alt+Tab and never steals focus
    public static void MakeOverlay(IntPtr h) { SetWindowLong(h, -20, GetWindowLong(h, -20) | 0x80 | 0x08000000); }
    public static void Raise(IntPtr h) { SetWindowPos(h, new IntPtr(-1), 0, 0, 0, 0, 0x13); }
    public static bool FullscreenOn(IntPtr pill) {
        IntPtr f = GetForegroundWindow();
        if (f == IntPtr.Zero || f == pill) return false;
        var s = new StringBuilder(128); GetClassName(f, s, 128);
        string c = s.ToString();
        if (c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd") return false;
        IntPtr m = MonitorFromWindow(f, 2);
        if (m != MonitorFromWindow(pill, 2)) return false;
        var i = new MONITORINFO(); i.Size = Marshal.SizeOf(typeof(MONITORINFO));
        RECT r;
        if (!GetMonitorInfo(m, ref i) || !GetWindowRect(f, out r)) return false;
        return r.L <= i.Monitor.L && r.T <= i.Monitor.T && r.R >= i.Monitor.R && r.B >= i.Monitor.B;
    }
}
"@

# ---------- Windows media session API ----------
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType = WindowsRuntime]
$null = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.IRandomAccessStreamWithContentType, Windows.Storage.Streams, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.IInputStream, Windows.Storage.Streams, ContentType = WindowsRuntime]

$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]

function Await($op, [type]$type) {
    $task = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
    if ($task.Wait(2000)) { return $task.Result }
    return $null
}

$managerType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager]
$propsType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties]
$manager = Await ($managerType::RequestAsync()) $managerType
if (-not $manager) { throw 'Could not reach the Windows media controls.' }

# Picks the session most likely to be YouTube Music
function Get-MusicSession {
    $best = $null; $bestScore = 0
    foreach ($s in $manager.GetSessions()) {
        try {
            $id = $s.SourceAppUserModelId
            if ($id -match 'youtube|ytmdesktop|ytmd|cinhimbnkkaeohfgghhklpknlkffjgod') { $score = 100 }
            elseif ($id -match 'chrome|msedge|firefox|308046B0AF4A39CB|brave|opera|vivaldi|zen') { $score = 10 }
            else { continue }
            $p = Await ($s.TryGetMediaPropertiesAsync()) $propsType
            if (-not $p -or -not $p.Title) { continue }
            if ($p.AlbumTitle) { $score += 20 }
            if ($p.Artist) { $score += 5 }
            if ([string]$s.GetPlaybackInfo().PlaybackStatus -eq 'Playing') { $score += 8 }
            if ($score -gt $bestScore) { $bestScore = $score; $best = @{ Session = $s; Props = $p } }
        } catch { }
    }
    return $best
}

function Get-Art($props) {
    if (-not $props.Thumbnail) { return $null }
    try {
        $ras = Await ($props.Thumbnail.OpenReadAsync()) ([Windows.Storage.Streams.IRandomAccessStreamWithContentType])
        $method = [System.IO.WindowsRuntimeStreamExtensions].GetMethod('AsStreamForRead', [type[]]@([Windows.Storage.Streams.IInputStream]))
        $stream = $method.Invoke($null, @($ras))
        $mem = New-Object System.IO.MemoryStream
        $stream.CopyTo($mem); $mem.Position = 0
        $img = New-Object System.Windows.Media.Imaging.BitmapImage
        $img.BeginInit(); $img.CacheOption = 'OnLoad'; $img.StreamSource = $mem; $img.EndInit(); $img.Freeze()
        $stream.Dispose(); $mem.Dispose()
        return $img
    } catch { return $null }
}

# ---------- UI ----------
function New-Window([string]$xaml) {
    $reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
    return [Windows.Markup.XamlReader]::Load($reader)
}

$pill = New-Window @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" Topmost="True"
        ShowInTaskbar="False" ShowActivated="False" ResizeMode="NoResize" Width="240" Height="40">
  <Border x:Name="Body" CornerRadius="20" Background="#F21C1C1F" BorderBrush="#33FFFFFF" BorderThickness="1" Cursor="Hand">
    <Grid Margin="4,0,14,0">
      <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
      <Grid Width="30" Height="30">
        <Ellipse Fill="#FFE0213A"/>
        <TextBlock Text="&#xE8D6;" FontFamily="Segoe MDL2 Assets" Foreground="White" FontSize="14" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        <Ellipse x:Name="Art"/>
      </Grid>
      <StackPanel Grid.Column="1" Margin="9,0,0,0" VerticalAlignment="Center">
        <TextBlock x:Name="Title" Text="Nothing playing" Foreground="White" FontSize="12" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
        <TextBlock x:Name="Artist" Text="YouTube Music" Foreground="#FFAAAAB2" FontSize="10" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
"@

$fly = New-Window @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" Topmost="True"
        ShowInTaskbar="False" ShowActivated="False" ResizeMode="NoResize" Width="300" Height="196">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="Width" Value="40"/>
      <Setter Property="Height" Value="40"/>
      <Setter Property="Margin" Value="10,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" CornerRadius="20" Background="{TemplateBinding Background}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#33FFFFFF"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.6"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.3"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border x:Name="Card" CornerRadius="16" Background="#F81C1C1F" BorderBrush="#33FFFFFF" BorderThickness="1" Padding="16">
    <Border.RenderTransform><TranslateTransform x:Name="Slide"/></Border.RenderTransform>
    <StackPanel>
      <Grid Height="64">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
        <Border Width="64" Height="64" CornerRadius="10" Background="#FF33333A">
          <Border x:Name="BigArt" CornerRadius="10"/>
        </Border>
        <StackPanel Grid.Column="1" Margin="12,0,0,0" VerticalAlignment="Center">
          <TextBlock x:Name="FTitle" Text="Nothing playing" Foreground="White" FontSize="14" FontWeight="SemiBold" TextWrapping="Wrap" TextTrimming="CharacterEllipsis" MaxHeight="40"/>
          <TextBlock x:Name="FArtist" Foreground="#FFAAAAB2" FontSize="12" Margin="0,3,0,0" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
      </Grid>
      <ProgressBar x:Name="Progress" Height="4" Margin="0,16,0,6" Maximum="1" BorderThickness="0" Background="#33FFFFFF" Foreground="#FFFF3B55"/>
      <Grid>
        <TextBlock x:Name="Elapsed" Text="0:00" Foreground="#FFAAAAB2" FontSize="11" HorizontalAlignment="Left"/>
        <TextBlock x:Name="Total" Text="--:--" Foreground="#FFAAAAB2" FontSize="11" HorizontalAlignment="Right"/>
      </Grid>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Center" Margin="0,6,0,0">
        <Button x:Name="Prev" Content="&#xE892;" ToolTip="Previous track"/>
        <Button x:Name="Play" Content="&#xE768;" ToolTip="Play / pause"/>
        <Button x:Name="Next" Content="&#xE893;" ToolTip="Next track"/>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
"@

$ui = @{}
foreach ($n in 'Body','Art','Title','Artist') { $ui[$n] = $pill.FindName($n) }
foreach ($n in 'Card','Slide','BigArt','FTitle','FArtist','Progress','Elapsed','Total','Prev','Play','Next') { $ui[$n] = $fly.FindName($n) }

$script:session = $null
$script:trackKey = ''
$script:artTries = 0
$script:away = 0
$script:down = $null

function Format-Time([TimeSpan]$t) {
    if ($t.TotalHours -ge 1) { return '{0}:{1:00}:{2:00}' -f [math]::Floor($t.TotalHours), $t.Minutes, $t.Seconds }
    return '{0}:{1:00}' -f [math]::Floor($t.TotalMinutes), $t.Seconds
}

function Set-Art($img) {
    if ($img) {
        $brush = New-Object System.Windows.Media.ImageBrush $img
        $brush.Stretch = 'UniformToFill'
        $ui.Art.Fill = $brush; $ui.BigArt.Background = $brush
    } else {
        $ui.Art.Fill = $null; $ui.BigArt.Background = $null
    }
}

function Update-Media {
    $found = Get-MusicSession
    if (-not $found) {
        $script:session = $null; $script:trackKey = ''
        $ui.Title.Text = 'Nothing playing'; $ui.Artist.Text = 'YouTube Music'
        $ui.FTitle.Text = 'Nothing playing'; $ui.FArtist.Text = 'Play something in YouTube Music'
        $ui.Elapsed.Text = '0:00'; $ui.Total.Text = '--:--'; $ui.Progress.Value = 0
        $ui.Play.Content = [string][char]0xE768
        $ui.Prev.IsEnabled = $false; $ui.Play.IsEnabled = $false; $ui.Next.IsEnabled = $false
        $pill.ToolTip = $null
        Set-Art $null
        return
    }
    $s = $found.Session; $p = $found.Props
    $script:session = $s

    $key = "$($p.Title)|$($p.Artist)"
    if ($key -ne $script:trackKey) {
        $script:trackKey = $key; $script:artTries = 6
        $ui.Title.Text = $p.Title; $ui.FTitle.Text = $p.Title
        $ui.Artist.Text = $p.Artist; $ui.FArtist.Text = $p.Artist
        $pill.ToolTip = "$($p.Title) - $($p.Artist)"
        Set-Art $null
    }
    # Cover art can arrive a moment after the title, so re-read it a few times
    if ($script:artTries -gt 0) {
        $script:artTries--
        $img = Get-Art $p
        if ($img) { Set-Art $img }
    }

    $info = $s.GetPlaybackInfo()
    $playing = [string]$info.PlaybackStatus -eq 'Playing'
    $ui.Play.Content = [string][char]$(if ($playing) { 0xE769 } else { 0xE768 })
    $ui.Play.IsEnabled = $true
    $ui.Prev.IsEnabled = $info.Controls.IsPreviousEnabled
    $ui.Next.IsEnabled = $info.Controls.IsNextEnabled

    $tl = $s.GetTimelineProperties()
    $length = $tl.EndTime - $tl.StartTime
    if ($length.TotalSeconds -gt 0) {
        $pos = $tl.Position - $tl.StartTime
        # Browsers report position only now and then; count forward in between
        if ($playing -and $tl.LastUpdatedTime.Year -gt 2000) { $pos += [DateTimeOffset]::Now - $tl.LastUpdatedTime }
        $secs = [math]::Max(0, [math]::Min($pos.TotalSeconds, $length.TotalSeconds))
        $ui.Elapsed.Text = Format-Time ([TimeSpan]::FromSeconds([math]::Floor($secs)))
        $ui.Total.Text = Format-Time $length
        $ui.Progress.Value = $secs / $length.TotalSeconds
    } else {
        $ui.Elapsed.Text = '0:00'; $ui.Total.Text = '--:--'; $ui.Progress.Value = 0
    }
}

function Invoke-Media([string]$action) {
    if (-not $script:session) { return }
    try {
        switch ($action) {
            'prev' { $op = $script:session.TrySkipPreviousAsync() }
            'play' { $op = $script:session.TryTogglePlayPauseAsync() }
            'next' { $op = $script:session.TrySkipNextAsync() }
        }
        $null = Await $op ([bool])
    } catch { }
}

# ---------- Positioning and pop-out ----------
$configFile = Join-Path $PSScriptRoot 'position.json'
$script:offset = 12
$script:dragging = $false
$script:quit = $false
if (Test-Path $configFile) {
    try {
        $c = Get-Content $configFile -Raw | ConvertFrom-Json
        if ($null -ne $c.Offset) { $script:offset = [int]$c.Offset }
    } catch { }
}

function Set-Dock {
    if (-not $script:dragging) { $script:offset = [PillNative]::Dock($helper.Handle, $script:offset) }
}

function Show-Flyout {
    $work = [Windows.SystemParameters]::WorkArea
    $x = $pill.Left + ($pill.Width - $fly.Width) / 2
    $minX = [Windows.SystemParameters]::VirtualScreenLeft
    $maxX = $minX + [Windows.SystemParameters]::VirtualScreenWidth - $fly.Width
    $fly.Left = [math]::Max($minX + 8, [math]::Min($x, $maxX - 8))
    # Open above the pill, or below it if the taskbar is at the top
    $above = $pill.Top - $fly.Height - 10
    if ($above -ge $work.Top) { $fly.Top = $above; $from = 16 } else { $fly.Top = $pill.Top + $pill.Height + 10; $from = -16 }
    $script:away = 0
    $fly.Show()
    $time = New-Object Windows.Duration ([TimeSpan]::FromMilliseconds(180))
    $slide = New-Object Windows.Media.Animation.DoubleAnimation($from, 0, $time)
    $slide.EasingFunction = New-Object Windows.Media.Animation.CubicEase
    $ui.Slide.BeginAnimation([Windows.Media.TranslateTransform]::YProperty, $slide)
    $fade = New-Object Windows.Media.Animation.DoubleAnimation(0, 1, $time)
    $ui.Card.BeginAnimation([Windows.UIElement]::OpacityProperty, $fade)
}

$ui.Prev.Add_Click({ Invoke-Media 'prev' })
$ui.Play.Add_Click({ Invoke-Media 'play' })
$ui.Next.Add_Click({ Invoke-Media 'next' })

# Click opens the pop-out, click-and-drag moves the pill
$ui.Body.Add_MouseLeftButtonDown({
    param($sender, $e)
    $script:down = $e.GetPosition($pill)
})
$ui.Body.Add_MouseMove({
    param($sender, $e)
    if ($null -eq $script:down -or $e.LeftButton -ne 'Pressed') { return }
    $now = $e.GetPosition($pill)
    if ([math]::Abs($now.X - $script:down.X) + [math]::Abs($now.Y - $script:down.Y) -gt 5) {
        $script:down = $null
        $fly.Hide()
        $script:dragging = $true
        try { $pill.DragMove() } finally { $script:dragging = $false }
        # Snap back into the taskbar at the new horizontal spot
        $script:offset = [PillNative]::OffsetOf($helper.Handle)
        Set-Dock
        @{ Offset = $script:offset } | ConvertTo-Json | Set-Content $configFile
    }
})
$ui.Body.Add_MouseLeftButtonUp({
    if ($null -eq $script:down) { return }
    $script:down = $null
    if ($fly.IsVisible) { $fly.Hide() } else { Show-Flyout }
})

# ---------- Right-click menu ----------
$startupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'YTM Taskbar Pill.lnk'
$menu = New-Object Windows.Controls.ContextMenu

$startItem = New-Object Windows.Controls.MenuItem
$startItem.Header = 'Start with Windows'
$startItem.IsCheckable = $true
$startItem.IsChecked = Test-Path $startupLink
$startItem.Add_Click({
    if ($startItem.IsChecked) {
        $link = (New-Object -ComObject WScript.Shell).CreateShortcut($startupLink)
        $link.TargetPath = "$env:SystemRoot\System32\conhost.exe"
        $link.Arguments = "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File `"$PSCommandPath`""
        $link.Save()
    } elseif (Test-Path $startupLink) { Remove-Item $startupLink }
})
$null = $menu.Items.Add($startItem)

$resetItem = New-Object Windows.Controls.MenuItem
$resetItem.Header = 'Reset position'
$resetItem.Add_Click({
    $fly.Hide(); $script:offset = 12; Set-Dock
    if (Test-Path $configFile) { Remove-Item $configFile }
})
$null = $menu.Items.Add($resetItem)

$exitItem = New-Object Windows.Controls.MenuItem
$exitItem.Header = 'Exit'
$exitItem.Add_Click({ $script:quit = $true; $pill.Close() })
$null = $menu.Items.Add($exitItem)
$menu.Add_Opened({ $null = $pill.Activate() })
$ui.Body.ContextMenu = $menu

# ---------- Run ----------
$helper = New-Object Windows.Interop.WindowInteropHelper $pill
$flyHelper = New-Object Windows.Interop.WindowInteropHelper $fly
$pill.Add_SourceInitialized({
    [PillNative]::MakeOverlay($helper.Handle)
    [PillNative]::Attach($helper.Handle)
})
$fly.Add_SourceInitialized({ [PillNative]::MakeOverlay($flyHelper.Handle) })

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(500)
$timer.Add_Tick({
    try {
        if ([PillNative]::Taskbar() -ne $script:tray) { $timer.Stop(); $pill.Dispatcher.InvokeShutdown(); return }
        Set-Dock
        if ([PillNative]::FullscreenOn($helper.Handle)) {
            $fly.Hide(); $pill.Opacity = 0; $pill.IsHitTestVisible = $false
            return
        }
        $pill.Opacity = 1; $pill.IsHitTestVisible = $true
        # The taskbar covers other windows when clicked, so keep moving back on top
        if (-not $menu.IsOpen) {
            [PillNative]::Raise($helper.Handle)
            if ($fly.IsVisible) { [PillNative]::Raise($flyHelper.Handle) }
        }
        Update-Media
        # Tuck the pop-out away about 2 seconds after the mouse leaves
        if ($fly.IsVisible) {
            if ($pill.IsMouseOver -or $fly.IsMouseOver) { $script:away = 0 } else { $script:away++ }
            if ($script:away -ge 4) { $fly.Hide() }
        }
    } catch {
        Add-Content $logFile "$(Get-Date -Format s) $($_.Exception.Message)"
    }
})

$pill.Add_Closed({ $timer.Stop(); $fly.Close(); $pill.Dispatcher.InvokeShutdown() })

# At sign-in the taskbar may not exist yet
while ([PillNative]::Taskbar() -eq [IntPtr]::Zero) { Start-Sleep -Seconds 1 }
$script:tray = [PillNative]::Taskbar()
$pill.Show()
Set-Dock
Update-Media
$timer.Start()
[Windows.Threading.Dispatcher]::Run()

# If Explorer restarts, the taskbar takes the pill with it, so start again
if (-not $script:quit) {
    $mutex.Dispose()
    Start-Sleep -Seconds 3
    Start-Process "$env:SystemRoot\System32\conhost.exe" "--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File `"$PSCommandPath`""
}

} catch {
    Add-Content $logFile "$(Get-Date -Format s) $($_ | Out-String)"
    Add-Type -AssemblyName PresentationFramework
    $null = [Windows.MessageBox]::Show("The pill could not run:`n`n$($_.Exception.Message)", 'YTM Taskbar Pill')
}
