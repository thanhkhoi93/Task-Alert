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
}

function Remove-Match([string]$s, $m) { return $s.Remove($m.Index, $m.Length).Insert($m.Index, ' ') }

function ConvertFrom-QuickText([string]$text, [datetime]$now = (Get-Date)) {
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
            @{ rx = '\b(?:next\s+)?(monday|mon|tuesday|tues|tue|wednesday|wed|thursday|thurs|thur|thu|friday|fri|t[2-6])\b|thứ\s*([2-6])'; kind = 'weekday' }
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
                    $key = if ($m.Groups[1].Success) { $m.Groups[1].Value.ToLower() } else { $m.Groups[2].Value }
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
    # Keep the deadline inside working hours 08:00-17:59
    if ($dl -and $dl.Hour -lt 8) {
        $dl = $dl.Date.AddHours(8); [void]$notes.Add('before work hours, set to 08:00')
    } elseif ($dl -and $dl.Hour -gt 17) {
        $dl = $dl.Date.AddHours(17); [void]$notes.Add('after work hours, set to 17:00')
        if ($dl -le $now) { $dl = (Add-Workdays $now.Date 1).AddHours(8); [void]$notes.Add('so next workday 08:00') }
    }
    if ($dl -and (Test-Weekend $dl)) {
        $dl = (Get-Workday $dl.Date).AddHours($dl.Hour).AddMinutes($dl.Minute)
        [void]$notes.Add('weekend, moved to Monday')
    }

    # --- task name = whatever is left, minus filler words at the edges ---
    $name = ($s -replace '\s+', ' ').Trim()
    $filler = '^(at|by|on|due|before|until|lúc|vào|trước)\s+|\s+(at|by|on|due|before|until|lúc|vào|trước)$|^(at|by|on|lúc|vào)$'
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
            foreach ($t in $arr) { if ($t -and $t.Id) { [void]$script:tasks.Add($t) } }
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
        Title="Task Alert" Width="980" Height="790" MinWidth="820" MinHeight="620"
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
          <Button x:Name="btnCats" DockPanel.Dock="Right" Content="⚙" Padding="8,2" Margin="6,0,0,0" ToolTip="Add / rename / delete categories"/>
          <ComboBox x:Name="cbCategory" DockPanel.Dock="Right" Width="160"/>
          <TextBlock DockPanel.Dock="Right" Text="Category" Foreground="#555" VerticalAlignment="Center" Margin="14,0,8,0"/>
          <TextBox x:Name="txtName" Padding="6,4"/>
        </DockPanel>

        <TextBlock Grid.Row="1" Style="{StaticResource Label}" Text="Details" VerticalAlignment="Top" Margin="0,4,10,8"/>
        <StackPanel Grid.Row="1" Grid.Column="1" Margin="0,0,0,8">
          <TextBox x:Name="txtDetails" Padding="6,4" Height="58" AcceptsReturn="True"
                   TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
          <TextBlock x:Name="tbLinks" TextWrapping="Wrap" Margin="2,4,0,0" Visibility="Collapsed"/>
        </StackPanel>

        <TextBlock Grid.Row="2" Style="{StaticResource Label}" Text="Deadline"/>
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
          <GridViewColumn Header="Task" Width="170" DisplayMemberBinding="{Binding Name}"/>
          <GridViewColumn Header="Category" Width="105">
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
          <GridViewColumn Header="Details" Width="110" DisplayMemberBinding="{Binding DetailsShort}"/>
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
          <GridViewColumn Header="Remind" Width="105" DisplayMemberBinding="{Binding AlertText}"/>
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

# ======================= App & windows =======================
$script:app = New-Object System.Windows.Application
$script:app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
$script:app.add_DispatcherUnhandledException({ Write-Log "Unhandled: $($_.Exception)"; $_.Handled = $true })

$script:main = [Windows.Markup.XamlReader]::Parse($mainXaml)
foreach ($n in 'txtCount','txtName','txtDetails','dpDeadline','cbHour','cbMinute','cbAlert','pnlCustom','dpAlert',
               'cbAlertHour','cbAlertMinute','btnAdd','btnClear','txtMsg','lvTasks','btnDone','btnDelete','chkShowDone','chkStartup',
               'tbLinks','pnlDetail','tbDetail','btnEdit','txtQuick','tbQuickHint','qToday','qTomorrow','qNextMon','qEow',
               'cbCategory','btnCats') {
    Set-Variable -Name $n -Value $script:main.FindName($n) -Scope Script
}

$script:appIcon = New-AppIcon
$script:main.Icon = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHIcon(
    $script:appIcon.Handle, [System.Windows.Int32Rect]::Empty,
    [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())

# ---------- 24h time pickers: [hour 00-23] : [minute 00-59] ----------
$script:workStart = 8
$script:workEnd   = 17
$hours = $script:workStart..$script:workEnd | ForEach-Object { '{0:00}' -f $_ }
$mins  = 0..59 | ForEach-Object { '{0:00}' -f $_ }
foreach ($h in $hours) { [void]$cbHour.Items.Add($h); [void]$cbAlertHour.Items.Add($h) }
foreach ($m in $mins)  { [void]$cbMinute.Items.Add($m); [void]$cbAlertMinute.Items.Add($m) }

# Put a date + time into a (DatePicker, hour, minute) set
function Set-PickedDateTime($dp, $cbH, $cbM, [datetime]$d) {
    $dp.SelectedDate = $d.Date
    $dp.DisplayDate = $d.Date
    # Hour list only has working hours (08-17); clamp anything outside
    $h = [math]::Min([math]::Max($d.Hour, $script:workStart), $script:workEnd)
    $cbH.SelectedIndex = $h - $script:workStart
    $cbM.SelectedIndex = if ($d.Hour -eq $h) { $d.Minute } else { 0 }
}
# Read date + time from a picker set; $null if no date picked
function Get-PickedDateTime($dp, $cbH, $cbM) {
    if (-not $dp.SelectedDate) { return $null }
    return ([datetime]$dp.SelectedDate).Date.AddHours([int]$cbH.SelectedItem).AddMinutes([int]$cbM.SelectedItem)
}

# ---------- Block Sat & Sun in the calendars (1 year back to 5 years ahead) ----------
foreach ($dp in $dpDeadline, $dpAlert) {
    $sat = (Get-Date).Date.AddYears(-1)
    while ($sat.DayOfWeek -ne 'Saturday') { $sat = $sat.AddDays(1) }
    $end = (Get-Date).Date.AddYears(5)
    while ($sat -lt $end) {
        $dp.BlackoutDates.Add((New-Object System.Windows.Controls.CalendarDateRange($sat, $sat.AddDays(1))))
        $sat = $sat.AddDays(7)
    }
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
    if ($dl -le $now) {
        # Old deadline has passed: suggest the next workday, same time
        $dl = (Add-Workdays $now.Date 1).AddHours($dl.Hour).AddMinutes($dl.Minute)
        $msg = 'Old deadline has passed - moved to the next workday. Adjust it, then click Save.'
    } elseif (Test-Weekend $dl) {
        $dl = Get-Workday $dl
        $msg = 'Old deadline was on a weekend - moved to Monday. Check it, then click Save.'
    }
    Show-Msg $msg
    Set-PickedDateTime $dpDeadline $cbHour $cbMinute $dl
    $m = [int]$t.AlertMinutes
    if ($m -lt 0 -or -not (Select-AlertOption $m)) {
        [void](Select-AlertOption -1)
        if ($al -gt $dl -or $al -le $now -or (Test-Weekend $al)) { $al = $dl }
        Set-PickedDateTime $dpAlert $cbAlertHour $cbAlertMinute $al
    }
    Update-CategoryCombo ([string]$t.Category)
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
    # Default deadline: always the NEXT workday, at the next full hour (kept within working hours 08-17)
    $h = (Get-Date).AddHours(1).Hour
    if ($h -lt $script:workStart) { $h = $script:workStart } elseif ($h -gt $script:workEnd) { $h = $script:workEnd }
    $d = (Add-Workdays (Get-Date).Date 1).AddHours($h)
    Set-PickedDateTime $dpDeadline $cbHour $cbMinute $d
    [void](Select-AlertOption 240)
    Set-PickedDateTime $dpAlert $cbAlertHour $cbAlertMinute $d
    $txtName.Focus() | Out-Null
}

# ---------- Task list ----------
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
            Id = $t.Id; Name = $t.Name; CategoryText = [string]$t.Category
            Details =$(if ($det) { $det } else { $null }); DetailsShort = $short
            DeadlineText = Format-Show $dl; AlertText = Get-AlertLabel $t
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
    $w.FindName('tTitle').Text = if ($dl -le $now) { '⚠  DEADLINE REACHED!' } else { '⏰  DEADLINE COMING UP' }
    $w.FindName('tDeadline').Text = 'Deadline: {0}   •   {1}' -f (Format-Show $dl), (Format-Span ($dl - $now))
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
                'done' { $t.Done = $true }
                'ack' {
                    if ($info.Kind -eq 'deadline') { $t.DeadlineFired = $true }
                    else { $t.Fired = $true; if ($deadlinePassed) { $t.DeadlineFired = $true } }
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
    $w.Tag = @{ Id = $t.Id; Kind = $kind }
    $w.Title = "Task Alert - $($t.Name)"
    $w.FindName('tName').Text = $t.Name
    $det = $w.FindName('tDetails')
    if ($t.Details) { [void](Set-LinkedText $det ($t.Details -replace '\s*\r?\n\s*', ' ') $false $script:brYellow) }
    else { $det.Visibility = 'Collapsed' }
    Update-AlertText $w
    foreach ($b in $w.FindName('pnlButtons').Children) { $b.add_Click($script:onAlertButton) }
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
        if ($script:flashOn) { $bd.Background = $script:brRed1; $bd.BorderBrush = $script:brYellow }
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
if ($chkStartup.IsChecked) { Set-Startup $true }
$chkStartup.add_Checked({ Set-Startup $true })
$chkStartup.add_Unchecked({ Set-Startup $false })

# ---------- Main window events ----------
$cbAlert.add_SelectionChanged({
    $pnlCustom.Visibility = if ([int]$cbAlert.SelectedItem.Tag -lt 0) { 'Visible' } else { 'Collapsed' }
    if ($txtQuick) { try { Update-QuickPreview } catch {} }
})
$chkShowDone.add_Click({ Update-List })
$btnClear.add_Click({ Reset-Form; $txtMsg.Text = '' })

# =====================================================================
#  Categories (stored in categories.json next to tasks.json)
# =====================================================================
$script:catFile = Join-Path $script:dataDir 'categories.json'
$script:categories = New-Object System.Collections.ArrayList
$script:noCategory = '(No category)'

function Load-Categories {
    $script:categories.Clear()
    if (Test-Path $script:catFile) {
        try {
            $arr = ConvertFrom-Json ([IO.File]::ReadAllText($script:catFile, [Text.Encoding]::UTF8))
            foreach ($c in $arr) { if ([string]$c) { [void]$script:categories.Add([string]$c) } }
            return
        } catch { Write-Log "Load categories: $_" }
    }
    foreach ($c in 'Work', 'Meeting', 'Report', 'Personal') { [void]$script:categories.Add($c) }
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
        Title="Categories" Width="360" Height="430" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" ShowInTaskbar="False" FontFamily="Segoe UI" FontSize="13" Background="#F4F5F7">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="12,4"/>
      <Setter Property="Margin" Value="0,0,6,0"/>
      <Setter Property="Cursor" Value="Hand"/>
    </Style>
  </Window.Resources>
  <DockPanel Margin="16">
    <TextBlock DockPanel.Dock="Top" Text="Categories" FontSize="17" FontWeight="SemiBold" Foreground="#C62828" Margin="0,0,0,4"/>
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
        if (-not $sel) { & $script:cd_say 'Select a category to rename.' $true; return }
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
        if (-not $sel) { & $script:cd_say 'Select a category to delete.' $true; return }
        $name = [string]$sel.Tag; $u = Get-CategoryUsage $name
        $q = if ($u) { "Delete '$name'? $u task$(if ($u -ne 1) { 's' }) will have no category." } else { "Delete '$name'?" }
        if ([System.Windows.MessageBox]::Show($q, 'Categories', 'YesNo', 'Question') -ne 'Yes') { return }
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
function Add-TaskEntry([string]$name, [string]$details, [datetime]$deadline, [int]$minsBefore, [datetime]$alertAt, [string]$extra = '', [string]$category = '') {
    $t = [pscustomobject]@{
        Id = [guid]::NewGuid().ToString()
        Name = $name
        Category = $category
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
    $catTxt = if ($category) { " [$category]" } else { '' }
    Show-Msg ("Added '{0}'{1} - deadline {2}, {3}.{4}" -f $name, $catTxt, (Format-Show $deadline), $when, $extra)
    Test-Alerts
}

# ---------- Quick add box ----------
$script:quickHintDefault = 'Type e.g. "Send report tomorrow 15:00" or "#Meeting Sync mon 9:30" (#name = category), then press Enter.   Ctrl+Alt+T opens this from anywhere.'
$script:brGray  = New-Brush '#888888'
$script:brGreen = New-Brush '#2E7D32'
$script:brOrange = New-Brush '#E65100'

function Get-QuickRemindMinutes {
    $m = [int]$cbAlert.SelectedItem.Tag
    if ($m -lt 0) { $m = 240 }
    return $m
}

# "#Work Send report tomorrow" -> category Work (must exist); otherwise use the form's Category
function Get-QuickParsed([string]$txt) {
    $cat = Get-FormCategory; $unknown = $null
    $m = [regex]::Match($txt, '(?<!\S)#(\S+)')
    if ($m.Success) {
        $found = Find-Category $m.Groups[1].Value
        if ($found) { $cat = $found } else { $unknown = $m.Groups[1].Value }
        $txt = Remove-Match $txt $m
    }
    $r = ConvertFrom-QuickText $txt
    $r.Category = $cat
    if ($unknown) { $r.Notes = @($r.Notes) + "no category '#$unknown'" }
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
        $mins = Get-QuickRemindMinutes
        $label = Get-AlertLabel ([pscustomobject]@{ AlertMinutes = $mins; AlertAt = $null })
        $note = if ($r.Notes.Count) { '   (' + ($r.Notes -join ', ') + ')' } else { '' }
        $catTxt = if ($r.Category) { "   ·   [$($r.Category)]" } else { '' }
        $tbQuickHint.Text = "→ '{0}'{4}   ·   deadline {1}   ·   remind {2}   ·   Enter to add{3}" -f $r.Name, (Format-Show $r.Deadline), $label, $note, $catTxt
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
            $txtName.Text = $r.Name
            Update-CategoryCombo $r.Category
            $txtQuick.Text = ''
            Show-Msg 'No date found - pick the deadline below, then click Add task.' $true
            $dpDeadline.Focus() | Out-Null
            return
        }
        $mins = Get-QuickRemindMinutes
        $extra = if ($r.Notes.Count) { ' (' + ($r.Notes -join ', ') + ')' } else { '' }
        Add-TaskEntry $r.Name '' $r.Deadline $mins ($r.Deadline.AddMinutes(-$mins)) $extra $r.Category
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
            if (Test-Weekend $now) { Show-Msg 'Today is a day off - use Tomorrow or pick a date.' $true; return }
            $d = $now.Date; $h = 17; $mi = 0
        }
        'tomorrow' { $d = Add-Workdays $now.Date 1 }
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
    $wk = Test-Weekend (Get-Date)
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
        $script:quickHintDefault = 'Type e.g. "Send report tomorrow 15:00" or "#Meeting Sync mon 9:30" (#name = category), then press Enter.   (Ctrl+Alt+T is taken by another app.)'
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
        $existing = if ($script:editingId) { Find-Task $script:editingId } else { $null }
        if (-not $existing) {
            Add-TaskEntry $name $txtDetails.Text.Trim() $deadline $minsBefore $alertAt '' (Get-FormCategory)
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
        Set-TaskProp $existing 'Category' (Get-FormCategory)
        $verb = 'Saved'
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
                Show-Msg $(if ($c) { "'$($t.Name)' is now in [$c]." } else { "Removed category from '$($t.Name)'." })
            }
            'catmanage' { Show-CategoryDialog }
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
        $catMenu = New-MenuItem '🏷  Category' $null
        foreach ($c in @($script:noCategory) + @($script:categories)) {
            $cur = if ([string]$t.Category) { [string]$t.Category } else { $script:noCategory }
            $label = if ($c -ieq $cur) { "✓  $c" } else { "     $c" }
            [void]$catMenu.Items.Add((New-MenuItem $label "cat|$c"))
        }
        [void]$catMenu.Items.Add((New-Object System.Windows.Controls.Separator))
        [void]$catMenu.Items.Add((New-MenuItem 'Manage categories...' 'catmanage'))
        [void]$cm.Items.Add($catMenu)
        [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))
        [void]$cm.Items.Add((New-MenuItem $(if ($t.Done) { '↺  Mark as not done' } else { '✔  Mark done' }) 'done'))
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
