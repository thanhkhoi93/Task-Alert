param([switch]$Minimized)
# =====================================================================
#  Task Alert - task reminders that flash red in the corner of the screen
#  Run: double-click "Chay TaskAlert.bat"
# =====================================================================

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing

$script:scriptPath = $PSCommandPath

# English calendar, week starts Monday, dates shown as dd/MM/yyyy
try {
    $en = [Globalization.CultureInfo]::GetCultureInfo('en-US').Clone()
    $en.DateTimeFormat.FirstDayOfWeek = [DayOfWeek]::Monday
    $en.DateTimeFormat.ShortDatePattern = 'dd/MM/yyyy'
    [System.Threading.Thread]::CurrentThread.CurrentCulture = $en
    [System.Threading.Thread]::CurrentThread.CurrentUICulture = $en
} catch {}

# ---------- Single instance; launching again brings the running window up ----------
$createdNew = $false
$instSuffix = if ($env:TASKALERT_DATA) { '_' + [Math]::Abs($env:TASKALERT_DATA.ToLower().GetHashCode()) } else { '' }
$script:mutex = New-Object System.Threading.Mutex($true, "Local\TaskAlertApp_SingleInstance$instSuffix", [ref]$createdNew)
$script:showEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, "Local\TaskAlertApp_Show$instSuffix")
if (-not $createdNew) {
    [void]$script:showEvent.Set()
    exit
}

# ---------- Data ----------
$script:dataDir = if ($env:TASKALERT_DATA) { $env:TASKALERT_DATA } else { Join-Path $env:APPDATA 'TaskAlert' }
New-Item -ItemType Directory -Force -Path $script:dataDir | Out-Null
$script:dataFile = Join-Path $script:dataDir 'tasks.json'
$script:logFile  = Join-Path $script:dataDir 'error.log'
$script:culture  = [Globalization.CultureInfo]::InvariantCulture
$script:fmt      = 'yyyy-MM-ddTHH:mm:ss'
$script:tasks    = New-Object System.Collections.ArrayList
$script:alertWindows = @{}
$script:alertOrder   = New-Object System.Collections.ArrayList
$script:exiting  = $false
$script:balloonShown = $false
$script:tick = 0
$script:flashOn = $false

function Write-Log($msg) {
    try { Add-Content -Path $script:logFile -Value ("[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg) -Encoding UTF8 } catch {}
}

function Get-TaskDate($s) {
    if ($s -is [datetime]) { return $s }
    return [datetime]::ParseExact([string]$s, $script:fmt, $script:culture)
}
function Format-TaskDate([datetime]$d) { return $d.ToString($script:fmt, $script:culture) }
# e.g. "Mon 07/12/2026  14:30"
function Format-Show([datetime]$d) { return $d.ToString('ddd dd/MM/yyyy  HH:mm', $script:culture) }

# Workdays: Saturday & Sunday are skipped
function Test-Weekend([datetime]$d) { return ($d.DayOfWeek -eq 'Saturday' -or $d.DayOfWeek -eq 'Sunday') }
function Get-Workday([datetime]$d) {
    while (Test-Weekend $d) { $d = $d.AddDays(1) }
    return $d
}
function Add-Workdays([datetime]$d, [int]$n) {
    for ($i = 0; $i -lt $n; $i++) { $d = Get-Workday $d.AddDays(1) }
    return $d
}

# ---------- Repeating tasks: '' (none), 'workday', 'daily', 'weekly' ----------
# 'hours:N' = every N hours from the start time until 22:00, then again next day at the start time
$script:hourlyDayEnd = 22
function Get-RepeatHours([string]$r) { if ($r -match '^hours:(\d+)$') { return [int]$Matches[1] } return 0 }
function Get-RepeatLabel([string]$r) {
    $n = Get-RepeatHours $r
    if ($n) { return "Every $n hour$(if ($n -gt 1) { 's' })" }
    switch ($r) { 'workday' { 'Every workday' } 'daily' { 'Every day' } 'weekly' { 'Every week' } default { '' } }
}
function Test-Repeat($t) { return [bool]([string]$t.Repeat) }

# Next time after $after. Daily/weekly keep the same clock time.
# Hourly: $startMin = minutes after midnight of the first reminder of each day.
function Get-NextOccurrence([datetime]$dl, [string]$r, [datetime]$after, [int]$startMin = -1) {
    $n = Get-RepeatHours $r
    if ($startMin -lt 0) { $startMin = $dl.Hour * 60 + $dl.Minute }
    $d = $dl
    do {
        if ($n) {
            $c = $d.AddHours($n)
            # Past 22:00 (or past midnight): wait until tomorrow's start time
            if ($c.Date -ne $d.Date -or $c -gt $d.Date.AddHours($script:hourlyDayEnd)) {
                $c = $d.Date.AddDays(1).AddMinutes($startMin)
            }
            # Far behind (PC was off for days): jump straight to today
            if ($c -lt $after.Date) { $c = $after.Date.AddMinutes($startMin) }
            $d = $c
        } else {
            switch ($r) {
                'workday' { $d = Get-Workday $d.AddDays(1) }
                'daily'   { $d = $d.AddDays(1) }
                'weekly'  { $d = $d.AddDays(7) }
                default   { return $null }
            }
        }
    } while ($d -le $after)
    return $d
}

function Format-Span([TimeSpan]$ts) {
    $neg = $ts.TotalSeconds -lt 0
    if ($neg) { $ts = $ts.Negate() }
    if ($ts.TotalDays -ge 1)        { $s = '{0}d {1}h' -f [int][math]::Floor($ts.TotalDays), $ts.Hours }
    elseif ($ts.TotalHours -ge 1)   { $s = '{0}h {1}m' -f $ts.Hours, $ts.Minutes }
    elseif ($ts.TotalMinutes -ge 1) { $s = '{0}m' -f $ts.Minutes }
    else { $s = '< 1m' }
    if ($neg) { return "Overdue by $s" } else { return "$s left" }
}

# =====================================================================
#  Quick add: understand text like "Send report tomorrow 15:00", "Meeting mon 9:30"
#  Returns @{ Name; Deadline (or $null); Notes }
# =====================================================================
$script:rxOpt = [Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:dayMap = @{
    'monday' = 1; 'mon' = 1; 't2' = 1; '2' = 1
    'tuesday' = 2; 'tues' = 2; 'tue' = 2; 't3' = 2; '3' = 2
    'wednesday' = 3; 'wed' = 3; 't4' = 3; '4' = 3
    'thursday' = 4; 'thurs' = 4; 'thur' = 4; 'thu' = 4; 't5' = 4; '5' = 4
    'friday' = 5; 'fri' = 5; 't6' = 5; '6' = 5
    'saturday' = 6; 'sat' = 6; 't7' = 6; '7' = 6
    'sunday' = 0; 'sun' = 0; 'cn' = 0
}

function Remove-Match([string]$s, $m) { return $s.Remove($m.Index, $m.Length).Insert($m.Index, ' ') }

function ConvertFrom-QuickText([string]$text, [datetime]$now = (Get-Date), [bool]$personal = $false) {
    $o = $script:rxOpt
    $s = " $text "
    $date = $null; $hour = $null; $min = 0; $exact = $null
    $notes = New-Object System.Collections.ArrayList

    # --- relative: "in 30m", "in 2h", "in 3 days" ---
    $m = [regex]::Match($s, '\bin\s+(\d{1,3})\s*(minutes?|mins?|m|hours?|hrs?|h|days?|d)\b', $o)
    if ($m.Success) {
        $n = [int]$m.Groups[1].Value
        $u = $m.Groups[2].Value.ToLower()
        if ($u.StartsWith('m')) { $exact = $now.AddMinutes($n) }
        elseif ($u.StartsWith('h')) { $exact = $now.AddHours($n) }
        else { $date = $now.Date.AddDays($n) }
        $s = Remove-Match $s $m
    }

    # --- time: "3pm", "3:30 pm", "15:00", "9h30", "15h", "noon" ---
    if (-not $exact) {
        $m = [regex]::Match($s, '\b(1[0-2]|0?[1-9])(?::([0-5]\d))?\s*(am|pm)\b', $o)
        if ($m.Success) {
            $h = [int]$m.Groups[1].Value % 12
            if ($m.Groups[3].Value.ToLower() -eq 'pm') { $h += 12 }
            $hour = $h; $min = if ($m.Groups[2].Success) { [int]$m.Groups[2].Value } else { 0 }
            $s = Remove-Match $s $m
        } else {
            $m = [regex]::Match($s, '(?<![\d/])\b([01]?\d|2[0-3])[:h]([0-5]\d)\b', $o)
            if (-not $m.Success) { $m = [regex]::Match($s, '(?<![\d/])\b([01]?\d|2[0-3])h\b', $o) }
            if ($m.Success) {
                $hour = [int]$m.Groups[1].Value
                $min = if ($m.Groups[2].Success) { [int]$m.Groups[2].Value } else { 0 }
                $s = Remove-Match $s $m
            } else {
                $m = [regex]::Match($s, '\b(noon|trưa)\b', $o)
                if ($m.Success) { $hour = 12; $min = 0; $s = Remove-Match $s $m }
            }
        }
    }

    # --- date ---
    if (-not $exact -and -not $date) {
        $m = [regex]::Match($s, '(?<![\d:])(\d{1,2})[/-](\d{1,2})(?:[/-](\d{2,4}))?(?![\d:])', $o)
        if ($m.Success) {
            try {
                $dd = [int]$m.Groups[1].Value; $mm = [int]$m.Groups[2].Value
                if ($m.Groups[3].Success) {
                    $yy = [int]$m.Groups[3].Value; if ($yy -lt 100) { $yy += 2000 }
                    $date = New-Object DateTime($yy, $mm, $dd)
                } else {
                    $date = New-Object DateTime($now.Year, $mm, $dd)
                    if ($date -lt $now.Date) { $date = $date.AddYears(1) }
                }
                $s = Remove-Match $s $m
            } catch { $date = $null }
        }
    }
    if (-not $exact -and -not $date) {
        $rules = @(
            @{ rx = '\b(today|tod|tonight)\b|hôm nay|\bhnay\b';               kind = 'today' }
            @{ rx = '\b(tomorrow|tmrw|tmr|tmw)\b|ngày mai|\bmai\b';           kind = 'tomorrow' }
            @{ rx = '\bend of (the )?week\b|\beow\b|cuối tuần';              kind = 'eow' }
            @{ rx = '\bnext week\b|tuần sau|tuần tới';                        kind = 'nextweek' }
            @{ rx = '\b(?:next\s+)?(monday|mon|tuesday|tues|tue|wednesday|wed|thursday|thurs|thur|thu|friday|fri|saturday|sat|sunday|sun|t[2-7]|cn)\b|thứ\s*([2-7])|(chủ\s*nhật)'; kind = 'weekday' }
        )
        foreach ($r in $rules) {
            $m = [regex]::Match($s, $r.rx, $o)
            if (-not $m.Success) { continue }
            switch ($r.kind) {
                'today'    { $date = $now.Date }
                'tomorrow' { $date = $now.Date.AddDays(1) }
                'eow' {
                    $date = $now.Date
                    while ($date.DayOfWeek -ne 'Friday') { $date = $date.AddDays(1) }
                    if ($null -eq $hour) { $hour = 17; $min = 0 }
                }
                'nextweek' {
                    $date = $now.Date.AddDays(1)
                    while ($date.DayOfWeek -ne 'Monday') { $date = $date.AddDays(1) }
                }
                'weekday' {
                    $key = if ($m.Groups[1].Success) { $m.Groups[1].Value.ToLower() }
                           elseif ($m.Groups[2].Success) { $m.Groups[2].Value } else { 'cn' }
                    $target = $script:dayMap[$key]
                    $date = $now.Date.AddDays(1)
                    while ([int]$date.DayOfWeek -ne $target) { $date = $date.AddDays(1) }
                }
            }
            $s = Remove-Match $s $m
            break
        }
    }

    # --- combine ---
    $dl = $null
    if ($exact) { $dl = $exact.AddSeconds(-$exact.Second) }
    elseif ($date -or $null -ne $hour) {
        if (-not $date) {
            # Only a time: today if still ahead, otherwise tomorrow
            $date = $now.Date
            if ($date.AddHours($hour).AddMinutes($min) -le $now) { $date = $date.AddDays(1) }
        }
        if ($null -eq $hour) { $hour = 17; $min = 0; [void]$notes.Add('no time given, using 17:00') }
        $dl = $date.AddHours($hour).AddMinutes($min)
    }
    # Work tasks: keep the deadline inside working hours 08:00-17:59 on workdays (personal reminders: any time)
    if ($personal) { }
    elseif ($dl -and $dl.Hour -lt 8) {
        $dl = $dl.Date.AddHours(8); [void]$notes.Add('before work hours, set to 08:00')
    } elseif ($dl -and $dl.Hour -gt 17) {
        $dl = $dl.Date.AddHours(17); [void]$notes.Add('after work hours, set to 17:00')
        if ($dl -le $now) { $dl = (Add-Workdays $now.Date 1).AddHours(8); [void]$notes.Add('so next workday 08:00') }
    }
    if (-not $personal -and $dl -and (Test-Weekend $dl)) {
        $dl = (Get-Workday $dl.Date).AddHours($dl.Hour).AddMinutes($dl.Minute)
        [void]$notes.Add('weekend, moved to Monday')
    }

    # --- task name = whatever is left, minus filler words at the edges ---
    $name = ($s -replace '\s+', ' ').Trim()
    $filler = '^(at|by|on|due|before|until|from|starting|lúc|vào|trước|từ)\s+|\s+(at|by|on|due|before|until|from|starting|lúc|vào|trước|từ)$|^(at|by|on|lúc|vào)$'
    do {
        $prev = $name
        $name = ([regex]::Replace($name, $filler, '', $o)).Trim(' ', ',', '-', ';', ':', '.')
    } while ($name -ne $prev)

    return @{ Name = $name; Deadline = $dl; Notes = @($notes) }
}

function Load-Tasks {
    $script:tasks.Clear()
    if (-not (Test-Path $script:dataFile)) { return }
    try {
        $raw = [IO.File]::ReadAllText($script:dataFile, [Text.Encoding]::UTF8)
        if ($raw.Trim()) {
            $arr = ConvertFrom-Json $raw
            foreach ($t in $arr) {
                # Tolerate a list nested inside the list (flatten it)
                $items = if ($t -and $t.PSObject.Properties['value'] -and -not $t.PSObject.Properties['Id']) { @($t.value) } else { @($t) }
                foreach ($x in $items) { if ($x -and $x -isnot [array] -and $x.Id -is [string]) { [void]$script:tasks.Add($x) } }
            }
        }
    } catch {
        Write-Log "Load failed: $_"
        Copy-Item $script:dataFile ($script:dataFile + '.broken') -Force -ErrorAction SilentlyContinue
    }
}

function Save-Tasks {
    try {
        $json = ConvertTo-Json -InputObject @($script:tasks) -Depth 5
        $tmp = $script:dataFile + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
        Move-Item $tmp $script:dataFile -Force
    } catch { Write-Log "Save failed: $_" }
}

function Find-Task($id) {
    foreach ($t in $script:tasks) { if ($t.Id -eq $id) { return $t } }
    return $null
}

# Roll a repeating task forward to its next time; returns the new time
function Move-TaskToNextRepeat($t) {
    $dl = Get-TaskDate $t.Deadline
    $startMin = if ($t.PSObject.Properties['RepeatStart'] -and $null -ne $t.RepeatStart) { [int]$t.RepeatStart } else { -1 }
    $next = Get-NextOccurrence $dl ([string]$t.Repeat) (Get-Date) $startMin
    if (-not $next) { return $null }
    $gap = [math]::Max(0, [int]$t.AlertMinutes)
    $t.Deadline = Format-TaskDate $next
    $t.AlertAt = Format-TaskDate ($next.AddMinutes(-$gap))
    $t.Fired = $false
    $t.DeadlineFired = ($gap -eq 0)
    $t.Done = $false
    return $next
}

function Get-AlertLabel($t) {
    $m = [int]$t.AlertMinutes
    if ($m -lt 0) { return (Get-TaskDate $t.AlertAt).ToString('ddd dd/MM HH:mm', $script:culture) }
    if ($m -eq 0) { return 'At deadline' }
    if ($m -lt 60) { return "$m min before" }
    if ($m -lt 1440) { $h = [int]($m / 60); return "$h hr$(if ($h -gt 1) { 's' }) before" }
    $d = [int]($m / 1440); return "$d day$(if ($d -gt 1) { 's' }) before"
}

# ---------- Red-dot icon for the system tray ----------
function New-AppBitmap([int]$size = 32) {
    $bmp = New-Object System.Drawing.Bitmap $size, $size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $k = $size / 32.0
    $g.ScaleTransform($k, $k)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(211, 47, 47))), 1, 1, 30, 30)
    $g.FillRectangle([System.Drawing.Brushes]::White, 14, 6, 4, 14)
    $g.FillEllipse([System.Drawing.Brushes]::White, 13, 22, 6, 6)
    $g.Dispose()
    return $bmp
}
function New-AppIcon { return [System.Drawing.Icon]::FromHandle((New-AppBitmap 32).GetHicon()) }

# Write a sharp .ico file (PNG inside) for shortcuts
function Save-AppIconFile([string]$path) {
    $ms = New-Object IO.MemoryStream
    $bmp = New-AppBitmap 256
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    $png = $ms.ToArray()
    $bw = New-Object IO.BinaryWriter ([IO.File]::Create($path))
    try {
        $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]1)          # header: 1 image
        $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0); $bw.Write([byte]0)  # 256x256
        $bw.Write([uint16]1); $bw.Write([uint16]32)                                # planes, bpp
        $bw.Write([uint32]$png.Length); $bw.Write([uint32]22)                      # size, offset
        $bw.Write($png)
    } finally { $bw.Close() }
}

# ======================= XAML: main window =======================
$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Task Alert" Width="980" Height="830" MinWidth="820" MinHeight="620"
        WindowStartupLocation="CenterScreen" Background="#F4F5F7"
        FontFamily="Segoe UI" FontSize="13">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="14,6"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
    <Style TargetType="TextBlock" x:Key="Label">
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Foreground" Value="#555"/>
      <Setter Property="Margin" Value="0,0,10,8"/>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
    <Style x:Key="QuickBtn" TargetType="Button">
      <Setter Property="Padding" Value="9,3"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Background" Value="#FFF3E0"/>
      <Setter Property="BorderBrush" Value="#FFB74D"/>
      <Setter Property="Foreground" Value="#B71C1C"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="TypeBtn" TargetType="RadioButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#CFD4DA"/>
      <Setter Property="Foreground" Value="#444"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="1.5" CornerRadius="15" Padding="14,4">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="WorkBtn" TargetType="RadioButton" BasedOn="{StaticResource TypeBtn}">
      <Style.Triggers>
        <Trigger Property="IsChecked" Value="True">
          <Setter Property="Background" Value="#C62828"/>
          <Setter Property="BorderBrush" Value="#B71C1C"/>
          <Setter Property="Foreground" Value="White"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="PersonalBtn" TargetType="RadioButton" BasedOn="{StaticResource TypeBtn}">
      <Style.Triggers>
        <Trigger Property="IsChecked" Value="True">
          <Setter Property="Background" Value="#1E88E5"/>
          <Setter Property="BorderBrush" Value="#1565C0"/>
          <Setter Property="Foreground" Value="White"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="DayButton" TargetType="CalendarDayButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CalendarDayButton">
            <Border x:Name="bg" Background="Transparent" BorderBrush="Transparent" BorderThickness="1"
                    CornerRadius="2" Margin="0.5" MinWidth="20" MinHeight="16">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" Margin="4,1"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bg" Property="Background" Value="#FFEBEE"/>
              </Trigger>
              <Trigger Property="IsToday" Value="True">
                <Setter TargetName="bg" Property="BorderBrush" Value="#C62828"/>
              </Trigger>
              <Trigger Property="IsInactive" Value="True">
                <Setter Property="Foreground" Value="#B0B0B0"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bg" Property="Background" Value="#C62828"/>
                <Setter Property="Foreground" Value="White"/>
              </Trigger>
              <Trigger Property="IsBlackedOut" Value="True">
                <Setter TargetName="bg" Property="Background" Value="#E6E6E6"/>
                <Setter TargetName="bg" Property="BorderBrush" Value="Transparent"/>
                <Setter Property="Foreground" Value="#A8A8A8"/>
                <Setter Property="Cursor" Value="No"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="BigCalendar" TargetType="Calendar">
      <Setter Property="CalendarDayButtonStyle" Value="{StaticResource DayButton}"/>
      <Setter Property="LayoutTransform">
        <Setter.Value>
          <ScaleTransform ScaleX="1.7" ScaleY="1.7"/>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="DatePicker">
      <Setter Property="CalendarStyle" Value="{StaticResource BigCalendar}"/>
      <Setter Property="FontSize" Value="14"/>
      <Setter Property="Padding" Value="4,3"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
  </Window.Resources>
  <Grid Margin="18">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <DockPanel Margin="0,0,0,12">
      <TextBlock x:Name="txtCount" DockPanel.Dock="Right" VerticalAlignment="Bottom" Foreground="#777"/>
      <TextBlock Text="Task Alert" FontSize="22" FontWeight="SemiBold" Foreground="#C62828"/>
    </DockPanel>

    <Border Grid.Row="1" Background="White" CornerRadius="8" BorderBrush="#E1E4E8" BorderThickness="1" Padding="16,16,16,12" Margin="0,0,0,12">
     <StackPanel>
      <Grid Margin="0,0,0,10">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="80"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <TextBlock Text="Quick add" FontWeight="SemiBold" Foreground="#C62828" VerticalAlignment="Top" Margin="0,7,10,0"/>
        <StackPanel Grid.Column="1">
          <TextBox x:Name="txtQuick" Padding="6,5" FontSize="14" BorderBrush="#E57373"/>
          <TextBlock x:Name="tbQuickHint" Foreground="#888" FontSize="12" Margin="2,3,0,0" TextWrapping="Wrap"/>
        </StackPanel>
      </Grid>
      <Separator Margin="0,0,0,12" Background="#EEE"/>
      <Grid Margin="0,0,0,10">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="80"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <TextBlock Text="Type" Foreground="#555" VerticalAlignment="Center"/>
        <StackPanel Grid.Column="1" Orientation="Horizontal">
          <RadioButton x:Name="rbWork" GroupName="taskType" Style="{StaticResource WorkBtn}" IsChecked="True"
                       ToolTip="Work task: red alert, Mon-Fri, 08-17">
            <StackPanel Orientation="Horizontal">
              <Ellipse Width="10" Height="10" Fill="#E53935" Stroke="White" StrokeThickness="1" Margin="0,0,7,0" VerticalAlignment="Center"/>
              <TextBlock Text="Work task"/>
            </StackPanel>
          </RadioButton>
          <RadioButton x:Name="rbPersonal" GroupName="taskType" Style="{StaticResource PersonalBtn}"
                       ToolTip="Personal reminder: blue alert, any day, any hour">
            <StackPanel Orientation="Horizontal">
              <Ellipse Width="10" Height="10" Fill="#1E88E5" Stroke="White" StrokeThickness="1" Margin="0,0,7,0" VerticalAlignment="Center"/>
              <TextBlock Text="Personal"/>
            </StackPanel>
          </RadioButton>
          <TextBlock x:Name="tbTypeHint" Foreground="#888" FontSize="12" VerticalAlignment="Center" Margin="6,0,0,0"/>
        </StackPanel>
      </Grid>
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="80"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <TextBlock Style="{StaticResource Label}" Text="Task"/>
        <DockPanel Grid.Column="1" Margin="0,0,0,8">
          <Button x:Name="btnCats" DockPanel.Dock="Right" Content="⚙" Padding="8,2" Margin="6,0,0,0" ToolTip="Add / rename / delete projects"/>
          <ComboBox x:Name="cbCategory" DockPanel.Dock="Right" Width="160"/>
          <TextBlock x:Name="lblProject" DockPanel.Dock="Right" Text="Project" Foreground="#555" VerticalAlignment="Center" Margin="14,0,8,0"/>
          <TextBox x:Name="txtName" Padding="6,4"/>
        </DockPanel>

        <TextBlock Grid.Row="1" Style="{StaticResource Label}" Text="Details" VerticalAlignment="Top" Margin="0,4,10,8"/>
        <StackPanel Grid.Row="1" Grid.Column="1" Margin="0,0,0,8">
          <TextBox x:Name="txtDetails" Padding="6,4" Height="58" AcceptsReturn="True"
                   TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
          <TextBlock x:Name="tbLinks" TextWrapping="Wrap" Margin="2,4,0,0" Visibility="Collapsed"/>
        </StackPanel>

        <TextBlock x:Name="lblDeadline" Grid.Row="2" Style="{StaticResource Label}" Text="Deadline"/>
        <StackPanel Grid.Row="2" Grid.Column="1" Orientation="Horizontal" Margin="0,0,0,8">
          <DatePicker x:Name="dpDeadline" Width="160" SelectedDateFormat="Short" ToolTip="Sat/Sun are days off and can't be picked"/>
          <ComboBox x:Name="cbHour" Width="60" Margin="10,0,4,0" ToolTip="Hour (working hours 08-17)"/>
          <TextBlock Text=":" VerticalAlignment="Center" FontWeight="Bold"/>
          <ComboBox x:Name="cbMinute" Width="60" Margin="4,0,0,0" ToolTip="Minute"/>
          <Button x:Name="qToday" Style="{StaticResource QuickBtn}" Content="Today 17:00" Margin="14,0,6,0" ToolTip="Today at 17:00"/>
          <Button x:Name="qTomorrow" Style="{StaticResource QuickBtn}" Content="Tomorrow" ToolTip="Next workday, keeps the time"/>
          <Button x:Name="qNextMon" Style="{StaticResource QuickBtn}" Content="Next Mon" ToolTip="Monday of next week, keeps the time"/>
          <Button x:Name="qEow" Style="{StaticResource QuickBtn}" Content="End of week" ToolTip="This Friday at 17:00"/>
        </StackPanel>

        <TextBlock Grid.Row="3" Style="{StaticResource Label}" Text="Remind"/>
        <StackPanel Grid.Row="3" Grid.Column="1" Orientation="Horizontal" Margin="0,0,0,12">
          <ComboBox x:Name="cbAlert" Width="190">
            <ComboBoxItem Tag="0" Content="At deadline"/>
            <ComboBoxItem Tag="30" Content="30 minutes before"/>
            <ComboBoxItem Tag="60" Content="1 hour before"/>
            <ComboBoxItem Tag="120" Content="2 hours before"/>
            <ComboBoxItem Tag="240" Content="4 hours before" IsSelected="True"/>
            <ComboBoxItem Tag="360" Content="6 hours before"/>
            <ComboBoxItem Tag="1440" Content="1 day before"/>
            <ComboBoxItem Tag="-1" Content="Custom time..."/>
          </ComboBox>
          <TextBlock Text="Repeat" Foreground="#555" VerticalAlignment="Center" Margin="18,0,8,0"/>
          <ComboBox x:Name="cbRepeat" Width="185" ToolTip="Remind again at the same time, over and over">
            <ComboBoxItem Tag="" Content="No repeat" IsSelected="True"/>
            <ComboBoxItem Tag="workday" Content="🔁 Every workday (Mon-Fri)"/>
            <ComboBoxItem Tag="daily" Content="🔁 Every day"/>
            <ComboBoxItem Tag="weekly" Content="🔁 Every week"/>
            <ComboBoxItem Tag="hours" Content="🔁 Every ... hours"/>
          </ComboBox>
          <StackPanel x:Name="pnlHours" Orientation="Horizontal" Visibility="Collapsed" Margin="8,0,0,0">
            <ComboBox x:Name="cbRepeatHours" Width="58" IsEditable="True" ToolTip="Type or pick the number of hours (1-12)"/>
            <TextBlock Text="hours  (until 22:00)" Foreground="#555" VerticalAlignment="Center" Margin="6,0,0,0"/>
          </StackPanel>
          <StackPanel x:Name="pnlCustom" Orientation="Horizontal" Visibility="Collapsed" Margin="10,0,0,0">
            <DatePicker x:Name="dpAlert" Width="160"/>
            <ComboBox x:Name="cbAlertHour" Width="60" Margin="10,0,4,0"/>
            <TextBlock Text=":" VerticalAlignment="Center" FontWeight="Bold"/>
            <ComboBox x:Name="cbAlertMinute" Width="60" Margin="4,0,0,0"/>
          </StackPanel>
        </StackPanel>

        <StackPanel Grid.Row="4" Grid.Column="1" Orientation="Horizontal">
          <Button x:Name="btnAdd" Content="+ Add task" Background="#C62828" Foreground="White" BorderBrush="#B71C1C" FontWeight="SemiBold"/>
          <Button x:Name="btnClear" Content="Clear form"/>
          <TextBlock x:Name="txtMsg" VerticalAlignment="Center" Margin="6,0,0,0" TextWrapping="Wrap"/>
        </StackPanel>
      </Grid>
     </StackPanel>
    </Border>

    <ListView x:Name="lvTasks" Grid.Row="2" BorderBrush="#E1E4E8" Background="White">
      <ListView.ItemContainerStyle>
        <Style TargetType="ListViewItem">
          <Setter Property="Padding" Value="2,6"/>
          <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
          <Setter Property="ToolTip" Value="{Binding Details}"/>
          <Style.Triggers>
            <DataTrigger Binding="{Binding State}" Value="overdue">
              <Setter Property="Background" Value="#FFEBEE"/>
            </DataTrigger>
            <DataTrigger Binding="{Binding State}" Value="alerting">
              <Setter Property="Background" Value="#FFCDD2"/>
              <Setter Property="FontWeight" Value="SemiBold"/>
            </DataTrigger>
            <DataTrigger Binding="{Binding State}" Value="done">
              <Setter Property="Foreground" Value="#9AA0A6"/>
            </DataTrigger>
          </Style.Triggers>
        </Style>
      </ListView.ItemContainerStyle>
      <ListView.View>
        <GridView>
          <GridViewColumn Header="Task" Width="160">
            <GridViewColumn.CellTemplate>
              <DataTemplate>
                <StackPanel Orientation="Horizontal">
                  <Ellipse x:Name="dot" Width="9" Height="9" Fill="#1E88E5" Margin="0,0,6,0" VerticalAlignment="Center" Visibility="Collapsed"
                           ToolTip="Personal reminder (blue alert)"/>
                  <TextBlock Text="{Binding Name}"/>
                </StackPanel>
                <DataTemplate.Triggers>
                  <DataTrigger Binding="{Binding IsPersonal}" Value="True">
                    <Setter TargetName="dot" Property="Visibility" Value="Visible"/>
                  </DataTrigger>
                </DataTemplate.Triggers>
              </DataTemplate>
            </GridViewColumn.CellTemplate>
          </GridViewColumn>
          <GridViewColumn Header="Project" Width="105">
            <GridViewColumn.CellTemplate>
              <DataTemplate>
                <Border x:Name="catBox" Background="#E3F2FD" BorderBrush="#90CAF9" BorderThickness="1" CornerRadius="9"
                        Padding="8,0" HorizontalAlignment="Left">
                  <TextBlock Text="{Binding CategoryText}" Foreground="#1565C0" FontSize="12"/>
                </Border>
                <DataTemplate.Triggers>
                  <DataTrigger Binding="{Binding CategoryText}" Value="">
                    <Setter TargetName="catBox" Property="Visibility" Value="Collapsed"/>
                  </DataTrigger>
                </DataTemplate.Triggers>
              </DataTemplate>
            </GridViewColumn.CellTemplate>
          </GridViewColumn>
          <GridViewColumn Header="Details" Width="85" DisplayMemberBinding="{Binding DetailsShort}"/>
          <GridViewColumn Width="185">
            <GridViewColumn.Header>
              <TextBlock Text="⏰ DEADLINE" FontWeight="Bold" Foreground="#C62828"/>
            </GridViewColumn.Header>
            <GridViewColumn.CellTemplate>
              <DataTemplate>
                <Border x:Name="dlBox" Background="#FFF3E0" BorderBrush="#FFB74D" BorderThickness="1"
                        CornerRadius="4" Padding="6,1" Margin="-4,0,0,0">
                  <TextBlock x:Name="dlText" Text="{Binding DeadlineText}" FontWeight="Bold" FontSize="13.5" Foreground="#B71C1C"/>
                </Border>
                <DataTemplate.Triggers>
                  <DataTrigger Binding="{Binding IsPersonal}" Value="True">
                    <Setter TargetName="dlBox" Property="Background" Value="#E3F2FD"/>
                    <Setter TargetName="dlBox" Property="BorderBrush" Value="#64B5F6"/>
                    <Setter TargetName="dlText" Property="Foreground" Value="#0D47A1"/>
                  </DataTrigger>
                  <DataTrigger Binding="{Binding State}" Value="overdue">
                    <Setter TargetName="dlBox" Property="Background" Value="#C62828"/>
                    <Setter TargetName="dlBox" Property="BorderBrush" Value="#B71C1C"/>
                    <Setter TargetName="dlText" Property="Foreground" Value="White"/>
                  </DataTrigger>
                  <DataTrigger Binding="{Binding State}" Value="done">
                    <Setter TargetName="dlBox" Property="Background" Value="Transparent"/>
                    <Setter TargetName="dlBox" Property="BorderBrush" Value="Transparent"/>
                    <Setter TargetName="dlText" Property="Foreground" Value="#9AA0A6"/>
                    <Setter TargetName="dlText" Property="FontWeight" Value="Normal"/>
                  </DataTrigger>
                </DataTemplate.Triggers>
              </DataTemplate>
            </GridViewColumn.CellTemplate>
          </GridViewColumn>
          <GridViewColumn Header="Remind" Width="140" DisplayMemberBinding="{Binding AlertText}"/>
          <GridViewColumn Header="Time left" Width="130" DisplayMemberBinding="{Binding Remaining}"/>
          <GridViewColumn Header="Status" Width="85" DisplayMemberBinding="{Binding StatusText}"/>
        </GridView>
      </ListView.View>
    </ListView>

    <Border x:Name="pnlDetail" Grid.Row="3" Background="#FAFBFC" BorderBrush="#E1E4E8" BorderThickness="1,0,1,1" Padding="10,8" Visibility="Collapsed">
      <ScrollViewer MaxHeight="90" VerticalScrollBarVisibility="Auto">
        <TextBlock x:Name="tbDetail" TextWrapping="Wrap"/>
      </ScrollViewer>
    </Border>

    <StackPanel Grid.Row="4" Orientation="Horizontal" Margin="0,12,0,0">
      <Button x:Name="btnEdit" Content="✎ Edit / remind again"/>
      <Button x:Name="btnDone" Content="✔ Mark done"/>
      <Button x:Name="btnDelete" Content="Delete"/>
      <CheckBox x:Name="chkShowDone" Content="Show done tasks" VerticalAlignment="Center" Margin="8,0,18,0"/>
      <CheckBox x:Name="chkStartup" Content="Start with Windows" VerticalAlignment="Center"/>
    </StackPanel>
  </Grid>
</Window>
'@

# ======================= XAML: flashing popup =======================
$alertXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ShowActivated="False" ResizeMode="NoResize"
        Width="390" Height="195" FontFamily="Segoe UI">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="10,4"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="Background" Value="White"/>
      <Setter Property="Foreground" Value="#B71C1C"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
  </Window.Resources>
  <Border x:Name="bd" Margin="8" CornerRadius="10" Background="#E53935" BorderBrush="#FFEB3B" BorderThickness="4" Padding="14,10">
    <Border.Effect>
      <DropShadowEffect BlurRadius="14" ShadowDepth="2" Opacity="0.55"/>
    </Border.Effect>
    <DockPanel>
      <WrapPanel x:Name="pnlButtons" DockPanel.Dock="Bottom" Margin="0,8,0,0">
        <Button Tag="done" Content="✔ Done"/>
        <Button Tag="5" Content="Snooze 5m"/>
        <Button Tag="15" Content="Snooze 15m"/>
        <Button Tag="ack" Content="Got it"/>
      </WrapPanel>
      <StackPanel>
        <TextBlock x:Name="tTitle" Foreground="#FFF59D" FontWeight="Bold" FontSize="13"/>
        <TextBlock x:Name="tName" Foreground="White" FontSize="19" FontWeight="SemiBold" TextWrapping="Wrap"
                   MaxHeight="52" TextTrimming="CharacterEllipsis" Margin="0,2,0,2"/>
        <TextBlock x:Name="tDetails" Foreground="#FFEBEE" TextWrapping="Wrap" MaxHeight="36" TextTrimming="CharacterEllipsis"/>
        <TextBlock x:Name="tDeadline" Foreground="White" FontWeight="SemiBold" Margin="0,4,0,0"/>
      </StackPanel>
    </DockPanel>
  </Border>
</Window>
'@

# ---------- Clickable links ----------
$script:urlRegex = '(https?://[^\s<>"]+|www\.[^\s<>"]+)'
$script:onLinkClick = {
    try {
        $u = [string]$this.Tag
        if ($u -notmatch '^https?://') { $u = 'https://' + $u }
        Start-Process $u
    } catch { Write-Log "Open link failed: $_" }
}

# Fill a TextBlock with text, turning URLs into clickable Hyperlinks. $linksOnly = show only the links.
function Set-LinkedText($tb, [string]$text, [bool]$linksOnly = $false, $linkBrush = $null) {
    $tb.Inlines.Clear()
    $count = 0
    if (-not $text) { return $count }
    $pos = 0
    foreach ($m in [regex]::Matches($text, $script:urlRegex)) {
        $url = $m.Value.TrimEnd('.', ',', ';', ':', ')', ']', '}', '!', '?', "'")
        if (-not $url) { continue }
        if ($linksOnly) {
            if ($count -gt 0) { $tb.Inlines.Add((New-Object System.Windows.Documents.Run('     '))) }
        } elseif ($m.Index -gt $pos) {
            $tb.Inlines.Add((New-Object System.Windows.Documents.Run($text.Substring($pos, $m.Index - $pos))))
        }
        $h = New-Object System.Windows.Documents.Hyperlink (New-Object System.Windows.Documents.Run($url))
        $h.Tag = $url
        $h.ToolTip = 'Click to open'
        $h.Cursor = [System.Windows.Input.Cursors]::Hand
        if ($linkBrush) { $h.Foreground = $linkBrush }
        $h.add_Click($script:onLinkClick)
        $tb.Inlines.Add($h)
        $pos = $m.Index + $url.Length
        $count++
    }
    if (-not $linksOnly -and $pos -lt $text.Length) {
        $tb.Inlines.Add((New-Object System.Windows.Documents.Run($text.Substring($pos))))
    }
    return $count
}

function New-Brush($hex) {
    $b = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
    $b.Freeze(); return $b
}
$script:brRed1    = New-Brush '#E53935'
$script:brRed2    = New-Brush '#7F0000'
$script:brYellow  = New-Brush '#FFEB3B'
$script:brBorder2 = New-Brush '#FF5252'
# Personal reminders flash blue instead of red
$script:brBlue1     = New-Brush '#1E88E5'
$script:brBlue2     = New-Brush '#0D47A1'
$script:brBlueEdge1 = New-Brush '#E3F2FD'
$script:brBlueEdge2 = New-Brush '#42A5F5'
$script:brBlueText  = New-Brush '#0D47A1'
function Test-BlueTask($t) { return [bool]$t.Personal }

# ======================= App & windows =======================
$script:app = New-Object System.Windows.Application
$script:app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
$script:app.add_DispatcherUnhandledException({ Write-Log "Unhandled: $($_.Exception)"; $_.Handled = $true })

$script:main = [Windows.Markup.XamlReader]::Parse($mainXaml)
foreach ($n in 'txtCount','txtName','txtDetails','dpDeadline','cbHour','cbMinute','cbAlert','pnlCustom','dpAlert',
               'cbAlertHour','cbAlertMinute','btnAdd','btnClear','txtMsg','lvTasks','btnDone','btnDelete','chkShowDone','chkStartup',
               'tbLinks','pnlDetail','tbDetail','btnEdit','txtQuick','tbQuickHint','qToday','qTomorrow','qNextMon','qEow',
               'cbCategory','btnCats','cbRepeat','rbWork','rbPersonal','tbTypeHint','lblProject','lblDeadline','pnlHours','cbRepeatHours') {
    Set-Variable -Name $n -Value $script:main.FindName($n) -Scope Script
}

$script:appIcon = New-AppIcon
$script:main.Icon = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
    $script:appIcon.Handle, [System.Windows.Int32Rect]::Empty,
    [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())

# ---------- 24h time pickers: [hour 00-23] : [minute 00-59] ----------
$script:workStart = 8
$script:workEnd   = 17
# Hours offered right now: 08-17 for work tasks, 00-23 for personal reminders
$script:hourMin = $script:workStart
$script:hourMax = $script:workEnd
$mins  = 0..59 | ForEach-Object { '{0:00}' -f $_ }
foreach ($m in $mins)  { [void]$cbMinute.Items.Add($m); [void]$cbAlertMinute.Items.Add($m) }

function Set-HourRange([int]$min, [int]$max) {
    $script:hourMin = $min; $script:hourMax = $max
    foreach ($cb in $cbHour, $cbAlertHour) {
        $sel = [string]$cb.SelectedItem
        $cb.Items.Clear()
        foreach ($h in $min..$max) { [void]$cb.Items.Add('{0:00}' -f $h) }
        if ($sel) {
            $h = [math]::Min([math]::Max([int]$sel, $min), $max)
            $cb.SelectedIndex = $h - $min
        } else { $cb.SelectedIndex = 0 }
    }
}
Set-HourRange $script:workStart $script:workEnd

# Put a date + time into a (DatePicker, hour, minute) set
function Set-PickedDateTime($dp, $cbH, $cbM, [datetime]$d) {
    $dp.SelectedDate = $d.Date
    $dp.DisplayDate = $d.Date
    # Clamp to the hours offered (work tasks: 08-17)
    $h = [math]::Min([math]::Max($d.Hour, $script:hourMin), $script:hourMax)
    $cbH.SelectedIndex = $h - $script:hourMin
    $cbM.SelectedIndex = if ($d.Hour -eq $h) { $d.Minute } else { 0 }
}
# Read date + time from a picker set; $null if no date picked
function Get-PickedDateTime($dp, $cbH, $cbM) {
    if (-not $dp.SelectedDate) { return $null }
    return ([datetime]$dp.SelectedDate).Date.AddHours([int]$cbH.SelectedItem).AddMinutes([int]$cbM.SelectedItem)
}

# ---------- Block Sat & Sun in the calendars (work tasks only; 1 year back to 5 years ahead) ----------
function Set-WeekendBlock([bool]$on) {
    foreach ($dp in $dpDeadline, $dpAlert) {
        $dp.BlackoutDates.Clear()
        if (-not $on) { continue }
        # A blacked-out day can't stay selected: move it to Monday first
        if ($dp.SelectedDate -and (Test-Weekend ([datetime]$dp.SelectedDate))) {
            $dp.SelectedDate = Get-Workday ([datetime]$dp.SelectedDate)
            $dp.DisplayDate = [datetime]$dp.SelectedDate
        }
        $sat = (Get-Date).Date.AddYears(-1)
        while ($sat.DayOfWeek -ne 'Saturday') { $sat = $sat.AddDays(1) }
        $end = (Get-Date).Date.AddYears(5)
        while ($sat -lt $end) {
            $dp.BlackoutDates.Add((New-Object System.Windows.Controls.CalendarDateRange($sat, $sat.AddDays(1))))
            $sat = $sat.AddDays(7)
        }
    }
}
Set-WeekendBlock $true

# ---------- Task type: Work task (red, Mon-Fri 08-17) or Personal (blue, any day/hour) ----------
$script:formPersonal = $false
$script:typeAuto = $true   # false while code sets the switch
function Set-FormType([bool]$personal) {
    $script:formPersonal = $personal
    $script:typeAuto = $false
    $rbPersonal.IsChecked = $personal
    $rbWork.IsChecked = -not $personal
    $script:typeAuto = $true
    $vis = if ($personal) { 'Collapsed' } else { 'Visible' }
    $cbCategory.Visibility = $vis; $btnCats.Visibility = $vis; $lblProject.Visibility = $vis
    $lblDeadline.Text = if ($personal) { 'Time' } else { 'Deadline' }
    if ($personal) { Set-HourRange 0 23 } else { Set-HourRange $script:workStart $script:workEnd }
    # "Every N hours" is for personal reminders only
    foreach ($it in $cbRepeat.Items) {
        if ([string]$it.Tag -eq 'hours') { $it.Visibility = if ($personal) { 'Visible' } else { 'Collapsed' } }
    }
    if (-not $personal -and [string]$cbRepeat.SelectedItem.Tag -eq 'hours') { Select-RepeatOption '' }
    Set-WeekendBlock (-not $personal)
    $tbTypeHint.Text = if ($personal) { 'Blue alert  ·  any day, any hour' } else { 'Red alert  ·  Mon-Fri, 08:00-17:00' }
    if (Get-Command Update-QuickButtons -ErrorAction SilentlyContinue) { Update-QuickButtons }
}

function Show-Msg([string]$text, [bool]$isError = $false) {
    $txtMsg.Text = $text
    $txtMsg.Foreground = if ($isError) { New-Brush '#C62828' } else { New-Brush '#2E7D32' }
}

$script:editingId = $null

function Set-EditMode($t) {
    if ($t) {
        $script:editingId = $t.Id
        $btnAdd.Content = '💾 Save & remind again'
        $btnClear.Content = 'Cancel edit'
    } else {
        $script:editingId = $null
        $btnAdd.Content = '+ Add task'
        $btnClear.Content = 'Clear form'
    }
}

# Hours box for "Every ... hours": pick 1-12 or type a number
foreach ($n in 1..12) { [void]$cbRepeatHours.Items.Add([string]$n) }
$cbRepeatHours.Text = '2'

function Select-RepeatOption([string]$r) {
    $n = Get-RepeatHours $r
    if ($n) { $cbRepeatHours.Text = [string]$n; $r = 'hours' }
    foreach ($it in $cbRepeat.Items) {
        if ([string]$it.Tag -eq $r) { $cbRepeat.SelectedItem = $it; return }
    }
    $cbRepeat.SelectedIndex = 0
}
# 'hours:N' for "Every N hours" ('hours:0' if the number typed is not valid)
function Get-FormRepeat {
    $tag = [string]$cbRepeat.SelectedItem.Tag
    if ($tag -ne 'hours') { return $tag }
    $n = 0
    if (-not [int]::TryParse(([string]$cbRepeatHours.Text).Trim(), [ref]$n) -or $n -lt 1 -or $n -gt 12) { $n = 0 }
    return "hours:$n"
}
$script:repeatAuto = $true   # false while the form is being filled by code

function Select-AlertOption([int]$minutes) {
    foreach ($it in $cbAlert.Items) {
        if ([int]$it.Tag -eq $minutes) { $cbAlert.SelectedItem = $it; return $true }
    }
    return $false
}

# $asCopy = load into the form as a NEW task (duplicate) instead of editing
function Edit-Task($t, [bool]$asCopy = $false) {
    if (-not $t) { return }
    $txtName.Text = $t.Name
    $txtDetails.Text = [string]$t.Details
    $dl = Get-TaskDate $t.Deadline
    $al = Get-TaskDate $t.AlertAt
    $now = Get-Date
    $msg = if ($asCopy) { "Copy of: $($t.Name) - adjust it, then click Add task." } else { "Editing: $($t.Name)" }
    $personal = [bool]$t.Personal
    Set-FormType $personal
    if ($dl -le $now) {
        # Old deadline has passed: suggest the next (work)day, same time
        $day = if ($personal) { $now.Date.AddDays(1) } else { Add-Workdays $now.Date 1 }
        $dl = $day.AddHours($dl.Hour).AddMinutes($dl.Minute)
        $msg = 'Old time has passed - moved to the next day. Adjust it, then click Save.'
    } elseif (-not $personal -and (Test-Weekend $dl)) {
        $dl = Get-Workday $dl
        $msg = 'Old deadline was on a weekend - moved to Monday. Check it, then click Save.'
    }
    Show-Msg $msg
    Set-PickedDateTime $dpDeadline $cbHour $cbMinute $dl
    $m = [int]$t.AlertMinutes
    if ($m -lt 0 -or -not (Select-AlertOption $m)) {
        [void](Select-AlertOption -1)
        if ($al -gt $dl -or $al -le $now -or (-not $personal -and (Test-Weekend $al))) { $al = $dl }
        Set-PickedDateTime $dpAlert $cbAlertHour $cbAlertMinute $al
    }
    Update-CategoryCombo ([string]$t.Category)
    $script:repeatAuto = $false
    Select-RepeatOption ([string]$t.Repeat)
    $script:repeatAuto = $true
    if ($asCopy) { Set-EditMode $null } else { Set-EditMode $t }
    $txtName.Focus() | Out-Null
    $txtName.SelectAll()
}

function Update-DetailPanel {
    $sel = $lvTasks.SelectedItem
    if ($sel -and $sel.Details) {
        [void](Set-LinkedText $tbDetail $sel.Details)
        $pnlDetail.Visibility = 'Visible'
    } else {
        $tbDetail.Inlines.Clear()
        $pnlDetail.Visibility = 'Collapsed'
    }
}

function Reset-Form {
    Set-EditMode $null
    $txtName.Text = ''
    $txtDetails.Text = ''
    # Always back to "Work task", so a work task is never added as blue by mistake
    Set-FormType $false
    # Default deadline: always the NEXT workday, at the next full hour (kept within working hours 08-17)
    $h = (Get-Date).AddHours(1).Hour
    if ($h -lt $script:workStart) { $h = $script:workStart } elseif ($h -gt $script:workEnd) { $h = $script:workEnd }
    $d = (Add-Workdays (Get-Date).Date 1).AddHours($h)
    Set-PickedDateTime $dpDeadline $cbHour $cbMinute $d
    [void](Select-AlertOption 240)
    Set-PickedDateTime $dpAlert $cbAlertHour $cbAlertMinute $d
    $script:repeatAuto = $false
    Select-RepeatOption ''
    $script:repeatAuto = $true
    $txtName.Focus() | Out-Null
}

# ---------- Task list ----------
# Remind column: "4 hrs before", or "🔁 Every workday" / "🔁 Every day, 1 hr before"
function Get-ListAlertText($t) {
    if (-not (Test-Repeat $t)) { return Get-AlertLabel $t }
    $s = '🔁 ' + (Get-RepeatLabel ([string]$t.Repeat))
    if ([int]$t.AlertMinutes -gt 0) { $s += ', ' + (Get-AlertLabel $t) }
    return $s
}

function Update-List {
    $selId = $null
    if ($lvTasks.SelectedItem) { $selId = $lvTasks.SelectedItem.Id }
    $now = Get-Date
    $items = New-Object System.Collections.ArrayList
    $pending = 0
    $sorted = @($script:tasks | Sort-Object @{ e = { [bool]$_.Done } }, @{ e = { Get-TaskDate $_.Deadline } })
    foreach ($t in $sorted) {
        if (-not $t.Done) { $pending++ }
        if ($t.Done -and -not $chkShowDone.IsChecked) { continue }
        $dl = Get-TaskDate $t.Deadline
        if ($t.Done) { $state = 'done'; $status = '✔ Done'; $remain = '' }
        elseif ($script:alertWindows.ContainsKey($t.Id)) { $state = 'alerting'; $status = '● Alerting'; $remain = Format-Span ($dl - $now) }
        elseif ($dl -le $now) { $state = 'overdue'; $status = 'Overdue'; $remain = Format-Span ($dl - $now) }
        elseif ($t.Fired) { $state = 'normal'; $status = 'Reminded'; $remain = Format-Span ($dl - $now) }
        else { $state = 'normal'; $status = 'Waiting'; $remain = Format-Span ($dl - $now) }
        $det = [string]$t.Details
        $short = ($det -replace '\s*\r?\n\s*', ' ')
        if ($short.Length -gt 40) { $short = $short.Substring(0, 40) + '…' }
        [void]$items.Add([pscustomobject]@{
            Id = $t.Id; Name = $t.Name; CategoryText = [string]$t.Category; IsPersonal = [bool]$t.Personal
            Details =$(if ($det) { $det } else { $null }); DetailsShort = $short
            DeadlineText = Format-Show $dl; AlertText = Get-ListAlertText $t
            Remaining = $remain; StatusText = $status; State = $state
        })
    }
    $lvTasks.ItemsSource = $items
    if ($selId) { foreach ($i in $items) { if ($i.Id -eq $selId) { $lvTasks.SelectedItem = $i; break } } }
    $txtCount.Text = "$pending pending task$(if ($pending -ne 1) { 's' })"
    $script:tray.Text = "Task Alert - $pending pending"
}

# ---------- Flashing popup ----------
function Set-AlertPositions {
    $wa = [System.Windows.SystemParameters]::WorkArea
    $y = $wa.Bottom - 4
    foreach ($w in $script:alertOrder) {
        $y -= $w.Height
        $w.Left = $wa.Right - $w.Width - 4
        $w.Top = [math]::Max($wa.Top, $y)
        $y -= 2
    }
}

function Update-AlertText($w) {
    $t = Find-Task $w.Tag.Id
    if (-not $t) { return }
    $dl = Get-TaskDate $t.Deadline
    $now = Get-Date
    $personal = [bool]$t.Personal
    $w.FindName('tTitle').Text = if (Test-Repeat $t) { '🔁  ' + (Get-RepeatLabel ([string]$t.Repeat)).ToUpper() + ' REMINDER' }
                                 elseif ($personal) { '🔔  REMINDER' }
                                 elseif ($dl -le $now) { '⚠  DEADLINE REACHED!' } else { '⏰  DEADLINE COMING UP' }
    $w.FindName('tDeadline').Text = if ((Test-Repeat $t) -or $personal) { 'Time: {0}' -f (Format-Show $dl) }
                                    else { 'Deadline: {0}   •   {1}' -f (Format-Show $dl), (Format-Span ($dl - $now)) }
}

$script:onAlertButton = {
    try {
        $w = [System.Windows.Window]::GetWindow($this)
        $info = $w.Tag
        $t = Find-Task $info.Id
        $action = [string]$this.Tag
        if ($t) {
            $now = Get-Date
            $deadlinePassed = (Get-TaskDate $t.Deadline) -le $now
            switch ($action) {
                'done' {
                    # Repeating: done for this time, wait for the next one
                    if (Test-Repeat $t) { [void](Move-TaskToNextRepeat $t) } else { $t.Done = $true }
                }
                'ack' {
                    if ($info.Kind -eq 'deadline') { $t.DeadlineFired = $true }
                    else { $t.Fired = $true; if ($deadlinePassed) { $t.DeadlineFired = $true } }
                    if ((Test-Repeat $t) -and $t.DeadlineFired) { [void](Move-TaskToNextRepeat $t) }
                }
                default {
                    # Snooze N minutes
                    $t.AlertAt = Format-TaskDate ($now.AddMinutes([int]$action))
                    $t.Fired = $false
                    if ($info.Kind -eq 'deadline' -or $deadlinePassed) { $t.DeadlineFired = $true }
                }
            }
            Save-Tasks
        }
        Close-Alert $info.Id
        Update-List
    } catch { Write-Log "Alert button: $_" }
}

function Show-Alert($t, [string]$kind) {
    $w = [Windows.Markup.XamlReader]::Parse($alertXaml)
    $blue = Test-BlueTask $t
    $w.Tag = @{ Id = $t.Id; Kind = $kind; Blue = $blue }
    if ($blue) { $w.FindName('bd').Background = $script:brBlue1; $w.FindName('bd').BorderBrush = $script:brBlueEdge1 }
    $w.Title = "Task Alert - $($t.Name)"
    $w.FindName('tName').Text = $t.Name
    $det = $w.FindName('tDetails')
    if ($t.Details) { [void](Set-LinkedText $det ($t.Details -replace '\s*\r?\n\s*', ' ') $false $script:brYellow) }
    else { $det.Visibility = 'Collapsed' }
    Update-AlertText $w
    foreach ($b in $w.FindName('pnlButtons').Children) {
        $b.add_Click($script:onAlertButton)
        if ($blue) { $b.Foreground = $script:brBlueText }
        if ((Test-Repeat $t) -and [string]$b.Tag -eq 'done') { $b.Content = 'Done for now' }
    }
    $script:alertWindows[$t.Id] = $w
    [void]$script:alertOrder.Add($w)
    Set-AlertPositions
    $w.Show()
    try { [System.Media.SystemSounds]::Exclamation.Play() } catch {}
}

function Close-Alert($id) {
    if (-not $script:alertWindows.ContainsKey($id)) { return }
    $w = $script:alertWindows[$id]
    $script:alertWindows.Remove($id)
    $script:alertOrder.Remove($w)
    $w.Close()
    Set-AlertPositions
}

function Test-Alerts {
    $now = Get-Date
    $changed = $false
    foreach ($t in @($script:tasks)) {
        if ($t.Done -or $script:alertWindows.ContainsKey($t.Id)) { continue }
        try {
            # "Every N hours": a reminder missed while the PC was off/asleep is skipped quietly
            # (no popup right after turning the PC on) - just move on to the next time
            if ((Get-RepeatHours ([string]$t.Repeat)) -and -not $t.Fired -and
                (Get-TaskDate $t.AlertAt) -le $now.AddMinutes(-15)) {
                [void](Move-TaskToNextRepeat $t)
                Save-Tasks; $changed = $true
                continue
            }
            if (-not $t.Fired) {
                if ((Get-TaskDate $t.AlertAt) -le $now) { Show-Alert $t 'alert'; $changed = $true }
            } elseif (-not $t.DeadlineFired) {
                if ((Get-TaskDate $t.Deadline) -le $now) { Show-Alert $t 'deadline'; $changed = $true }
            }
        } catch { Write-Log "Test-Alerts ($($t.Name)): $_" }
    }
    if ($changed) { Update-List }
}

function Update-Flash {
    $script:flashOn = -not $script:flashOn
    foreach ($w in $script:alertOrder) {
        $bd = $w.FindName('bd')
        if ($w.Tag.Blue) {
            if ($script:flashOn) { $bd.Background = $script:brBlue1; $bd.BorderBrush = $script:brBlueEdge1 }
            else { $bd.Background = $script:brBlue2; $bd.BorderBrush = $script:brBlueEdge2 }
        } elseif ($script:flashOn) { $bd.Background = $script:brRed1; $bd.BorderBrush = $script:brYellow }
        else { $bd.Background = $script:brRed2; $bd.BorderBrush = $script:brBorder2 }
    }
}

# ---------- System tray ----------
function Show-Main {
    $script:main.Show()
    if ($script:main.WindowState -eq 'Minimized') { $script:main.WindowState = 'Normal' }
    $script:main.Activate() | Out-Null
    Update-List
}

function Exit-App {
    $script:exiting = $true
    $script:timer.Stop()
    if ($script:hotkey) { try { $script:hotkey.Dispose() } catch {} }
    foreach ($w in @($script:alertOrder)) { $w.Close() }
    $script:tray.Visible = $false
    $script:tray.Dispose()
    $script:main.Close()
    $script:app.Shutdown()
}

$script:tray = New-Object System.Windows.Forms.NotifyIcon
$script:tray.Icon = $script:appIcon
$script:tray.Text = 'Task Alert'
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('Open Task Alert')
$miOpen.add_Click({ Show-Main })
$miExit = $menu.Items.Add('Exit (no more reminders)')
$miExit.add_Click({ Exit-App })
$script:tray.ContextMenuStrip = $menu
$script:tray.add_MouseClick({ if ($_.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Show-Main } })
$script:tray.Visible = $true

# ---------- Start with Windows ----------
$script:startupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'TaskAlert.lnk'

# Shortcut that starts the app with NO console window:
# "conhost --headless" runs PowerShell without ever showing a window.
function New-AppShortcut([string]$lnkPath, [bool]$minimized = $false) {
    $ws = New-Object -ComObject WScript.Shell
    $sc = $ws.CreateShortcut($lnkPath)
    $sc.TargetPath = Join-Path $env:WINDIR 'System32\conhost.exe'
    $ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $sc.Arguments = "--headless `"$ps`" -NoProfile -STA -ExecutionPolicy Bypass -File `"$script:scriptPath`"$(if ($minimized) { ' -Minimized' })"
    $sc.WorkingDirectory = Split-Path $script:scriptPath
    $sc.Description = 'Task Alert - task reminders'
    if ($script:iconFile -and (Test-Path $script:iconFile)) { $sc.IconLocation = "$script:iconFile,0" }
    $sc.Save()
}

# Save the red-dot icon so shortcuts can show it
$script:iconFile = Join-Path $script:dataDir 'TaskAlert.ico'
try { Save-AppIconFile $script:iconFile } catch { Write-Log "Icon file: $_" }

# "Task Alert" shortcuts next to the script and in the Start menu (searchable from Start)
if (-not $env:TASKALERT_DATA) {
    foreach ($lnk in (Join-Path (Split-Path $script:scriptPath) 'Task Alert.lnk'),
                     (Join-Path ([Environment]::GetFolderPath('Programs')) 'Task Alert.lnk')) {
        try { New-AppShortcut $lnk } catch { Write-Log "Shortcut ${lnk}: $_" }
    }
}

function Set-Startup([bool]$on) {
    try {
        if ($on) {
            New-AppShortcut $script:startupLnk $true
        } elseif (Test-Path $script:startupLnk) {
            Remove-Item $script:startupLnk -Force
        }
    } catch { Write-Log "Startup: $_"; Show-Msg "Couldn't set start with Windows: $_" $true }
}
$chkStartup.IsChecked = Test-Path $script:startupLnk
# Re-point the shortcut at this copy of the script, in case the folder was moved.
if ($chkStartup.IsChecked -and -not $env:TASKALERT_DATA) { Set-Startup $true }
$chkStartup.add_Checked({ Set-Startup $true })
$chkStartup.add_Unchecked({ Set-Startup $false })

# ---------- Main window events ----------
$cbAlert.add_SelectionChanged({
    $pnlCustom.Visibility = if ([int]$cbAlert.SelectedItem.Tag -lt 0) { 'Visible' } else { 'Collapsed' }
    if ($txtQuick) { try { Update-QuickPreview } catch {} }
})
$cbRepeat.add_SelectionChanged({
    try {
        $pnlHours.Visibility = if ([string]$cbRepeat.SelectedItem.Tag -eq 'hours') { 'Visible' } else { 'Collapsed' }
        if (-not $script:repeatAuto) { return }
        $r = Get-FormRepeat
        if (-not $r) { return }
        # A repeating reminder usually goes off exactly at its time
        if ([int]$cbAlert.SelectedItem.Tag -eq 240) { [void](Select-AlertOption 0) }
        # Start today if the chosen time is still ahead
        $cur = Get-PickedDateTime $dpDeadline $cbHour $cbMinute
        $now = Get-Date
        if ($cur -and -not $script:editingId) {
            $today = $now.Date.AddHours($cur.Hour).AddMinutes($cur.Minute)
            if ($today -gt $now -and $today -lt $cur -and ($script:formPersonal -or -not (Test-Weekend $today))) {
                Set-PickedDateTime $dpDeadline $cbHour $cbMinute $today
                $cur = $today
            }
        }
        $at = if ($cur) { $cur.ToString('HH:mm') } else { 'the chosen time' }
        if (Get-RepeatHours $r) {
            Show-Msg ("{0} from {1} until {2}:00, then again from {1} the next day. Pick the start in Time." -f (Get-RepeatLabel $r), $at, $script:hourlyDayEnd)
        } else {
            Show-Msg ("{0} at {1} - pick the time in Deadline. First reminder is the date shown there." -f (Get-RepeatLabel $r), $at)
        }
    } catch { Write-Log "Repeat select: $_" }
})
# Work task / Personal switch
$script:onTypeChanged = {
    try {
        if (-not $script:typeAuto) { return }
        $personal = [bool]$rbPersonal.IsChecked
        if ($personal -eq $script:formPersonal) { return }
        Set-FormType $personal
        # Personal: start today if the time is still ahead, else tomorrow (weekends are fine)
        $cur = Get-PickedDateTime $dpDeadline $cbHour $cbMinute
        if ($personal -and $cur -and -not $script:editingId) {
            $now = Get-Date
            $d = $now.Date.AddHours($cur.Hour).AddMinutes($cur.Minute)
            if ($d -le $now) { $d = $d.AddDays(1) }
            if ($d -lt $cur) { Set-PickedDateTime $dpDeadline $cbHour $cbMinute $d }
        }
        $m = [int]$cbAlert.SelectedItem.Tag
        if ($personal -and $m -eq 240) { [void](Select-AlertOption 0) }                         # personal: remind at the time
        elseif (-not $personal -and $m -eq 0 -and -not (Get-FormRepeat)) { [void](Select-AlertOption 240) }
        if ($txtQuick) { try { Update-QuickPreview } catch {} }
    } catch { Write-Log "Type switch: $_"; Show-Msg "Error: $_" $true }
}
$rbWork.add_Checked($script:onTypeChanged)
$rbPersonal.add_Checked($script:onTypeChanged)
$chkShowDone.add_Click({ Update-List })
$btnClear.add_Click({ Reset-Form; $txtMsg.Text = '' })

# =====================================================================
#  Categories (stored in categories.json next to tasks.json)
# =====================================================================
$script:catFile = Join-Path $script:dataDir 'categories.json'
$script:categories = New-Object System.Collections.ArrayList
$script:noCategory = '(No project)'

function Load-Categories {
    $script:categories.Clear()
    if (Test-Path $script:catFile) {
        try {
            $arr = ConvertFrom-Json ([IO.File]::ReadAllText($script:catFile, [Text.Encoding]::UTF8))
            foreach ($c in $arr) { if ([string]$c) { [void]$script:categories.Add([string]$c) } }
            return
        } catch { Write-Log "Load categories: $_" }
    }
    foreach ($c in 'Work', 'Meeting', 'Report') { [void]$script:categories.Add($c) }
    Save-Categories
}
function Save-Categories {
    try {
        $json = ConvertTo-Json -InputObject @($script:categories)
        [IO.File]::WriteAllText($script:catFile, $json, (New-Object Text.UTF8Encoding($false)))
    } catch { Write-Log "Save categories: $_" }
}
function Find-Category([string]$name) {
    foreach ($c in $script:categories) { if ($c -ieq $name) { return $c } }
    return $null
}

# Safely set a property even on tasks saved before that property existed
function Set-TaskProp($t, [string]$name, $value) {
    if ($t.PSObject.Properties[$name]) { $t.$name = $value }
    else { $t | Add-Member -NotePropertyName $name -NotePropertyValue $value }
}

function Get-FormCategory {
    $c = [string]$cbCategory.SelectedItem
    if (-not $c -or $c -eq $script:noCategory) { return '' }
    return $c
}

function Update-CategoryCombo([string]$select = $null) {
    if ($null -eq $select) { $select = Get-FormCategory }
    $cbCategory.Items.Clear()
    [void]$cbCategory.Items.Add($script:noCategory)
    foreach ($c in $script:categories) { [void]$cbCategory.Items.Add($c) }
    $found = Find-Category $select
    $cbCategory.SelectedItem = if ($found) { $found } else { $script:noCategory }
}

$catDialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Projects" Width="360" Height="430" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="13" Background="#F4F5F7">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="12,4"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
  </Window.Resources>
  <DockPanel Margin="16">
    <TextBlock DockPanel.Dock="Top" Text="Projects" FontSize="17" FontWeight="SemiBold" Foreground="#C62828" Margin="0,0,0,4"/>
    <TextBlock DockPanel.Dock="Top" Text="Select one to rename or delete it." Foreground="#888" Margin="0,0,0,8"/>
    <DockPanel DockPanel.Dock="Bottom" LastChildFill="False" Margin="0,12,0,0">
      <Button x:Name="bClose" DockPanel.Dock="Right" Content="Close" Margin="0"/>
    </DockPanel>
    <StackPanel DockPanel.Dock="Bottom" Margin="0,10,0,0">
      <TextBox x:Name="tName" Padding="6,4" FontSize="14"/>
      <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
        <Button x:Name="bAdd" Content="+ Add" Background="#C62828" Foreground="White" BorderBrush="#B71C1C" FontWeight="SemiBold"/>
        <Button x:Name="bRename" Content="Rename"/>
        <Button x:Name="bDelete" Content="Delete"/>
      </StackPanel>
      <TextBlock x:Name="tMsg" Margin="0,6,0,0" TextWrapping="Wrap"/>
    </StackPanel>
    <ListBox x:Name="lb" FontSize="14" Padding="2"/>
  </DockPanel>
</Window>
'@

function Get-CategoryUsage([string]$name) {
    $n = 0
    foreach ($t in $script:tasks) { if ([string]$t.Category -ieq $name) { $n++ } }
    return $n
}

function Show-CategoryDialog {
    $script:catDlg = [Windows.Markup.XamlReader]::Parse($catDialogXaml)
    $script:catDlg.Owner = $script:main
    foreach ($n in 'tName','bAdd','bRename','bDelete','bClose','lb','tMsg') {
        Set-Variable -Name ('cd_' + $n) -Value $script:catDlg.FindName($n) -Scope Script
    }
    $refresh = {
        param($sel)
        $script:cd_lb.Items.Clear()
        foreach ($c in $script:categories) {
            $u = Get-CategoryUsage $c
            $item = New-Object System.Windows.Controls.ListBoxItem
            $item.Content = if ($u) { "$c   ($u task$(if ($u -ne 1) { 's' }))" } else { $c }
            $item.Tag = $c
            [void]$script:cd_lb.Items.Add($item)
            if ($sel -and $c -eq $sel) { $script:cd_lb.SelectedItem = $item }
        }
    }
    $script:cd_refresh = $refresh
    $say = { param($text, $err) $script:cd_tMsg.Text = $text; $script:cd_tMsg.Foreground = if ($err) { New-Brush '#C62828' } else { New-Brush '#2E7D32' } }
    $script:cd_say = $say

    $script:cd_lb.add_SelectionChanged({
        if ($script:cd_lb.SelectedItem) { $script:cd_tName.Text = [string]$script:cd_lb.SelectedItem.Tag }
    })
    $script:cd_bAdd.add_Click({
        $name = $script:cd_tName.Text.Trim()
        if (-not $name) { & $script:cd_say 'Type a name first.' $true; return }
        if (Find-Category $name) { & $script:cd_say "'$name' already exists." $true; return }
        [void]$script:categories.Add($name); Save-Categories
        & $script:cd_refresh $name
        & $script:cd_say "Added '$name'." $false
    })
    $script:cd_bRename.add_Click({
        $sel = $script:cd_lb.SelectedItem
        if (-not $sel) { & $script:cd_say 'Select a project to rename.' $true; return }
        $old = [string]$sel.Tag; $new = $script:cd_tName.Text.Trim()
        if (-not $new) { & $script:cd_say 'Type the new name.' $true; return }
        $clash = Find-Category $new
        if ($clash -and $clash -cne $old) { & $script:cd_say "'$new' already exists." $true; return }
        $i = $script:categories.IndexOf($old); $script:categories[$i] = $new; Save-Categories
        $n = 0
        foreach ($t in $script:tasks) { if ([string]$t.Category -ieq $old) { Set-TaskProp $t 'Category' $new; $n++ } }
        if ($n) { Save-Tasks }
        & $script:cd_refresh $new
        & $script:cd_say "Renamed '$old' to '$new'$(if ($n) { " ($n task$(if ($n -ne 1) { 's' }) updated)" })." $false
    })
    $script:cd_bDelete.add_Click({
        $sel = $script:cd_lb.SelectedItem
        if (-not $sel) { & $script:cd_say 'Select a project to delete.' $true; return }
        $name = [string]$sel.Tag; $u = Get-CategoryUsage $name
        $q = if ($u) { "Delete '$name'? $u task$(if ($u -ne 1) { 's' }) will have no project." } else { "Delete '$name'?" }
        if ([System.Windows.MessageBox]::Show($q, 'Projects', 'YesNo', 'Question') -ne 'Yes') { return }
        $script:categories.Remove($name); Save-Categories
        foreach ($t in $script:tasks) { if ([string]$t.Category -ieq $name) { Set-TaskProp $t 'Category' '' } }
        if ($u) { Save-Tasks }
        $script:cd_tName.Text = ''
        & $script:cd_refresh $null
        & $script:cd_say "Deleted '$name'." $false
    })
    $script:cd_tName.add_KeyDown({ if ($_.Key -eq 'Return') { $script:cd_bAdd.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))) } })
    $script:cd_bClose.add_Click({ $script:catDlg.Close() })

    & $refresh $null
    $script:cd_tName.Focus() | Out-Null
    [void]$script:catDlg.ShowDialog()
    Update-CategoryCombo
    Update-List
}
$btnCats.add_Click({ try { Show-CategoryDialog } catch { Write-Log "Category dialog: $_"; Show-Msg "Error: $_" $true } })

# Create a new task, save, refresh, and say when it will remind
function Add-TaskEntry([string]$name, [string]$details, [datetime]$deadline, [int]$minsBefore, [datetime]$alertAt, [string]$extra = '', [string]$category = '', [string]$repeat = '', [bool]$personal = $false) {
    if ($personal) { $category = '' }
    $t = [pscustomobject]@{
        Id = [guid]::NewGuid().ToString()
        Name = $name
        Category = $category
        Personal = $personal
        Repeat = $repeat
        RepeatStart = $deadline.Hour * 60 + $deadline.Minute
        Details = $details
        Deadline = Format-TaskDate $deadline
        AlertAt = Format-TaskDate $alertAt
        AlertMinutes = $minsBefore
        Fired = $false
        DeadlineFired = ($alertAt -ge $deadline)
        Done = $false
        CreatedAt = Format-TaskDate (Get-Date)
    }
    [void]$script:tasks.Add($t)
    Save-Tasks
    Update-List
    if ($alertAt -le (Get-Date)) { $when = 'reminder time already passed, so it alerts now' }
    else { $when = 'will remind at ' + (Format-Show $alertAt) }
    $catTxt = if ($personal) { ' (personal, blue)' } elseif ($category) { " [$category]" } else { '' }
    if (Get-RepeatHours $repeat) {
        Show-Msg ("Added '{0}'{1} - {2} from {3:HH:mm} until {4}:00 each day, first time {5}.{6}" -f $name, $catTxt, (Get-RepeatLabel $repeat).ToLower(), $deadline, $script:hourlyDayEnd, (Format-Show $alertAt), $extra)
    } elseif ($repeat) {
        Show-Msg ("Added '{0}'{1} - {2} at {3:HH:mm}, first time {4}.{5}" -f $name, $catTxt, (Get-RepeatLabel $repeat).ToLower(), $deadline, (Format-Show $alertAt), $extra)
    } else {
        Show-Msg ("Added '{0}'{1} - deadline {2}, {3}.{4}" -f $name, $catTxt, (Format-Show $deadline), $when, $extra)
    }
    Test-Alerts
}

# ---------- Quick add box ----------
$script:quickHintDefault = 'Type e.g. "Send report tomorrow 15:00", "#Meeting Sync mon 9:30" (#name = project, #me = personal) or "Timesheet daily 16:30" (repeats), then press Enter.   Ctrl+Alt+T opens this from anywhere.'
$script:brGray  = New-Brush '#888888'
$script:brGreen = New-Brush '#2E7D32'
$script:brOrange = New-Brush '#E65100'

function Get-QuickRemindMinutes {
    $m = [int]$cbAlert.SelectedItem.Tag
    if ($m -lt 0) { $m = 240 }
    return $m
}

# "#Work Send report tomorrow" -> category Work (must exist); otherwise use the form's Category
# "#me Gym daily 18:00" -> personal reminder (blue); also when the form is switched to Personal
function Get-QuickParsed([string]$txt) {
    $o = $script:rxOpt
    $personal = $script:formPersonal
    $pm = [regex]::Match($txt, '(?<!\S)#(me|personal|cn|canhan|cánhân)(?!\S)', $o)
    if ($pm.Success) { $personal = $true; $txt = Remove-Match $txt $pm }
    # "every 4h", "every 2 hours", "mỗi 4 tiếng", "4 tiếng 1 lần" -> every N hours (personal only)
    $hourly = 0
    $hm = [regex]::Match($txt, '\bevery\s+(\d{1,2})\s*(?:h|hrs?|hours?)\b|mỗi\s+(\d{1,2})\s*(?:tiếng|giờ|h)\b|\b(\d{1,2})\s*(?:tiếng|giờ|h)\s*(?:1|một)\s*lần', $o)
    if ($hm.Success) {
        $hv = @($hm.Groups[1], $hm.Groups[2], $hm.Groups[3]) | Where-Object { $_.Success } | Select-Object -First 1
        $hourly = [math]::Min([math]::Max([int]$hv.Value, 1), 12)
        $personal = $true
        $txt = Remove-Match $txt $hm
    }
    $cat = Get-FormCategory; $unknown = $null
    $m = [regex]::Match($txt, '(?<!\S)#(\S+)')
    if ($m.Success) {
        $found = Find-Category $m.Groups[1].Value
        if ($found) { $cat = $found } else { $unknown = $m.Groups[1].Value }
        $txt = Remove-Match $txt $m
    }
    if ($personal) { $cat = ''; $unknown = $null }
    # Repeat words: "daily 9:00", "every workday 16:30", "hàng ngày 9h", "weekly fri 15h", "every mon 9:30"
    $rep = ''
    $rm = [regex]::Match($txt, '\b(every\s+(work\s*day|week\s*day)s?|weekdays)\b', $o)
    if ($hourly) { $rep = "hours:$hourly" }
    elseif ($rm.Success) { $rep = 'workday'; $txt = Remove-Match $txt $rm }
    elseif (($rm = [regex]::Match($txt, '\b(daily|every\s*day)\b|hàng\s*ngày|mỗi\s*ngày', $o)).Success) {
        # "daily": workdays for work tasks, really every day for personal reminders
        $rep = if ($personal) { 'daily' } else { 'workday' }
        $txt = Remove-Match $txt $rm
    }
    else {
        $rm = [regex]::Match($txt, '\b(weekly|every\s+week)\b|hàng\s*tuần|mỗi\s*tuần', $o)
        if ($rm.Success) { $rep = 'weekly'; $txt = Remove-Match $txt $rm }
        else {
            $rm = [regex]::Match($txt, '\bevery\s+(?=(mon|tue|wed|thu|fri|sat|sun))|mỗi\s+(?=(thứ|chủ\s*nhật|t[2-7]\b|cn\b))', $o)
            if ($rm.Success) { $rep = 'weekly'; $txt = Remove-Match $txt $rm }
        }
    }
    $now = Get-Date
    $r = ConvertFrom-QuickText $txt $now $personal
    $r.Category = $cat
    $r.Repeat = $rep
    $r.Personal = $personal
    # Every N hours with no start time given: first reminder N hours from now
    if ($hourly -and -not $r.Deadline) {
        $first = $now.AddHours($hourly)
        $first = $first.AddSeconds(-$first.Second).AddMilliseconds(-$first.Millisecond)
        # Not at night: after 22:00 start tomorrow at 08:00
        if ($first.Date -ne $now.Date -or $first -gt $now.Date.AddHours($script:hourlyDayEnd)) {
            $first = $now.Date.AddDays(1).AddHours(8)
            $r.Notes = @($r.Notes) + 'night, starts 08:00 tomorrow'
        }
        $r.Deadline = $first
    }
    if ($unknown) { $r.Notes = @($r.Notes) + "no project '#$unknown'" }
    return $r
}

function Update-QuickPreview {
    $txt = $txtQuick.Text
    if (-not $txt.Trim()) { $tbQuickHint.Text = $script:quickHintDefault; $tbQuickHint.Foreground = $script:brGray; return }
    $r = Get-QuickParsed $txt
    if (-not $r.Name) {
        $tbQuickHint.Text = '→ Add a task name too'
        $tbQuickHint.Foreground = $script:brOrange
    } elseif (-not $r.Deadline) {
        $tbQuickHint.Text = "→ No date/time found. Enter puts '$($r.Name)' into the form below so you can pick the deadline."
        $tbQuickHint.Foreground = $script:brOrange
    } else {
        $mins = if ($r.Personal) { 0 } else { Get-QuickRemindMinutes }
        $label = Get-AlertLabel ([pscustomobject]@{ AlertMinutes = $mins; AlertAt = $null })
        $note = if ($r.Notes.Count) { '   (' + ($r.Notes -join ', ') + ')' } else { '' }
        $catTxt = if ($r.Personal) { '   ·   🔵 personal' } elseif ($r.Category) { "   ·   [$($r.Category)]" } else { '' }
        if (Get-RepeatHours $r.Repeat) {
            $tbQuickHint.Text = "→ '{0}'{3}   ·   🔁 {1}, first {2}, until {4}:00 each day   ·   Enter to add{5}" -f $r.Name, (Get-RepeatLabel $r.Repeat).ToLower(), (Format-Show $r.Deadline), $catTxt, $script:hourlyDayEnd, $note
        } elseif ($r.Repeat) {
            $tbQuickHint.Text = "→ '{0}'{4}   ·   🔁 {1} at {2:HH:mm}, first {3}   ·   Enter to add{5}" -f $r.Name, (Get-RepeatLabel $r.Repeat).ToLower(), $r.Deadline, (Format-Show $r.Deadline), $catTxt, $note
        } else {
            $tbQuickHint.Text = "→ '{0}'{4}   ·   deadline {1}   ·   remind {2}   ·   Enter to add{3}" -f $r.Name, (Format-Show $r.Deadline), $label, $note, $catTxt
        }
        $tbQuickHint.Foreground = $script:brGreen
    }
}

$txtQuick.add_TextChanged({ try { Update-QuickPreview } catch { Write-Log "Quick preview: $_" } })
$txtQuick.add_KeyDown({
    try {
        if ($_.Key -eq 'Escape') { $txtQuick.Text = ''; return }
        if ($_.Key -ne 'Return') { return }
        $_.Handled = $true
        $r = Get-QuickParsed $txtQuick.Text
        if (-not $r.Name) { Show-Msg 'Type a task name too.' $true; return }
        if (-not $r.Deadline) {
            Reset-Form
            Set-FormType ([bool]$r.Personal)
            if ($r.Personal) { [void](Select-AlertOption 0) }
            $txtName.Text = $r.Name
            Update-CategoryCombo $r.Category
            $txtQuick.Text = ''
            Show-Msg 'No date found - pick the deadline below, then click Add task.' $true
            $dpDeadline.Focus() | Out-Null
            return
        }
        # Repeating and personal reminders go off exactly at their time
        $mins = if ($r.Repeat -or $r.Personal) { 0 } else { Get-QuickRemindMinutes }
        $extra = if ($r.Notes.Count) { ' (' + ($r.Notes -join ', ') + ')' } else { '' }
        Add-TaskEntry $r.Name '' $r.Deadline $mins ($r.Deadline.AddMinutes(-$mins)) $extra $r.Category $r.Repeat ([bool]$r.Personal)
        $txtQuick.Text = ''
        $txtQuick.Focus() | Out-Null
    } catch { Write-Log "Quick add: $_"; Show-Msg "Error: $_" $true }
})

# ---------- Quick deadline buttons ----------
function Set-QuickDeadline([string]$kind) {
    $now = Get-Date
    $cur = Get-PickedDateTime $dpDeadline $cbHour $cbMinute
    $h = if ($cur) { $cur.Hour } else { 17 }
    $mi = if ($cur) { $cur.Minute } else { 0 }
    switch ($kind) {
        'today' {
            if ((Test-Weekend $now) -and -not $script:formPersonal) { Show-Msg 'Today is a day off - use Tomorrow or pick a date.' $true; return }
            $d = $now.Date; $h = 17; $mi = 0
        }
        'tomorrow' { $d = if ($script:formPersonal) { $now.Date.AddDays(1) } else { Add-Workdays $now.Date 1 } }
        'nextmon' {
            # The Monday AFTER the next workday, so it never equals "Tomorrow"
            $d = (Add-Workdays $now.Date 1).AddDays(1)
            while ($d.DayOfWeek -ne 'Monday') { $d = $d.AddDays(1) }
        }
        'eow' {
            $d = $now.Date; while ($d.DayOfWeek -ne 'Friday') { $d = $d.AddDays(1) }
            $h = 17; $mi = 0
            if ($d.AddHours(17) -le $now) { $d = $d.AddDays(7) }
        }
    }
    $dt = $d.AddHours($h).AddMinutes($mi)
    Set-PickedDateTime $dpDeadline $cbHour $cbMinute $dt
    Show-DeadlineChange
    if ($dt -le $now) { Show-Msg ("Deadline {0} has already passed." -f (Format-Show $dt)) $true }
    else { Show-Msg ("Deadline set to {0}" -f (Format-Show $dt)) }
}

# Visual feedback: flash the date box and pop the calendar open on the new date for ~2s
$script:brFlash = New-Brush '#FFE082'
$script:calTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:calTimer.Interval = [TimeSpan]::FromMilliseconds(1800)
$script:calTimer.add_Tick({
    try {
        $script:calTimer.Stop()
        $dpDeadline.ClearValue([System.Windows.Controls.Control]::BackgroundProperty)
        $popup = $dpDeadline.Template.FindName('PART_Popup', $dpDeadline)
        $hovered = $popup -and $popup.Child -and $popup.Child.IsMouseOver
        if ($dpDeadline.IsDropDownOpen -and -not $hovered) { $dpDeadline.IsDropDownOpen = $false }
    } catch { Write-Log "Calendar close: $_" }
})
function Show-DeadlineChange {
    $dpDeadline.Background = $script:brFlash
    $dpDeadline.DisplayDate = [datetime]$dpDeadline.SelectedDate
    $dpDeadline.IsDropDownOpen = $true
    $script:calTimer.Stop()
    $script:calTimer.Start()
}

# "Today 17:00" makes no sense on Sat/Sun - grey it out then
function Update-QuickButtons {
    $wk = (Test-Weekend (Get-Date)) -and -not $script:formPersonal
    $qToday.IsEnabled = -not $wk
    $qToday.ToolTip = if ($wk) { 'Today is a day off' } else { 'Today at 17:00' }
}
$qToday.add_Click({ Set-QuickDeadline 'today' })
$qTomorrow.add_Click({ Set-QuickDeadline 'tomorrow' })
$qNextMon.add_Click({ Set-QuickDeadline 'nextmon' })
$qEow.add_Click({ Set-QuickDeadline 'eow' })

# ---------- Global hotkey Ctrl+Alt+T ----------
$hotkeySrc = @'
using System;
using System.Windows.Forms;
using System.Runtime.InteropServices;
public class TaskAlertHotkey : NativeWindow, IDisposable {
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    public event EventHandler Pressed;
    public bool Registered;
    public TaskAlertHotkey(uint mods, uint vk) {
        CreateHandle(new CreateParams());
        Registered = RegisterHotKey(Handle, 1, mods, vk);
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg == 0x0312) { EventHandler p = Pressed; if (p != null) p(this, EventArgs.Empty); }
        base.WndProc(ref m);
    }
    public void Dispose() { UnregisterHotKey(Handle, 1); DestroyHandle(); }

    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, IntPtr pid);
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    // Bring a window to the front even when another app currently has focus
    public static void ForceForeground(IntPtr h) {
        if (IsIconic(h)) ShowWindow(h, 9);
        // Windows only lets the app that got the latest input take focus: tap Alt so that is us
        keybd_event(0x12, 0, 0, UIntPtr.Zero);
        keybd_event(0x12, 0, 2, UIntPtr.Zero);
        uint fgThread = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero);
        uint me = GetCurrentThreadId();
        if (fgThread != 0 && fgThread != me) {
            AttachThreadInput(me, fgThread, true);
            BringWindowToTop(h); SetForegroundWindow(h);
            AttachThreadInput(me, fgThread, false);
        } else { BringWindowToTop(h); SetForegroundWindow(h); }
    }
}
'@
function Open-QuickAdd {
    Show-Main
    try {
        # Briefly topmost so it is surely visible above other apps
        $script:main.Topmost = $true
        $h = (New-Object System.Windows.Interop.WindowInteropHelper($script:main)).Handle
        [TaskAlertHotkey]::ForceForeground($h)
        $script:main.Activate() | Out-Null
        $script:main.Topmost = $false
    } catch { Write-Log "Foreground: $_" }
    $txtQuick.Focus() | Out-Null
    [System.Windows.Input.Keyboard]::Focus($txtQuick) | Out-Null
    $txtQuick.SelectAll()
}
$script:hotkey = $null
try {
    Add-Type -TypeDefinition $hotkeySrc -ReferencedAssemblies System.Windows.Forms
    # MOD_ALT(1) | MOD_CONTROL(2) | MOD_NOREPEAT(0x4000), key 'T'
    $script:hotkey = New-Object TaskAlertHotkey([uint32]0x4003, [uint32]0x54)
    if ($script:hotkey.Registered) {
        $script:hotkey.add_Pressed({ try { Open-QuickAdd } catch { Write-Log "Hotkey: $_" } })
    } else {
        $script:quickHintDefault = 'Type e.g. "Send report tomorrow 15:00", "#Meeting Sync mon 9:30" (#name = project, #me = personal) or "Timesheet daily 16:30" (repeats), then press Enter.   (Ctrl+Alt+T is taken by another app.)'
        Write-Log 'Ctrl+Alt+T could not be registered (used by another app).'
    }
} catch { Write-Log "Hotkey setup: $_" }

$btnAdd.add_Click({
    try {
        $name = $txtName.Text.Trim()
        if (-not $name) { Show-Msg 'Please enter a task name.' $true; $txtName.Focus() | Out-Null; return }
        $deadline = Get-PickedDateTime $dpDeadline $cbHour $cbMinute
        if (-not $deadline) { Show-Msg 'Please pick a deadline date (Sat/Sun not allowed).' $true; return }
        $minsBefore = [int]$cbAlert.SelectedItem.Tag
        if ($minsBefore -lt 0) {
            $alertAt = Get-PickedDateTime $dpAlert $cbAlertHour $cbAlertMinute
            if (-not $alertAt) { Show-Msg 'Please pick a reminder date.' $true; return }
            if ($alertAt -gt $deadline) { Show-Msg 'Reminder time must be at or before the deadline.' $true; return }
        } else {
            $alertAt = $deadline.AddMinutes(-$minsBefore)
        }
        $repeat = Get-FormRepeat
        if ($repeat -eq 'hours:0') { Show-Msg 'Type the number of hours for "Every ... hours" (1-12).' $true; $cbRepeatHours.Focus() | Out-Null; return }
        $personal = [bool]$rbPersonal.IsChecked
        $project = if ($personal) { '' } else { Get-FormCategory }
        # Repeating: keep the custom reminder as a fixed "N minutes before" so it carries to every repeat
        if ($repeat -and $minsBefore -lt 0) { $minsBefore = [int]($deadline - $alertAt).TotalMinutes }
        $existing = if ($script:editingId) { Find-Task $script:editingId } else { $null }
        if (-not $existing) {
            Add-TaskEntry $name $txtDetails.Text.Trim() $deadline $minsBefore $alertAt '' $project $repeat $personal
            Reset-Form
            return
        }
        # Editing: update and reset the reminder state so it alerts again
        Close-Alert $existing.Id
        $existing.Name = $name
        $existing.Details = $txtDetails.Text.Trim()
        $existing.Deadline = Format-TaskDate $deadline
        $existing.AlertAt = Format-TaskDate $alertAt
        $existing.AlertMinutes = $minsBefore
        $existing.Fired = $false
        $existing.DeadlineFired = ($alertAt -ge $deadline)
        $existing.Done = $false
        Set-TaskProp $existing 'Category' $project
        Set-TaskProp $existing 'Personal' $personal
        Set-TaskProp $existing 'Repeat' $repeat
        Set-TaskProp $existing 'RepeatStart' ($deadline.Hour * 60 + $deadline.Minute)
        $verb = if ($repeat) { 'Saved (' + (Get-RepeatLabel $repeat).ToLower() + ')' } else { 'Saved' }
        Save-Tasks
        Reset-Form
        if ($alertAt -le (Get-Date)) { Show-Msg "$verb. Reminder time already passed, so it will alert now." }
        else { Show-Msg ("{0}. Will remind at {1}" -f $verb, (Format-Show $alertAt)) }
        Update-List
        Test-Alerts
    } catch { Write-Log "Add: $_"; Show-Msg "Error: $_" $true }
})

$txtDetails.add_TextChanged({
    $n = Set-LinkedText $tbLinks $txtDetails.Text $true
    $tbLinks.Visibility = if ($n -gt 0) { 'Visible' } else { 'Collapsed' }
})
$lvTasks.add_SelectionChanged({ Update-DetailPanel })
$lvTasks.add_MouseDoubleClick({ if ($lvTasks.SelectedItem) { Edit-Task (Find-Task $lvTasks.SelectedItem.Id) } })
$btnEdit.add_Click({
    $sel = $lvTasks.SelectedItem
    if (-not $sel) { Show-Msg 'Select a task in the list first.' $true; return }
    Edit-Task (Find-Task $sel.Id)
})

function Switch-TaskDone($t) {
    if (-not $t) { return }
    if ((Test-Repeat $t) -and -not $t.Done) {
        # Repeating: "done" means done for this time - move on to the next one
        Close-Alert $t.Id
        $next = Move-TaskToNextRepeat $t
        Save-Tasks; Update-List
        Show-Msg ("'{0}' done for now - next reminder {1}" -f $t.Name, (Format-Show (Get-TaskDate $t.AlertAt)))
        return
    }
    $t.Done = -not $t.Done
    Save-Tasks
    if ($t.Done) { Close-Alert $t.Id }
    Update-List
}

function Remove-TaskAsk($t) {
    if (-not $t) { return }
    $r = [System.Windows.MessageBox]::Show("Delete task `"$($t.Name)`"?", 'Task Alert', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    Close-Alert $t.Id
    $script:tasks.Remove($t)
    if ($script:editingId -eq $t.Id) { Reset-Form }
    Save-Tasks
    Update-List
}

# Remind again at $when (deadline unchanged)
function Set-TaskSnooze($t, [datetime]$when) {
    Close-Alert $t.Id
    $t.Done = $false
    $t.AlertAt = Format-TaskDate $when
    $t.Fired = $false
    $t.DeadlineFired = ($when -ge (Get-TaskDate $t.Deadline))
    Save-Tasks
    Update-List
    Show-Msg ("Will remind '{0}' again at {1}" -f $t.Name, (Format-Show $when))
}

# Push the deadline by $workdays workdays, keeping the same reminder gap
function Move-TaskDeadline($t, [int]$workdays) {
    $dl = Get-TaskDate $t.Deadline
    $gap = $dl - (Get-TaskDate $t.AlertAt)
    $base = if ($dl -lt (Get-Date)) { (Get-Date).Date.AddHours($dl.Hour).AddMinutes($dl.Minute) } else { $dl }
    $newDl = Add-Workdays $base.Date $workdays
    $newDl = $newDl.AddHours($dl.Hour).AddMinutes($dl.Minute)
    $newAl = $newDl - $gap
    Close-Alert $t.Id
    $t.Deadline = Format-TaskDate $newDl
    $t.AlertAt = Format-TaskDate $newAl
    $t.Fired = $false
    $t.DeadlineFired = ($newAl -ge $newDl)
    $t.Done = $false
    Save-Tasks
    Update-List
    Show-Msg ("Moved deadline of '{0}' to {1}" -f $t.Name, (Format-Show $newDl))
}

$btnDone.add_Click({
    $sel = $lvTasks.SelectedItem
    if (-not $sel) { Show-Msg 'Select a task in the list first.' $true; return }
    Switch-TaskDone (Find-Task $sel.Id)
})

$btnDelete.add_Click({
    $sel = $lvTasks.SelectedItem
    if (-not $sel) { Show-Msg 'Select a task in the list first.' $true; return }
    Remove-TaskAsk (Find-Task $sel.Id)
})

# ---------- Right-click menu on the task list ----------
$script:onMenu = {
    try {
        $sel = $lvTasks.SelectedItem
        if (-not $sel) { return }
        $t = Find-Task $sel.Id
        if (-not $t) { return }
        $action = [string]$this.Tag
        $now = Get-Date
        switch -Wildcard ($action) {
            'edit'      { Edit-Task $t }
            'copyform'  { Edit-Task $t $true }
            'snooze:*'  { Set-TaskSnooze $t $now.AddMinutes([int]$action.Split(':')[1]) }
            'morning'   { Set-TaskSnooze $t (Add-Workdays $now.Date 1).AddHours(9) }
            'atdl'      { Set-TaskSnooze $t (Get-TaskDate $t.Deadline) }
            'shift:*'   { Move-TaskDeadline $t ([int]$action.Split(':')[1]) }
            'done'      { Switch-TaskDone $t }
            'clip'      {
                $txt = $t.Name
                if ($t.Details) { $txt += "`r`n" + $t.Details }
                $txt += "`r`nDeadline: " + (Format-Show (Get-TaskDate $t.Deadline))
                [System.Windows.Clipboard]::SetText($txt)
                Show-Msg 'Task copied to clipboard.'
            }
            'link|*'    {
                $u = $action.Substring(5)
                if ($u -notmatch '^https?://') { $u = 'https://' + $u }
                Start-Process $u
            }
            'delete'    { Remove-TaskAsk $t }
            'cat|*'     {
                $c = $action.Substring(4)
                if ($c -eq $script:noCategory) { $c = '' }
                Set-TaskProp $t 'Category' $c
                Save-Tasks; Update-List
                Show-Msg $(if ($c) { "'$($t.Name)' is now in [$c]." } else { "Removed project from '$($t.Name)'." })
            }
            'catmanage' { Show-CategoryDialog }
            'ptoggle'   {
                $p = -not [bool]$t.Personal
                Set-TaskProp $t 'Personal' $p
                if ($p) { Set-TaskProp $t 'Category' '' }
                Save-Tasks; Update-List
                Show-Msg $(if ($p) { "'$($t.Name)' is now a personal reminder (blue)." } else { "'$($t.Name)' is now a work task (red)." })
            }
            'norepeat'  {
                Set-TaskProp $t 'Repeat' ''
                Save-Tasks; Update-List
                Show-Msg ("'{0}' no longer repeats - it reminds once more at {1}." -f $t.Name, (Format-Show (Get-TaskDate $t.AlertAt)))
            }
        }
    } catch { Write-Log "Menu: $_"; Show-Msg "Error: $_" $true }
}

function New-MenuItem([string]$header, [string]$tag) {
    $mi = New-Object System.Windows.Controls.MenuItem
    # TextBlock header so "_" (e.g. in links) isn't treated as an access key
    $tbh = New-Object System.Windows.Controls.TextBlock
    $tbh.Text = $header
    $mi.Header = $tbh
    if ($tag) { $mi.Tag = $tag; $mi.add_Click($script:onMenu) }
    return $mi
}

$lvTasks.ContextMenu = New-Object System.Windows.Controls.ContextMenu
$lvTasks.add_ContextMenuOpening({
    try {
        # Only open the menu when right-clicking on a task row
        $el = $_.OriginalSource
        while ($el -and -not ($el -is [System.Windows.Controls.ListViewItem])) {
            if ($el -is [System.Windows.Media.Visual]) { $el = [System.Windows.Media.VisualTreeHelper]::GetParent($el) }
            else { $el = [System.Windows.LogicalTreeHelper]::GetParent($el) }
        }
        if (-not $el) { $_.Handled = $true; return }
        $lvTasks.SelectedItem = $el.DataContext
        $t = Find-Task $el.DataContext.Id
        if (-not $t) { $_.Handled = $true; return }

        $cm = $lvTasks.ContextMenu
        $cm.Items.Clear()
        [void]$cm.Items.Add((New-MenuItem '✎  Edit / remind again' 'edit'))
        $snooze = New-MenuItem '⏰  Remind me again' $null
        [void]$snooze.Items.Add((New-MenuItem 'In 30 minutes' 'snooze:30'))
        [void]$snooze.Items.Add((New-MenuItem 'In 1 hour' 'snooze:60'))
        [void]$snooze.Items.Add((New-MenuItem 'In 2 hours' 'snooze:120'))
        [void]$snooze.Items.Add((New-MenuItem 'Next workday at 09:00' 'morning'))
        if ((Get-TaskDate $t.Deadline) -gt (Get-Date)) {
            [void]$snooze.Items.Add((New-MenuItem 'At the deadline' 'atdl'))
        }
        [void]$cm.Items.Add($snooze)
        $shift = New-MenuItem '📅  Push deadline' $null
        [void]$shift.Items.Add((New-MenuItem '+1 workday' 'shift:1'))
        [void]$shift.Items.Add((New-MenuItem '+2 workdays' 'shift:2'))
        [void]$shift.Items.Add((New-MenuItem '+1 week (5 workdays)' 'shift:5'))
        [void]$cm.Items.Add($shift)
        if ($t.Personal) { [void]$cm.Items.Add((New-MenuItem '🔴  Switch to Work task (red)' 'ptoggle')) }
        else { [void]$cm.Items.Add((New-MenuItem '🔵  Switch to Personal (blue)' 'ptoggle')) }
        $catMenu = New-MenuItem '🏷  Project' $null
        if ($t.Personal) { $catMenu.Visibility = 'Collapsed' }
        foreach ($c in @($script:noCategory) + @($script:categories)) {
            $cur = if ([string]$t.Category) { [string]$t.Category } else { $script:noCategory }
            $label = if ($c -ieq $cur) { "✓  $c" } else { "     $c" }
            [void]$catMenu.Items.Add((New-MenuItem $label "cat|$c"))
        }
        [void]$catMenu.Items.Add((New-Object System.Windows.Controls.Separator))
        [void]$catMenu.Items.Add((New-MenuItem 'Manage projects...' 'catmanage'))
        [void]$cm.Items.Add($catMenu)
        [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))
        if (Test-Repeat $t) {
            [void]$cm.Items.Add((New-MenuItem '✔  Done for now (skip to next time)' 'done'))
            [void]$cm.Items.Add((New-MenuItem '⏹  Stop repeating' 'norepeat'))
        } else {
            [void]$cm.Items.Add((New-MenuItem $(if ($t.Done) { '↺  Mark as not done' } else { '✔  Mark done' }) 'done'))
        }
        [void]$cm.Items.Add((New-MenuItem '⧉  Duplicate task' 'copyform'))
        [void]$cm.Items.Add((New-MenuItem '📋  Copy to clipboard' 'clip'))
        $links = @([regex]::Matches([string]$t.Details, $script:urlRegex) | ForEach-Object { $_.Value.TrimEnd('.', ',', ';', ':', ')', ']', '}', '!', '?', "'") })
        if ($links.Count -gt 0) {
            $lm = New-MenuItem '🔗  Open link' $null
            foreach ($u in $links) { [void]$lm.Items.Add((New-MenuItem $u "link|$u")) }
            [void]$cm.Items.Add($lm)
        }
        [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))
        [void]$cm.Items.Add((New-MenuItem '🗑  Delete' 'delete'))
    } catch { Write-Log "ContextMenu: $_" }
})

$txtName.add_KeyDown({ if ($_.Key -eq 'Return') { $btnAdd.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))) } })

$script:main.add_Closing({
    if (-not $script:exiting) {
        $_.Cancel = $true
        $script:main.Hide()
        if (-not $script:balloonShown) {
            $script:balloonShown = $true
            $script:tray.ShowBalloonTip(4000, 'Task Alert is still running',
                'It keeps running in the system tray to remind you. Click the red dot icon to open it again.', 'Info')
        }
    }
})

# ---------- Main timer: flashing + checking reminder times ----------
$script:timer = New-Object System.Windows.Threading.DispatcherTimer
$script:timer.Interval = [TimeSpan]::FromMilliseconds(450)
$script:timer.add_Tick({
    try {
        $script:tick++
        if ($script:alertOrder.Count -gt 0) { Update-Flash }
        if ($script:tick % 4 -eq 0) {
            Test-Alerts
            if ($script:showEvent.WaitOne(0)) { Show-Main }
        }
        if ($script:tick % 30 -eq 0) {
            foreach ($w in $script:alertOrder) { Update-AlertText $w; $w.Topmost = $false; $w.Topmost = $true }
            if ($script:main.IsVisible) { Update-List; Update-QuickButtons }
        }
        # Beep again every ~30s while a popup is still open
        if ($script:alertOrder.Count -gt 0 -and $script:tick % 66 -eq 0) {
            try { [System.Media.SystemSounds]::Exclamation.Play() } catch {}
        }
    } catch { Write-Log "Tick: $_" }
})

# ---------- Start ----------
Load-Tasks
Load-Categories
Update-CategoryCombo ''
$cbCategory.add_SelectionChanged({ if ($txtQuick) { try { Update-QuickPreview } catch {} } })
Reset-Form
$txtMsg.Text = ''
Update-QuickPreview
Update-QuickButtons
Update-List
$script:main.add_Loaded({ $txtQuick.Focus() | Out-Null })
if (-not $Minimized) { $script:main.Show() }
Test-Alerts
$script:timer.Start()
[void]$script:app.Run()
$script:mutex.ReleaseMutex()
