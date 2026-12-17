param(
    [switch]$AutoStart,
    [switch]$TestExpand,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

# ---------------------------------------------------------------- single instance guard
# Without this, every restart leaves a ghost tray icon behind and a second copy
# can be launched by both the scheduled task and a manual double-click.
if (-not $SelfTest) {
    $script:OrbMutex = New-Object System.Threading.Mutex($false, 'Global\Beacon_SingleInstance')
    if (-not $script:OrbMutex.WaitOne(0)) {
        exit
    }
}

# make the process DPI-aware so mouse hit-testing is correct on monitors
# whose scale factor differs from the primary display
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class DpiAware {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
"@ -ErrorAction SilentlyContinue
try { [void][DpiAware]::SetProcessDPIAware() } catch {}

# ---------------------------------------------------------------- paths
$Base         = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $Base) { $Base = (Get-Location).Path }
# optional external timetable file; if it is missing the schedule pane just shows empty
$SchedulePath = Join-Path (Split-Path $Base -Parent) 'desktop-calendar\schedule.json'
$NotesPath    = Join-Path $Base 'notes.json'
$StatePath    = Join-Path $Base 'state.json'
$CtlDir       = Join-Path $Base 'ctl'
if (-not (Test-Path $CtlDir)) { New-Item -ItemType Directory -Path $CtlDir -Force | Out-Null }

# ---------------------------------------------------------------- helpers
function Brush([string]$hex) {
    New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
}

$COLORS = @{
    'Big Data Analytics'                                = '#FF9F0A'
    'Data Analysis'                                     = '#30D158'
    'Data Mining and AI'                                = '#BF5AF2'
    'Introduction to Data Science'                      = '#0A84FF'
    'Data Visualisation'                                = '#FF375F'
    'Research Methods and Dissertation Preparation'     = '#64D2FF'
    'Business Intelligence'                             = '#FFD60A'
    'Data and Society'                                  = '#AC8E68'
    'Data Science'                                      = '#5E5CE6'
    'Database Design'                                   = '#32ADE6'
}
$FALLBACK = @('#FF9F0A','#30D158','#BF5AF2','#0A84FF','#FF375F','#64D2FF','#FFD60A','#AC8E68','#5E5CE6','#32ADE6')

function ColorFor([string]$title) {
    if ($COLORS.ContainsKey($title)) { return $COLORS[$title] }
    $h = 0
    foreach ($ch in $title.ToCharArray()) { $h = (($h * 31) + [int]$ch) % 2147483647 }
    return $FALLBACK[$h % $FALLBACK.Length]
}

function ShortName([string]$t) {
    if ($COLORS.ContainsKey($t)) { return $t }
    if ($t.Contains(';')) { return '学院简报' }
    return $t
}

$SHORT = @{}

function ShortLabel([string]$t) {
    if (-not $t) { return '' }
    if ($t.Contains(';')) { return '简报' }

    $words = @($t -split '\s+' | Where-Object { $_ })
    if ($words.Count -le 3) { return $t }

    $take = @($words[0], $words[1], $words[2])
    # drop trailing connectors so we do not end on "and" / "to" / "of"
    while ($take.Count -gt 1 -and $take[-1] -match '^(and|to|of|the|a|an|in|for)$') {
        $take = @($take[0..($take.Count - 2)])
    }
    return ($take -join ' ')
}

# ---------------------------------------------------------------- data
$Schedule = @()
if (Test-Path $SchedulePath) {
    try {
        $rawJson = Get-Content $SchedulePath -Raw -Encoding UTF8
        $parsed = $rawJson | ConvertFrom-Json
        $Schedule = @($parsed)          # variable form expands; pipeline form would nest
        # PS 5.1 ConvertFrom-Json silently turns ISO date strings into DateTime
        foreach ($e in $Schedule) {
            $v = $e.date
            if ($v -isnot [string]) { $e.date = ([datetime]$v).ToString('yyyy-MM-dd') }
            $v = $e.start
            if ($v -isnot [string]) { $e.start = ([datetime]$v).ToString('yyyy-MM-ddTHH:mm:ss') }
            $v = $e.end
            if ($null -ne $v -and $v -isnot [string]) { $e.end = ([datetime]$v).ToString('yyyy-MM-ddTHH:mm:ss') }
        }
    } catch { $Schedule = @() }
}

# ---------------------------------------------------------------- imported ics sources
$SourcesPath = Join-Path $Base 'imported.json'

function Load-Sources {
    if (Test-Path $SourcesPath) {
        try {
            $raw = Get-Content $SourcesPath -Raw -Encoding UTF8
            if ($raw -and $raw.Trim()) {
                $o = $raw | ConvertFrom-Json
                if ($o -and $o.sources) { return @($o.sources) }
            }
        } catch {}
    }
    return @()
}

function Save-Sources($items) {
    $arr = @()
    if ($null -ne $items) { $arr = @($items | Where-Object { $null -ne $_ }) }
    $obj = [pscustomobject]@{ sources = $arr }
    $json = $obj | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($SourcesPath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

$script:Sources = Load-Sources

function Rebuild-Events {
    # 2026-11-30：多来源合在一起时按「名字+开始时间」去重。学校的整学期 ics 和本周 ics
    # 经常互相覆盖，重叠的部分在面板上是重复两行、导出到手机就是重复两节课。
    $all = @($Schedule)
    foreach ($s in $script:Sources) {
        if ($s.events) { $all += @($s.events) }
    }
    $seen = @{}
    $uniq = @()
    foreach ($e in $all) {
        if ($null -eq $e) { continue }
        $k = ([string]$e.title).ToLowerInvariant() + '|' + [string]$e.start
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        $uniq += $e
    }
    $script:Events = $uniq
}
Rebuild-Events

function Unescape-Ics([string]$s) {
    if (-not $s) { return '' }
    return $s.Replace('\n', ' ').Replace('\N', ' ').Replace('\,', ',').Replace('\;', ';').Replace('\\', '\')
}

function Convert-IcsDate([string]$s) {
    if (-not $s) { return $null }
    $s = $s.Trim().TrimEnd('Z')
    if ($s.Length -ge 15) {
        try { return [datetime]::ParseExact($s.Substring(0,15), 'yyyyMMddTHHmmss', $null) } catch {}
    }
    if ($s.Length -ge 8) {
        try { return [datetime]::ParseExact($s.Substring(0,8), 'yyyyMMdd', $null) } catch {}
    }
    return $null
}

function Convert-VEvent($e) {
    $dtstart = $null
    $dtend   = $null
    foreach ($k in $e.Keys) {
        if ($k -like 'DTSTART*') { $dtstart = $e[$k] }
        elseif ($k -like 'DTEND*') { $dtend = $e[$k] }
    }
    if (-not $dtstart) { return $null }

    $st = Convert-IcsDate $dtstart
    if (-not $st -or $st.Year -lt 2000) { return $null }
    $en = $null
    if ($dtend) { $en = Convert-IcsDate $dtend }

    $sum = ''
    if ($e.ContainsKey('SUMMARY')) { $sum = $e['SUMMARY'] }
    $loc = ''
    if ($e.ContainsKey('LOCATION')) { $loc = $e['LOCATION'] }

    $sum = ((Unescape-Ics $sum).Trim() -replace '\s+', ' ')
    $loc = ((Unescape-Ics $loc).Trim() -replace '\s+', ' ')

    return [pscustomobject]@{
        title    = $sum
        start    = $st.ToString('yyyy-MM-ddTHH:mm:ss')
        end      = $(if ($en) { $en.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
        location = $loc
        date     = $st.ToString('yyyy-MM-dd')
        time     = $st.ToString('HH:mm')
    }
}

# 2026-11-30：学校的 ics 里有些课是一条 VEVENT + RRULE（原来只留下第一次到今天那一条，
# 于是「26 号应该有两节课」只显示一节）。这里把本次见得到的形状展开：
#   FREQ=WEEKLY;INTERVAL=n;COUNT=k;BYDAY=XX  /  UNTIL=...
# 其余形状（DAILY/MONTHLY/BYDAY 列表）暂时不猜，原样返回一条 —— 宁可少一条，不要编错。
function Expand-Recurrence($ev, [string]$rrule) {
    if (-not $ev -or -not $rrule) { return @($ev) }
    if ($rrule -notmatch 'FREQ=WEEKLY') { return @($ev) }

    $interval = 1
    $m = [regex]::Match($rrule, 'INTERVAL=(\d+)')
    if ($m.Success) { $interval = [int]$m.Groups[1].Value }

    $limit = 0
    $m = [regex]::Match($rrule, 'COUNT=(\d+)')
    if ($m.Success) { $limit = [int]$m.Groups[1].Value }

    $until = $null
    $m = [regex]::Match($rrule, 'UNTIL=(\d{8}T?\d{0,6})')
    if ($m.Success) { $until = Convert-IcsDate $m.Groups[1].Value }

    # COUNT 和 UNTIL 都没写就不展开（免得跑成无限循环），最多 52 条封顶
    if ($limit -le 0 -and -not $until) { $limit = 52 }
    if ($limit -gt 260) { $limit = 260 }

    $base = $null
    try { $base = [datetime]::ParseExact([string]$ev.start, 'yyyy-MM-ddTHH:mm:ss', $null) } catch { return @($ev) }
    if (-not $base) { return @($ev) }

    $baseEnd = $null
    if ($ev.end) {
        try { $baseEnd = [datetime]::ParseExact([string]$ev.end, 'yyyy-MM-ddTHH:mm:ss', $null) } catch {}
    }

    $out = @()
    for ($i = 0; $i -lt $limit; $i++) {
        $st = $base.AddDays(7 * $interval * $i)
        if ($until -and $st -gt $until) { break }
        if ($st.Year -gt 2035) { break }
        $en = $null
        if ($baseEnd) { $en = $baseEnd.AddDays(7 * $interval * $i) }
        $out += [pscustomobject]@{
            title    = $ev.title
            start    = $st.ToString('yyyy-MM-ddTHH:mm:ss')
            end      = $(if ($en) { $en.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
            location = $ev.location
            date     = $st.ToString('yyyy-MM-dd')
            time     = $st.ToString('HH:mm')
        }
    }
    if ($out.Count -eq 0) { return @($ev) }
    return $out
}

function Parse-IcsText([string]$text) {
    $lines = $text -split "`r?`n"
    $un = New-Object System.Collections.ArrayList
    foreach ($l in $lines) {
        if ($l -match '^[ \t]' -and $un.Count -gt 0) {
            $un[$un.Count - 1] = $un[$un.Count - 1] + $l.Substring(1)
        } else { [void]$un.Add($l) }
    }

    $res = @()
    $cur = $null
    foreach ($l in $un) {
        if ($l -eq 'BEGIN:VEVENT') { $cur = @{} }
        elseif ($l -eq 'END:VEVENT') {
            if ($null -ne $cur) {
                $ev = Convert-VEvent $cur
                if ($ev) {
                    if ($cur.ContainsKey('RRULE')) {
                        foreach ($r in @(Expand-Recurrence $ev $cur['RRULE'])) {
                            if ($r) { $res += $r }
                        }
                    } else {
                        $res += $ev
                    }
                }
            }
            $cur = $null
        }
        elseif ($null -ne $cur -and $l.Contains(':')) {
            $i = $l.IndexOf(':')
            $k = $l.Substring(0, $i)
            $v = $l.Substring($i + 1)
            if (-not $cur.ContainsKey($k)) { $cur[$k] = $v }
        }
    }
    return $res
}

function Load-Notes {
    if (Test-Path $NotesPath) {
        try {
            $raw = Get-Content $NotesPath -Raw -Encoding UTF8
            if ($raw -and $raw.Trim()) {
                $o = $raw | ConvertFrom-Json
                if ($o -and $o.items) {
                    $items = @($o.items)
                    foreach ($it in $items) {
                        # ConvertFrom-Json may have turned the due string into DateTime
                        if ($null -ne $it.due -and $it.due -isnot [string]) {
                            $it.due = ([datetime]$it.due).ToString('yyyy-MM-dd')
                        }
                    }
                    return $items
                }
            }
        } catch {}
    }
    return @()
}

function Reload-Notes {
    # 外部（beacon-sync / 别处写入）改过 notes.json 时内存里那份是旧的；
    # 开面板、刷新、定时重绘之前从这里重读一次。读不懂就保持原样，不把内存清空。
    try {
        if (-not (Test-Path $NotesPath)) { return }
        $raw = [System.IO.File]::ReadAllText($NotesPath, [System.Text.Encoding]::UTF8)
        if (-not $raw -or -not $raw.Trim()) { return }
        $o = $raw | ConvertFrom-Json
        if ($null -eq $o) { return }
        $items = @($o.items | Where-Object { $null -ne $_ })
        foreach ($it in $items) {
            if ($null -ne $it.due -and $it.due -isnot [string]) {
                $it.due = ([datetime]$it.due).ToString('yyyy-MM-dd')
            }
        }
        $script:Notes = $items
    } catch {}
}

function Get-AgendaDays {
    # 日程列表取哪几天：有课的日期 ∪ 有截止日的备忘日期（都 >= 今天），排序取前 5 天。
    # 原来只按「有课的日子」取 key，于是「今天只有备忘」「备忘落在没课那天」整块被吃掉。
    $todayKey = (Get-Date).ToString('yyyy-MM-dd')
    $days = [ordered]@{}
    $cls  = @{}
    $nts  = @{}

    foreach ($e in @($script:Events)) {
        if ($null -eq $e -or -not $e.date) { continue }
        $d = [string]$e.date
        if ($d -lt $todayKey) { continue }
        if (-not $days.Contains($d)) { $days[$d] = $true; $cls[$d] = @() }
        $cls[$d] = @($cls[$d]) + $e
    }

    foreach ($n in @($script:Notes)) {
        if ($null -eq $n -or $n.done -or -not $n.due) { continue }
        $d = [string]$n.due
        if ($d -lt $todayKey) { continue }
        if (-not $days.Contains($d)) { $days[$d] = $true }
        if (-not $nts.ContainsKey($d)) { $nts[$d] = @() }
        $nts[$d] = @($nts[$d]) + $n
    }

    $keys = @($days.Keys | Sort-Object | Select-Object -First 5)
    return [pscustomobject]@{ Today = $todayKey; Keys = $keys; Classes = $cls; Notes = $nts }
}

function Save-Notes($items) {
    $arr = @()
    if ($null -ne $items) { $arr = @($items | Where-Object { $null -ne $_ }) }
    $obj = [pscustomobject]@{ items = $arr }
    $json = $obj | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($NotesPath, $json, (New-Object System.Text.UTF8Encoding($false)))
    # 自己写的盘，别让监视把它当外部改动又读一遍
    try { $script:NotesStamp = (Get-Item $NotesPath).LastWriteTimeUtc.Ticks } catch {}
    # 2026-11-30：备忘也是手机那份 feed 的一部分，改了就立刻重建 export\beacon-merged.ics，
    # 别等 22:00 才更新（否则加的 deadline 当天手机上看不到）。
    try { [void](Save-MergedIcs) } catch {}
}

$Notes = Load-Notes

if ($SelfTest) {
    # 只读自检：打印「日程会显示哪几天、每天几条」，供命令行验数据与取日期的逻辑。
    $a = Get-AgendaDays
    Write-Output ('today=' + $a.Today)
    Write-Output ('notes=' + @($script:Notes).Count)
    foreach ($k in @($a.Keys)) {
        $c = 0
        if ($a.Classes.ContainsKey($k)) { $c = @($a.Classes[$k]).Count }
        $n = 0
        if ($a.Notes.ContainsKey($k)) { $n = @($a.Notes[$k]).Count }
        Write-Output ("day=$k classes=$c notes=$n")
    }
    foreach ($x in @($script:Notes)) {
        $d = 'null'
        if ($x.due) { $d = [string]$x.due }
        $dn = 'false'
        if ($x.done) { $dn = 'true' }
        Write-Output ("note due=$d done=$dn id=$($x.id)")
    }
    exit 0
}


# pending due date for the note being written; null = no date
$script:DueDate  = $null
$script:CalYear  = (Get-Date).Year
$script:CalMonth = (Get-Date).Month

function Format-DueShort($key) {
    if (-not $key) { return '' }
    try {
        $dt = [datetime]::ParseExact([string]$key, 'yyyy-MM-dd', $null)
        return "$($MON[$dt.Month-1])$($dt.Day)日"
    } catch { return [string]$key }
}

function Load-State {
    $s = @{ Left = $null; Top = $null; GpuPick = 'auto'; WeatherLat = $null; WeatherLon = $null
            PosPin = $false; PosLeft = $null; PosTop = $null; Clocks = @(); ClockOpen = $true
            MouseProvider = 'auto'; MouseIntervalMin = 10 }
    if (Test-Path $StatePath) {
        try {
            $o = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $o.Left) { $s.Left = [double]$o.Left }
            if ($null -ne $o.Top)  { $s.Top  = [double]$o.Top }
            if ($null -ne $o.GpuPick -and "$($o.GpuPick)") { $s.GpuPick = [string]$o.GpuPick }
            if ($null -ne $o.MouseProvider -and "$($o.MouseProvider)") { $s.MouseProvider = [string]$o.MouseProvider }
            if ($null -ne $o.MouseIntervalMin -and "$($o.MouseIntervalMin)" -match '^\d+$') { $s.MouseIntervalMin = [int]$o.MouseIntervalMin }
            if ($null -ne $o.WeatherLat -and "$($o.WeatherLat)") { $s.WeatherLat = [double]$o.WeatherLat }
            if ($null -ne $o.WeatherLon -and "$($o.WeatherLon)") { $s.WeatherLon = [double]$o.WeatherLon }
            if ("$($o.PosPin)" -eq 'True') { $s.PosPin = $true }
            if ($null -ne $o.PosLeft -and "$($o.PosLeft)") { $s.PosLeft = [double]$o.PosLeft }
            if ($null -ne $o.PosTop -and "$($o.PosTop)") { $s.PosTop = [double]$o.PosTop }
            # 时间模块（2026-11-24 KJ：启动就有）：**不看存档，永远启动即开**。
            # 之前那版会用存档里的 false 把默认顶掉，导致关过一次之后每次启动都是关的——KJ 17:49 反馈的就是这个。
            $s.ClockOpen = $true
            # 世界时钟清单（2026-11-23）：[{Name, Zone}]，Zone 是 Windows 时区 ID。
            # PS 5.1 的 ConvertFrom-Json 会把单元素数组还原成对象，所以外面一律 @() 再包一层。
            if ($null -ne $o.Clocks) {
                $s.Clocks = @(@($o.Clocks) | Where-Object { $_ -and "$($_.Zone)" } | ForEach-Object {
                    $nm = [string]$_.Name
                    if (-not $nm) { $nm = ([string]$_.Zone).Split('/')[-1] }
                    @{ Name = $nm; Zone = [string]$_.Zone }
                })
            }
        } catch {}
    }
    return $s
}

function Save-State {
    $o = [pscustomobject]@{
        Left       = [double]$w.Left
        Top        = [double]$w.Top
        GpuPick    = [string]$script:GpuPick
        MouseProvider = [string]$script:MouseProvider
        MouseIntervalMin = [int]$script:MouseIntervalMin
        WeatherLat = $script:WeatherLat
        WeatherLon = $script:WeatherLon
        PosPin     = [bool]$script:PosPin
        PosLeft    = $script:PosLeft
        PosTop     = $script:PosTop
        Clocks     = @(@($script:Clocks) | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Zone = [string]$_.Zone } })
    }
    [System.IO.File]::WriteAllText($StatePath, ($o | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- xaml
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Orb" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize"
        Width="448" Height="76"
        FontFamily="Microsoft YaHei UI, Segoe UI, sans-serif">
  <Window.Resources>
    <Style x:Key="TabBtn" TargetType="Button">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border Background="{TemplateBinding Background}" CornerRadius="6" Padding="11,5">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="{x:Type ScrollBar}">
      <Setter Property="Width" Value="8"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type ScrollBar}">
            <Border Background="Transparent" Width="8">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="{x:Type Thumb}">
                        <Border CornerRadius="4" Background="#38FFFFFF" Margin="1,2"/>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid x:Name="Root">

    <Border x:Name="OrbView" Width="448" Height="76" CornerRadius="14"
            Background="#F0181B21" BorderBrush="#42FFFFFF" BorderThickness="1">
      <Grid Margin="15,0,10,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto" MaxWidth="100"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <StackPanel Grid.Column="0" VerticalAlignment="Center" Margin="0,0,20,0">
          <TextBlock x:Name="ClockText" Text="--:--" Foreground="#FFFFFF" FontSize="17"
                     FontWeight="SemiBold" HorizontalAlignment="Left"/>
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Left" Margin="0,2,0,0">
            <TextBlock x:Name="OrbDay" Text="15" Foreground="#9A9AA0" FontSize="11"/>
            <TextBlock Text="·" Foreground="#4E4E54" FontSize="11" Margin="3,0"/>
            <TextBlock x:Name="OrbWd" Text="周日" Foreground="#6E6E73" FontSize="11"/>
          </StackPanel>
          <StackPanel Orientation="Horizontal" Margin="0,2,0,0" HorizontalAlignment="Left" ToolTip="鼠标电量">
            <Grid x:Name="MouseIcon" Width="10" Height="14" VerticalAlignment="Center">
              <Grid.Clip>
                <RectangleGeometry Rect="0,0,10,14" RadiusX="5" RadiusY="5"/>
              </Grid.Clip>
              <Rectangle x:Name="MouseTrack" Width="10" Height="14" Fill="#3A404A"/>
              <Rectangle x:Name="MouseFill" Width="10" Height="0" VerticalAlignment="Bottom" Fill="#8A8A90"/>
              <Rectangle Width="1.8" Height="4.2" RadiusX="0.9" RadiusY="0.9" Fill="#14171C" VerticalAlignment="Top"
                         HorizontalAlignment="Center" Margin="0,2.6,0,0"/>
            </Grid>
            <TextBlock x:Name="MouseText" Text="--" Foreground="#6E6E73" FontSize="10.5"
                       Margin="4,0,0,0" VerticalAlignment="Center"/>
          </StackPanel>
        </StackPanel>

        <Grid Grid.Column="1" VerticalAlignment="Center" Margin="0,0,20,0">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>

          <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="0,0,0,4">
            <TextBlock x:Name="CpuText" Text="CPU --" Width="52" Foreground="#D8D8DC" FontSize="11"/>
            <TextBlock x:Name="TempText" Text="--°C" Width="42" Margin="4,0,0,0" Foreground="#6E6E73" FontSize="11"/>
            <TextBlock x:Name="GpuText" Text="GPU --" Width="56" Margin="8,0,0,0" Foreground="#D8D8DC" FontSize="11"/>
          </StackPanel>

          <StackPanel Grid.Row="1" Orientation="Horizontal">
            <TextBlock x:Name="RamText" Text="RAM --" Width="98" Foreground="#8A8A90" FontSize="11"/>
            <TextBlock x:Name="WeatherText" Text="--" Width="72" Margin="4,0,0,0" Foreground="#8A8A90" FontSize="11"/>
          </StackPanel>
        </Grid>

        <Grid Grid.Column="2" VerticalAlignment="Center" HorizontalAlignment="Left">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Ellipse x:Name="DueDot" Grid.Column="0" Width="7" Height="7" Fill="#30D158"
                   Visibility="Collapsed" VerticalAlignment="Center" Margin="0,0,6,0"/>
          <StackPanel Grid.Column="1">
            <TextBlock x:Name="NextMain" Text="—" Foreground="#F5F5F7" FontSize="11.5"
                       FontWeight="Medium" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="NextSub" Text="" Foreground="#6E6E73" FontSize="9.5"
                       Margin="0,3,0,0" TextTrimming="CharacterEllipsis"/>
          </StackPanel>
        </Grid>

        <Grid Grid.Column="3" VerticalAlignment="Center" HorizontalAlignment="Right">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <Border x:Name="MemoBtn" Grid.Row="0" Grid.Column="0" Width="20" Height="22" Background="Transparent"
                  CornerRadius="5" Cursor="Hand" ToolTip="备忘录">
            <TextBlock x:Name="MemoIcon" Text="&#xE8A5;" FontFamily="Segoe MDL2 Assets"
                       FontSize="12" Foreground="#7A7A80"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="LockBtn" Grid.Row="0" Grid.Column="1" Width="20" Height="22" Background="Transparent"
                  CornerRadius="5" Cursor="Hand" Margin="1,0,0,0" ToolTip="锁定 / 解锁">
            <TextBlock x:Name="LockIcon" Text="&#xE785;" FontFamily="Segoe MDL2 Assets"
                       FontSize="12" Foreground="#7A7A80"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="LayerBtn" Grid.Row="1" Grid.Column="0" Width="20" Height="22" Background="Transparent"
                  CornerRadius="5" Cursor="Hand" Margin="0,2,0,0" ToolTip="置顶">
            <TextBlock x:Name="LayerIcon" Text="&#xE718;" FontFamily="Segoe MDL2 Assets"
                       FontSize="12" Foreground="#0A84FF"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <Border x:Name="ClockBtn" Grid.Row="1" Grid.Column="1" Width="20" Height="22" Background="Transparent"
                  CornerRadius="5" Cursor="Hand" Margin="1,2,0,0" ToolTip="世界时钟">
            <TextBlock x:Name="ClockIcon" Text="&#xE823;" FontFamily="Segoe MDL2 Assets"
                       FontSize="12" Foreground="#7A7A80"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
        </Grid>
      </Grid>
    </Border>

    <Border x:Name="PanelView" Visibility="Collapsed" Width="380" Height="560"
            CornerRadius="16" Background="#F5141619" BorderBrush="#2EFFFFFF" BorderThickness="1">
      <Grid x:Name="PanelGrid">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="190"/>
        </Grid.RowDefinitions>

        <Grid Grid.Row="0" Margin="20,16,14,10">
          <StackPanel VerticalAlignment="Center">
            <TextBlock x:Name="HeadDate" Text="" Foreground="#F5F5F7" FontSize="16.5" FontWeight="SemiBold"/>
            <TextBlock x:Name="HeadSub" Text="" Foreground="#8A8A90" FontSize="11.5" Margin="0,3,0,0"/>
          </StackPanel>

          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,36,0">
            <Button x:Name="TabMonth" Content="月历" Style="{StaticResource TabBtn}"
                    Background="Transparent" Foreground="#8A8A90" BorderThickness="0"
                    FontSize="10.5" Cursor="Hand"/>
            <Button x:Name="TabSchedule" Content="日程" Style="{StaticResource TabBtn}" Margin="4,0,0,0"
                    Background="#33FFFFFF" Foreground="#F5F5F7" BorderThickness="0"
                    FontSize="10.5" Cursor="Hand"/>
            <Button x:Name="SettingsBtn" Style="{StaticResource TabBtn}" Margin="10,0,0,0"
                    Background="Transparent" Foreground="#8A8A90" BorderThickness="0"
                    Cursor="Hand" Padding="8,0">
              <TextBlock Text="&#xE713;" FontFamily="Segoe MDL2 Assets" FontSize="12"/>
            </Button>
          </StackPanel>

          <Button x:Name="CloseBtn" Content="✕" HorizontalAlignment="Right" VerticalAlignment="Center"
                  Width="28" Height="28" Background="Transparent" Foreground="#8A8A90"
                  BorderThickness="0" FontSize="13" Cursor="Hand" Padding="0"/>
        </Grid>

        <Grid Grid.Row="1">
          <ScrollViewer x:Name="ScheduleView" VerticalScrollBarVisibility="Auto" Margin="16,0,10,0">
            <StackPanel x:Name="ClassList" Margin="0,0,6,0"/>
          </ScrollViewer>

          <Grid x:Name="MonthView" Visibility="Collapsed" Margin="16,2,12,6">
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="*"/>
            </Grid.RowDefinitions>

            <Grid Grid.Row="0" Margin="0,0,0,8">
              <TextBlock x:Name="MvTitle" FontSize="12.5" FontWeight="SemiBold" Foreground="#F5F5F7"
                         HorizontalAlignment="Center" VerticalAlignment="Center"/>
              <Button x:Name="MvPrev" Content="‹" Width="24" Height="22" HorizontalAlignment="Left"
                      Background="Transparent" Foreground="#8A8A90" BorderThickness="0"
                      FontSize="13" Cursor="Hand" Padding="0"/>
              <Button x:Name="MvNext" Content="›" Width="24" Height="22" HorizontalAlignment="Right"
                      Background="Transparent" Foreground="#8A8A90" BorderThickness="0"
                      FontSize="13" Cursor="Hand" Padding="0"/>
            </Grid>

            <UniformGrid Grid.Row="1" Columns="7" Margin="0,0,0,4">
              <TextBlock Text="日" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
              <TextBlock Text="一" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
              <TextBlock Text="二" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
              <TextBlock Text="三" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
              <TextBlock Text="四" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
              <TextBlock Text="五" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
              <TextBlock Text="六" Foreground="#5E5E64" FontSize="9.5" HorizontalAlignment="Center"/>
            </UniformGrid>

            <UniformGrid x:Name="MvGrid" Grid.Row="2" Columns="7" Rows="6" Height="228"/>

            <Grid Grid.Row="3" Margin="0,10,0,0">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>
              <TextBlock x:Name="MvDayTitle" Grid.Row="0" Text="" Foreground="#8A8A90"
                         FontSize="11" Margin="2,0,0,6"/>
              <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto">
                <StackPanel x:Name="MvDayEvents"/>
              </ScrollViewer>
            </Grid>
          </Grid>
        </Grid>

        <Grid x:Name="NoteHeaderRow" Grid.Row="2" Margin="20,14,18,6">
          <TextBlock Text="备忘" Foreground="#8A8A90" FontSize="11.5" VerticalAlignment="Center"/>
          <TextBlock x:Name="NoteCount" Text="" Foreground="#5E5E64" FontSize="11"
                     HorizontalAlignment="Right" VerticalAlignment="Center"/>
        </Grid>

        <Grid x:Name="NoteAreaRow" Grid.Row="3" Margin="16,0,16,16">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <Border Grid.Row="0" CornerRadius="9" Background="#1FFFFFFF" Margin="0,0,0,6">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>
              <TextBox x:Name="NoteInput" Grid.Column="0" Background="Transparent" BorderThickness="0"
                       Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="11,9"
                       FontSize="12.5" VerticalContentAlignment="Center"/>
              <TextBlock x:Name="NoteHint" Grid.Column="0" Text="写点什么…" IsHitTestVisible="False"
                         Foreground="#5E5E64" FontSize="12.5" Margin="13,0,0,0"
                         VerticalAlignment="Center"/>
              <Button x:Name="DueBtn" Grid.Column="1" Content="&#x1F4C5;" Width="30" Height="30"
                      Margin="0,0,1,0" Background="Transparent" Foreground="#8A8A90"
                      BorderThickness="0" FontSize="13" Cursor="Hand"
                      VerticalAlignment="Center" Padding="0"/>
              <Button x:Name="AddBtn" Grid.Column="2" Content="+" Width="34" Height="30"
                      Margin="0,0,3,0" Background="Transparent" Foreground="#0A84FF"
                      BorderThickness="0" FontSize="18" FontWeight="SemiBold" Cursor="Hand"
                      VerticalAlignment="Center" Padding="0"/>
            </Grid>
          </Border>

          <Border x:Name="DueChip" Grid.Row="1" Visibility="Collapsed"
                  HorizontalAlignment="Left" CornerRadius="6" Background="#26FF9F0A"
                  Padding="8,3" Margin="2,0,0,6">
            <StackPanel Orientation="Horizontal">
              <TextBlock x:Name="DueText" Foreground="#FF9F0A" FontSize="10.5" VerticalAlignment="Center"/>
              <TextBlock x:Name="DueClear" Text="✕" Foreground="#FF9F0A" FontSize="9.5"
                         Cursor="Hand" Margin="6,1,0,0" VerticalAlignment="Center"/>
            </StackPanel>
          </Border>

          <ScrollViewer Grid.Row="2" VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="NoteList"/>
          </ScrollViewer>
        </Grid>
      </Grid>
    </Border>

    <Popup x:Name="CalPopup" StaysOpen="False" AllowsTransparency="True" PopupAnimation="Fade" Placement="Top">
      <Border CornerRadius="12" Background="#F51A1D23" BorderBrush="#3AFFFFFF" BorderThickness="1" Padding="12">
        <StackPanel>
          <Grid Margin="0,0,0,10">
            <TextBlock x:Name="CalTitle" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                       HorizontalAlignment="Center" VerticalAlignment="Center"/>
            <Button x:Name="CalPrev" Content="‹" Width="26" Height="24" HorizontalAlignment="Left"
                    Background="Transparent" Foreground="#8A8A90" BorderThickness="0" FontSize="14" Cursor="Hand" Padding="0"/>
            <Button x:Name="CalNext" Content="›" Width="26" Height="24" HorizontalAlignment="Right"
                    Background="Transparent" Foreground="#8A8A90" BorderThickness="0" FontSize="14" Cursor="Hand" Padding="0"/>
          </Grid>
          <UniformGrid x:Name="CalGrid" Columns="7" Rows="7"/>
        </StackPanel>
      </Border>
    </Popup>
  </Grid>
</Window>
'@

# ---------------------------------------------------------------- settings window xaml
$settingsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="日程球 设置" WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize"
        Width="640" Height="600"
        FontFamily="Microsoft YaHei UI, Segoe UI, sans-serif">
  <Window.Resources>
    <Style TargetType="{x:Type ScrollBar}">
      <Setter Property="Width" Value="8"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="{x:Type ScrollBar}">
            <Border Background="Transparent" Width="8">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="{x:Type Thumb}">
                        <Border CornerRadius="4" Background="#38FFFFFF" Margin="1,2"/>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border CornerRadius="16" Background="#FC15181E" BorderBrush="#2EFFFFFF" BorderThickness="1">
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>

      <Grid x:Name="SetHeader" Grid.Row="0" Margin="22,15,14,8" Background="Transparent">
        <TextBlock Text="设置" Foreground="#F5F5F7" FontSize="15" FontWeight="SemiBold"
                   VerticalAlignment="Center"/>
        <Button x:Name="SetCloseBtn" Content="✕" HorizontalAlignment="Right" Width="28" Height="28"
                Background="Transparent" Foreground="#8A8A90" BorderThickness="0"
                FontSize="13" Cursor="Hand" Padding="0"/>
      </Grid>

      <Grid Grid.Row="1">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="138"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <Border Grid.Column="0" Background="#0A0B0E" CornerRadius="0,0,0,16" Padding="10,2,10,12">
          <StackPanel>
            <Border x:Name="NavGpu" Tag="gpu" CornerRadius="8" Padding="11,8"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavGpuText" Text="显卡监控" FontSize="12" Foreground="#8A8A90"/>
            </Border>
            <Border x:Name="NavMouse" Tag="mouse" CornerRadius="8" Padding="11,8" Margin="0,2,0,0"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavMouseText" Text="鼠标电量" FontSize="12" Foreground="#8A8A90"/>
            </Border>
            <Border x:Name="NavPos" Tag="pos" CornerRadius="8" Padding="11,8" Margin="0,2,0,0"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavPosText" Text="出现位置" FontSize="12" Foreground="#8A8A90"/>
            </Border>
            <Border x:Name="NavLoc" Tag="loc" CornerRadius="8" Padding="11,8" Margin="0,2,0,0"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavLocText" Text="天气位置" FontSize="12" Foreground="#8A8A90"/>
            </Border>
            <Border x:Name="NavClock" Tag="clock" CornerRadius="8" Padding="11,8" Margin="0,2,0,0"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavClockText" Text="世界时钟" FontSize="12" Foreground="#8A8A90"/>
            </Border>
            <Border x:Name="NavCal" Tag="cal" CornerRadius="8" Padding="11,8" Margin="0,2,0,0"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavCalText" Text="日历订阅" FontSize="12" Foreground="#8A8A90"/>
            </Border>
            <Border x:Name="NavAbout" Tag="about" CornerRadius="8" Padding="11,8" Margin="0,2,0,0"
                    Background="Transparent" Cursor="Hand">
              <TextBlock x:Name="NavAboutText" Text="关于" FontSize="12" Foreground="#8A8A90"/>
            </Border>
          </StackPanel>
        </Border>

        <ScrollViewer Grid.Column="1" VerticalScrollBarVisibility="Auto" Margin="22,2,12,14">
          <Grid>
            <StackPanel x:Name="SetPaneGpu">
              <TextBlock Text="监控哪块显卡" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                         Margin="0,4,0,10"/>
              <WrapPanel x:Name="SetGpuRow"/>
              <TextBlock x:Name="SetGpuHint" Text="" Foreground="#6E6E73" FontSize="10.5"
                         Margin="2,8,0,0" TextWrapping="Wrap"/>
              <TextBlock Text="温度和占用每 2 秒刷新一次，切换后立即生效。"
                         Foreground="#4E4E54" FontSize="10" Margin="2,10,0,0" TextWrapping="Wrap"/>
            </StackPanel>

            <StackPanel x:Name="SetPanePos" Visibility="Collapsed">
              <TextBlock Text="面板出现位置" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                         Margin="0,4,0,6"/>
              <TextBlock Text="决定主条每次启动时出现在哪。坐标以主屏左上角为原点，左侧副屏是负数。"
                         Foreground="#6E6E73" FontSize="10.5" TextWrapping="Wrap" Margin="0,0,0,12"/>
              <WrapPanel x:Name="SetPosRow">
                <Button x:Name="SetPosPinBtn" Content="固定到当前位置" Background="#1FFFFFFF"
                        Foreground="#F5F5F7" BorderThickness="0" FontSize="11.5"
                        Padding="12,7" Margin="0,0,8,8" Cursor="Hand"/>
                <Button x:Name="SetPosFollowBtn" Content="跟随上次位置" Background="Transparent"
                        Foreground="#8A8A90" BorderThickness="0" FontSize="11.5"
                        Padding="12,7" Margin="0,0,8,8" Cursor="Hand"/>
              </WrapPanel>
              <StackPanel Orientation="Horizontal" Margin="0,4,0,0">
                <Border CornerRadius="9" Background="#1FFFFFFF" Width="104">
                  <Grid>
                    <TextBox x:Name="SetPosXInput" Background="Transparent" BorderThickness="0"
                             Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="10,8" FontSize="11.5"/>
                    <TextBlock x:Name="SetPosXPh" Text="X" IsHitTestVisible="False" Foreground="#4E4E54"
                               FontSize="11" Margin="12,0,0,0" VerticalAlignment="Center"/>
                  </Grid>
                </Border>
                <Border CornerRadius="9" Background="#1FFFFFFF" Width="104" Margin="8,0,0,0">
                  <Grid>
                    <TextBox x:Name="SetPosYInput" Background="Transparent" BorderThickness="0"
                             Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="10,8" FontSize="11.5"/>
                    <TextBlock x:Name="SetPosYPh" Text="Y" IsHitTestVisible="False" Foreground="#4E4E54"
                               FontSize="11" Margin="12,0,0,0" VerticalAlignment="Center"/>
                  </Grid>
                </Border>
                <Button x:Name="SetPosApplyBtn" Content="应用" Width="54" Height="32" Margin="8,0,0,0"
                        Background="Transparent" Foreground="#0A84FF" BorderThickness="0"
                        FontSize="11.5" Cursor="Hand" Padding="0"/>
              </StackPanel>
              <TextBlock x:Name="SetPosHint" Text="" Foreground="#6E6E73" FontSize="10"
                         Margin="2,8,0,0" TextWrapping="Wrap"/>
              <TextBlock Text="「固定」= 每次启动都回到这个点，拖动也不会记住；「跟随」= 记住你最后放的地方。"
                         Foreground="#4E4E54" FontSize="10" Margin="2,12,0,0" TextWrapping="Wrap"/>
            </StackPanel>

            <StackPanel x:Name="SetPaneLoc" Visibility="Collapsed">
              <TextBlock Text="天气位置" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                         Margin="0,4,0,6"/>
              <TextBlock Text="填这个地方的经纬度（不是窗口位置）。改完点「应用」。"
                         Foreground="#6E6E73" FontSize="10.5" TextWrapping="Wrap" Margin="0,0,0,12"/>
              <StackPanel Orientation="Horizontal">
                <Border CornerRadius="9" Background="#1FFFFFFF" Width="112">
                  <Grid>
                    <TextBox x:Name="SetLatInput" Background="Transparent" BorderThickness="0"
                             Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="10,8" FontSize="11.5"/>
                    <TextBlock x:Name="SetLatPh" Text="纬度" IsHitTestVisible="False" Foreground="#4E4E54" FontSize="11"
                               Margin="12,0,0,0" VerticalAlignment="Center"/>
                  </Grid>
                </Border>
                <Border CornerRadius="9" Background="#1FFFFFFF" Width="112" Margin="8,0,0,0">
                  <Grid>
                    <TextBox x:Name="SetLonInput" Background="Transparent" BorderThickness="0"
                             Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="10,8" FontSize="11.5"/>
                    <TextBlock x:Name="SetLonPh" Text="经度" IsHitTestVisible="False" Foreground="#4E4E54" FontSize="11"
                               Margin="12,0,0,0" VerticalAlignment="Center"/>
                  </Grid>
                </Border>
                <Button x:Name="SetLocBtn" Content="应用" Width="54" Height="32" Margin="8,0,0,0"
                        Background="Transparent" Foreground="#0A84FF" BorderThickness="0"
                        FontSize="11.5" Cursor="Hand" Padding="0"/>
              </StackPanel>
              <TextBlock x:Name="SetLocHint" Text="" Foreground="#6E6E73" FontSize="10"
                         Margin="2,8,0,0" TextWrapping="Wrap"/>
              <TextBlock Text="两个都留空就等于用谢菲尔德；想换成别处，搜「地名 + 经纬度」填进来再点「应用」。"
                         Foreground="#4E4E54" FontSize="10" Margin="2,12,0,0" TextWrapping="Wrap"/>
            </StackPanel>

            <StackPanel x:Name="SetPaneClock" Visibility="Collapsed">
              <TextBlock Text="世界时钟" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                         Margin="0,4,0,6"/>
              <TextBlock Text="点缩小条上的时钟按钮，会按下面这份清单在它下方弹出几个独立小窗（每个地区一个）。"
                         Foreground="#6E6E73" FontSize="10.5" TextWrapping="Wrap" Margin="0,0,0,12"/>
              <StackPanel x:Name="ClockList"/>
              <Border CornerRadius="9" Background="#1FFFFFFF" Margin="0,12,0,0">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBox x:Name="ClockNameInput" Grid.Column="0" Background="Transparent" BorderThickness="0"
                           Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="11,9" FontSize="11.5"/>
                  <TextBlock x:Name="ClockNamePh" Grid.Column="0" Text="地名，如 深圳" IsHitTestVisible="False"
                             Foreground="#4E4E54" FontSize="11.5" Margin="13,0,0,0" VerticalAlignment="Center"/>
                  <!-- 2026-11-23：ComboBox 的默认模板会把 Background 吃掉，白底白字根本看不清。
                       换成一个完全自己画的「◀ 时区 ▶」选择器，颜色说了算。 -->
                  <Grid Grid.Column="1" Width="196" VerticalAlignment="Center">
                    <Grid.ColumnDefinitions>
                      <ColumnDefinition Width="22"/>
                      <ColumnDefinition Width="*"/>
                      <ColumnDefinition Width="22"/>
                    </Grid.ColumnDefinitions>
                    <Border x:Name="ZonePrev" Grid.Column="0" Background="#2AFFFFFF" CornerRadius="6" Cursor="Hand">
                      <TextBlock Text="&#xE76B;" FontFamily="Segoe MDL2 Assets" FontSize="8"
                                 Foreground="#D8D8DE" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <Border x:Name="ZoneBox" Grid.Column="1" Background="#1FFFFFFF" CornerRadius="6" Margin="4,0">
                      <TextBlock x:Name="ZoneText" Text="选出区" FontSize="10.5" Foreground="#FFFFFF"
                                 HorizontalAlignment="Center" VerticalAlignment="Center"
                                 TextTrimming="CharacterEllipsis"/>
                    </Border>
                    <Border x:Name="ZoneNext" Grid.Column="2" Background="#2AFFFFFF" CornerRadius="6" Cursor="Hand">
                      <TextBlock Text="&#xE76C;" FontFamily="Segoe MDL2 Assets" FontSize="8"
                                 Foreground="#D8D8DE" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                  </Grid>
                </Grid>
              </Border>
              <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
                <Button x:Name="ClockAddBtn" Content="添加" Width="54" Height="32"
                        Background="Transparent" Foreground="#0A84FF" BorderThickness="0"
                        FontSize="11.5" Cursor="Hand" Padding="0"/>
                <TextBlock x:Name="ClockHint" Text="" Foreground="#8E8E93" FontSize="10"
                           VerticalAlignment="Center" Margin="8,0,0,0" TextWrapping="Wrap"/>
              </StackPanel>
              <TextBlock Text="每个地区一个独立小窗：加一个就多一个，删了就少一个；点时钟按钮收起全部。"
                         Foreground="#4E4E54" FontSize="10" Margin="2,12,0,0" TextWrapping="Wrap"/>
            </StackPanel>

            <StackPanel x:Name="SetPaneCal" Visibility="Collapsed">
              <TextBlock Text="日历订阅" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                         Margin="0,4,0,6"/>
              <TextBlock Text="粘贴 .ics 链接，或点下面的「选 .ics 文件」挑本地文件。几个都行，全部合并成一份显示。"
                         Foreground="#6E6E73" FontSize="10.5" TextWrapping="Wrap" Margin="0,0,0,10"/>
              <Border CornerRadius="9" Background="#1FFFFFFF">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBox x:Name="SetUrlInput" Grid.Column="0" Background="Transparent" BorderThickness="0"
                           Foreground="#F5F5F7" CaretBrush="#F5F5F7" Padding="11,9" FontSize="11.5"/>
                  <TextBlock x:Name="SetUrlHint" Grid.Column="0" Text="https://…" IsHitTestVisible="False"
                             Foreground="#4E4E54" FontSize="11.5" Margin="13,0,0,0" VerticalAlignment="Center"/>
                  <Button x:Name="SetImportBtn" Grid.Column="1" Content="导入" Width="54" Height="30"
                          Margin="0,0,4,0" Background="Transparent" Foreground="#0A84FF"
                          BorderThickness="0" FontSize="11.5" Cursor="Hand" Padding="0"
                          VerticalAlignment="Center"/>
                </Grid>
              </Border>
              <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
                <Button x:Name="SetFileBtn" Content="选 .ics 文件" Background="#1FFFFFFF"
                        Foreground="#F5F5F7" BorderThickness="0" FontSize="11.5"
                        Padding="12,7" Cursor="Hand"/>
                <Button x:Name="SetFileRefreshBtn" Content="立即刷新" Background="Transparent"
                        Foreground="#0A84FF" BorderThickness="0" FontSize="11.5"
                        Padding="10,7" Margin="4,0,0,0" Cursor="Hand"/>
              </StackPanel>
              <TextBlock x:Name="SetStatus" Text="" Foreground="#8A8A90" FontSize="10.5"
                         Margin="2,8,0,0" TextWrapping="Wrap"/>
              <Button x:Name="SetExportBtn" Content="导出 .ics" Background="#1FFFFFFF"
                      Foreground="#F5F5F7" BorderThickness="0" FontSize="11.5"
                      Padding="12,7" Margin="0,12,0,0" HorizontalAlignment="Left" Cursor="Hand"/>
              <TextBlock Text="「导出」存成文件，导进手机日历。「已导入的日历」每一项右边的「复制链接」= 把那条 ics 的订阅地址放进剪贴板，手机日历里「添加订阅日历」粘进去即可。"
                         Foreground="#6E6E73" FontSize="10" Margin="2,8,0,0" TextWrapping="Wrap"/>
              <TextBlock Text="已导入的日历" Foreground="#8A8A90" FontSize="10.5" Margin="0,16,0,8"/>
              <StackPanel x:Name="SetSourceList"/>
            </StackPanel>

            <StackPanel x:Name="SetPaneMouse" Visibility="Collapsed">
              <TextBlock Text="鼠标电量来源" Foreground="#F5F5F7" FontSize="13" FontWeight="SemiBold"
                         Margin="0,4,0,10"/>
              <WrapPanel x:Name="SetMouseRow"/>
              <TextBlock x:Name="SetMouseHint" Text="" Foreground="#6E6E73" FontSize="10.5"
                         Margin="2,8,0,0" TextWrapping="Wrap"/>
              <TextBlock Text="刷新间隔" Foreground="#8A8A90" FontSize="10.5" Margin="0,14,0,6"/>
              <WrapPanel x:Name="SetMouseIntRow"/>
              <TextBlock Text="默认只读一只鼠标（自动选第一只读得到的）；低于等于 30% 变黄、15% 变红。"
                         Foreground="#4E4E54" FontSize="10" Margin="2,10,0,0" TextWrapping="Wrap"/>
              <TextBlock Text="换型号/品牌：新雷蛇把 PID 加进 mouse-battery.py 的 RAZER_PIDS；罗技等新品牌在 PROVIDERS 里加一个读取器即可（当前已适配雷蛇 HID，罗技只留了检测入口）。"
                         Foreground="#4E4E54" FontSize="10" Margin="2,6,0,0" TextWrapping="Wrap"/>
            </StackPanel>

            <StackPanel x:Name="SetPaneAbout" Visibility="Collapsed">
              <TextBlock Text="日程球 Beacon" Foreground="#F5F5F7" FontSize="14" FontWeight="SemiBold"
                         Margin="0,4,0,4"/>
              <TextBlock Text="v1.0.19 · 日程 · 硬件监控 · 天气 · 世界时钟 · 鼠标电量" Foreground="#6E6E73"
                         FontSize="10.5" TextWrapping="Wrap"/>
              <Border Margin="0,16,0,0" CornerRadius="9" Background="#12FFFFFF" Padding="12,10">
                <StackPanel>
                  <TextBlock Text="项目主页" Foreground="#8A8A90" FontSize="10"/>
                  <TextBlock x:Name="SetRepoLink" Text="github.com/T0086/beacon" Foreground="#0A84FF"
                             FontSize="11.5" Cursor="Hand" Margin="0,4,0,0"/>
                </StackPanel>
              </Border>
              <TextBlock Text="数据全部存在本地（state / notes / imported 三个 json），不上传到任何服务器。"
                         Foreground="#4E4E54" FontSize="10" TextWrapping="Wrap" Margin="2,14,0,0"/>
            </StackPanel>
          </Grid>
        </ScrollViewer>
      </Grid>
    </Grid>
  </Border>
</Window>
'@

$w = [System.Windows.Markup.XamlReader]::Parse($xaml)

# window icon (taskbar / alt-tab)
try {
    $winIcon = Join-Path $Base 'assets\beacon.ico'
    if (-not (Test-Path $winIcon)) { $winIcon = Join-Path $Base 'app\assets\beacon.ico' }
    if (Test-Path $winIcon) {
        $w.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([uri]$winIcon)
    }
} catch {}

$OrbView   = $w.FindName('OrbView')
$PanelView = $w.FindName('PanelView')
$PanelGrid = $w.FindName('PanelGrid')
$OrbDay    = $w.FindName('OrbDay')
$OrbWd     = $w.FindName('OrbWd')
$ClockText = $w.FindName('ClockText')
$CpuText   = $w.FindName('CpuText')
$TempText  = $w.FindName('TempText')
$GpuText   = $w.FindName('GpuText')
$RamText   = $w.FindName('RamText')
$WeatherText = $w.FindName('WeatherText')
$MouseText   = $w.FindName('MouseText')
$MouseIcon   = $w.FindName('MouseIcon')
$MouseFill   = $w.FindName('MouseFill')
$NextMain  = $w.FindName('NextMain')
$NextSub   = $w.FindName('NextSub')
$DueDot    = $w.FindName('DueDot')
$ScheduleView = $w.FindName('ScheduleView')
$MonthView    = $w.FindName('MonthView')
$TabSchedule  = $w.FindName('TabSchedule')
$TabMonth     = $w.FindName('TabMonth')
$MvTitle      = $w.FindName('MvTitle')
$MvGrid       = $w.FindName('MvGrid')
$MvDayTitle   = $w.FindName('MvDayTitle')
$MvDayEvents  = $w.FindName('MvDayEvents')
$MvPrev       = $w.FindName('MvPrev')
$MvNext       = $w.FindName('MvNext')
$SettingsBtn  = $w.FindName('SettingsBtn')
$MemoBtn      = $w.FindName('MemoBtn')
$LockBtn      = $w.FindName('LockBtn')
$LockIcon     = $w.FindName('LockIcon')
$LayerBtn     = $w.FindName('LayerBtn')
$LayerIcon    = $w.FindName('LayerIcon')
$ClockBtn     = $w.FindName('ClockBtn')
$ClockIcon    = $w.FindName('ClockIcon')
$NoteHeaderRow = $w.FindName('NoteHeaderRow')
$NoteAreaRow   = $w.FindName('NoteAreaRow')

# settings window
$sw = [System.Windows.Markup.XamlReader]::Parse($settingsXaml)
$SetHeader     = $sw.FindName('SetHeader')
$SetCloseBtn   = $sw.FindName('SetCloseBtn')
$SetUrlInput   = $sw.FindName('SetUrlInput')
$SetUrlHint    = $sw.FindName('SetUrlHint')
$SetImportBtn  = $sw.FindName('SetImportBtn')
$SetFileBtn    = $sw.FindName('SetFileBtn')
$SetFileRefreshBtn = $sw.FindName('SetFileRefreshBtn')
$SetStatus     = $sw.FindName('SetStatus')
$SetSourceList = $sw.FindName('SetSourceList')
$SetGpuRow     = $sw.FindName('SetGpuRow')
$SetGpuHint    = $sw.FindName('SetGpuHint')
$SetMouseRow   = $sw.FindName('SetMouseRow')
$SetMouseIntRow = $sw.FindName('SetMouseIntRow')
$SetMouseHint  = $sw.FindName('SetMouseHint')
$SetPaneMouse  = $sw.FindName('SetPaneMouse')
$NavMouse      = $sw.FindName('NavMouse')
$NavMouseText  = $sw.FindName('NavMouseText')
$SetLatInput    = $sw.FindName('SetLatInput')
$SetLonInput    = $sw.FindName('SetLonInput')
$SetLatPh       = $sw.FindName('SetLatPh')
$SetLonPh       = $sw.FindName('SetLonPh')
$SetLocBtn      = $sw.FindName('SetLocBtn')
$SetLocHint     = $sw.FindName('SetLocHint')
$SetPaneGpu     = $sw.FindName('SetPaneGpu')
$SetPanePos     = $sw.FindName('SetPanePos')
$SetPosPinBtn    = $sw.FindName('SetPosPinBtn')
$SetPosFollowBtn = $sw.FindName('SetPosFollowBtn')
$SetPosXInput    = $sw.FindName('SetPosXInput')
$SetPosYInput    = $sw.FindName('SetPosYInput')
$NavClock        = $sw.FindName('NavClock')
$NavClockText    = $sw.FindName('NavClockText')
$SetPaneClock    = $sw.FindName('SetPaneClock')
$ClockList       = $sw.FindName('ClockList')
$ClockNameInput  = $sw.FindName('ClockNameInput')
$ClockNamePh     = $sw.FindName('ClockNamePh')
$ZonePrev        = $sw.FindName('ZonePrev')
$ZoneNext        = $sw.FindName('ZoneNext')
$ZoneText        = $sw.FindName('ZoneText')
$ClockAddBtn     = $sw.FindName('ClockAddBtn')
$ClockHint       = $sw.FindName('ClockHint')
$SetPosXPh       = $sw.FindName('SetPosXPh')
$SetPosYPh       = $sw.FindName('SetPosYPh')
$SetPosApplyBtn  = $sw.FindName('SetPosApplyBtn')
$SetPosHint      = $sw.FindName('SetPosHint')
$NavPos         = $sw.FindName('NavPos')
$NavPosText     = $sw.FindName('NavPosText')
$SetPaneLoc     = $sw.FindName('SetPaneLoc')
$SetPaneCal     = $sw.FindName('SetPaneCal')
$SetPaneAbout   = $sw.FindName('SetPaneAbout')
$NavGpu         = $sw.FindName('NavGpu')
$NavLoc         = $sw.FindName('NavLoc')
$NavCal         = $sw.FindName('NavCal')
$NavAbout       = $sw.FindName('NavAbout')
$NavGpuText     = $sw.FindName('NavGpuText')
$NavLocText     = $sw.FindName('NavLocText')
$NavCalText     = $sw.FindName('NavCalText')
$NavAboutText   = $sw.FindName('NavAboutText')
$SetRepoLink    = $sw.FindName('SetRepoLink')
$HeadDate  = $w.FindName('HeadDate')
$HeadSub   = $w.FindName('HeadSub')
$CloseBtn  = $w.FindName('CloseBtn')
$ClassList = $w.FindName('ClassList')
$NoteList  = $w.FindName('NoteList')
$NoteInput = $w.FindName('NoteInput')
$NoteHint  = $w.FindName('NoteHint')
$NoteCount = $w.FindName('NoteCount')
$AddBtn    = $w.FindName('AddBtn')
$DueBtn    = $w.FindName('DueBtn')
$DueChip   = $w.FindName('DueChip')
$DueText   = $w.FindName('DueText')
$DueClear  = $w.FindName('DueClear')
$CalPopup  = $w.FindName('CalPopup')
$CalTitle  = $w.FindName('CalTitle')
$CalGrid   = $w.FindName('CalGrid')
$CalPrev   = $w.FindName('CalPrev')
$CalNext   = $w.FindName('CalNext')

# ---------------------------------------------------------------- placement
# 安全启动：上次如果没干净退出，lock 还留着，就别信「上次位置」——
# 崩溃/断电时存下来的坐标经常是半截的，照着恢复会让条子跑到屏幕外或者叠在任务栏上。
$LockPath = Join-Path $Base 'ctl\running.lock'
$safeMode = Test-Path $LockPath
try { New-Item -ItemType Directory -Force -Path (Split-Path $LockPath) | Out-Null } catch {}
try { Set-Content -Path $LockPath -Value (Get-Date -Format 'o') -Encoding UTF8 } catch {}
$wa = [System.Windows.SystemParameters]::WorkArea
$state = Load-State
$script:GpuPick    = [string]$state.GpuPick
$script:MouseProvider = [string]$state.MouseProvider
$script:MouseIntervalMin = [int]$state.MouseIntervalMin
if ($script:MouseIntervalMin -lt 1) { $script:MouseIntervalMin = 10 }
$script:WeatherLat = $state.WeatherLat
$script:WeatherLon = $state.WeatherLon
$script:PosPin     = [bool]$state.PosPin
$script:PosLeft    = $state.PosLeft
$script:PosTop     = $state.PosTop
# 世界时钟清单（2026-11-23）：第一次用给三个默认地区，之后只认 state.json
$script:Clocks     = @(@($state.Clocks) | Where-Object { $_ -and "$($_.Zone)" })
if ($script:Clocks.Count -eq 0) {
    $script:Clocks = @(
        @{ Name = '谢菲尔德'; Zone = 'Europe/London' },
        @{ Name = '深圳';     Zone = 'Asia/Shanghai' },
        @{ Name = '多伦多';   Zone = 'America/Toronto' }
    )
}
# 时间模块每次启动都亮着；面板里关掉只影响本次运行，不写存档（KJ 2026-11-24 定：启动就有）
$script:ClocksOpen = [bool]$state.ClockOpen
# 固定位置优先：勾了「固定」就用那组坐标，不再跟随上次拖动
if ($script:PosPin -and $null -ne $script:PosLeft -and $null -ne $script:PosTop) {
    $w.Left = $script:PosLeft
    $w.Top  = $script:PosTop
} elseif (-not $safeMode -and $null -ne $state.Left -and $null -ne $state.Top) {
    $w.Left = $state.Left
    $w.Top  = $state.Top
} else {
    # Prefer the user's spot on the secondary monitor (-1912, 7).
    # If that point does not fall inside any connected display, fall back to
    # the top-right corner of the primary screen.
    $prefLeft = -1912
    $prefTop  = 7
    $prefOk   = $false
    foreach ($sc in [System.Windows.Forms.Screen]::AllScreens) {
        $b = $sc.Bounds
        if ($prefLeft -ge ($b.Left - 4)  -and $prefLeft -le ($b.Right - 200) -and
            $prefTop  -ge ($b.Top  - 4)  -and $prefTop  -le ($b.Bottom - 100)) {
            $prefOk = $true
            break
        }
    }
    if ($prefOk) {
        $w.Left = $prefLeft
        $w.Top  = $prefTop
    } else {
        $w.Left = $wa.Right - 448 - 28
        $w.Top  = $wa.Top + 20
    }
}

# keep it on some real screen; otherwise fall back to the primary corner
Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
$onScreen = $false
foreach ($sc in [System.Windows.Forms.Screen]::AllScreens) {
    $b = $sc.Bounds
    if ($w.Left -ge ($b.Left - 40)  -and $w.Left -le ($b.Right - 120) -and
        $w.Top  -ge ($b.Top  - 10)  -and $w.Top  -le ($b.Bottom - 40)) { $onScreen = $true; break }
}
if (-not $onScreen) {
    $w.Left = $wa.Right - 448 - 28
    $w.Top  = $wa.Top + 150
}

# ---------------------------------------------------------------- metrics
$script:RamTotalGB = 31.1
try {
    $os0 = Get-CimInstance Win32_OperatingSystem
    $script:RamTotalGB = [math]::Round($os0.TotalVisibleMemorySize / 1MB, 1)
} catch {}

$script:pcCpu = $null
try {
    $script:pcCpu = New-Object System.Diagnostics.PerformanceCounter('Processor', '% Processor Time', '_Total')
    $null = $script:pcCpu.NextValue()
} catch {}

$script:pcMem = $null
try {
    $script:pcMem = New-Object System.Diagnostics.PerformanceCounter('Memory', 'Available MBytes')
    $null = $script:pcMem.NextValue()
} catch {}

# ---------------------------------------------------------------- cpu temperature via LibreHardwareMonitor
$script:LhmComputer = $null
try {
    $libDir = Join-Path $Base 'lib'
    foreach ($n in @(
        'System.Runtime.CompilerServices.Unsafe.dll',
        'System.Buffers.dll',
        'System.Numerics.Vectors.dll',
        'System.Threading.Tasks.Extensions.dll',
        'System.Memory.dll',
        'HidSharp.dll',
        'LibreHardwareMonitorLib.dll')) {
        $p = Join-Path $libDir $n
        if (Test-Path $p) {
            try { [void][System.Reflection.Assembly]::Load([System.IO.File]::ReadAllBytes($p)) } catch {}
        }
    }
    $lhm = New-Object LibreHardwareMonitor.Hardware.Computer
    $lhm.IsCpuEnabled = $true
    $lhm.IsGpuEnabled = $true
    $lhm.Open()
    $script:LhmComputer = $lhm
} catch {
    $script:LhmComputer = $null
}

function Get-LhmCpuTemp {
    if (-not $script:LhmComputer) { return $null }
    try {
        foreach ($h in $script:LhmComputer.Hardware) {
            if ("$($h.HardwareType)" -ne 'Cpu') { continue }
            $h.Update()
            $best = $null
            foreach ($s in $h.Sensors) {
                if ("$($s.SensorType)" -ne 'Temperature') { continue }
                if ($null -eq $s.Value -or $s.Value -le 1) { continue }
                if ($s.Name -like 'Core (Tctl/Tdie)*') { return [double]$s.Value }
                if ($s.Name -eq 'CPU Package' -and $null -eq $best) { $best = [double]$s.Value }
                if ($s.Name -like 'Core #1*' -and $null -eq $best) { $best = [double]$s.Value }
            }
            if ($null -ne $best) { return $best }
        }
    } catch {}
    return $null
}

function Get-LhmGpuList {
    $out = @()
    if (-not $script:LhmComputer) { return $out }
    try {
        foreach ($h in $script:LhmComputer.Hardware) {
            if ("$($h.HardwareType)" -notmatch 'Gpu') { continue }
            $out += "$($h.Name)"
        }
    } catch {}
    return $out
}

function Get-LhmGpuLoad {
    if (-not $script:LhmComputer) { return $null }
    try {
        $pick = if ($script:GpuPick) { [string]$script:GpuPick } else { 'auto' }
        $entries = @()
        foreach ($h in $script:LhmComputer.Hardware) {
            $type = "$($h.HardwareType)"
            if ($type -notmatch 'Gpu') { continue }
            # honour the user's explicit adapter choice from Settings
            if ($pick -ne 'auto' -and "$($h.Name)" -ne $pick) { continue }
            $h.Update()
            $load = $null
            foreach ($s in $h.Sensors) {
                if ("$($s.SensorType)" -eq 'Load' -and "$($s.Name)" -eq 'GPU Core' -and $null -ne $s.Value) {
                    $load = [double]$s.Value
                    break
                }
            }
            if ($null -ne $load) {
                $entries += [pscustomobject]@{ Type = $type; Name = "$($h.Name)"; Load = $load }
            }
        }
        if ($entries.Count -eq 0) { return $null }

        # 1) NVIDIA adapters are always discrete - prefer them
        $nv = $entries | Where-Object { $_.Type -eq 'GpuNvidia' } | Select-Object -First 1
        if ($nv) { return $nv.Load }

        # 2) discrete AMD / Intel cards usually carry "RX " / "Radeon Pro" / "Arc "
        $disc = $entries | Where-Object { $_.Name -match 'RX |Radeon Pro|Arc ' } | Select-Object -First 1
        if ($disc) { return $disc.Load }

        # 3) single-adapter or integrated-only machine: take the busiest one
        return ($entries | Sort-Object -Property Load -Descending | Select-Object -First 1).Load
    } catch {}
    return $null
}

# ---------------------------------------------------------------- weather
$script:WeatherCache = '--'
$script:WeatherAt    = [datetime]::MinValue

function Get-WeatherDesc([int]$code) {
    if ($code -eq 0) { return '晴' }
    if ($code -eq 1 -or $code -eq 2) { return '多云' }
    if ($code -eq 3) { return '阴' }
    if ($code -eq 45 -or $code -eq 48) { return '雾' }
    if ($code -ge 51 -and $code -le 57) { return '毛毛雨' }
    if ($code -ge 61 -and $code -le 67) { return '雨' }
    if ($code -ge 71 -and $code -le 77) { return '雪' }
    if ($code -ge 80 -and $code -le 82) { return '阵雨' }
    if ($code -eq 85 -or $code -eq 86) { return '阵雪' }
    if ($code -ge 95) { return '雷雨' }
    return ''
}

function Update-Weather {
    if (((Get-Date) - $script:WeatherAt).TotalMinutes -lt 20) { return }
    $script:WeatherAt = Get-Date
    try {
        $lat = if ($null -ne $script:WeatherLat) { [double]$script:WeatherLat } else { 53.3811 }
        $lon = if ($null -ne $script:WeatherLon) { [double]$script:WeatherLon } else { -1.4701 }
        $url = "https://api.open-meteo.com/v1/forecast?latitude=$lat&longitude=$lon&current=temperature_2m,weather_code"
        $r = Invoke-RestMethod -Uri $url -TimeoutSec 8
        $t = [math]::Round([double]$r.current.temperature_2m)
        $desc = Get-WeatherDesc ([int]$r.current.weather_code)
        $script:WeatherCache = "$t°C $desc"
    } catch {
        if ($script:WeatherCache -eq '--') { $script:WeatherCache = '天气 --' }
    }
}

$script:NvSmi = $null -ne (Get-Command nvidia-smi -ErrorAction SilentlyContinue)

function Update-NextThing {
    $now = Get-Date
    $todayKey = $now.ToString('yyyy-MM-dd')
    $nowT = $now.ToString('HH:mm')
    $tomorrowKey = $now.AddDays(1).ToString('yyyy-MM-dd')

    $best = $null
    $bestKey = ''

    foreach ($e in $script:Events) {
        if ($e.date -lt $todayKey) { continue }
        if ($e.date -eq $todayKey -and $e.time -lt $nowT) { continue }
        $k = "$($e.date) $($e.time)"
        if ($null -eq $best -or $k -lt $bestKey) {
            $dt = [datetime]::ParseExact($e.date, 'yyyy-MM-dd', $null)
            $dayLabel = $(if ($e.date -eq $todayKey) { '今天' } elseif ($e.date -eq $tomorrowKey) { '明天' } else { "$($dt.Month)/$($dt.Day)" })
            $bestKey = $k
            $best = [pscustomobject]@{ Main = (ShortLabel $e.title); Sub = "$dayLabel $($e.time)"; Kind = 'class' }
        }
    }

    foreach ($n in $script:Notes) {
        if ($n.done -or -not $n.due) { continue }
        $d = [string]$n.due
        if ($d -lt $todayKey) { continue }
        $k = "$d 23:59"
        if ($null -eq $best -or $k -lt $bestKey) {
            $dd = [datetime]::ParseExact($d, 'yyyy-MM-dd', $null)
            $dayLabel = $(if ($d -eq $todayKey) { '今天' } elseif ($d -eq $tomorrowKey) { '明天' } else { "$($dd.Month)/$($dd.Day)" })
            $leftDays = ($dd.Date - $now.Date).Days
            $dotColor = $(if ($leftDays -le 0) { '#FF453A' } elseif ($leftDays -le 3) { '#FFD60A' } else { '#30D158' })
            $bestKey = $k
            $best = [pscustomobject]@{ Main = $n.text; Sub = "截止 $dayLabel"; Kind = 'due'; DotColor = $dotColor }
        }
    }

    if ($null -eq $best) {
        $NextMain.Text = '—'
        $NextMain.ToolTip = ''
        $NextMain.Foreground = Brush '#6E6E73'
        $NextSub.Text = '没有近期安排'
        $DueDot.Visibility = 'Collapsed'
        return
    }

    $NextMain.Text = $best.Main
    $NextMain.ToolTip = $best.Main
    $NextSub.Text = $best.Sub

    if ($best.Kind -eq 'due') {
        $NextMain.Foreground = Brush '#FF9F0A'
        $DueDot.Visibility = 'Visible'
        $DueDot.Fill = Brush $best.DotColor
    } else {
        $NextMain.Foreground = Brush '#F5F5F7'
        $DueDot.Visibility = 'Collapsed'
    }
}

# ---------------------------------------------------------------- mouse battery (HID, no vendor app)
$script:MouseBat     = $null
$script:MouseBatRaw  = $null
$script:MouseBatName = ''
$script:MouseBatWhen = [datetime]::MinValue
$script:PyExe        = ''

function Update-MouseBattery {
    try {
        $prov = [string]$script:MouseProvider
        if ($prov -eq 'off') { $script:MouseBat = $null; $script:MouseBatRaw = $null; $script:MouseBatName = ''; return }
        $tool = Join-Path $Base 'mouse-battery.py'
        if (-not (Test-Path $tool)) { return }
        if (-not $script:PyExe) {
            foreach ($c in @('py.exe', 'py', 'python.exe', 'python')) {
                try { $g = Get-Command $c -ErrorAction Stop; if ($g -and $g.Source) { $script:PyExe = $g.Source; break } } catch {}
            }
            if (-not $script:PyExe) {
                $cand = Join-Path $env:LOCALAPPDATA 'Programs\Python\Launcher\py.exe'
                if (Test-Path $cand) { $script:PyExe = $cand }
            }
        }
        if (-not $script:PyExe) { return }
        $out = & $script:PyExe $tool --tsv --provider $prov 2>$null
        $line = [string]($out | Select-Object -Last 1)
        $m = [regex]::Match($line, '^\s*(\d+)\s+(\d+)(?:\s+(.*))?$')
        if ($m.Success) {
            $raw = [int]$m.Groups[2].Value
            if ($raw -gt 0) {
                $script:MouseBat    = [int]$m.Groups[1].Value
                $script:MouseBatRaw = $raw
                $script:MouseBatName = [string]$m.Groups[3].Value.Trim()
            }
            $script:MouseBatWhen = Get-Date
        }
    } catch {}
}

function Update-Orb {
    $now = Get-Date
    $OrbDay.Text = $now.Day.ToString()
    $OrbWd.Text  = $WD[[int]$now.DayOfWeek]
    if ($ClockText) { $ClockText.Text = $now.ToString('HH:mm') }

    if ($script:pcCpu) {
        try { $CpuText.Text = 'CPU ' + [int][math]::Round($script:pcCpu.NextValue()) + '%' }
        catch { $CpuText.Text = 'CPU --' }
    }

    # CPU temperature: LibreHardwareMonitor first, AIDA64 registry as fallback
    $temp = Get-LhmCpuTemp
    if ($null -eq $temp) {
        try {
            $so = Get-ItemProperty 'HKCU:\Software\FinalWire\AIDA64\SensorValues' -ErrorAction Stop
            foreach ($cand in @('Value.TCPU', 'Value.TCPU1', 'TCPU1', 'TCPU')) {
                $vv = $so.$cand
                if ($null -ne $vv -and "$vv".Trim() -match '^\d+(\.\d+)?$') {
                    $temp = [double]$vv
                    break
                }
            }
        } catch {}
    }
    if ($null -ne $temp) {
        $TempText.Text = ([int][math]::Round($temp, 0)).ToString() + '°C'
        $TempText.Foreground = Brush $(if ($temp -ge 85) { '#FF453A' } elseif ($temp -ge 70) { '#FF9F0A' } else { '#8A8A90' })
    } else {
        $TempText.Text = '--°C'
        $TempText.Foreground = Brush '#6E6E73'
    }

    # GPU: LibreHardwareMonitor handles both discrete and integrated GPUs (works on
    # laptops with only iGPU). nvidia-smi is the fallback when LHM has nothing.
    $gpuPct = Get-LhmGpuLoad
    if ($null -eq $gpuPct -and $script:NvSmi) {
        try {
            $o = & nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>$null
            if ($o) { $gpuPct = [double]([string]$o).Trim() }
        } catch {}
    }
    if ($null -ne $gpuPct) {
        $GpuText.Text = 'GPU ' + ([math]::Round($gpuPct, 0)).ToString() + '%'
        $GpuText.Foreground = Brush $(if ($gpuPct -ge 90) { '#FF453A' } elseif ($gpuPct -ge 60) { '#FF9F0A' } else { '#D8D8DC' })
    } else {
        $GpuText.Text = 'GPU --'
        $GpuText.Foreground = Brush '#6E6E73'
    }

    if ($script:pcMem) {
        try {
            $availGB = $script:pcMem.NextValue() / 1024
            $usedGB  = $script:RamTotalGB - $availGB
            $RamText.Text = 'RAM ' + ([math]::Round($usedGB, 1)).ToString() + '/' +
                            $script:RamTotalGB.ToString()
        } catch { }
    }

    Update-Weather
    $WeatherText.Text = $script:WeatherCache

    if ($MouseText) {
        if ($null -eq $script:MouseBat) {
            $MouseText.Text = '--'
            $MouseText.Foreground = Brush '#6E6E73'
            if ($MouseFill) { $MouseFill.Height = 0 }
            if ($MouseIcon) { $MouseIcon.ToolTip = '鼠标电量：未读到' }
        } else {
            $mc = $(if ($script:MouseBat -le 15) { '#FF453A' } elseif ($script:MouseBat -le 30) { '#FF9F0A' } else { '#8A8A90' })
            $MouseText.Text = [string]$script:MouseBat + '%'
            $MouseText.Foreground = Brush $mc
            if ($MouseFill) {
                $MouseFill.Height = [math]::Max(0.0, [math]::Min(14.0, 14.0 * $script:MouseBat / 100.0))
                $MouseFill.Fill = Brush $mc
            }
            if ($MouseIcon) { $MouseIcon.ToolTip = ($(if ($script:MouseBatName) { $script:MouseBatName + ' · ' } else { '' }) + $script:MouseBat + '%') }
        }
    }

    Update-NextThing
}

# ---------------------------------------------------------------- month view
$script:MvYear  = (Get-Date).Year
$script:MvMonth = (Get-Date).Month

function Switch-Tab([string]$name) {
    if ($name -eq 'month') {
        $ScheduleView.Visibility = 'Collapsed'
        $MonthView.Visibility    = 'Visible'
        $TabMonth.Background     = Brush '#33FFFFFF'
        $TabMonth.Foreground     = Brush '#F5F5F7'
        $TabSchedule.Background  = Brush 'Transparent'
        $TabSchedule.Foreground  = Brush '#8A8A90'
        Render-Month
    } else {
        $MonthView.Visibility    = 'Collapsed'
        $ScheduleView.Visibility = 'Visible'
        $TabSchedule.Background  = Brush '#33FFFFFF'
        $TabSchedule.Foreground  = Brush '#F5F5F7'
        $TabMonth.Background     = Brush 'Transparent'
        $TabMonth.Foreground     = Brush '#8A8A90'
    }

    # the notes block only belongs to the schedule view
    $notesVis = $(if ($name -eq 'schedule') { 'Visible' } else { 'Collapsed' })
    $NoteHeaderRow.Visibility = $notesVis
    $NoteAreaRow.Visibility   = $notesVis

    # collapse the fixed 190px row too, otherwise it squeezes the month view
    if ($name -eq 'schedule') {
        $PanelGrid.RowDefinitions[3].Height = New-Object System.Windows.GridLength(190)
    } else {
        $PanelGrid.RowDefinitions[3].Height = New-Object System.Windows.GridLength(0)
    }
}

$script:MvSelected = (Get-Date).ToString('yyyy-MM-dd')

function Render-MvDayEvents {
    $MvDayEvents.Children.Clear()
    $key = $script:MvSelected

    $dt = [datetime]::ParseExact($key, 'yyyy-MM-dd', $null)
    $MvDayTitle.Text = "$($MON[$dt.Month-1])$($dt.Day)日 $($WD[[int]$dt.DayOfWeek])"

    $evs = @($script:Events | Where-Object { $_.date -eq $key } | Sort-Object start)
    foreach ($e in $evs) {
        $row = New-Object System.Windows.Controls.Border
        $row.CornerRadius = '7'
        $row.Background = Brush '#14FFFFFF'
        $row.Margin = '0,0,0,4'
        $row.Padding = '9,6,9,7'

        $g = New-Object System.Windows.Controls.Grid
        $c0 = New-Object System.Windows.Controls.ColumnDefinition
        $c0.Width = '4'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition
        $g.ColumnDefinitions.Add($c0)
        $g.ColumnDefinitions.Add($c1)

        $bar = New-Object System.Windows.Controls.Border
        $bar.Background = Brush (ColorFor $e.title)
        $bar.CornerRadius = '2,0,0,2'
        [System.Windows.Controls.Grid]::SetColumn($bar, 0)
        $g.Children.Add($bar) | Out-Null

        $sp = New-Object System.Windows.Controls.StackPanel
        $sp.Margin = '9,0,0,0'
        [System.Windows.Controls.Grid]::SetColumn($sp, 1)

        $tt = New-Object System.Windows.Controls.TextBlock
        $tt.Text = "$($e.time) " + (ShortName $e.title)
        $tt.Foreground = Brush '#F5F5F7'
        $tt.FontSize = 11.5
        $tt.TextTrimming = 'CharacterEllipsis'
        $sp.Children.Add($tt) | Out-Null

        if ($e.location) {
            $tl = New-Object System.Windows.Controls.TextBlock
            $tl.Text = $e.location
            $tl.Foreground = Brush '#5E5E64'
            $tl.FontSize = 9.5
            $tl.TextTrimming = 'CharacterEllipsis'
            $tl.Margin = '0,2,0,0'
            $sp.Children.Add($tl) | Out-Null
        }
        $g.Children.Add($sp) | Out-Null
        $row.Child = $g
        $MvDayEvents.Children.Add($row) | Out-Null
    }

    $dueNotes = @($script:Notes | Where-Object { -not $_.done -and $_.due -and ([string]$_.due) -eq $key })
    foreach ($n in $dueNotes) {
        $row = New-Object System.Windows.Controls.Border
        $row.CornerRadius = '7'
        $row.Background = Brush '#1FFF9F0A'
        $row.Margin = '0,0,0,4'
        $row.Padding = '9,6,9,7'
        $sp = New-Object System.Windows.Controls.StackPanel
        $sp.Orientation = 'Horizontal'
        $tag = New-Object System.Windows.Controls.TextBlock
        $tag.Text = '截止'
        $tag.Foreground = Brush '#FF9F0A'
        $tag.FontSize = 9.5
        $tag.VerticalAlignment = 'Center'
        $tag.Margin = '0,0,7,0'
        $sp.Children.Add($tag) | Out-Null
        $tx = New-Object System.Windows.Controls.TextBlock
        $tx.Text = $n.text
        $tx.Foreground = Brush '#E8E8EC'
        $tx.FontSize = 11.5
        $sp.Children.Add($tx) | Out-Null
        $row.Child = $sp
        $MvDayEvents.Children.Add($row) | Out-Null
    }

    if ($evs.Count -eq 0 -and $dueNotes.Count -eq 0) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = '这天没有安排'
        $t.Foreground = Brush '#A8A8B0'
        $t.FontSize = 11
        $t.Margin = '2,4,0,0'
        $MvDayEvents.Children.Add($t) | Out-Null
    }
}

function Render-Month {
    $MvTitle.Text = "$($script:MvYear) 年 $($script:MvMonth) 月"
    $MvGrid.Children.Clear()

    $first  = New-Object DateTime($script:MvYear, $script:MvMonth, 1)
    $offset = [int]$first.DayOfWeek
    $days   = [DateTime]::DaysInMonth($script:MvYear, $script:MvMonth)
    $todayKey = (Get-Date).ToString('yyyy-MM-dd')

    $dueSet = @{}
    foreach ($n in $script:Notes) {
        if (-not $n.done -and $n.due) { $dueSet[[string]$n.due] = $true }
    }

    for ($i = 0; $i -lt $offset; $i++) {
        $MvGrid.Children.Add((New-Object System.Windows.Controls.Border)) | Out-Null
    }

    for ($d = 1; $d -le $days; $d++) {
        $key = "$($script:MvYear)-$($script:MvMonth.ToString('00'))-$($d.ToString('00'))"

        $cell = New-Object System.Windows.Controls.Border
        $cell.CornerRadius = '7'
        $cell.Margin = '1'
        $cell.Background = Brush 'Transparent'
        $cell.Cursor = 'Hand'
        $cell.Tag = $key

        $sp = New-Object System.Windows.Controls.StackPanel
        $sp.VerticalAlignment = 'Center'
        $sp.HorizontalAlignment = 'Center'

        $ring = New-Object System.Windows.Controls.Border
        $ring.Width = 24
        $ring.Height = 24
        $ring.CornerRadius = '12'
        $ring.BorderThickness = '1.5'
        $ring.BorderBrush = Brush $(if ($key -eq $script:MvSelected) { '#FF453A' } else { 'Transparent' })
        $ring.HorizontalAlignment = 'Center'

        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = [string]$d
        $t.FontSize = 10.5
        $t.HorizontalAlignment = 'Center'
        $t.VerticalAlignment = 'Center'
        if ($key -eq $todayKey) {
            $t.Foreground = Brush '#FF453A'
            $t.FontWeight = 'SemiBold'
        } else {
            $t.Foreground = Brush '#D8D8DC'
        }
        $ring.Child = $t
        $sp.Children.Add($ring) | Out-Null

        $dots = New-Object System.Windows.Controls.StackPanel
        $dots.Orientation = 'Horizontal'
        $dots.HorizontalAlignment = 'Center'
        $dots.Margin = '0,3,0,0'
        $dots.Height = 5

        $evs = @($script:Events | Where-Object { $_.date -eq $key })
        if ($evs.Count -gt 0) {
            $seen = @{}
            foreach ($e in $evs) {
                $c = ColorFor $e.title
                if ($seen.ContainsKey($c)) { continue }
                $seen[$c] = 1
                $dot = New-Object System.Windows.Shapes.Ellipse
                $dot.Width = 4; $dot.Height = 4
                $dot.Fill = Brush $c
                $dot.Margin = '0,0,2,0'
                $dots.Children.Add($dot) | Out-Null
                if ($dots.Children.Count -ge 3) { break }
            }
        }
        if ($dueSet.ContainsKey($key)) {
            $dot = New-Object System.Windows.Shapes.Ellipse
            $dot.Width = 4; $dot.Height = 4
            $dot.Fill = Brush '#FF9F0A'
            $dot.Margin = '0,0,2,0'
            $dots.Children.Add($dot) | Out-Null
        }
        if ($dots.Children.Count -gt 0) { $sp.Children.Add($dots) | Out-Null }

        $cell.Child = $sp
        $cell.Add_MouseLeftButtonUp({
            param($s, $ev)
            $script:MvSelected = [string]$s.Tag
            Render-Month
        })
        $MvGrid.Children.Add($cell) | Out-Null
    }

    Render-MvDayEvents
}

$TabSchedule.Add_Click({ Switch-Tab 'schedule' })
$TabMonth.Add_Click({ Switch-Tab 'month' })

$MvPrev.Add_Click({
    $script:MvMonth--
    if ($script:MvMonth -lt 1) { $script:MvMonth = 12; $script:MvYear-- }
    Render-Month
})
$MvNext.Add_Click({
    $script:MvMonth++
    if ($script:MvMonth -gt 12) { $script:MvMonth = 1; $script:MvYear++ }
    Render-Month
})

# ---------------------------------------------------------------- settings window wiring
$SetCloseBtn.Add_Click({ $sw.Hide() })

$SetHeader.Add_MouseLeftButtonDown({ $sw.DragMove() })

# ---- left nav: one pane at a time, nothing stacked on one screen
$script:SetTab = 'gpu'
function Select-Pane([string]$key) {
    $script:SetTab = $key
    $rows = @(
        @{ k = 'gpu';   nav = $NavGpu;   txt = $NavGpuText;   pane = $SetPaneGpu },
        @{ k = 'mouse'; nav = $NavMouse; txt = $NavMouseText; pane = $SetPaneMouse },
        @{ k = 'pos';   nav = $NavPos;   txt = $NavPosText;   pane = $SetPanePos },
        @{ k = 'loc';   nav = $NavLoc;   txt = $NavLocText;   pane = $SetPaneLoc },
        @{ k = 'clock'; nav = $NavClock; txt = $NavClockText; pane = $SetPaneClock },
        @{ k = 'cal';   nav = $NavCal;   txt = $NavCalText;   pane = $SetPaneCal },
        @{ k = 'about'; nav = $NavAbout; txt = $NavAboutText; pane = $SetPaneAbout }
    )
    foreach ($r in $rows) {
        if ($r.k -eq $key) {
            $r.nav.Background = Brush '#1FFFFFFF'
            $r.txt.Foreground = Brush '#F5F5F7'
            $r.txt.FontWeight = 'SemiBold'
            $r.pane.Visibility = 'Visible'
        } else {
            $r.nav.Background = Brush 'Transparent'
            $r.txt.Foreground = Brush '#8A8A90'
            $r.txt.FontWeight = 'Normal'
            $r.pane.Visibility = 'Collapsed'
        }
    }
}

$NavGpu.Add_MouseLeftButtonUp({ Select-Pane 'gpu' })
$NavMouse.Add_MouseLeftButtonUp({ Select-Pane 'mouse' })
$NavPos.Add_MouseLeftButtonUp({ Select-Pane 'pos' })
$NavLoc.Add_MouseLeftButtonUp({ Select-Pane 'loc' })
$NavClock.Add_MouseLeftButtonUp({ Select-Pane 'clock'; Render-ClockList })
$NavCal.Add_MouseLeftButtonUp({ Select-Pane 'cal' })
$NavAbout.Add_MouseLeftButtonUp({ Select-Pane 'about' })

$SetRepoLink.Add_MouseLeftButtonUp({
    try { [System.Diagnostics.Process]::Start('https://github.com/T0086/beacon') } catch {}
})

$SetUrlInput.Add_TextChanged({
    if ($SetUrlInput.Text) { $SetUrlHint.Visibility = 'Collapsed' } else { $SetUrlHint.Visibility = 'Visible' }
})

$SetImportBtn.Add_Click({ Import-IcsSource })
$SetFileBtn.Add_Click({ Import-IcsFiles })
$SetFileRefreshBtn.Add_Click({
    $SetStatus.Text = '正在刷新…'
    $SetStatus.Foreground = Brush '#8A8A90'
    Refresh-AllSources
    Render-Settings
    Render-Classes
    Render-Month
    $SetStatus.Text = '已刷新 ' + @($script:Sources).Count + ' 个来源'
    $SetStatus.Foreground = Brush '#30D158'
})
$SetExportBtn  = $sw.FindName('SetExportBtn')
$SetExportBtn.Add_Click({ Export-Ics })

# apply the weather location (lat / lon)
$SetLocBtn.Add_Click({
    $laTxt = ([string]$SetLatInput.Text).Trim()
    $loTxt = ([string]$SetLonInput.Text).Trim()
    if (-not $laTxt -and -not $loTxt) {
        # both empty = clear the custom location, fall back to the built-in default
        $script:WeatherLat = $null
        $script:WeatherLon = $null
        $script:WeatherAt  = [datetime]::MinValue
        Save-State
        Update-Weather
        $SetLocHint.Text = '已清空，天气按谢菲尔德查'
        return
    }
    try {
        $la = [double]::Parse($laTxt, [System.Globalization.CultureInfo]::InvariantCulture)
        $lo = [double]::Parse($loTxt, [System.Globalization.CultureInfo]::InvariantCulture)
        if ($la -lt -90 -or $la -gt 90) { throw 'lat' }
        if ($lo -lt -180 -or $lo -gt 180) { throw 'lon' }
        $script:WeatherLat = $la
        $script:WeatherLon = $lo
        $script:WeatherAt  = [datetime]::MinValue
        Save-State
        Update-Weather
        $SetLocHint.Text = "已保存 $la, $lo"
    } catch {
        $SetLocHint.Text = '请输入有效数字（纬度 -90~90，经度 -180~180）'
    }
})

# watermark: hide the 纬度 / 经度 hint as soon as the box has text in it
function Sync-LocPlaceholder {
    $SetLatPh.Visibility = if ("$($SetLatInput.Text)") { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    $SetLonPh.Visibility = if ("$($SetLonInput.Text)") { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
}
$SetLatInput.Add_TextChanged({ Sync-LocPlaceholder })
$SetLonInput.Add_TextChanged({ Sync-LocPlaceholder })

# ---- 出现位置：固定 or 跟随上次
function Sync-PosPlaceholder {
    $SetPosXPh.Visibility = if ("$($SetPosXInput.Text)") { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    $SetPosYPh.Visibility = if ("$($SetPosYInput.Text)") { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
}
$SetPosXInput.Add_TextChanged({ Sync-PosPlaceholder })
$SetPosYInput.Add_TextChanged({ Sync-PosPlaceholder })

function Set-PosPin([bool]$pin, [double]$left, [double]$top) {
    $script:PosPin = $pin
    if ($pin) {
        $script:PosLeft = $left
        $script:PosTop  = $top
        $w.Left = $left
        $w.Top  = $top
    }
    Save-State
    Render-Settings
    Select-Pane 'pos'
}

$SetPosPinBtn.Add_Click({
    Set-PosPin $true $w.Left $w.Top
    $SetPosHint.Text = '已固定到 ' + [math]::Round($w.Left) + ', ' + [math]::Round($w.Top)
})
$SetPosFollowBtn.Add_Click({
    Set-PosPin $false 0 0
    $SetPosHint.Text = '已改为跟随上次位置'
})
$SetPosApplyBtn.Add_Click({
    try {
        $x = [double]::Parse(([string]$SetPosXInput.Text).Trim(), [System.Globalization.CultureInfo]::InvariantCulture)
        $y = [double]::Parse(([string]$SetPosYInput.Text).Trim(), [System.Globalization.CultureInfo]::InvariantCulture)
        Set-PosPin $true $x $y
        $SetPosHint.Text = "已固定到 $x, $y"
    } catch {
        $SetPosHint.Text = '请输入数字（左侧副屏是负数，例如 -1912）'
    }
})

function Show-SettingsWindow {
    if (-not $sw.IsVisible) {
        try {
            $pt = New-Object System.Drawing.Point([int]$w.Left, [int]$w.Top)
            $scrS = [System.Windows.Forms.Screen]::FromPoint($pt)
            if (-not $scrS) { $scrS = [System.Windows.Forms.Screen]::PrimaryScreen }
            $wa2 = $scrS.WorkingArea
            $swW = [math]::Min(640, $wa2.Width - 16)
            $swH = [math]::Min(600, $wa2.Height - 16)
            if ($swW -lt 320) { $swW = 320 }
            if ($swH -lt 300) { $swH = 300 }
            $sw.Width = $swW
            $sw.Height = $swH
            $l = $w.Left - $swW - 12
            if ($l -lt $wa2.Left + 8) { $l = $wa2.Left + 8 }
            if (($l + $swW) -gt ($wa2.Right - 8)) { $l = $wa2.Right - 8 - $swW }
            $t = [math]::Max($wa2.Top + 8, [math]::Min($w.Top, $wa2.Bottom - $swH - 8))
            $sw.Left = $l
            $sw.Top  = $t
            $sw.Show() | Out-Null
        } catch {
            try { $sw.Show() | Out-Null } catch {}
        }
    } else {
        try { $sw.Activate() } catch {}
    }
    try { $sw.Owner = $w } catch {}
    Set-ToolWindowFor $sw
    Render-Settings
    Select-Pane $script:SetTab
    if ($script:SetTab -eq 'clock') { Render-ClockList }
}
$SettingsBtn.Add_Click({ Show-SettingsWindow })

# ---------------------------------------------------------------- world clocks (2026-11-23 KJ)
# 每个地区一个独立小窗，横排在缩小条下面。加一个地区就多一个窗，删了就少一个；
# 缩小条上的时钟按钮只管开关，不改清单。
$script:ClockWins  = @()
$script:ClockOpen  = $script:ClocksOpen
$script:ClockResume = $false

$script:ClockZones = @(
    'Europe/London', 'Asia/Shanghai', 'Asia/Tokyo', 'Asia/Seoul', 'Asia/Singapore', 'Asia/Bangkok',
    'Asia/Kolkata', 'Asia/Dubai',
    'America/Toronto', 'America/New_York', 'America/Chicago', 'America/Los_Angeles', 'America/Vancouver',
    'America/Mexico_City', 'America/Sao_Paulo', 'America/Argentina/Buenos_Aires',
    'Europe/Paris', 'Europe/Berlin', 'Europe/Moscow',
    'Africa/Cairo', 'Africa/Johannesburg',
    'Australia/Sydney', 'Pacific/Auckland'
)

# PS 5.1 跑在 .NET Framework 上，FindSystemTimeZoneById 只认 Windows 时区 ID，
# 不认 IANA 名（Europe/London 这种会直接抛）。清单里存 IANA 方便人读，解析时查这张表。
$script:ZoneMap = @{
    'Europe/London'                   = 'GMT Standard Time'
    'Asia/Shanghai'                   = 'China Standard Time'
    'Asia/Tokyo'                      = 'Tokyo Standard Time'
    'Asia/Seoul'                      = 'Korea Standard Time'
    'Asia/Singapore'                  = 'Singapore Standard Time'
    'Asia/Bangkok'                    = 'SE Asia Standard Time'
    'Asia/Kolkata'                    = 'India Standard Time'
    'Asia/Dubai'                      = 'Arabian Standard Time'
    'America/Toronto'                 = 'Eastern Standard Time'
    'America/New_York'                = 'Eastern Standard Time'
    'America/Chicago'                 = 'Central Standard Time'
    'America/Los_Angeles'             = 'Pacific Standard Time'
    'America/Vancouver'               = 'Pacific Standard Time'
    'America/Mexico_City'             = 'Central Standard Time (Mexico)'
    'America/Sao_Paulo'               = 'E. South America Standard Time'
    'America/Argentina/Buenos_Aires'  = 'Argentina Standard Time'
    'Europe/Paris'                    = 'Romance Standard Time'
    'Europe/Berlin'                   = 'W. Europe Standard Time'
    'Europe/Moscow'                   = 'Russian Standard Time'
    'Africa/Cairo'                    = 'Egypt Standard Time'
    'Africa/Johannesburg'             = 'South Africa Standard Time'
    'Australia/Sydney'                = 'AUS Eastern Standard Time'
    'Pacific/Auckland'                = 'New Zealand Standard Time'
}

function Resolve-Zone([string]$id) {
    if (-not $id) { return $null }
    try { return [System.TimeZoneInfo]::FindSystemTimeZoneById($id) } catch {}
    $win = $script:ZoneMap[$id]
    if ($win) {
        try { return [System.TimeZoneInfo]::FindSystemTimeZoneById($win) } catch {}
    }
    try {
        foreach ($z in [System.TimeZoneInfo]::GetSystemTimeZones()) {
            if ($z.Id -eq $id -or $z.StandardName -eq $id) { return $z }
        }
    } catch {}
    return $null
}

function Get-ZoneLabel([string]$id) {
    $z = Resolve-Zone $id
    if (-not $z) { return $id }
    try {
        $off = $z.GetUtcOffset([datetime]::UtcNow)
        $sign = if ($off.TotalMinutes -ge 0) { '+' } else { '-' }
        $h = [int][math]::Floor([math]::Abs($off.TotalHours))
        $m = [math]::Abs($off.Minutes)
        $t = if ($m -gt 0) { "UTC$sign$h" + ':' + $m.ToString('00') } else { "UTC$sign$h" }
        return $id + '  (' + $t + ')'
    } catch { return $id }
}

function New-ClockWindow {
    $cw = New-Object System.Windows.Window
    $cw.WindowStyle        = 'None'
    $cw.AllowsTransparency = $true
    $cw.Background         = [System.Windows.Media.Brushes]::Transparent
    $cw.Topmost            = $true
    $cw.ShowInTaskbar      = $false
    $cw.ResizeMode         = 'NoResize'
    $cw.ShowActivated      = $false
    $cw.Width              = 228
    $cw.Height             = 34

    $bd = New-Object System.Windows.Controls.Border
    $bd.CornerRadius    = '10'
    $bd.Background      = Brush '#F0181B21'
    $bd.BorderBrush     = Brush '#42FFFFFF'
    $bd.BorderThickness = '1'
    $bd.Padding         = '0'

    # 2026-11-23 KJ：要「百叶窗」那种短横条 —— 左边地名，右边时间和日期。
    $dp = New-Object System.Windows.Controls.DockPanel
    $dp.LastChildFill = $true
    $dp.Margin = '13,0,11,0'

    $右 = New-Object System.Windows.Controls.StackPanel
    $右.Orientation = 'Horizontal'
    $右.VerticalAlignment = 'Center'
    [System.Windows.Controls.DockPanel]::SetDock($右, 'Right')

    $tName = New-Object System.Windows.Controls.TextBlock
    $tName.FontSize          = 11.5
    $tName.Foreground        = Brush '#D2D2D8'
    $tName.VerticalAlignment = 'Center'
    $tName.TextTrimming      = 'CharacterEllipsis'

    $tTime = New-Object System.Windows.Controls.TextBlock
    $tTime.FontSize          = 15
    $tTime.FontWeight        = 'SemiBold'
    $tTime.Foreground        = Brush '#FFFFFF'
    $tTime.VerticalAlignment = 'Center'

    $tDay = New-Object System.Windows.Controls.TextBlock
    $tDay.FontSize           = 9.5
    $tDay.Foreground         = Brush '#7A7A80'
    $tDay.VerticalAlignment  = 'Center'
    $tDay.Margin             = '8,1,0,0'

    [void]$右.Children.Add($tTime)
    [void]$右.Children.Add($tDay)
    [void]$dp.Children.Add($右)
    [void]$dp.Children.Add($tName)
    $bd.Child = $dp
    $cw.Content = $bd

    # Add-Member 默认会把对象吐到管道里；不吞掉的话 New-ClockWindow 的返回值会变成
    # 「一堆 Window 的数组」，后面赋值全失败 —— 2026-11-23 第一次跑就踩了这个。
    [void]($cw | Add-Member -NotePropertyName Zone    -NotePropertyValue ''       -Force)
    [void]($cw | Add-Member -NotePropertyName TxtName -NotePropertyValue $tName   -Force)
    [void]($cw | Add-Member -NotePropertyName TxtTime -NotePropertyValue $tTime   -Force)
    [void]($cw | Add-Member -NotePropertyName TxtDay  -NotePropertyValue $tDay    -Force)
    # 小窗只显示不接点击：一建出来就打上穿透，别等下一次 Update-ClickThrough
    $cw.Add_SourceInitialized({ param($s, $e) try { Set-WinTransparent $s $true } catch {} })
    return $cw
}

function Build-WorldClocks {
    foreach ($old in @($script:ClockWins)) { try { $old.Close() } catch {} }
    $script:ClockWins = @()
    foreach ($c in @($script:Clocks)) {
        $id = [string]$c.Zone
        if (-not $id) { continue }
        if (-not (Resolve-Zone $id)) { continue }
        $nm = [string]$c.Name
        if (-not $nm) { $nm = $id.Split('/')[-1] }
        try {
            $cw = New-ClockWindow
            $cw.Zone = $id
            $cw.TxtName.Text = $nm
            # 2026-11-23 KJ：别在 Alt+Tab 里占一堆坑 —— 挂到主窗当 owned window，就只在主窗那一项里。
            try { $cw.Owner = $w } catch {}
            $script:ClockWins += $cw
        } catch {
            try { [System.IO.File]::WriteAllText((Join-Path $Base 'clock-err.txt'), ($id + ' :: ' + $_.Exception.Message), (New-Object System.Text.UTF8Encoding($false))) } catch {}
        }
    }
}

function Update-WorldClocks {
    if (-not $script:ClockOpen -or $script:ClockWins.Count -eq 0) { return }
    $now = Get-Date
    $wd = @('周日', '周一', '周二', '周三', '周四', '周五', '周六')
    $left = [double]$w.Left
    $top  = [double]$w.Top + 80
    for ($i = 0; $i -lt $script:ClockWins.Count; $i++) {
        $cw = $script:ClockWins[$i]
        try {
            $z = Resolve-Zone $cw.Zone
            if ($z) {
                $t = [System.TimeZoneInfo]::ConvertTime($now, $z)
                $cw.TxtTime.Text = $t.ToString('HH:mm')
                $cw.TxtDay.Text  = $t.ToString('MM-dd') + ' ' + $wd[[int]$t.DayOfWeek]
            }
        } catch {}
        try {
            # 横条竖着叠（百叶窗），每条 34 高、间隔 4
            $cw.Left = $left
            $cw.Top  = $top + $i * (34 + 4)
        } catch {}
    }
}

function Show-WorldClocks([bool]$on, [bool]$persist = $false) {
    $script:ClockOpen = $on
    $日志 = ''
    if ($on) {
        if ($script:ClockWins.Count -eq 0) { Build-WorldClocks }
        foreach ($cw in @($script:ClockWins)) {
            try { if (-not $cw.IsVisible) { $cw.Show() } } catch { $日志 += ('|EX:' + $_.Exception.Message) }
            Set-ToolWindowFor $cw
            Set-WinTransparent $cw $true
            $日志 += ('|' + $cw.Zone + ' vis=' + $cw.IsVisible + ' txt=' + [string]$cw.TxtTime.Text + ' @' + [int]$cw.Left + ',' + [int]$cw.Top + ' ' + [int]$cw.Width + 'x' + [int]$cw.Height)
        }
        Update-WorldClocks
        $日志 = ''
        foreach ($cw in @($script:ClockWins)) {
            $日志 += ('|' + $cw.Zone + ' vis=' + $cw.IsVisible + ' txt=[' + [string]$cw.TxtTime.Text + '] name=[' + [string]$cw.TxtName.Text + '] @' + [int]$cw.Left + ',' + [int]$cw.Top)
        }
    } else {
        foreach ($cw in @($script:ClockWins)) { try { $cw.Hide() } catch {} }
    }
    try {
        [System.IO.File]::WriteAllText((Join-Path $Base 'clock-debug.txt'),
            ("on=" + $on + " clocks=" + @($script:Clocks).Count + " wins=" + @($script:ClockWins).Count + $日志),
            (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
    try { $ClockIcon.Foreground = Brush $(if ($on) { '#0A84FF' } else { '#7A7A80' }) } catch {}
    # 只有用户自己开关（按钮 / ctl）才落盘；展开面板时的临时收起不算，
    # 否则中途崩一次就把「关掉」记进 state，下次启动时间模块就没了。
    if ($persist) { try { Save-State } catch {} }
}

function New-ClockRowBtn([string]$txt, [int]$tag, [string]$color) {
    $b = New-Object System.Windows.Controls.Button
    $b.Content = $txt
    $b.Tag = $tag
    $b.Width = 22
    $b.Height = 22
    $b.Margin = '0,0,2,0'
    $b.Background = 'Transparent'
    $b.Foreground = Brush $color
    $b.BorderThickness = '0'
    $b.FontSize = 11
    $b.Cursor = 'Hand'
    $b.Padding = '0'
    return $b
}

function Move-Clock([int]$i, [int]$delta) {
    try {
        $列 = @($script:Clocks)
        $j = $i + $delta
        if ($i -lt 0 -or $j -lt 0 -or $i -ge $列.Count -or $j -ge $列.Count) { return }
        $tmp = $列[$i]
        $列[$i] = $列[$j]
        $列[$j] = $tmp
        $script:Clocks = $列
        Save-State
        Render-ClockList
        Build-WorldClocks
        if ($script:ClockOpen) { Show-WorldClocks $true } else { Show-WorldClocks $false }
    } catch {}
}

function Render-ClockList {
    try { $ClockList.Children.Clear() } catch { return }
    $列 = @($script:Clocks)
    if ($列.Count -eq 0) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = '还没有地区，下面加一个'
        $t.Foreground = Brush '#9A9AA2'
        $t.FontSize = 10.5
        $t.Margin = '2,0,0,0'
        [void]$ClockList.Children.Add($t)
        return
    }
    $idx = 0
    foreach ($c in $列) {
        #{ 每行：左边名字+时区，右边 ↑ ↓ ✕
        $dp = New-Object System.Windows.Controls.DockPanel
        $dp.Margin = '0,0,0,10'
        $dp.LastChildFill = $true

        $右 = New-Object System.Windows.Controls.StackPanel
        $右.Orientation = 'Horizontal'
        $右.VerticalAlignment = 'Center'
        [System.Windows.Controls.DockPanel]::SetDock($右, 'Right')

        $up = New-ClockRowBtn '↑' $idx '#B0B0B8'
        $up.Add_Click({ param($s, $ev) Move-Clock ([int]$s.Tag) (-1) })
        $dn = New-ClockRowBtn '↓' $idx '#B0B0B8'
        $dn.Add_Click({ param($s, $ev) Move-Clock ([int]$s.Tag) 1 })
        $del = New-ClockRowBtn '✕' $idx '#FF453A'
        $del.Add_Click({
            param($s, $ev)
            $i = [int]$s.Tag
            $now = @($script:Clocks)
            if ($i -ge 0 -and $i -lt $now.Count) {
                $new = @()
                for ($j = 0; $j -lt $now.Count; $j++) { if ($j -ne $i) { $new += $now[$j] } }
                $script:Clocks = $new
                Save-State
                Render-ClockList
                Build-WorldClocks
                if ($script:ClockOpen) { Show-WorldClocks $true } else { Show-WorldClocks $false }
                $ClockHint.Text = '删掉了'
            }
        })
        [void]$右.Children.Add($up)
        [void]$右.Children.Add($dn)
        [void]$右.Children.Add($del)

        $左 = New-Object System.Windows.Controls.StackPanel
        $左.VerticalAlignment = 'Center'
        $nm = New-Object System.Windows.Controls.TextBlock
        $nm.Text = [string]$c.Name
        $nm.Foreground = Brush '#FFFFFF'
        $nm.FontSize = 11.5
        $zn = New-Object System.Windows.Controls.TextBlock
        $zn.Text = Get-ZoneLabel ([string]$c.Zone)
        $zn.Foreground = Brush '#9A9AA2'
        $zn.FontSize = 9.5
        $zn.Margin = '0,2,0,0'
        [void]$左.Children.Add($nm)
        [void]$左.Children.Add($zn)

        [void]$dp.Children.Add($右)
        [void]$dp.Children.Add($左)
        [void]$ClockList.Children.Add($dp)
        $idx++
    }
}

$ClockBtn.Add_MouseLeftButtonUp({
    Show-WorldClocks (-not $script:ClockOpen) -persist $true
})

try {
    [void]$ClockNameInput.Add_TextChanged({
        if ($ClockNameInput.Text) { $ClockNamePh.Visibility = 'Collapsed' } else { $ClockNamePh.Visibility = 'Visible' }
    })
} catch {}

$script:ZoneIdx = 0
function Show-ZonePick {
    try {
        $list = @($script:ClockZones)
        if ($list.Count -eq 0) { $ZoneText.Text = '没有可选时区'; return }
        if ($script:ZoneIdx -lt 0) { $script:ZoneIdx = $list.Count - 1 }
        if ($script:ZoneIdx -ge $list.Count) { $script:ZoneIdx = 0 }
        $ZoneText.Text = Get-ZoneLabel ([string]$list[$script:ZoneIdx])
    } catch {}
}
try { $ZonePrev.Add_MouseLeftButtonUp({ $script:ZoneIdx = $script:ZoneIdx - 1; Show-ZonePick }) } catch {}
try { $ZoneNext.Add_MouseLeftButtonUp({ $script:ZoneIdx = $script:ZoneIdx + 1; Show-ZonePick }) } catch {}
Show-ZonePick

$ClockAddBtn.Add_Click({
    $list = @($script:ClockZones)
    $zone = ''
    if ($list.Count -gt 0) {
        $k = [Math]::Max(0, [Math]::Min($script:ZoneIdx, $list.Count - 1))
        $zone = [string]$list[$k]
    }
    if (-not $zone) { $ClockHint.Text = '先选一个时区'; return }
    $nm = ([string]$ClockNameInput.Text).Trim()
    if (-not $nm) { $nm = $zone.Split('/')[-1] }
    $script:Clocks = @(@($script:Clocks) + @{ Name = $nm; Zone = $zone })
    Save-State
    Render-ClockList
    $ClockNameInput.Text = ''
    $ClockNamePh.Visibility = 'Visible'
    $ClockHint.Text = '已加 ' + $nm
    Build-WorldClocks
    if ($script:ClockOpen) { Show-WorldClocks $true } else { Show-WorldClocks $false }
})

# ---------------------------------------------------------------- lock / layer
# 2026-11-22 KJ：开机默认就是「锁定」——点击穿透，桌面上只留一条淡的条子和右半边解锁键，
# 想动它就点一下解锁。以前默认是 false（未锁），每次启动都要手动锁一次。
# 要改回去就把它设回 $false。
$script:Locked = $true
$script:OnTop  = $true

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class OrbWin32 {
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
  [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
  [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
}
"@ -ErrorAction SilentlyContinue

# 全屏检测（2026-11-23 KJ）：玩游戏时鼠标滑出游戏、落到这个条上，很烦。
# 光看 SHQueryUserNotificationState 不准（桌面上也可能返回 2），所以直接问「前台窗口是不是铺满整个显示器」。
Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class FsCheck {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
  [DllImport("user32.dll")] public static extern bool GetMonitorInfo(IntPtr m, ref MONITORINFO mi);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool ClipCursor(ref RECT r);
  [DllImport("user32.dll")] public static extern bool ClipCursor(IntPtr r);
  [DllImport("user32.dll")] public static extern bool IsZoomed(IntPtr h);
  public static bool IsFullscreen() {
    RECT r;
    return GetFullscreenRect(out r);
  }
  public static bool GetFullscreenRect(out RECT r) {
    r = new RECT();
    IntPtr h = GetForegroundWindow();
    if (h == IntPtr.Zero) return false;
    // 2026-11-25：最大化 ≠ 全屏。最大化的窗口比显示器大 8px（实测 Chrome 是 -8,-8,1928,1088），
    // 四条边都盖住了显示器，于是「最大化着看网页」被当成全屏，穿透一路开着 —— KJ 报的
    // 「锁着打开月历关不掉」就是这么来的。IsZoomed 只对最大化窗口为真，全屏游戏/F11 不受影响。
    if (IsZoomed(h)) return false;
    var sb = new StringBuilder(256);
    GetClassName(h, sb, 256);
    string cls = sb.ToString();
    if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd") return false;
    RECT wr;
    if (!GetWindowRect(h, out wr)) return false;
    IntPtr mon = MonitorFromWindow(h, 2);
    if (mon == IntPtr.Zero) return false;
    MONITORINFO mi = new MONITORINFO();
    mi.cbSize = Marshal.SizeOf(mi);
    if (!GetMonitorInfo(mon, ref mi)) return false;
    bool full = wr.Left <= mi.rcMonitor.Left && wr.Top <= mi.rcMonitor.Top
             && wr.Right >= mi.rcMonitor.Right && wr.Bottom >= mi.rcMonitor.Bottom;
    if (!full) return false;
    r = mi.rcMonitor;
    return true;
  }
  // 只保留解锁：以前这里还有个 ClipToFullscreen 把光标锁进全屏那块屏，
  // 副作用是全屏软件下鼠标出不了那块显示器（2026-11-23 KJ 报的），已删。
  // 要「鼠标别落到条上」用 Set-ClickThrough 就够，不需要碰光标本身。
  public static void Unclip() { ClipCursor(IntPtr.Zero); }
}
"@ -ErrorAction SilentlyContinue

# WS_EX_TOPMOST on the real window versus $script:OnTop are two different things and they
# drift: a hidden-then-shown window, a fullscreen app taking the top, a game changing mode.
# Toggling the cached boolean then costs two clicks - the first one clears a flag that was
# already effectively off, and only the second one actually raises the window. So never
# trust the variable: ask the window, then force the z-order with SetWindowPos.
function Get-OnTopActual {
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($w)).Handle
        if ($hwnd -eq [IntPtr]::Zero) { return $script:OnTop }
        $ex = [int][OrbWin32]::GetWindowLong($hwnd, -20)
        return (($ex -band 0x00000008) -ne 0)
    } catch { return $script:OnTop }
}

function Set-OnTop([bool]$on) {
    $script:OnTop = $on
    try { $w.Topmost = $on } catch {}
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($w)).Handle
        if ($hwnd -ne [IntPtr]::Zero) {
            # HWND_TOPMOST = -1, HWND_NOTOPMOST = -2, SWP_NOMOVE|SWP_NOSIZE = 0x0003
            $after = [IntPtr]$(if ($on) { -1 } else { -2 })
            [void][OrbWin32]::SetWindowPos($hwnd, $after, 0, 0, 0, 0, 0x0003)
        }
    } catch {}
    try { Update-LayerUI } catch {}
}

# Click-through: only WS_EX_TRANSPARENT really forwards clicks to *other processes*.
# WM_NCHITTEST / HTTRANSPARENT only skips between windows of the same thread, which is
# why clicking through to the browser did nothing. To keep the padlock usable we park a
# tiny invisible always-on-top window exactly over it; that one eats the unlock click
# while everything else on the bar lets the mouse reach the app underneath.
$script:ClickThrough = $false

# 2026-11-25 KJ：时钟那三条小窗也挡鼠标。它们只是显示，没有任何点击行为，挡在桌面上
# 纯粹是白吃别家窗口的点击 —— 所以小窗一律穿透，不跟锁定状态联动。
function Set-WinTransparent($win, [bool]$on) {
    try {
        if (-not $win) { return }
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($win)).Handle
        if ($hwnd -eq [IntPtr]::Zero) { return }
        $ex = [int][OrbWin32]::GetWindowLong($hwnd, -20)
        $cur = (($ex -band 0x00000020) -ne 0)
        if ($cur -eq $on) { return }
        if ($on) { $ex = $ex -bor 0x00000020 } else { $ex = $ex -band (-bnot 0x00000020) }
        [void][OrbWin32]::SetWindowLong($hwnd, -20, $ex)
    } catch {}
}

function Set-ClickThrough([bool]$on) {
    try {
        # 2026-11-25：窗口还没建时 Handle 是 Zero，SetWindowLong 静默失败，旧代码却已经把
        # $script:ClickThrough 记成 true —— 之后每次调用都被这个缓存挡住，锁着的那条就再也不穿透了。
        # 现在统一走 Set-WinTransparent（没句柄不写），缓存只从窗口实况读回来，不再当判据。
        Set-WinTransparent $w $on
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($w)).Handle
        if ($hwnd -ne [IntPtr]::Zero) {
            $script:ClickThrough = ((([int][OrbWin32]::GetWindowLong($hwnd, -20)) -band 0x00000020) -ne 0)
        }
    } catch {}
}

# 2026-11-25：「该不该穿透」只在这里算，别在各个入口各写一遍（以前就写漏过入口）。
#   面板开着 -> 永不穿透。这条是硬规矩：面板一旦穿透，✕ 点不动，只能杀进程。
#   收起一条 -> 锁定 才穿透。（2026-12-07 KJ：全屏不参与，beacon 只跟锁定开关走）
$script:PeekOpen = $false
function Update-ClickThrough {
    try { Set-ClickThrough ((-not $script:IsOpen) -and $script:Locked) } catch {}
    # 世界时钟小窗永远穿透（只显示、不接点击），新建的、刚 Show 出来的都在这条线上对齐
    foreach ($cw in @($script:ClockWins)) { Set-WinTransparent $cw $true }
}

$script:UnlockWin = $null

# 2026-12-07 KJ：全屏不影响 beacon 本身 —— 穿透/层级只归锁定开关。这里只负责判「是否全屏」，
# 结果写进 fullscreen.json 给桌面那个小鲲球（desktop-orb）用。
$script:FullScreen = $false
$script:FsBeatAt = [datetime]::UtcNow.AddSeconds(-60)
function Check-FullScreen {
    try {
        $fs = [bool][FsCheck]::IsFullscreen()
        $changed = ($fs -ne [bool]$script:FullScreen)
        # 2026-11-29：这份文件除了"变化时写"，还要每 5 秒刷一次心跳。desktop-orb 靠它决定
        # 要不要沉到全屏游戏下面；beacon 一挂文件就冻在 true，球会沉下去又点不到（它没有托盘）。
        # 球那侧只认 30 秒内刷过的文件，所以这里必须持续刷。
        if (-not $changed -and ([datetime]::UtcNow - $script:FsBeatAt).TotalSeconds -lt 5) { return }
        $script:FsBeatAt = [datetime]::UtcNow
        $script:FullScreen = $fs
        # 桌面那个小鲲球（desktop-orb）读这个文件：决定要不要吃鼠标、要不要降到全屏窗口下面 ——
        # 它自己查不了前台窗口。
        try {
            $dir = Join-Path $env:USERPROFILE '.dsh\desktop-orb'
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $js = '{"fullscreen":' + $(if ($fs) { 'true' } else { 'false' }) + '}'
            [System.IO.File]::WriteAllText((Join-Path $dir 'fullscreen.json'), $js, (New-Object System.Text.UTF8Encoding($false)))
        } catch {}
        if (-not $changed) { return }
        if (-not $fs) { try { [FsCheck]::Unclip() } catch {} }
        # 2026-12-07：这里以前还调 Update-ClickThrough 强制穿透，KJ 说不要了 —— 全屏状态只给 orb 用。
    } catch {}
}

# WS_EX_NOACTIVATE (0x08000000): the bar never takes activation, so clicking it
# while a game is in the foreground no longer pulls focus out of the game.
function Set-NoActivate {
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($w)).Handle
        $ex = [int][OrbWin32]::GetWindowLong($hwnd, -20)
        if (($ex -band 0x08000000) -eq 0) {
            [void][OrbWin32]::SetWindowLong($hwnd, -20, ($ex -bor 0x08000000))
        }
    } catch {}
}

# WS_EX_TOOLWINDOW (0x80): 工具窗不进 Alt+Tab、也不进任务栏。
# 2026-11-23 KJ：主窗和它那几个钟表窗在 Alt+Tab 里各占一格，烦。把主窗也标成工具窗，
# 连带 owned window 一起，Alt+Tab 里就彻底没有 beacon 了。
function Set-ToolWindowFor($win) {
    try {
        if (-not $win) { return }
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($win)).Handle
        if ($hwnd -eq [IntPtr]::Zero) { return }
        $ex = [int][OrbWin32]::GetWindowLong($hwnd, -20)
        $ex = ($ex -bor 0x00000080) -band (-bnot 0x00040000)
        [void][OrbWin32]::SetWindowLong($hwnd, -20, $ex)
        $script:ToolWindow = $true
    } catch {}
}

function Set-ToolWindow {
    Set-ToolWindowFor $w
}

$w.Add_SourceInitialized({ Set-NoActivate; if ($script:OnTop) { Set-OnTop $true } })

# 2026-11-21：NOACTIVATE 让这个窗口永远拿不到键盘焦点，备忘输入框于是打不进字。
# 点输入框时临时允许激活并抢一次焦点，窗口失焦后再恢复 NOACTIVATE（游戏里仍然不抢焦点）。
function Set-Activatable([bool]$on) {
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($w)).Handle
        $ex = [int][OrbWin32]::GetWindowLong($hwnd, -20)
        if ($on) { $ex = $ex -band (-bnot 0x08000000) } else { $ex = $ex -bor 0x08000000 }
        [void][OrbWin32]::SetWindowLong($hwnd, -20, $ex)
    } catch {}
}

function Show-UnlockPatch {
    try {
        if (-not $script:UnlockWin) {
            $uw = New-Object System.Windows.Window
            $uw.WindowStyle       = 'None'
            $uw.AllowsTransparency = $true
            $uw.Background        = Brush '#01161920'   # alpha 1/255: invisible yet hit-testable
            $uw.ShowInTaskbar     = $false
            $uw.Topmost           = $true
            $uw.ResizeMode        = 'NoResize'
            $uw.ShowActivated     = $false
            $uw.Cursor            = 'Hand'
            $uw.Add_MouseLeftButtonUp({
                param($s, $ev)
                $ev.Handled = $true
                # 2026-11-23 KJ：锁定时四个按钮都要能点。窗内坐标减掉 5 的边距就是按钮区坐标，
                # 挨个比对打开时记下的矩形，落在谁身上就执行谁的动作。
                $ax = 0.0
                $ay = 0.0
                try { $pos = $ev.GetPosition($script:UnlockWin); $ax = [double]$pos.X - 5; $ay = [double]$pos.Y - 5 } catch {}
                $hit = ''
                try {
                    foreach ($k in @('Memo', 'Lock', 'Layer', 'Clock')) {
                        $r = $script:PatchHit[$k]
                        if (-not $r) { continue }
                        if ($ax -ge ($r.X - 2) -and $ax -le ($r.X + $r.W + 2) -and $ay -ge ($r.Y - 2) -and $ay -le ($r.Y + $r.H + 2)) { $hit = $k; break }
                    }
                } catch {}
                switch ($hit) {
                    'Memo'  { Expand-Orb }
                    'Lock'  { $script:Locked = $false; Update-LockUI }
                    'Layer' { Set-OnTop (-not (Get-OnTopActual)) }
                    'Clock' { Show-WorldClocks (-not $script:ClockOpen) -persist $true }
                }
            })
            $script:UnlockWin = $uw
        }
        $脚本 = $script:UnlockWin
        $script:PatchHit = @{}
        $p1 = $MemoBtn.TranslatePoint((New-Object System.Windows.Point(0, 0)), $w)
        $最大右 = [double]$p1.X
        $最大下 = [double]$p1.Y
        foreach ($b in @(@('Memo', $MemoBtn), @('Lock', $LockBtn), @('Layer', $LayerBtn), @('Clock', $ClockBtn))) {
            $el = $b[1]
            if (-not $el -or $el.ActualWidth -le 0) { continue }
            $p = $el.TranslatePoint((New-Object System.Windows.Point(0, 0)), $w)
            $script:PatchHit[$b[0]] = @{
                X = ([double]$p.X - [double]$p1.X)
                Y = ([double]$p.Y - [double]$p1.Y)
                W = [double]$el.ActualWidth
                H = [double]$el.ActualHeight
            }
            if (($p.X + $el.ActualWidth) -gt $最大右) { $最大右 = $p.X + $el.ActualWidth }
            if (($p.Y + $el.ActualHeight) -gt $最大下) { $最大下 = $p.Y + $el.ActualHeight }
        }
        if ($script:PatchHit.Count -eq 0) { return }
        $脚本.Width  = [double]($最大右 - $p1.X) + 10
        $脚本.Height = [double]($最大下 - $p1.Y) + 10
        $脚本.Left   = $w.Left + $p1.X - 5
        $脚本.Top    = $w.Top  + $p1.Y - 5
        if (-not $脚本.IsVisible) { $脚本.Show() }
        # 2026-11-23：补丁窗也是顶层窗，不设工具样式就会在 Alt+Tab 里单独占一项。
        Set-ToolWindowFor $脚本
    } catch {}
}

function Hide-UnlockPatch {
    try { if ($script:UnlockWin) { $script:UnlockWin.Hide() } } catch {}
}

# 2026-11-25：收起那一刻窗口刚从 380x560 变回 448x76，布局还没跑，按钮的坐标还是展开时的
# （实测补丁窗落到 y=255 而不是 13）。所以不立即算，等一帧之后再算。
$script:PatchFix = New-Object System.Windows.Threading.DispatcherTimer
$script:PatchFix.Interval = [TimeSpan]::FromMilliseconds(150)
$script:PatchFix.Add_Tick({
    $script:PatchFix.Stop()
    if ($script:Locked -and -not $script:IsOpen) { try { Show-UnlockPatch } catch {} }
})

function Update-LockUI {
    if ($script:Locked) {
        $LockIcon.Text = [string][char]0xE72E
        $LockIcon.Foreground = Brush '#FF9F0A'
        # locked: fade the bar down so underlying content stays readable
        try { $OrbView.Background = Brush '#8C161920' } catch {}
        # 面板开着就先收起补丁窗，再统一按规矩算穿透（Update-ClickThrough）
        if ($script:IsOpen) { Hide-UnlockPatch } else { Show-UnlockPatch }
        Update-ClickThrough
    } else {
        $LockIcon.Text = [string][char]0xE785
        $LockIcon.Foreground = Brush '#7A7A80'
        try { $OrbView.Background = Brush '#F0181B21' } catch {}
        Set-ClickThrough $false
        Hide-UnlockPatch
    }
}

# 2026-11-23：脚本执行到这里时窗口还没布局（$app.Run 在最后），按钮的 ActualWidth 还是 0，
# 补丁窗会算不出矩形而根本不显示 —— 锁定时四个按钮就全点不到。所以等布局完成再刷一次。
$w.Add_Loaded({
    try { Update-LockUI } catch {}
    Set-ToolWindow
    # 2026-11-24 KJ：时间模块「启动就有」—— 开机按 state 记的开关直接亮出来，
    # 不用再去点那个时钟按钮。关掉过的人下次启动仍然是收着的。
    if ($script:ClockOpen) {
        try { Show-WorldClocks $true } catch { Write-Err 'clocks' }
    }
})

function Update-LayerUI {
    $LayerIcon.Foreground = Brush $(if ($script:OnTop) { '#0A84FF' } else { '#5E5E64' })
}

$LockBtn.Add_MouseLeftButtonDown({
    param($s, $ev)
    $ev.Handled = $true
    # Handled=true stops the parent from starting a drag, but it also skips ButtonBase's own
    # capture - and without capture a click that moves 2px loses its ButtonUp. Hold it here.
    try { [void]$LockBtn.CaptureMouse() } catch {}
})
$LayerBtn.Add_MouseLeftButtonDown({
    param($s, $ev)
    $ev.Handled = $true
    try { [void]$LayerBtn.CaptureMouse() } catch {}
})

$LockBtn.Add_MouseLeftButtonUp({
    param($s, $ev)
    $ev.Handled = $true
    try { [void]$LockBtn.ReleaseMouseCapture() } catch {}
    $script:Locked = -not $script:Locked
    Update-LockUI
})

$MemoBtn.Add_MouseLeftButtonDown({
    param($s, $ev)
    $ev.Handled = $true
    try { [void]$MemoBtn.CaptureMouse() } catch {}
})
$MemoBtn.Add_MouseLeftButtonUp({
    param($s, $ev)
    $ev.Handled = $true
    try { [void]$MemoBtn.ReleaseMouseCapture() } catch {}
    Expand-Orb
})
$LayerBtn.Add_MouseLeftButtonUp({
    param($s, $ev)
    $ev.Handled = $true
    try { [void]$LayerBtn.ReleaseMouseCapture() } catch {}
    Set-OnTop (-not (Get-OnTopActual))
})

Update-LockUI
Update-LayerUI

# ---------------------------------------------------------------- render classes
$WD = @('周日','周一','周二','周三','周四','周五','周六')
$MON = @('1月','2月','3月','4月','5月','6月','7月','8月','9月','10月','11月','12月')

function Add-DayHeader($dayKey) {
    $dt = [datetime]::ParseExact($dayKey, 'yyyy-MM-dd', $null)
    $todayKey = (Get-Date).ToString('yyyy-MM-dd')
    $diff = ($dt.Date - (Get-Date).Date).Days
    $label = switch ($diff) { 0 { '今天' } 1 { '明天' } 2 { '后天' } default { '' } }

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = 'Horizontal'
    $sp.Margin = '4,10,0,7'

    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = "$($MON[$dt.Month-1])$($dt.Day)日 $($WD[[int]$dt.DayOfWeek])"
    $t1.Foreground = Brush '#F5F5F7'
    $t1.FontSize = 12.5
    $t1.FontWeight = 'SemiBold'
    $sp.Children.Add($t1) | Out-Null

    if ($label) {
        $t2 = New-Object System.Windows.Controls.TextBlock
        $t2.Text = $label
        $t2.Foreground = Brush '#8A8A90'
        $t2.FontSize = 11
        $t2.Margin = '8,1,0,0'
        $sp.Children.Add($t2) | Out-Null
    }
    $ClassList.Children.Add($sp) | Out-Null
}

function Add-ClassRow($e) {
    $border = New-Object System.Windows.Controls.Border
    $border.CornerRadius = '9'
    $border.Background = Brush '#14FFFFFF'
    $border.Margin = '0,0,0,5'

    $grid = New-Object System.Windows.Controls.Grid
    $col0 = New-Object System.Windows.Controls.ColumnDefinition
    $col0.Width = '4'
    $col1 = New-Object System.Windows.Controls.ColumnDefinition
    $grid.ColumnDefinitions.Add($col0)
    $grid.ColumnDefinitions.Add($col1)

    $bar = New-Object System.Windows.Controls.Border
    $bar.Background = Brush (ColorFor $e.title)
    $bar.CornerRadius = '2,0,0,2'
    [System.Windows.Controls.Grid]::SetColumn($bar, 0)
    $grid.Children.Add($bar) | Out-Null

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = '11,8,10,9'
    [System.Windows.Controls.Grid]::SetColumn($sp, 1)

    $tc = New-Object System.Windows.Controls.TextBlock
    $endT = ''
    if ($e.end) { $endT = ' – ' + ([datetime]$e.end).ToString('HH:mm') }
    $tc.Text = "$($e.time)$endT"
    $tc.Foreground = Brush '#8A8A90'
    $tc.FontSize = 10.5
    $sp.Children.Add($tc) | Out-Null

    $tt = New-Object System.Windows.Controls.TextBlock
    $tt.Text = ShortName $e.title
    $tt.Foreground = Brush '#F5F5F7'
    $tt.FontSize = 12.5
    $tt.FontWeight = 'SemiBold'
    $tt.TextTrimming = 'CharacterEllipsis'
    $tt.Margin = '0,2,0,0'
    $sp.Children.Add($tt) | Out-Null

    if ($e.location) {
        $tl = New-Object System.Windows.Controls.TextBlock
        $tl.Text = $e.location
        $tl.Foreground = Brush '#5E5E64'
        $tl.FontSize = 10.5
        $tl.TextTrimming = 'CharacterEllipsis'
        $tl.Margin = '0,2,0,0'
        $sp.Children.Add($tl) | Out-Null
    }

    $grid.Children.Add($sp) | Out-Null
    $border.Child = $grid
    $ClassList.Children.Add($border) | Out-Null
}

function Add-DeadlineRow($n) {
    $border = New-Object System.Windows.Controls.Border
    $border.CornerRadius = '9'
    $border.Background = Brush '#1FFF9F0A'
    $border.Margin = '0,0,0,5'
    $border.Padding = '11,7,10,8'

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = 'Horizontal'

    $tag = New-Object System.Windows.Controls.TextBlock
    $tag.Text = '截止'
    $tag.Foreground = Brush '#FF9F0A'
    $tag.FontSize = 9.5
    $tag.VerticalAlignment = 'Center'
    $tag.Margin = '0,0,7,0'
    $sp.Children.Add($tag) | Out-Null

    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $n.text
    $t.Foreground = Brush '#E8E8EC'
    $t.FontSize = 12
    $t.TextTrimming = 'CharacterEllipsis'
    $t.VerticalAlignment = 'Center'
    $sp.Children.Add($t) | Out-Null

    $border.Child = $sp
    $border.Tag = $n.id
    $border.Cursor = 'Hand'
    $border.Add_MouseLeftButtonUp({
        param($s, $ev)
        $id = $s.Tag
        foreach ($item in $script:Notes) {
            if ($item.id -eq $id) { $item.done = -not $item.done; break }
        }
        Save-Notes $script:Notes
        Render-Classes
        Render-Notes
    })
    $ClassList.Children.Add($border) | Out-Null
}

function Dump-AgendaUi {
    # walk what is actually painted in ClassList and write it out line by line.
    # used from ctl: "dump" -> ctl\ui-dump.txt, so a command line can check the panel without a screen.
    try {
        $lines = @()
        foreach ($c in $ClassList.Children) {
            $txts = @()
            $queue = @($c)
            $guard = 0
            while ($queue.Count -gt 0 -and $guard -lt 4000) {
                $guard++
                $cur = $queue[0]
                $queue = @($queue | Select-Object -Skip 1)
                if ($null -eq $cur) { continue }
                if ($cur -is [System.Windows.Controls.TextBlock]) { $txts += [string]$cur.Text; continue }
                if ($cur -is [System.Windows.Controls.Border] -and $cur.Child) { $queue += $cur.Child; continue }
                if ($cur -is [System.Windows.Controls.StackPanel]) { foreach ($ch in $cur.Children) { $queue += $ch }; continue }
                if ($cur -is [System.Windows.Controls.Grid]) { foreach ($ch in $cur.Children) { $queue += $ch }; continue }
            }
            $lines += ($txts -join ' | ')
        }
        $outPath = Join-Path $CtlDir 'ui-dump.txt'
        [System.IO.File]::WriteAllText($outPath, ($lines -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { Write-Err 'dump' }
}
function Render-Classes {
    $ClassList.Children.Clear()
    $a = Get-AgendaDays
    $keys = @($a.Keys)

    if ($keys.Count -eq 0) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = '这一学期没有更多课程了'
        $t.Foreground = Brush '#A8A8B0'
        $t.FontSize = 12
        $t.Margin = '6,24,0,0'
        $ClassList.Children.Add($t) | Out-Null
        return
    }

    foreach ($k in $keys) {
        Add-DayHeader $k
        if ($a.Classes.ContainsKey($k)) {
            # 多个来源混在一起时顺序是「来源顺序」的，得按当天开始时间重排，否则屏幕上乱序
            $dayEvents = @(@($a.Classes[$k]) | Sort-Object @{Expression={ [string]$_.start }}, @{Expression={ [string]$_.title }})
            foreach ($e in $dayEvents) { Add-ClassRow $e }
        }
        if ($a.Notes.ContainsKey($k)) {
            foreach ($n in @($a.Notes[$k])) { Add-DeadlineRow $n }
        }
    }
}

# ---------------------------------------------------------------- date picker
function Build-Calendar {
    $CalGrid.Children.Clear()
    $CalTitle.Text = "$($script:CalYear) 年 $($script:CalMonth) 月"

    foreach ($wd in @('日','一','二','三','四','五','六')) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = $wd
        $t.Foreground = Brush '#A8A8B0'
        $t.FontSize = 9.5
        $t.HorizontalAlignment = 'Center'
        $t.VerticalAlignment = 'Center'
        $t.Margin = '0,0,0,5'
        $CalGrid.Children.Add($t) | Out-Null
    }

    $first = New-Object DateTime($script:CalYear, $script:CalMonth, 1)
    $offset = [int]$first.DayOfWeek
    $days = [DateTime]::DaysInMonth($script:CalYear, $script:CalMonth)
    $todayKey = (Get-Date).ToString('yyyy-MM-dd')

    for ($i = 0; $i -lt $offset; $i++) {
        $CalGrid.Children.Add((New-Object System.Windows.Controls.Border)) | Out-Null
    }

    for ($d = 1; $d -le $days; $d++) {
        $key = "$($script:CalYear)-$($script:CalMonth.ToString('00'))-$($d.ToString('00'))"
        $btn = New-Object System.Windows.Controls.Button
        $btn.Content = [string]$d
        $btn.Width = 26
        $btn.Height = 24
        $btn.Margin = '1'
        $btn.Padding = '0'
        $btn.BorderThickness = '0'
        $btn.Background = Brush 'Transparent'
        $btn.Foreground = Brush '#F2F2F5'
        $btn.FontSize = 10.5
        $btn.Cursor = 'Hand'
        $btn.Tag = $key

        if ($key -eq $todayKey) {
            $btn.Foreground = Brush '#FF453A'
            $btn.FontWeight = 'SemiBold'
        }
        if ($script:DueDate -and $key -eq $script:DueDate) {
            $btn.Background = Brush '#0A84FF'
            $btn.Foreground = Brush '#FFFFFF'
        }

        $btn.Add_Click({
            param($s, $ev)
            $script:DueDate = [string]$s.Tag
            $DueText.Text = '截止 ' + (Format-DueShort $script:DueDate)
            $DueChip.Visibility = 'Visible'
            $CalPopup.IsOpen = $false
        })
        $CalGrid.Children.Add($btn) | Out-Null
    }
}

# ---------------------------------------------------------------- render notes
function Render-Notes {
    $NoteList.Children.Clear()

    # notes WITH a due date live in the class list, not here
    $pending = @($Notes | Where-Object { -not $_.due })
    $active  = @($pending | Where-Object { -not $_.done })
    $NoteCount.Text = if ($active.Count -gt 0) { "$($active.Count) 条待办" } else { '' }

    if ($pending.Count -eq 0) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = '还没有备忘'
        $t.Foreground = Brush '#A8A8B0'
        $t.FontSize = 11.5
        $t.Margin = '5,6,0,0'
        $NoteList.Children.Add($t) | Out-Null
        return
    }

    $sorted = @($pending | Sort-Object `
        @{Expression={[bool]$_.done}},
        @{Expression={ if ($_.due) { [string]$_.due } else { '9999-99-99' } }},
        @{Expression={$_.created}; Descending=$true})

    foreach ($n in $sorted) {
        $row = New-Object System.Windows.Controls.Border
        $row.CornerRadius = '7'
        $row.Background = Brush '#10FFFFFF'
        $row.Margin = '0,0,0,4'
        $row.Padding = '9,7,9,7'
        $row.Tag = $n.id

        $g = New-Object System.Windows.Controls.Grid
        $c0 = New-Object System.Windows.Controls.ColumnDefinition
        $c0.Width = '22'
        $c1 = New-Object System.Windows.Controls.ColumnDefinition
        $c2 = New-Object System.Windows.Controls.ColumnDefinition
        $c2.Width = '20'
        $g.ColumnDefinitions.Add($c0)
        $g.ColumnDefinitions.Add($c1)
        $g.ColumnDefinitions.Add($c2)

        $box = New-Object System.Windows.Controls.Border
        $box.Width = 14; $box.Height = 14
        $box.CornerRadius = '7'
        $box.BorderThickness = '1.3'
        $box.HorizontalAlignment = 'Left'
        $box.VerticalAlignment = 'Center'
        if ($n.done) {
            $box.Background = Brush '#30D158'
            $box.BorderBrush = Brush '#30D158'
        } else {
            $box.Background = Brush 'Transparent'
            $box.BorderBrush = Brush '#6E6E73'
        }
        [System.Windows.Controls.Grid]::SetColumn($box, 0)
        $g.Children.Add($box) | Out-Null

        $textCol = New-Object System.Windows.Controls.StackPanel
        $textCol.VerticalAlignment = 'Center'

        $txt = New-Object System.Windows.Controls.TextBlock
        $txt.Text = $n.text
        $txt.FontSize = 12
        $txt.TextWrapping = 'Wrap'
        $txt.Foreground = Brush $(if ($n.done) { '#5E5E64' } else { '#E8E8EC' })
        if ($n.done) { $txt.TextDecorations = [System.Windows.TextDecorations]::Strikethrough }
        $textCol.Children.Add($txt) | Out-Null

        if ($n.due) {
            $dueStr = [string]$n.due
            $todayKey = (Get-Date).ToString('yyyy-MM-dd')
            $dt = New-Object System.Windows.Controls.TextBlock
            $dt.FontSize = 9.5
            $dt.Margin = '0,2,0,0'
            if ($dueStr -lt $todayKey) {
                $dt.Text = '逾期 · ' + (Format-DueShort $dueStr)
                $dt.Foreground = Brush '#FF453A'
            } elseif ($dueStr -eq $todayKey) {
                $dt.Text = '今天到期'
                $dt.Foreground = Brush '#FF9F0A'
            } else {
                $dt.Text = (Format-DueShort $dueStr) + ' 到期'
                $dt.Foreground = Brush '#6E6E73'
            }
            $textCol.Children.Add($dt) | Out-Null
        }

        [System.Windows.Controls.Grid]::SetColumn($textCol, 1)
        $g.Children.Add($textCol) | Out-Null

        $x = New-Object System.Windows.Controls.TextBlock
        $x.Text = '✕'
        $x.FontSize = 11
        $x.Foreground = Brush '#6E6E73'
        $x.Cursor = 'Hand'
        $x.HorizontalAlignment = 'Right'
        $x.VerticalAlignment = 'Center'
        [System.Windows.Controls.Grid]::SetColumn($x, 2)
        $g.Children.Add($x) | Out-Null

        $row.Child = $g
        $row.Cursor = 'Hand'

        $row.Add_MouseLeftButtonUp({
            param($s, $ev)
            $id = $s.Tag
            foreach ($item in $script:Notes) {
                if ($item.id -eq $id) { $item.done = -not $item.done; break }
            }
            Save-Notes $script:Notes
            Render-Notes
        })

        $x.Add_MouseLeftButtonUp({
            param($s, $ev)
            $ev.Handled = $true
            $id = $s.Tag
            $script:Notes = @($script:Notes | Where-Object { $_.id -ne $id })
            Save-Notes $script:Notes
            Render-Notes
        })
        $x.Tag = $n.id

        $NoteList.Children.Add($row) | Out-Null
    }
}

# ---------------------------------------------------------------- settings / import
function Render-Settings {
    # ---- GPU selector
    $SetGpuRow.Children.Clear()
    $mkGpuBtn = {
        param($label, $value)
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '7'
        $b.Padding = '10,5,10,5'
        $b.Margin = '0,0,6,0'
        $b.Cursor = 'Hand'
        $b.Tag = $value
        $b.BorderThickness = '1'
        if ("$($script:GpuPick)" -eq "$value") {
            $b.Background = Brush '#33FF9F0A'
            $b.BorderBrush = Brush '#FF9F0A'
        } else {
            $b.Background = Brush '#14FFFFFF'
            $b.BorderBrush = Brush 'Transparent'
        }
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $label
        $tb.FontSize = 10.5
        $tb.TextTrimming = 'CharacterEllipsis'
        $tb.MaxWidth = 150
        $tb.Foreground = Brush $(if ("$($script:GpuPick)" -eq "$value") { '#FFBF4A' } else { '#B0B0B6' })
        $b.Child = $tb
        $b.Add_MouseLeftButtonUp({
            param($sender, $ev)
            $script:GpuPick = [string]$sender.Tag
            Save-State
            Render-Settings
        })
        $SetGpuRow.Children.Add($b) | Out-Null
    }

    & $mkGpuBtn '自动' 'auto'
    $gpuNames = Get-LhmGpuList
    foreach ($gn in $gpuNames) { & $mkGpuBtn $gn $gn }

    if (-not $script:LhmComputer) {
        $SetGpuHint.Text = '硬件监控库未加载，无法读取显卡'
    } elseif (@($gpuNames).Count -le 1) {
        $SetGpuHint.Text = '只检测到一块显卡'
    } else {
        $SetGpuHint.Text = '自动 = 优先独显，没有独显就用核显'
    }

    # ---- mouse battery provider
    $SetMouseRow.Children.Clear()
    $mkMouseBtn = {
        param($label, $value)
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '7'
        $b.Padding = '10,5,10,5'
        $b.Margin = '0,0,6,0'
        $b.Cursor = 'Hand'
        $b.Tag = $value
        $b.BorderThickness = '1'
        if ("$($script:MouseProvider)" -eq "$value") {
            $b.Background = Brush '#33FF9F0A'
            $b.BorderBrush = Brush '#FF9F0A'
        } else {
            $b.Background = Brush '#14FFFFFF'
            $b.BorderBrush = Brush 'Transparent'
        }
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $label
        $tb.FontSize = 10.5
        $tb.Foreground = Brush $(if ("$($script:MouseProvider)" -eq "$value") { '#FFBF4A' } else { '#B0B0B6' })
        $b.Child = $tb
        $b.Add_MouseLeftButtonUp({
            param($sender, $ev)
            $script:MouseProvider = [string]$sender.Tag
            Save-State
            Update-MouseBattery
            Render-Settings
        })
        $SetMouseRow.Children.Add($b) | Out-Null
    }
    & $mkMouseBtn '自动' 'auto'
    & $mkMouseBtn '雷蛇 HID' 'razer'
    & $mkMouseBtn '关闭' 'off'
    if ($script:MouseProvider -eq 'off') {
        $SetMouseHint.Text = '已关闭鼠标电量显示'
    } elseif ($null -ne $script:MouseBat) {
        $SetMouseHint.Text = '当前：' + $script:MouseBatName + ' · ' + $script:MouseBat + '%'
    } else {
        $SetMouseHint.Text = '没读到鼠标（鼠标可能在休眠，动一下再看）'
    }

    # ---- mouse battery refresh interval
    $SetMouseIntRow.Children.Clear()
    $mkIntBtn = {
        param($label, $min)
        $b = New-Object System.Windows.Controls.Border
        $b.CornerRadius = '7'
        $b.Padding = '10,5,10,5'
        $b.Margin = '0,0,6,0'
        $b.Cursor = 'Hand'
        $b.Tag = $min
        $b.BorderThickness = '1'
        if ([int]$script:MouseIntervalMin -eq [int]$min) {
            $b.Background = Brush '#33FF9F0A'
            $b.BorderBrush = Brush '#FF9F0A'
        } else {
            $b.Background = Brush '#14FFFFFF'
            $b.BorderBrush = Brush 'Transparent'
        }
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $label
        $tb.FontSize = 10.5
        $tb.Foreground = Brush $(if ([int]$script:MouseIntervalMin -eq [int]$min) { '#FFBF4A' } else { '#B0B0B6' })
        $b.Child = $tb
        $b.Add_MouseLeftButtonUp({
            param($sender, $ev)
            $script:MouseIntervalMin = [int]$sender.Tag
            try { $script:MouseBatTimer.Interval = [TimeSpan]::FromMinutes([double]$script:MouseIntervalMin) } catch {}
            Save-State
            Render-Settings
        })
        $SetMouseIntRow.Children.Add($b) | Out-Null
    }
    & $mkIntBtn '5 分钟' 5
    & $mkIntBtn '10 分钟' 10

    # ---- appear position
    if ($script:PosPin -and $null -ne $script:PosLeft -and $null -ne $script:PosTop) {
        $SetPosXInput.Text = [string]$script:PosLeft
        $SetPosYInput.Text = [string]$script:PosTop
        $SetPosHint.Text = '已固定 · 每次启动都回到这里'
    } else {
        $SetPosXInput.Text = ''
        $SetPosYInput.Text = ''
        $SetPosHint.Text = '跟随上次位置（现在 ' + [math]::Round($w.Left) + ', ' + [math]::Round($w.Top) + '）'
    }
    Sync-PosPlaceholder

    # ---- weather location fields
    if ($null -ne $script:WeatherLat -and $null -ne $script:WeatherLon) {
        $SetLatInput.Text = [string]$script:WeatherLat
        $SetLonInput.Text = [string]$script:WeatherLon
        $SetLocHint.Text = '当前坐标'
    } else {
        $SetLatInput.Text = ''
        $SetLonInput.Text = ''
        $SetLocHint.Text = '还没设置，天气按谢菲尔德（53.3811, -1.4701）查'
    }
    Sync-LocPlaceholder

    $SetSourceList.Children.Clear()
    if (@($script:Sources).Count -eq 0) {
        $t = New-Object System.Windows.Controls.TextBlock
        $t.Text = '还没有导入任何日历'
        $t.Foreground = Brush '#A8A8B0'
        $t.FontSize = 11
        $t.Margin = '2,6,0,0'
        $SetSourceList.Children.Add($t) | Out-Null
        return
    }

    foreach ($s in $script:Sources) {
        $row = New-Object System.Windows.Controls.Border
        $row.CornerRadius = '8'
        $row.Background = Brush '#12FFFFFF'
        $row.Margin = '0,0,0,5'
        $row.Padding = '10,8,10,8'

        $g = New-Object System.Windows.Controls.Grid
        $c0 = New-Object System.Windows.Controls.ColumnDefinition
        $c1 = New-Object System.Windows.Controls.ColumnDefinition
        $c1.Width = 'Auto'
        $c2 = New-Object System.Windows.Controls.ColumnDefinition
        $c2.Width = '22'
        $g.ColumnDefinitions.Add($c0)
        $g.ColumnDefinitions.Add($c1)
        $g.ColumnDefinitions.Add($c2)

        $sp = New-Object System.Windows.Controls.StackPanel

        $n1 = New-Object System.Windows.Controls.TextBlock
        $n1.Text = [string]$s.name
        $n1.Foreground = Brush '#F5F5F7'
        $n1.FontSize = 11.5
        $n1.TextTrimming = 'CharacterEllipsis'
        $sp.Children.Add($n1) | Out-Null

        $cnt = 0
        if ($s.events) { $cnt = @($s.events).Count }
        $n2 = New-Object System.Windows.Controls.TextBlock
        $n2.Text = "$cnt 个事件"
        $n2.Foreground = Brush '#6E6E73'
        $n2.FontSize = 9.5
        $n2.Margin = '0,2,0,0'
        $sp.Children.Add($n2) | Out-Null

        [System.Windows.Controls.Grid]::SetColumn($sp, 0)
        $g.Children.Add($sp) | Out-Null

        $x = New-Object System.Windows.Controls.TextBlock
        $x.Text = '✕'
        $x.FontSize = 11
        $x.Foreground = Brush '#6E6E73'
        $x.Cursor = 'Hand'
        $x.HorizontalAlignment = 'Right'
        $x.VerticalAlignment = 'Center'
        # 2026-11-30 KJ：「复制」要的是这条日历的订阅链接（粘到手机日历里订阅），
        # 不是把整份日历内容复制出来。
        $cp = New-Object System.Windows.Controls.TextBlock
        $cp.FontSize = 10
        $cp.Foreground = Brush '#0A84FF'
        $cp.Cursor = 'Hand'
        $cp.VerticalAlignment = 'Center'
        $cp.Margin = '0,0,8,0'
        if ([string]$s.url) { $cp.Text = '复制链接' } else { $cp.Text = '复制路径' }
        $cp.Tag = $s
        [System.Windows.Controls.Grid]::SetColumn($cp, 1)
        $g.Children.Add($cp) | Out-Null
        $cp.Add_MouseLeftButtonUp({
            param($snd, $evt)
            $src = $snd.Tag
            $target = [string]$src.url
            if (-not $target) { $target = [string]$src.path }
            if (-not $target) {
                $SetStatus.Text = '这一项没有可复制的链接'
                $SetStatus.Foreground = Brush '#FF9F0A'
                return
            }
            if (Set-ClipboardText $target) {
                $SetStatus.Text = '已复制「' + [string]$src.name + '」的链接，粘到手机日历里订阅即可'
                $SetStatus.Foreground = Brush '#30D158'
            } else {
                $SetStatus.Text = '剪贴板被别的程序占着，再点一次'
                $SetStatus.Foreground = Brush '#FF9F0A'
            }
        })

        $x.Tag = [string]$s.id
        [System.Windows.Controls.Grid]::SetColumn($x, 2)
        $g.Children.Add($x) | Out-Null

        $x.Add_MouseLeftButtonUp({
            param($snd, $evt)
            $id = [string]$snd.Tag
            $script:Sources = @($script:Sources | Where-Object { [string]$_.id -ne $id })
            Save-Sources $script:Sources
            Rebuild-Events
            Render-Settings
            Render-Classes
            Render-Month
        })

        $row.Child = $g
        $SetSourceList.Children.Add($row) | Out-Null
    }
}

# ---------------------------------------------------------------- 导出 ics
# 把现在手里的东西整合成一份标准 .ics：课程事件（带时间的）+ 带截止日的备忘（全天）。
# 时间写成「不带时区的本地时间」——个人日历按本机时区理解，不必为 Europe/London
# 的夏令时维护一整段 VTIMEZONE；换到别的时区日历里也仍然是你当时写下的那个钟点。
function Escape-IcsText([string]$s) {
    if (-not $s) { return '' }
    $t = $s -replace '\\', '\\\\'
    $t = $t -replace ';', '\;'
    $t = $t -replace ',', '\,'
    $t = $t -replace "`r`n", '\n'
    $t = $t -replace "`n", '\n'
    return $t
}

function New-IcsUid([string]$seed) {
    try {
        $sha = [System.Security.Cryptography.SHA1]::Create()
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($seed))
        return ([System.BitConverter]::ToString($hash) -replace '-', '').Substring(0, 24).ToLower() + '@beacon'
    } catch {
        return ([guid]::NewGuid().ToString('N').Substring(0, 24)) + '@beacon'
    }
}

function Build-Ics {
    $nl = "`r`n"
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('BEGIN:VCALENDAR')
    [void]$lines.Add('VERSION:2.0')
    [void]$lines.Add('PRODID:-//beacon//beacon//ZH')
    [void]$lines.Add('CALSCALE:GREGORIAN')
    [void]$lines.Add('METHOD:PUBLISH')
    [void]$lines.Add('X-WR-CALNAME:beacon')
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $count = 0
    $script:ExportSeen = @{}

    foreach ($e in @($script:Events)) {
        if (-not $e -or -not $e.start) { continue }
        $st = [string]$e.start
        if ($st -notmatch '^\d{4}-\d{2}-\d{2}T') { continue }
        # 导出去重：同名同起只写一条（合并清单里不该出现两节一样的课）
        $uKey = ([string]$e.title).ToLowerInvariant() + '|' + $st
        if ($script:ExportSeen.ContainsKey($uKey)) { continue }
        $script:ExportSeen[$uKey] = $true
        [void]$lines.Add('BEGIN:VEVENT')
        [void]$lines.Add('UID:' + (New-IcsUid ($st + '|' + [string]$e.title)))
        [void]$lines.Add('DTSTAMP:' + $stamp)
        [void]$lines.Add('DTSTART:' + ($st -replace '[-:]', ''))
        if ($e.end) {
            $en = [string]$e.end
            if ($en -match '^\d{4}-\d{2}-\d{2}T') { [void]$lines.Add('DTEND:' + ($en -replace '[-:]', '')) }
        }
        [void]$lines.Add('SUMMARY:' + (Escape-IcsText ([string]$e.title)))
        if ($e.location) { [void]$lines.Add('LOCATION:' + (Escape-IcsText ([string]$e.location))) }
        [void]$lines.Add('END:VEVENT')
        $count++
    }

    foreach ($n in @($script:Notes)) {
        if (-not $n -or $n.done -or -not $n.due) { continue }
        $due = [string]$n.due
        if ($due -notmatch '^\d{4}-\d{2}-\d{2}$') { continue }
        $noteText = [string]$n.text

        # 时间规则（KJ 定的）：备注里写了 HH:mm 就用它；没写就落到晚上 22:00。
        # 时长：写了「X 小时 / X分钟」按它算，没写就一小时。
        $hh = 22; $mm = 0
        $tm = [regex]::Match($noteText, '(?<!\d)([01]?\d|2[0-3])[:：]([0-5]\d)(?!\d)')
        if ($tm.Success) {
            $hh = [int]$tm.Groups[1].Value
            $mm = [int]$tm.Groups[2].Value
        }
        $mins = 60
        $dm = [regex]::Match($noteText, '(\d+(?:\.\d+)?)\s*(小时|h|hr|hour)')
        if ($dm.Success) {
            $mins = [int][math]::Round([double]$dm.Groups[1].Value * 60)
        } else {
            $dm2 = [regex]::Match($noteText, '(\d+)\s*(分钟|min)')
            if ($dm2.Success) { $mins = [int]$dm2.Groups[1].Value }
        }
        if ($mins -lt 15) { $mins = 15 }
        if ($mins -gt 12 * 60) { $mins = 12 * 60 }

        $startAt = $null
        try { $startAt = [datetime]::ParseExact($due, 'yyyy-MM-dd', $null).AddHours($hh).AddMinutes($mm) } catch { continue }
        $endAt = $startAt.AddMinutes($mins)

        [void]$lines.Add('BEGIN:VEVENT')
        [void]$lines.Add('UID:' + (New-IcsUid ('note|' + [string]$n.id + '|' + $due)))
        [void]$lines.Add('DTSTAMP:' + $stamp)
        [void]$lines.Add('DTSTART:' + $startAt.ToString('yyyyMMddTHHmmss'))
        [void]$lines.Add('DTEND:' + $endAt.ToString('yyyyMMddTHHmmss'))
        [void]$lines.Add('SUMMARY:' + (Escape-IcsText $noteText))
        [void]$lines.Add('DESCRIPTION:' + (Escape-IcsText ('备忘 · 来自 beacon · ' + $mins + ' 分钟')))
        [void]$lines.Add('TRANSP:TRANSPARENT')
        [void]$lines.Add('END:VEVENT')
        $count++
    }

    [void]$lines.Add('END:VCALENDAR')
    return [pscustomobject]@{ text = (($lines -join $nl) + $nl); count = $count }
}

function Save-MergedIcs {
    # 固定副本：不管点不点「导出」，合并结果都躺在 export\beacon-merged.ics 里。
    # 手机那边每次从同一个地方拿（同步盘搬一次，或者手动传一次），不用记上次存到哪。
    try {
        $built = Build-Ics
        if ($built.count -eq 0) { return 0 }
        $dir = Join-Path $Base 'export'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::WriteAllText((Join-Path $dir 'beacon-merged.ics'), $built.text, (New-Object System.Text.UTF8Encoding($false)))
        return $built.count
    } catch { return 0 }
}

function Export-Ics {
    try {
        $built = Build-Ics
        if ($built.count -eq 0) {
            $SetStatus.Text = '现在没有可导出的事件'
            $SetStatus.Foreground = Brush '#FF9F0A'
            return
        }
        $expDir = Join-Path $Base 'export'
        if (-not (Test-Path $expDir)) { New-Item -ItemType Directory -Path $expDir -Force | Out-Null }

        $dlg = New-Object Microsoft.Win32.SaveFileDialog
        $dlg.Filter = 'iCalendar (*.ics)|*.ics'
        $dlg.DefaultExt = 'ics'
        $dlg.FileName = 'beacon-' + (Get-Date -Format 'yyyyMMdd') + '.ics'
        $dlg.InitialDirectory = $expDir
        if ($dlg.ShowDialog() -ne $true) { return }

        [System.IO.File]::WriteAllText($dlg.FileName, $built.text, (New-Object System.Text.UTF8Encoding($false)))
        # 固定副本：手机那边每次从同一个地方拿，不用记上次存到哪
        try {
            [System.IO.File]::WriteAllText((Join-Path $expDir 'beacon-merged.ics'), $built.text, (New-Object System.Text.UTF8Encoding($false)))
        } catch {}
        $SetStatus.Text = '已导出 ' + $built.count + ' 条 → ' + [System.IO.Path]::GetFileName($dlg.FileName) + '（副本 export\beacon-merged.ics）'
        $SetStatus.Foreground = Brush '#30D158'
    } catch {
        $SetStatus.Text = '导出失败：' + $_.Exception.Message
        $SetStatus.Foreground = Brush '#FF453A'
    }
}

function Set-ClipboardText([string]$text) {
    # 2026-11-30：Clipboard.SetText 在别的程序短暂占用剪贴板时会抛，重试几次就过得去。
    # DataObject + copy=true：写完即便本程序退出，内容也还在。
    for ($i = 0; $i -lt 6; $i++) {
        try {
            $dp = New-Object System.Windows.DataObject
            $dp.SetText($text)
            [System.Windows.Clipboard]::SetDataObject($dp, $true)
            return $true
        } catch {
            Start-Sleep -Milliseconds 120
        }
    }
    return $false
}

function Import-IcsSource {
    $url = [string]$SetUrlInput.Text
    if (-not $url -or -not $url.Trim()) {
        $SetStatus.Text = '先粘贴一个链接'
        $SetStatus.Foreground = Brush '#FF9F0A'
        return
    }
    $url = $url.Trim()
    if ($url -like 'webcal://*') { $url = 'https://' + $url.Substring(9) }
    if ($url -notmatch '^https?://') {
        $SetStatus.Text = '只支持 http / https / webcal 链接'
        $SetStatus.Foreground = Brush '#FF453A'
        return
    }

    $SetStatus.Text = '正在下载…'
    $SetStatus.Foreground = Brush '#8A8A90'

    try {
        $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 25
        $text = [string]$resp.Content
        if ($text -notmatch 'BEGIN:VCALENDAR') {
            $SetStatus.Text = '这个链接不是 .ics 日历'
            $SetStatus.Foreground = Brush '#FF453A'
            return
        }

        $evs = @(Parse-IcsText $text)
        if ($evs.Count -eq 0) {
            $SetStatus.Text = '下载成功，但里面没有可用事件'
            $SetStatus.Foreground = Brush '#FF9F0A'
            return
        }

        $name = ''
        try {
            $u = [uri]$url
            $name = [System.IO.Path]::GetFileNameWithoutExtension($u.AbsolutePath)
        } catch {}
        if (-not $name) { $name = '导入的日历' }

        $src = [pscustomobject]@{
            id     = [guid]::NewGuid().ToString()
            name   = $name
            url    = $url
            added  = (Get-Date).ToString('o')
            events = $evs
        }
        $script:Sources = @($script:Sources) + $src
        Save-Sources $script:Sources
        Rebuild-Events

        $SetStatus.Text = "已导入 $($evs.Count) 个事件（$name）"
        $SetStatus.Foreground = Brush '#30D158'
        $SetUrlInput.Text = ''
        $SetUrlHint.Visibility = 'Visible'
        Render-Settings
        Render-Classes
        Render-Month
    } catch {
        $SetStatus.Text = '下载失败：' + $_.Exception.Message
        $SetStatus.Foreground = Brush '#FF453A'
    }
}

# ---------------------------------------------------------------- 本地 .ics 文件
# 2026-11-30 KJ：要能直接喂本地文件（学校导出的 .ics 往往是一份文件，不是链接）。
# 存成 kind=file + path，刷新时从盘上重读 —— 他把新导出的同名文件覆盖进去就自动跟上。
function Add-IcsFileSource([string]$path) {
    $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    if ($text -notmatch 'BEGIN:VCALENDAR') { throw '里面没有 VCALENDAR' }
    $evs = @(Parse-IcsText $text)
    if ($evs.Count -eq 0) { throw '里面没有可用事件' }
    $name = [System.IO.Path]::GetFileNameWithoutExtension($path)
    if (-not $name) { $name = '本地日历' }
    $src = [pscustomobject]@{
        id     = [guid]::NewGuid().ToString()
        kind   = 'file'
        name   = $name
        path   = $path
        added  = (Get-Date).ToString('o')
        events = $evs
    }
    $script:Sources = @($script:Sources) + $src
    return $evs.Count
}

function Import-IcsFiles {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'iCalendar (*.ics)|*.ics|所有文件 (*.*)|*.*'
    $dlg.Multiselect = $true
    $dlg.Title = '选一个或多个 .ics 日历'
    $init = ''
    try { $init = Join-Path $env:USERPROFILE '.dsh\user-schedule' } catch {}
    if ($init -and (Test-Path $init)) { $dlg.InitialDirectory = $init }
    if ($dlg.ShowDialog() -ne $true) { return }

    $okFiles = 0
    $okEvents = 0
    $bad = @()
    foreach ($f in @($dlg.FileNames)) {
        try {
            $n = Add-IcsFileSource $f
            $okFiles++
            $okEvents += $n
        } catch {
            $bad += ([System.IO.Path]::GetFileName($f) + '：' + $_.Exception.Message)
        }
    }
    Save-Sources $script:Sources
    Rebuild-Events
    [void](Save-MergedIcs)
    if ($okFiles -gt 0) {
        Render-Settings
        Render-Classes
        Render-Month
        $SetStatus.Text = "导入了 $okFiles 个文件、$okEvents 个事件"
        $SetStatus.Foreground = Brush '#30D158'
    }
    if ($bad.Count -gt 0) {
        $head = '跳过：'
        if ($okFiles -eq 0) { $head = '没导入：' }
        $SetStatus.Text = $head + ($bad -join '；')
        $SetStatus.Foreground = Brush '#FF9F0A'
    }
}

# ---------------------------------------------------------------- note input
function Add-Note {
    $text = $NoteInput.Text
    if (-not $text -or -not $text.Trim()) { return }
    try {
        $item = [pscustomobject]@{
            id      = [guid]::NewGuid().ToString()
            text    = $text.Trim()
            done    = $false
            created = (Get-Date).ToString('o')
            due     = $(if ($script:DueDate) { [string]$script:DueDate } else { $null })
        }
        $script:Notes = @($script:Notes) + $item
        Save-Notes $script:Notes
        $NoteInput.Text = ''
        $NoteHint.Visibility = 'Visible'
        $script:DueDate = $null
        $DueChip.Visibility = 'Collapsed'
        Render-Notes
        Render-Classes
    } catch {
        Write-Err 'add-note'
    }
}

$NoteInput.Add_PreviewMouseLeftButtonDown({
    Set-Activatable $true
    try { $w.Activate() } catch {}
})
$w.Add_Deactivated({ Set-Activatable $false })

$NoteInput.Add_TextChanged({
    if ($NoteInput.Text) { $NoteHint.Visibility = 'Collapsed' } else { $NoteHint.Visibility = 'Visible' }
})

$AddBtn.Add_Click({ Add-Note })

$CalPopup.PlacementTarget = $DueBtn
$CalPopup.Placement = [System.Windows.Controls.Primitives.PlacementMode]::Top

$DueBtn.Add_Click({
    $script:CalYear  = (Get-Date).Year
    $script:CalMonth = (Get-Date).Month
    Build-Calendar
    $CalPopup.IsOpen = $true
})

$CalPrev.Add_Click({
    $script:CalMonth--
    if ($script:CalMonth -lt 1) { $script:CalMonth = 12; $script:CalYear-- }
    Build-Calendar
})

$CalNext.Add_Click({
    $script:CalMonth++
    if ($script:CalMonth -gt 12) { $script:CalMonth = 1; $script:CalYear++ }
    Build-Calendar
})

$DueClear.Add_MouseLeftButtonUp({
    $script:DueDate = $null
    $DueChip.Visibility = 'Collapsed'
})

$NoteInput.Add_PreviewKeyDown({
    param($s, $ev)
    if ($ev.Key -eq [System.Windows.Input.Key]::Enter) {
        Add-Note
        $ev.Handled = $true
    }
})

# ---------------------------------------------------------------- expand / collapse
$script:IsOpen = $false

function Write-Err([string]$where) {
    try {
        $msg = (Get-Date).ToString('s') + " [" + $where + "] " + $_.Exception.ToString() + "`r`n"
        [System.IO.File]::AppendAllText((Join-Path $Base 'error.log'), $msg, (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
}

function Expand-Orb {
    # 置顶 drifts while the bar sits collapsed; force the z-order before anything else
    if ($script:OnTop) { Set-OnTop $true }
    if ($script:IsOpen) { return }

    try {
        Reload-Notes
        Render-Classes
        Render-Notes
    } catch {
        Write-Err 'render'
        return
    }

    $script:IsOpen = $true

    # 2026-11-25 KJ：锁着的时候从托盘 / 托盘左键 / ctl 展开，主窗仍是穿透的，✕ 点不动。
    # 只有点补丁窗里那几个按钮才会顺手解除穿透，别的入口全漏。所以统一放在这里：
    # 锁着展开 = 临时看一眼（peek），必须可点；收起时 Collapse-Orb 会把穿透还回去。
    if ($script:Locked) { $script:PeekOpen = $true; Hide-UnlockPatch }
    Update-ClickThrough

    # 收起时的条是锚：面板怎么摆都从它算，收起时原样还回去。
    $script:BarLeft = $w.Left
    $script:BarTop  = $w.Top

    # 面板贴哪一边，看条落在屏幕的哪个半边：靠左贴左，靠右贴右；
    # 上下同理，条在下半屏时面板往上长。原来是永远贴右、永远往下，条在左边时
    # 面板离屏幕边还差 90px，看着很别扭。
    $scr = $null
    try {
        $pt = New-Object System.Drawing.Point([int]($script:BarLeft + 224), [int]($script:BarTop + 38))
        $scr = [System.Windows.Forms.Screen]::FromPoint($pt)
    } catch {}
    if (-not $scr) { $scr = [System.Windows.Forms.Screen]::PrimaryScreen }
    $b = $scr.Bounds

    $newLeft = $(if (($script:BarLeft + 224) -lt ($b.Left + $b.Width / 2)) { $script:BarLeft } else { $script:BarLeft + 448 - 380 })
    $newTop  = $(if (($script:BarTop + 38) -lt ($b.Top + $b.Height / 2)) { $script:BarTop } else { $script:BarTop + 76 - 560 })

    # 再钳一次，别把面板推出这块屏
    if ($newLeft -lt $b.Left) { $newLeft = $b.Left }
    if (($newLeft + 380) -gt $b.Right) { $newLeft = $b.Right - 380 }
    if ($newTop -lt $b.Top) { $newTop = $b.Top }
    if (($newTop + 560) -gt $b.Bottom) { $newTop = $b.Bottom - 560 }

    $w.Width  = 380
    $w.Height = 560
    $w.Left = $newLeft
    $w.Top  = $newTop

    $OrbView.Visibility = 'Collapsed'
    $PanelView.Visibility = 'Visible'

    # 2026-11-23 KJ：面板一展开，那几个世界时钟的条正好压在面板上。先收起来，
    # 收起面板时再按原来的开关状态还回去 —— 不能问都不问直接关掉，他可能是特意开着的。
    if ($script:ClockOpen) {
        $script:ClockResume = $true
        try { Show-WorldClocks $false } catch {}
    }

    # the month calendar is the default view whenever the panel opens
    try { Switch-Tab 'month' } catch { Write-Err 'tab' }
}

function Collapse-Orb {
    if (-not $script:IsOpen) { return }
    $script:IsOpen = $false

    # 回到展开前的那个位置，不再假设"右下角锚定"
    $w.Width  = 448
    $w.Height = 76
    $w.Left = $script:BarLeft
    $w.Top  = $script:BarTop

    $PanelView.Visibility = 'Collapsed'
    $OrbView.Visibility = 'Visible'
    # 展开时被收起来的世界时钟，这里还回去
    if ($script:ClockResume) {
        $script:ClockResume = $false
        try { Show-WorldClocks $true } catch {}
    }
    # 收起后回到「锁着的那条」：穿透和补丁窗都要还回去，否则锁着却一个按钮都点不到
    $script:PeekOpen = $false
    Update-ClickThrough
    if ($script:Locked) { try { $script:PatchFix.Stop(); $script:PatchFix.Start() } catch {} }
    Save-State
    Update-Orb
}

$CloseBtn.Add_Click({ Collapse-Orb })

$OrbView.Add_MouseLeftButtonDown({
    if ($script:Locked) { return }
    $script:preLeft = $w.Left
    $script:preTop  = $w.Top
    $w.DragMove()
    if ([math]::Abs($w.Left - $script:preLeft) -lt 3 -and [math]::Abs($w.Top - $script:preTop) -lt 3) {
        Expand-Orb
    } else {
        Save-State
    }
})

# ---------------------------------------------------------------- tray
$ni = New-Object System.Windows.Forms.NotifyIcon
$iconPath = Join-Path $Base 'assets\beacon.ico'
if (-not (Test-Path $iconPath)) { $iconPath = Join-Path $Base 'app\assets\beacon.ico' }
if (Test-Path $iconPath) {
    try { $ni.Icon = New-Object System.Drawing.Icon($iconPath) }
    catch { $ni.Icon = [System.Drawing.SystemIcons]::Application }
} else {
    $ni.Icon = [System.Drawing.SystemIcons]::Application
}
$ni.Text = 'beacon'
$ni.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miShow = New-Object System.Windows.Forms.ToolStripMenuItem '展开'
$miShow.Add_Click({
    if (-not $w.IsVisible) { $w.Show() }
    Expand-Orb
})
# when locked the window is click-through, so the tray is the only way back
$miUnlock = New-Object System.Windows.Forms.ToolStripMenuItem '解除锁定'
$miUnlock.Add_Click({
    if ($script:Locked) {
        $script:Locked = $false
        Update-LockUI
    }
})
$miQuit = New-Object System.Windows.Forms.ToolStripMenuItem '退出'
$miQuit.Add_Click({
    Save-State
    $ni.Visible = $false
    $w.Close()
})
$menu.Items.Add($miShow) | Out-Null
$menu.Items.Add($miUnlock) | Out-Null
$menu.Items.Add($miQuit) | Out-Null
$ni.ContextMenuStrip = $menu

$ni.Add_MouseClick({
    param($s, $ev)
    if ($ev.Button -eq [System.Windows.Forms.MouseButtons]::Left) {
        if ($script:IsOpen) { Collapse-Orb } else { Expand-Orb }
    }
})

# ---------------------------------------------------------------- run
Update-Orb
$w.Topmost = $true

if ($TestExpand) {
    $w.Add_ContentRendered({ Expand-Orb })
}

$app = New-Object System.Windows.Application
$app.Add_Exit({
    try { $ni.Visible = $false; $ni.Dispose() } catch {}
    try { $script:OrbMutex.ReleaseMutex() } catch {}
})

$w.Add_ContentRendered({
    try {
        $p0 = New-Object System.Windows.Point(0,0)
        $po = $OrbView.TranslatePoint($p0, $w)
        $pl = $LockBtn.TranslatePoint($p0, $w)
        $pm = $MemoBtn.TranslatePoint($p0, $w)
        $pg = $LayerBtn.TranslatePoint($p0, $w)
        $need = $pg.X + $LayerBtn.ActualWidth
        $msg = "window=$($w.ActualWidth)x$($w.ActualHeight)`r`n" +
               "orb=$($OrbView.ActualWidth)x$($OrbView.ActualHeight) at $($po.X),$($po.Y)`r`n" +
               "memo=$($MemoBtn.ActualWidth)x$($MemoBtn.ActualHeight) at $($pm.X),$($pm.Y)`r`n" +
               "lock=$($LockBtn.ActualWidth)x$($LockBtn.ActualHeight) at $($pl.X),$($pl.Y)`r`n" +
               "layer=$($LayerBtn.ActualWidth)x$($LayerBtn.ActualHeight) at $($pg.X),$($pg.Y)`r`n" +
               "layerRight=$([Math]::Round($need,1)) / windowRight=$($w.ActualWidth) -> " +
               $(if ($need -le $w.ActualWidth) { 'OK 完整可见' } else { "被裁 $([Math]::Round($need - $w.ActualWidth,1))px" })
        [System.IO.File]::WriteAllText((Join-Path $Base 'layout.txt'), $msg, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        [System.IO.File]::WriteAllText((Join-Path $Base 'layout.txt'), "ERR: $($_.Exception.Message)", (New-Object System.Text.UTF8Encoding($false)))
    }
})

# metrics refresh every 2s
$metricTimer = New-Object System.Windows.Threading.DispatcherTimer
$metricTimer.Interval = [TimeSpan]::FromSeconds(2)
$metricTimer.Add_Tick({
    Update-Orb
    Update-WorldClocks
    # 锁定时补丁窗要是没显示出来（首次布局没跑完就会这样），每 2 秒补一次 —— 否则四个按钮一个都点不到。
    # 面板开着时不补：那时窗口本来就该能点，补丁窗只会压在面板上吃点击。
    if ($script:Locked -and -not $script:IsOpen) {
        try { if (-not $script:UnlockWin -or -not $script:UnlockWin.IsVisible) { Show-UnlockPatch } } catch {}
    }
    # 不变量：穿透 ⟺ 锁着且收着。窗口样式会被 WPF 重建窗口、全屏切换、手滑的开关悄悄改掉，
    # 每 2 秒按实况对一次，比在各种入口各修一遍可靠。全屏期间交给 Check-FullScreen 管，别抢。
    Update-ClickThrough
})
$metricTimer.Start()

# mouse battery: low-frequency HID poll (5~10 min, set in Settings; no Synapse)
$script:MouseBatTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:MouseBatTimer.Interval = [TimeSpan]::FromMinutes([double]$script:MouseIntervalMin)
$script:MouseBatTimer.Add_Tick({ Update-MouseBattery })
$script:MouseBatTimer.Start()
try { Update-MouseBattery } catch {}

# ---------------------------------------------------------------- graceful shutdown
# The tray icon only goes away if the process disposes it itself; Stop-Process leaves a
# ghost. Every shutdown path therefore funnels through this one function.
function Invoke-BeaconStop {
    try { Save-State } catch {}
    # 全局光标裁剪是进程外的东西，退出前一定要还回去，否则鼠标永远出不了那块屏
    try { [FsCheck]::Unclip() } catch {}
    try { foreach ($cw in @($script:ClockWins)) { $cw.Close() } } catch {}
    # 正常退出：清掉 lock，下次启动才不算「意外退出」
    try { Remove-Item (Join-Path $Base 'ctl\running.lock') -Force -ErrorAction SilentlyContinue } catch {}
    try { $ni.Visible = $false; $ni.Dispose() } catch {}
    try { $script:OrbMutex.ReleaseMutex() } catch {}
    try { $w.Close() } catch {}
    # closing the window alone does not always end the process, and a lingering
    # process is what leaves the ghost tray icon behind
    try { [System.Windows.Application]::Current.Shutdown() } catch {}
    [Environment]::Exit(0)
}

# 全屏检测跑快一点（300ms）：游戏一打到全屏就得马上锁住光标，晚了鼠标已经溜到副屏。
$fsTimer = New-Object System.Windows.Threading.DispatcherTimer
$fsTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$fsTimer.Add_Tick({ Check-FullScreen })
$fsTimer.Start()

# graceful shutdown channel: writing quit.flag lets a restart dispose the tray icon
# properly instead of leaving a ghost behind (Stop-Process can't clean up NotifyIcon)
$quitWatcher = New-Object System.Windows.Threading.DispatcherTimer
$quitWatcher.Interval = [TimeSpan]::FromSeconds(2)
$quitWatcher.Add_Tick({
    $qf = Join-Path $Base 'quit.flag'
    if (Test-Path $qf) {
        Remove-Item $qf -Force -ErrorAction SilentlyContinue
        Invoke-BeaconStop
    }
})
$quitWatcher.Start()

# ---------------------------------------------------------------- control channel
# This process is meant to outlive the shells that talk to it, so nobody holds a handle
# to it. Both sides use files under ctl\ instead:
#   cmd.txt      verbs to run, one per line; consumed and deleted by beacon
#   status.json  heartbeat rewritten every 2s (pid, startedAt, uptimeSec, expanded, locked)
#   result.txt   outcome of the last verb, tab separated
$script:StartedAt = Get-Date

function Write-CtlFile([string]$Name, [string]$Text) {
    $path = Join-Path $CtlDir $Name
    $tmp  = "$path.tmp"
    [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Write-CtlResult([string]$Verb, [string]$Status) {
    try {
        $at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Write-CtlFile 'result.txt' "$at`t$Verb`t$Status"
    } catch {}
}

function Write-BeaconHeartbeat {
    try {
        $up = [int]((Get-Date) - $script:StartedAt).TotalSeconds
        $exp = 'false'
        if ($script:IsOpen) { $exp = 'true' }
        $lck = 'false'
        if ($script:Locked) { $lck = 'true' }
        $hb = '{"pid":' + $PID +
              ',"startedAt":"' + $script:StartedAt.ToString('yyyy-MM-dd HH:mm:ss') + '"' +
              ',"uptimeSec":' + $up +
              ',"expanded":' + $exp +
              ',"locked":' + $lck +
              ',"at":"' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '"}'
        Write-CtlFile 'status.json' $hb
    } catch {}
}

function Invoke-CtlCommand([string]$Verb, [string]$Arg) {
    switch ($Verb) {
        'stop'     { Write-CtlResult 'stop' 'ok'; Invoke-BeaconStop }
        'expand'   { if (-not $w.IsVisible) { $w.Show() }; Expand-Orb; Write-CtlResult 'expand' 'ok' }
        'collapse' { Collapse-Orb; Write-CtlResult 'collapse' 'ok' }
        'lock'     { $script:Locked = $true; Update-LockUI; Write-CtlResult 'lock' 'ok' }
        'unlock'   { $script:Locked = $false; Update-LockUI; Write-CtlResult 'unlock' 'ok' }
        'refresh'  { Reload-Notes; if ($script:IsOpen) { Render-Classes; Render-Notes }; Write-CtlResult 'refresh' 'ok' }
        'dump'     { Dump-AgendaUi; Write-CtlResult 'dump' 'ok' }
        'ping'     { Write-CtlResult 'ping' 'ok' }
        'clocks'   { Show-WorldClocks (-not $script:ClockOpen) -persist $true; Write-CtlResult 'clocks' $(if ($script:ClockOpen) { 'on' } else { 'off' }) }
        'settings' { Show-SettingsWindow; Select-Pane 'clock'; Render-ClockList; Write-CtlResult 'settings' 'ok' }
        'fullscreen' { Check-FullScreen; Write-CtlResult 'fullscreen' $(if ($script:FullScreen) { 'on' } else { 'off' }) }
        'state'    { Write-CtlResult 'state' ("locked=" + $script:Locked + " open=" + $script:IsOpen + " ct=" + $script:ClickThrough + " fs=" + $script:FullScreen + " peek=" + $script:PeekOpen + " patch=" + $(if ($script:UnlockWin) { [string]$script:UnlockWin.IsVisible } else { 'none' })) }
        default    { Write-CtlResult $Verb 'unknown' }
    }
}

$ctlTimer = New-Object System.Windows.Threading.DispatcherTimer
$ctlTimer.Interval = [TimeSpan]::FromSeconds(2)
$ctlTimer.Add_Tick({
    Write-BeaconHeartbeat
    $cmdFile = Join-Path $CtlDir 'cmd.txt'
    if (-not (Test-Path $cmdFile)) { return }
    $lines = @()
    try { $lines = @(Get-Content -LiteralPath $cmdFile -ErrorAction Stop) } catch { return }
    Remove-Item -LiteralPath $cmdFile -Force -ErrorAction SilentlyContinue
    foreach ($line in $lines) {
        $text = ([string]$line).Trim()
        if (-not $text) { continue }
        $parts = @($text -split '\s+', 2)
        $verb  = ([string]$parts[0]).ToLower()
        $arg   = ''
        if ($parts.Count -gt 1) { $arg = [string]$parts[1] }
        try { Invoke-CtlCommand $verb $arg } catch {
            try { Write-CtlResult $verb ('error: ' + $_.Exception.Message) } catch {}
        }
    }
})
$ctlTimer.Start()

Write-BeaconHeartbeat

# schedule refresh every 5min
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMinutes(5)
$timer.Add_Tick({
    Reload-Notes
    if ($script:IsOpen) { Render-Classes }
})
$timer.Start()

# 外部写入监视（2026-11-21）：beacon-sync / deadline-to-beacon 改的是磁盘上的 notes.json，
# 内存里那份还是旧的——下一次 Save-Notes 就会把外部写进来的条目整份覆盖。
# 11-19 写进 Beacon 的 9 条学校 deadline 就是这么丢的（日志说写成功，第二天全没了）。
# 每 10 秒比一次 mtime，被外部改过就重读，不等用户下一次操作、也不等 5 分钟那个定时。
$script:NotesStamp = 0
try { if (Test-Path $NotesPath) { $script:NotesStamp = (Get-Item $NotesPath).LastWriteTimeUtc.Ticks } } catch {}
$watchTimer = New-Object System.Windows.Threading.DispatcherTimer
$watchTimer.Interval = [TimeSpan]::FromSeconds(10)
$watchTimer.Add_Tick({
    try {
        if (-not (Test-Path $NotesPath)) { return }
        $stamp = (Get-Item $NotesPath).LastWriteTimeUtc.Ticks
        if ($stamp -ne $script:NotesStamp) {
            $script:NotesStamp = $stamp
            Reload-Notes
            if ($script:IsOpen) { Render-Notes }
        }
    } catch {}
})
$watchTimer.Start()

# ---------------------------------------------------------------- 22:00 auto refresh of imported sources
function Refresh-AllSources([switch]$FilesOnly) {
    if (@($script:Sources).Count -eq 0) { return }
    $newList = @()
    foreach ($s in $script:Sources) {
        try {
            if ("$($s.kind)" -eq 'file' -and $s.path) {
                # 本地文件：从盘上重读（覆盖成新导出的就自动跟上）
                if (Test-Path ([string]$s.path)) {
                    $text = [System.IO.File]::ReadAllText([string]$s.path, [System.Text.Encoding]::UTF8)
                    if ($text -match 'BEGIN:VCALENDAR') {
                        $evs = @(Parse-IcsText $text)
                        if ($evs.Count -gt 0) { $s.events = $evs }
                    }
                }
            } elseif (-not $FilesOnly) {
                $resp = Invoke-WebRequest -Uri $s.url -UseBasicParsing -TimeoutSec 25
                $text = [string]$resp.Content
                if ($text -match 'BEGIN:VCALENDAR') {
                    $evs = @(Parse-IcsText $text)
                    if ($evs.Count -gt 0) { $s.events = $evs }
                }
            }
        } catch {}
        $newList += $s
    }
    $script:Sources = $newList
    Save-Sources $script:Sources
    Rebuild-Events
    if ($script:IsOpen) { Render-Classes; Render-Month }
    [void](Save-MergedIcs)
}

$script:LastAutoRefresh = ''
$refreshTimer = New-Object System.Windows.Threading.DispatcherTimer
$refreshTimer.Interval = [TimeSpan]::FromSeconds(60)
$refreshTimer.Add_Tick({
    $n = Get-Date
    if ($n.Hour -eq 22 -and $n.Minute -eq 0) {
        $d = $n.ToString('yyyy-MM-dd')
        if ($script:LastAutoRefresh -ne $d) {
            $script:LastAutoRefresh = $d
            Refresh-AllSources
        }
    }
})
# 启动先把本地文件来源重读一遍（不碰网络）：覆盖了同名 .ics 之后重启就跟上
try { Refresh-AllSources -FilesOnly } catch {}
$refreshTimer.Start()

# A crash used to leave nothing behind. Log it (do not swallow: behaviour stays the same).
$app.Add_DispatcherUnhandledException({
    param($s, $e)
    try {
        $line = "[{0}] {1}`r`n{2}`r`n`r`n" -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'),
                $e.Exception.GetType().FullName, $e.Exception.ToString()
        Add-Content -Path (Join-Path $Base 'error.log') -Value $line -Encoding UTF8
    } catch {}
})

$app.Run($w) | Out-Null
