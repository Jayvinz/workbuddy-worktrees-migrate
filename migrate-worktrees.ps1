<#
.SYNOPSIS
    WorkBuddy Worktrees 目录迁移工具（Windows）

.DESCRIPTION
    WorkBuddy 把任务 worktree 固定放在 %USERPROFILE%\WorkBuddy\Worktrees，
    且没有提供修改位置的设置项。本脚本通过「目录联接（Junction）」把该路径
    重定向到其他磁盘，程序侧无需任何改动。

    流程：检测进程 -> 选盘 -> 复制 -> 逐项校验 -> 原目录改名 -> 建联接 -> 清理。

    迁移前会检查目标路径下是否存在超过 260 字符的文件：若存在且 Git 长路径
    （core.longpaths）未开启，会提示并询问是否开启，避免 WorkBuddy 删除
    worktree 时报 "Filename too long" 并遗留无法删除的孤儿目录。

.PARAMETER SourcePath
    源目录，一般不用改。

.PARAMETER TargetRoot
    目标目录（最终存放 Worktrees 的完整路径）。指定后跳过交互选盘，
    例如 D:\WorkBuddyData\Worktrees

.PARAMETER Restore
    还原模式：把数据从联接目标搬回 C 盘，并删除联接。

.PARAMETER Force
    跳过所有确认提示。

.PARAMETER DryRun
    只做检查与统计，不复制、不改动任何文件。

.PARAMETER Repair
    修复模式：只删除悬空/损坏的目录联接，不搬运任何数据。

.PARAMETER SkipProcessCheck
    跳过 WorkBuddy 进程检查（仅供自动化测试使用，正常使用不要加）。

.EXAMPLE
    .\migrate-worktrees.ps1
    交互式迁移，会列出所有磁盘供选择。

.EXAMPLE
    .\migrate-worktrees.ps1 -DryRun
    只体检，看迁移后能省多少空间。

.EXAMPLE
    .\migrate-worktrees.ps1 -Restore
    把数据搬回 C 盘并恢复成普通目录。
#>
[CmdletBinding()]
param(
    [string]$SourcePath = (Join-Path $env:USERPROFILE 'WorkBuddy\Worktrees'),
    [string]$TargetRoot,
    [switch]$Restore,
    [switch]$Force,
    [switch]$DryRun,
    [switch]$Repair,
    [switch]$SkipProcessCheck
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$script:LogFile = Join-Path $env:TEMP ('wb-worktrees-migrate-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$script:Stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

# ---------------------------------------------------------------- 输出与日志

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    try {
        $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    } catch { }
}

# 统一往控制台写一行，color 为 $null 时用默认色
# 注意：输出被重定向时 Write-Host 不写换行，多行会粘连，这里分情况处理
function Write-Line {
    param([string]$Message = '', $Color = $null)
    try {
        if ([Console]::IsOutputRedirected) {
            [Console]::Out.WriteLine($Message)
            return
        }
        if ($null -ne $Color) { Write-Host $Message -ForegroundColor $Color }
        else { Write-Host $Message }
    } catch {
        # 某些宿主下 Write-Host 不可用，退回标准输出流
        [Console]::Out.WriteLine($Message)
    }
}

function Say {
    param([string]$Message = '')
    Write-Line $Message
    Write-Log $Message
}
function Ok {
    param([string]$Message)
    Write-Line $Message Green
    Write-Log $Message
}
function Warn {
    param([string]$Message)
    Write-Line $Message Yellow
    Write-Log $Message 'WARN'
}
function Fail {
    param([string]$Message)
    Write-Line $Message Red
    Write-Log $Message 'ERROR'
}
function Step {
    param([string]$Message)
    Write-Line ''
    Write-Line ('== ' + $Message) Cyan
    Write-Log ''
    Write-Log ('== ' + $Message)
}

# ---------------------------------------------------------------- 基础工具

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0} B' -f [int]$Bytes)
}

# 用 .NET 枚举，兼容超过 260 字符的长路径
# 大目录枚举可能持续几十秒，按时间间隔打印进度，避免看起来像卡死；
# Label 用于区分同时在统计的目录（如校验时的源与目标）。
function Get-TreeStats {
    param(
        [string]$Path,
        [string]$Label = '',
        [double]$ProgressIntervalSeconds = 2.0,
        [switch]$Quiet
    )
    $count = 0
    $bytes = [long]0
    $maxPathLength = 0
    $longestPath = ''
    if (-not [System.IO.Directory]::Exists($Path)) {
        return [pscustomobject]@{ Count = 0; Bytes = [long]0; MaxPathLength = 0; LongestPath = '' }
    }
    $prefix = if ($Label) { $Label + '：' } else { '' }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextReport = $ProgressIntervalSeconds
    try {
        foreach ($f in [System.IO.Directory]::EnumerateFiles($Path, '*', [System.IO.SearchOption]::AllDirectories)) {
            $count++
            if ($f.Length -gt $maxPathLength) { $maxPathLength = $f.Length; $longestPath = $f }
            try { $bytes += ([System.IO.FileInfo]::new($f)).Length } catch { }
            # 每 200 个文件才读一次计时器，统计开销可忽略
            if ($Quiet -or (($count % 200) -ne 0)) { continue }
            $sec = $sw.Elapsed.TotalSeconds
            if ($sec -lt $nextReport) { continue }
            $nextReport = $sec + $ProgressIntervalSeconds
            $rate = if ($sec -gt 0) { [long]($count / $sec) } else { 0 }
            Write-Line ('  {0}已扫描 {1:N0} 个文件 / {2}（{3:N0} 个/秒）' -f $prefix, $count, (Format-Size $bytes), $rate)
        }
    } catch {
        # 静默模式用于复制过程中的轮询，此时目录正在被写入，偶发错误属正常
        if (-not $Quiet) { Write-Log "Get-TreeStats 部分失败: $($_.Exception.Message)" 'WARN' }
    }
    if (-not $Quiet) {
        Write-Log ("统计完成 $Path :: {0} 个文件 / {1}，用时 {2:N1} 秒" -f $count, (Format-Size $bytes), $sw.Elapsed.TotalSeconds)
    }
    return [pscustomobject]@{ Count = $count; Bytes = $bytes; MaxPathLength = $maxPathLength; LongestPath = $longestPath }
}

function Test-IsRedirect {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force
    if (-not [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { return $false }
    if ($item.LinkType -eq 'Junction') { return $true }
    # 兼容 Junction / SymbolicLink 以及部分环境拿不到 LinkType 的情况
    return -not [string]::IsNullOrWhiteSpace(($item.Target -join ''))
}

function Get-RedirectTarget {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    if ($null -eq $item.Target) { return $null }
    return @($item.Target)[0]
}

function New-DirJunction {
    param([string]$Link, [string]$Target)
    $null = New-Item -ItemType Junction -Path $Link -Target $Target -ErrorAction Stop
}

# 只删联接本身，绝不触碰目标目录里的真实文件
function Remove-DirJunction {
    param([string]$Path)
    if (-not (Test-IsRedirect $Path)) {
        throw "安全检查未通过：$Path 不是目录联接，已拒绝删除。"
    }
    [System.IO.Directory]::Delete($Path, $false)
}

function Remove-RealDirectory {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    # 未开启系统长路径时，Test-Path/Get-Item/Remove-Item 对 >260 字符的路径会误判或失败；
    # 统一改用 \\?\ 前缀访问，必要时再用 rd 兜底。
    if ($full.StartsWith('\\?\')) {
        $longPath = $full
    } elseif ($full.StartsWith('\\')) {
        $longPath = '\\?\UNC\' + $full.Substring(2)
    } else {
        $longPath = '\\?\' + $full
    }

    if (-not [System.IO.Directory]::Exists($longPath)) { return }

    try {
        $attrs = [System.IO.File]::GetAttributes($longPath)
    } catch {
        throw "安全检查未通过：无法读取 $Path 的属性（$($_.Exception.Message)）。"
    }
    if ([bool]($attrs -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw "安全检查未通过：$Path 是联接/符号链接，已拒绝递归删除。"
    }

    try {
        Remove-Item -LiteralPath $longPath -Recurse -Force -ErrorAction Stop
        return
    } catch {
        Write-Log "Remove-Item 删除失败，改用 rd 长路径删除: $($_.Exception.Message)" 'WARN'
    }

    & cmd.exe /c ('rd /s /q "{0}"' -f $longPath) 2>$null
    if ($LASTEXITCODE -eq 0) { return }

    Write-Log "rd 删除返回码 $LASTEXITCODE，回退 .NET 删除" 'WARN'
    [System.IO.Directory]::Delete($full, $true)
}

function Get-WbProcesses {
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -match '^(WorkBuddy|workbuddy-)' } |
        Sort-Object ProcessName, Id
}

function Confirm-Action {
    param([string]$Question, [string]$Default = 'n')
    if ($Force) { Write-Log "Force 模式，自动确认: $Question"; return $true }
    while ($true) {
        $hint = if ($Default -eq 'y') { '[Y/n]' } else { '[y/N]' }
        $ans = Read-Host ("$Question $hint")
        if ([string]::IsNullOrWhiteSpace($ans)) { $ans = $Default }
        switch ($ans.Trim().ToLower()) {
            'y' { return $true }
            'yes' { return $true }
            'n' { return $false }
            'no' { return $false }
            default { Warn '请输入 y 或 n' }
        }
    }
}

function Get-GitLongPathsState {
    param([string]$GitPath)
    # 读取 core.longpaths 的有效布尔值：global 优先于 system，未设置视为关闭。
    # 注意：只有显式 true 才算开启；显式 false 仍然关闭。
    if ([string]::IsNullOrWhiteSpace($GitPath)) { return $null }
    foreach ($scope in @('--global', '--system')) {
        $out = & $GitPath config $scope --bool --get core.longpaths 2>$null
        if ($LASTEXITCODE -eq 0) { return ("$out".Trim() -eq 'true') }
    }
    return $false
}

# 迁移前检查：按「目标目录 + 源目录内的相对路径」估算迁移后的路径长度，
# 超过 260 且 Git 长路径未开启时告警，并让用户确认是否开启全局长路径。
# 说明：迁移后 WorkBuddy 看到的路径仍是源路径，但 git 会解析联接得到目标内的
# 真实路径；WorkBuddy 删除 worktree 用的就是这条真实路径。
function Confirm-GitLongPaths {
    param(
        [string]$SourceRoot,
        [string]$TargetRoot,
        [object]$SourceStats,
        [int]$Threshold = 260
    )
    if ($null -eq $SourceStats -or $SourceStats.MaxPathLength -le 0) { return }

    $srcLen = $SourceRoot.TrimEnd('\').Length
    $tgtRoot = $TargetRoot.TrimEnd('\')
    $tgtLen = $tgtRoot.Length
    # 相对路径长度不变，目标路径长度 = 目标根长度 + 源路径长度 - 源根长度
    $mappedMax = $tgtLen + ($SourceStats.MaxPathLength - $srcLen)
    if ($mappedMax -le $Threshold) { return }

    $git = Get-Command git -ErrorAction SilentlyContinue
    $state = Get-GitLongPathsState -GitPath $(if ($git) { $git.Source } else { $null })
    if ($state -eq $true) {
        Write-Log ("长路径检查：目标最长路径 {0} 字符，但 core.longpaths 已开启，跳过告警" -f $mappedMax)
        return
    }

    $sample = $tgtRoot
    if ($SourceStats.LongestPath -and $SourceStats.LongestPath.Length -gt $srcLen) {
        $sample = $tgtRoot + $SourceStats.LongestPath.Substring($srcLen)
    }
    Say ''
    Warn '检测到迁移后目标路径下存在超过 260 字符的文件：'
    Say ('  示例：{0}' -f $sample)
    Say ('  最长目标路径：{0} 字符（Git / Windows 默认上限 260）' -f $mappedMax)
    Say '  影响：WorkBuddy 删除这类 worktree 时，git 会报 "Filename too long"；'
    Say '        首次失败后 git 已删除注册信息，目录会变成无法再删的孤儿。'

    if ($null -eq $state) {
        Warn '  未找到 git，无法检测/开启长路径；请安装 Git 后执行：git config --global core.longpaths true'
        return
    }
    if ($DryRun) {
        Say '  建议迁移前执行：git config --global core.longpaths true'
        return
    }
    if ($Force) {
        Warn '  -Force 模式不会修改全局 Git 配置；请手动执行：git config --global core.longpaths true'
        return
    }
    if (-not (Confirm-Action '是否现在开启 Git 长路径（git config --global core.longpaths true）？' 'y')) {
        Warn '  未开启。删除含超长路径的 worktree 仍可能失败。'
        return
    }

    & $git.Source config --global core.longpaths true
    if ($LASTEXITCODE -ne 0) {
        Warn '  设置失败，请手动执行：git config --global core.longpaths true'
        return
    }
    $now = & $git.Source config --global --bool --get core.longpaths 2>$null
    if ($LASTEXITCODE -eq 0 -and ("$now".Trim() -eq 'true')) {
        Ok '  已开启 Git 长路径（core.longpaths=true）。'
        Write-Log '已设置 git config --global core.longpaths true'
    } else {
        Warn '  设置后校验失败，请手动确认：git config --global core.longpaths true'
    }
}



# ---------------------------------------------------------------- 进程检查

function Assert-WbExited {
    if ($SkipProcessCheck) {
        Warn '已跳过 WorkBuddy 进程检查（-SkipProcessCheck）'
        return
    }

    $inWbTerminal = [bool]($env:CODEBUDDY_SESSION_ID -or $env:WORKBUDDY_STARTUP_PID)
    if ($inWbTerminal) {
        Warn '注意：当前终端看起来是 WorkBuddy 内置终端。'
        Warn '退出 WorkBuddy 会连带结束这个窗口，脚本也会中断。'
        Warn '建议改用「Windows Terminal」或独立 PowerShell 窗口重新运行本脚本。'
        Say ''
        if (-not (Confirm-Action '仍要在此终端继续吗？' 'n')) {
            throw '已取消。请换到外部终端重试。'
        }
    }

    $round = 0
    while ($true) {
        $round++
        if ($round -gt 30) { throw '等待退出超时，已放弃。' }
        $procs = @(Get-WbProcesses)
        if ($procs.Count -eq 0) {
            Ok 'WorkBuddy 已完全退出，文件未被占用。'
            return
        }
        Warn ('检测到 {0} 个 WorkBuddy 相关进程仍在运行：' -f $procs.Count)
        $procs | Select-Object -First 12 |
            ForEach-Object { Say ('   PID {0,-7} {1}' -f $_.Id, $_.ProcessName) }
        if ($procs.Count -gt 12) { Say ('   ... 另有 {0} 个' -f ($procs.Count - 12)) }
        Say ''
        Say '请先完全退出 WorkBuddy（包括右下角托盘图标：右键 -> 退出），再回来继续。'
        Say '  直接回车 = 重新检测'
        Say '  输入 s   = 强制结束上述进程（可能有未保存内容丢失）'
        Say '  输入 q   = 取消迁移'
        $ans = Read-Host '你的选择'
        switch ($ans.Trim().ToLower()) {
            'q' { throw '已取消。' }
            's' {
                if (Confirm-Action '确定强制结束这些进程吗？' 'n') {
                    $procs | ForEach-Object {
                        try { Stop-Process -Id $_.Id -Force -ErrorAction Stop; Write-Log "已结束 PID $($_.Id) $($_.ProcessName)" }
                        catch { Write-Log "结束 PID $($_.Id) 失败: $($_.Exception.Message)" 'WARN' }
                    }
                    Start-Sleep -Seconds 2
                }
            }
            default { }
        }
    }
}

# ---------------------------------------------------------------- 选盘

function Select-TargetPath {
    param([string]$SourcePath, [long]$NeededBytes)

    $srcDrive = (Split-Path -Qualifier $SourcePath).TrimEnd(':', '\', '/')
    $drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Sort-Object DeviceID)

    Say ''
    Say '本机磁盘：'
    Say ('  {0}  {1}  {2}  {3}  {4}' -f '序号'.PadRight(4), '盘符'.PadRight(4), '可用'.PadLeft(10), '总容量'.PadLeft(10), '卷标 / 备注')
    Say ('  ' + ('-' * 66))
    $i = 0
    $map = @{}
    foreach ($d in $drives) {
        $i++
        $map[[string]$i] = $d.DeviceID
        $label = if ($d.VolumeName) { $d.VolumeName } else { '-' }
        $note = @()
        if ($d.DeviceID.TrimEnd(':') -eq $srcDrive) { $note += '当前盘' }
        if ($d.FreeSpace -lt $NeededBytes) { $note += '空间不足' }
        $noteText = ($note -join ' / ')
        $tail = if ($noteText) { "$label  [$noteText]" } else { $label }
        Say ('  {0}  {1}  {2}  {3}  {4}' -f ([string]$i).PadRight(4), $d.DeviceID.PadRight(4),
            (Format-Size $d.FreeSpace).PadLeft(10), (Format-Size $d.Size).PadLeft(10), $tail)    }
    Say ''
    Say ('  需要空间：{0}（含 5% 余量）' -f (Format-Size $NeededBytes))
    Say '  输入序号选择磁盘；输入 0 手动指定完整路径；输入 q 取消'

    while ($true) {
        $ans = (Read-Host '请选择').Trim()
        if ($ans -eq 'q') { throw '已取消。' }
        if ($ans -eq '0') {
            $p = (Read-Host '请输入目标目录完整路径（例如 D:\WorkBuddyData\Worktrees）').Trim().Trim('"')
            if ([string]::IsNullOrWhiteSpace($p)) { Warn '路径不能为空'; continue }
            return $p
        }
        if ($map.ContainsKey($ans)) {
            $dev = $map[$ans]
            return (Join-Path ($dev + '\') 'WorkBuddyData\Worktrees')
        }
        Warn '无效选项，请重新输入'
    }
}

function Assert-TargetOk {
    param([string]$SourcePath, [string]$TargetPath, [long]$NeededBytes)

    $srcFull = [System.IO.Path]::GetFullPath($SourcePath).TrimEnd('\')
    $dstFull = [System.IO.Path]::GetFullPath($TargetPath).TrimEnd('\')

    if ($dstFull.Equals($srcFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw '目标路径不能与源路径相同。'
    }
    if ($dstFull.StartsWith($srcFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw '目标路径不能位于源目录内部。'
    }
    if ($srcFull.StartsWith($dstFull + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw '源目录不能位于目标路径内部。'
    }

    $dstDriveLetter = [System.IO.Path]::GetPathRoot($dstFull)
    if ([string]::IsNullOrWhiteSpace($dstDriveLetter)) { throw '目标路径必须是绝对路径。' }
    $disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($dstDriveLetter.TrimEnd('\'))'"
    if (-not $disk) { throw "目标盘 $dstDriveLetter 不存在。" }
    if ($disk.DriveType -ne 3) { throw '目标必须是本地固定磁盘。' }

    if ($disk.FreeSpace -lt $NeededBytes) {
        throw ('目标盘可用空间不足：需要 {0}，实际可用 {1}。' -f (Format-Size $NeededBytes), (Format-Size $disk.FreeSpace))
    }
    return $disk
}

# ---------------------------------------------------------------- 复制与校验

# 把单个参数转成命令行安全形式（包含空白或引号时加引号）
function ConvertTo-CommandLineArg {
    param([string]$Value)
    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }
    return $Value
}

# 复制期间每 PollSeconds 秒统计一次目标目录，按源目录总量算百分比/速率/剩余时间
function Invoke-RobocopyChecked {
    param(
        [string]$Src,
        [string]$Dst,
        [long]$ExpectedCount = 0,
        [long]$ExpectedBytes = 0,
        [long]$BaselineCount = 0,
        [long]$BaselineBytes = 0,
        [double]$PollSeconds = 2.0
    )
    $rcArgs = @($Src, $Dst, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/MT:8')
    $argLine = ($rcArgs | ForEach-Object { ConvertTo-CommandLineArg $_ }) -join ' '

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command robocopy.exe -ErrorAction Stop).Source
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try {
        # robocopy 的控制台输出用系统 OEM 代码页，不是脚本设置的 UTF-8
        $oem = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        $psi.StandardOutputEncoding = $oem
        $psi.StandardErrorEncoding = $oem
    } catch { }

    $showProgress = ($ExpectedBytes -gt 0 -or $ExpectedCount -gt 0)
    if ($showProgress) {
        Say ('  开始复制：{0:N0} 个文件 / {1}，每 {2:0.#} 秒刷新一次进度...' -f $ExpectedCount, (Format-Size $ExpectedBytes), $PollSeconds)
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $outTask = $null
    $errTask = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $null = $proc.Start()
        # 异步抽取输出，避免 robocopy 写满管道后被阻塞
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        $nextPoll = $PollSeconds
        while (-not $proc.WaitForExit(250)) {
            if (-not $showProgress) { continue }
            $sec = $sw.Elapsed.TotalSeconds
            if ($sec -lt $nextPoll) { continue }
            $nextPoll = $sec + $PollSeconds
            $pollSw = [System.Diagnostics.Stopwatch]::StartNew()
            $cur = Get-TreeStats -Path $Dst -Quiet
            # 目标树很大时统计本身就要几秒，按上次耗时放宽间隔，避免轮询占满 IO
            $nextPoll = $sec + [math]::Max($PollSeconds, $pollSw.Elapsed.TotalSeconds * 2)
            $doneCount = [long][math]::Max(0, $cur.Count - $BaselineCount)
            $doneBytes = [long][math]::Max(0, $cur.Bytes - $BaselineBytes)
            if ($ExpectedBytes -gt 0) {
                $pct = [int][math]::Round(100.0 * $doneBytes / $ExpectedBytes)
            } else {
                $pct = [int][math]::Round(100.0 * $doneCount / [math]::Max([long]1, $ExpectedCount))
            }
            $pct = [math]::Min(100, [math]::Max(0, $pct))
            $rate = if ($sec -gt 0) { $doneBytes / $sec } else { 0 }
            $eta = if ($ExpectedBytes -gt 0 -and $rate -gt 0) { [long](($ExpectedBytes - $doneBytes) / $rate) } else { -1 }
            $etaText = if ($eta -ge 1) { '  约剩 {0:N0} 秒' -f $eta } else { '' }
            Write-Line ('  复制中 {0,3}%  {1:N0}/{2:N0} 个文件  {3} / {4}  {5}/秒{6}' -f `
                $pct, $doneCount, $ExpectedCount, (Format-Size $doneBytes), (Format-Size $ExpectedBytes), (Format-Size $rate), $etaText)
        }
        $proc.WaitForExit()
        $stdout = $outTask.Result
        $stderr = $errTask.Result
        $code = $proc.ExitCode
    } finally {
        $proc.Dispose()
    }

    Write-Log ("robocopy '$Src' -> '$Dst' exit=$code 用时 {0:N1} 秒" -f $sw.Elapsed.TotalSeconds)
    if ($code -ge 8) {
        # 输出已被重定向，失败时把 robocopy 自己的报错写入日志并提示最后一行
        $detail = @((($stdout + "`r`n" + $stderr) -split "`r?`n") | Where-Object { $_.Trim() })
        foreach ($line in $detail) { Write-Log ('  robocopy: ' + $line.Trim()) }
        if ($detail.Count -gt 0) { Warn ('  robocopy: ' + $detail[-1].Trim()) }
        throw "robocopy 复制失败（退出码 $code）。完整输出见日志 $($script:LogFile)"
    }
}

function Assert-CopyMatches {
    param([string]$Src, [string]$Dst)
    $a = Get-TreeStats -Path $Src -Label '校验源'
    $b = Get-TreeStats -Path $Dst -Label '校验目标'
    Say ('  源目录：{0} 个文件 / {1}' -f $a.Count, (Format-Size $a.Bytes))
    Say ('  目标  ：{0} 个文件 / {1}' -f $b.Count, (Format-Size $b.Bytes))
    if ($a.Count -ne $b.Count) { throw "文件数量不一致（源 $($a.Count)，目标 $($b.Count)），已中止。" }
    if ([math]::Abs($a.Bytes - $b.Bytes) -ge 1) { throw "总字节数不一致（源 $($a.Bytes)，目标 $($b.Bytes)），已中止。" }
    Ok '  校验通过：文件数与总字节完全一致。'
}

# ---------------------------------------------------------------- 迁移主流程

function Invoke-Migrate {
    Step '1/6 检查源目录'
    $isRedirect = Test-IsRedirect $SourcePath
    $srcExists = Test-Path -LiteralPath $SourcePath

    if ($isRedirect -and -not $Restore) {
        $cur = Get-RedirectTarget $SourcePath
        if ([string]::IsNullOrWhiteSpace($cur) -or -not (Test-Path -LiteralPath $cur)) {
            Warn '检测到异常状态：源目录是目录联接，但它指向的目标已经不存在（悬空联接）。'
            Say ('  联接指向：{0}' -f $cur)
            Say ''
            Say '  这会让 WorkBuddy 无法创建新的 worktree，需要先修复。'
            Say '  修复方式（任选其一）：'
            Say '    1) 重新运行本脚本，加 -Repair 参数，自动删除悬空联接'
            Say '    2) 把数据从备份恢复回原位置后，删除该联接'
            Say ''
            if ($Force -or (Confirm-Action '现在就删除这个悬空联接吗？（不会影响任何真实文件）' 'n')) {
                Remove-DirJunction $SourcePath
                Ok '  已删除悬空联接，源目录已不存在。'
                Say '  请重新运行本脚本完成迁移，或用备份恢复数据。'
            }
            return
        }
        Warn "源目录已经是目录联接，当前指向：$cur"
        Say ''
        Say '这通常说明迁移已经完成过，无需重复执行。'
        Say '如果要换到别的盘，请按下面两步操作：'
        Say '  1) .\migrate-worktrees.ps1 -Restore     先搬回系统盘'
        Say '  2) .\migrate-worktrees.ps1              再迁移到新盘'
        Say ''
        Say ('  当前实际占用统计（目标盘）：')
        $curStats = Get-TreeStats -Path $cur -Label '目标盘'
        Say ('    {0} 个文件 / {1}' -f $curStats.Count, (Format-Size $curStats.Bytes))
        return
    }

    $stats = [pscustomobject]@{ Count = 0; Bytes = [long]0 }
    if ($srcExists -and -not $isRedirect) {
        Say '  统计现有文件，请稍候（大目录可能需要几十秒，期间会显示进度）...'
        $stats = Get-TreeStats -Path $SourcePath -Label '源目录'
        Ok ('  源目录：{0}' -f $SourcePath)
        Say ('  现有 {0} 个文件，共 {1}' -f $stats.Count, (Format-Size $stats.Bytes))
    } elseif (-not $srcExists) {
        Warn '  源目录不存在，将只创建目录联接（没有历史文件需要迁移）。'
    }

    $needed = [long]($stats.Bytes * 1.05) + 200MB

    Step '2/6 选择目标磁盘'
    $target = $TargetRoot
    if ([string]::IsNullOrWhiteSpace($target)) {
        $target = Select-TargetPath -SourcePath $SourcePath -NeededBytes $needed
    } else {
        Say "  已指定目标：$target"
    }
    $target = $target.Trim().Trim('"').TrimEnd('\')
    $disk = Assert-TargetOk -SourcePath $SourcePath -TargetPath $target -NeededBytes $needed

    # 迁移前长路径检查：目标路径含 >260 字符文件且 Git 长路径未开启时告警并询问
    Confirm-GitLongPaths -SourceRoot $SourcePath -TargetRoot $target -SourceStats $stats

    Step '3/6 确认迁移方案'
    Say ('  源目录    ：{0}' -f $SourcePath)
    Say ('  目标目录  ：{0}' -f $target)
    Say ('  迁移数据  ：{0} 个文件 / {1}' -f $stats.Count, (Format-Size $stats.Bytes))
    Say ('  需要空间  ：{0}（含 5% 余量）' -f (Format-Size $needed))
    Say ('  目标盘可用：{0}' -f (Format-Size $disk.FreeSpace))
    Say ''
    Say '  执行内容：复制全部文件 -> 逐项校验 -> 原目录改名备份 -> 建立目录联接 -> 询问是否删除备份'
    Say '  迁移后 WorkBuddy 仍按原路径读写，实际数据落在目标盘。'

    if ($DryRun) {
        Say ''
        Ok '这是 -DryRun 体检模式，未做任何改动。'
        Ok ('迁移完成后可释放系统盘 {0} 空间。' -f (Format-Size $stats.Bytes))
        return
    }

    Step '4/6 检查 WorkBuddy 进程'
    Assert-WbExited

    if (-not (Confirm-Action '确认开始迁移吗？' 'n')) { throw '已取消。' }

    Step '5/6 复制文件'
    $baseCount = [long]0
    $baseBytes = [long]0
    if (-not (Test-Path -LiteralPath $target)) {
        $null = New-Item -ItemType Directory -Path $target -Force
        Say "  已创建目标目录：$target"
    } else {
        $existing = Get-TreeStats -Path $target -Label '目标目录'
        if ($existing.Count -gt 0) {
            Warn ('  目标目录已存在且非空：{0} 个文件 / {1}' -f $existing.Count, (Format-Size $existing.Bytes))
            Warn '  如果把源文件合并进去，两边内容会混在一起，可能导致 worktree 状态错乱。'
            Say ''
            Say '  建议改用一个新的空目录，或选择下面其中一种处理方式：'
            Say '    a) 取消本次操作，换一个目标路径'
            Say '    b) 把已有目标目录改名保留，再继续（推荐）'
            Say '    c) 忽略风险，直接合并（不推荐）'
            $pick = if ($Force) { 'c' } else { (Read-Host '  请选择 [a/b/c]').Trim().ToLower() }
            switch ($pick) {
                'a' { throw '已取消。' }
                'b' {
                    $aside = "$target.old-$($script:Stamp)"
                    Rename-Item -LiteralPath $target -NewName (Split-Path -Leaf $aside) -ErrorAction Stop
                    Say "  已把原有内容改名为：$aside"
                    $null = New-Item -ItemType Directory -Path $target -Force
                }
                'c' {
                    Warn '  将执行合并复制。'
                    if (-not (Confirm-Action '  确定继续吗？' 'n')) { throw '已取消。' }
                    $baseCount = $existing.Count
                    $baseBytes = $existing.Bytes
                }
                default { throw '已取消。' }
            }
        }
    }

    $start = Get-Date
    Invoke-RobocopyChecked -Src $SourcePath -Dst $target -ExpectedCount $stats.Count -ExpectedBytes $stats.Bytes `
        -BaselineCount $baseCount -BaselineBytes $baseBytes
    $elapsed = (Get-Date) - $start
    Ok ('  复制完成，耗时 {0:N0} 秒。' -f $elapsed.TotalSeconds)

    Say ''
    Say '  校验中...'
    Assert-CopyMatches -Src $SourcePath -Dst $target

    Step '6/6 切换为目录联接'
    if (-not $srcExists) {
        New-DirJunction -Link $SourcePath -Target $target
        Ok "  已创建目录联接：$SourcePath -> $target"
    } else {
        $backup = "$SourcePath.old-$($script:Stamp)"
        if (Test-Path -LiteralPath $backup) { throw "备份目录已存在：$backup" }
        Rename-Item -LiteralPath $SourcePath -NewName (Split-Path -Leaf $backup) -ErrorAction Stop
        Say "  原目录已改名为：$backup"
        try {
            New-DirJunction -Link $SourcePath -Target $target
            Ok "  已创建目录联接：$SourcePath -> $target"
        } catch {
            Fail ('  创建联接失败：' + $_.Exception.Message)
            Warn '  正在回滚...'
            Rename-Item -LiteralPath $backup -NewName (Split-Path -Leaf $SourcePath) -ErrorAction SilentlyContinue
            Warn '  已把原目录改回，数据未丢失。目标盘的副本保留在：'
            Warn "  $target"
            throw
        }

        Say ''
        if (Confirm-Action "是否删除 C 盘上的旧备份目录？`n  $backup`n  （选择 n 可先保留，确认无误后自行删除）" 'y') {
            $null = Remove-RealDirectory $backup
            Ok "  已删除旧备份，释放 $(Format-Size $stats.Bytes)。"
        } else {
            Warn "  已保留旧备份：$backup"
            Warn '  它占用着系统盘空间，确认迁移无误后请手动删除。'
        }
    }

    # 抽样验证：联接下的 worktree 仍能被 git 正常识别
    if ($null -ne (Get-Command git -ErrorAction SilentlyContinue)) {
        $sample = Get-ChildItem -LiteralPath $SourcePath -Directory -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Directory -ErrorAction SilentlyContinue } |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName '.git') } |
            Select-Object -First 1
        if ($sample) {
            Say ''
            Say ("  抽样验证：$($sample.Name)")
            Push-Location $sample.FullName
            try {
                $null = & git status --porcelain 2>&1
                if ($LASTEXITCODE -eq 0) { Ok '  git 在该 worktree 中工作正常。' }
                else { Warn '  git 读取该 worktree 失败，请检查。' }
            } catch { Warn ('  git 调用异常：' + $_.Exception.Message) }
            finally { Pop-Location }
        }
    }

    Step '完成'
    $cdrv = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$((Split-Path -Qualifier $SourcePath).TrimEnd('\'))'"
    Ok ('  {0} 现在可用空间：{1}' -f (Split-Path -Qualifier $SourcePath), (Format-Size $cdrv.FreeSpace))
    Say "  日志：$($script:LogFile)"
    Say ''
    Say '现在可以重新启动 WorkBuddy 了。'
    Say '以后要换盘：先 -Restore 还原，再重新运行本脚本。'
}

# ---------------------------------------------------------------- 还原流程

function Invoke-Restore {
    Step '1/5 检查当前状态'
    if (-not (Test-IsRedirect $SourcePath)) {
        if (-not (Test-Path -LiteralPath $SourcePath)) { throw '源目录不存在，无需还原。' }
        Ok '  源目录是普通目录，未做过迁移，无需还原。'
        return
    }
    $cur = Get-RedirectTarget $SourcePath
    Ok ('  源目录是目录联接，当前指向：{0}' -f $cur)

    if ([string]::IsNullOrWhiteSpace($cur) -or -not (Test-Path -LiteralPath $cur)) {
        Warn '  但该联接指向的目标已经不存在（悬空联接），没有数据可以搬回。'
        Say '  如果数据在别处还有备份，请手动复制回源位置；否则只能删除联接重建。'
        Say ''
        if ($Force -or (Confirm-Action '  删除这个悬空联接吗？（不会影响任何真实文件）' 'n')) {
            Remove-DirJunction $SourcePath
            Ok '  已删除悬空联接。源目录已不存在，WorkBuddy 下次启动会自动重建。'
        }
        return
    }

    Step '2/5 统计'
    Say '  统计待搬回的文件，请稍候（期间会显示进度）...'
    $stats = Get-TreeStats -Path $cur -Label '待搬回'
    Say ('  待搬回 {0} 个文件，共 {1}' -f $stats.Count, (Format-Size $stats.Bytes))
    $needDisk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$((Split-Path -Qualifier $SourcePath).TrimEnd('\'))'"
    $need = [long]($stats.Bytes * 1.05) + 200MB
    if ($needDisk.FreeSpace -lt $need) {
        throw ('{0} 盘空间不足：需要 {1}，可用 {2}。' -f $needDisk.DeviceID, (Format-Size $need), (Format-Size $needDisk.FreeSpace))
    }
    Ok ('  空间充足（需要 {0}，可用 {1}）' -f (Format-Size $need), (Format-Size $needDisk.FreeSpace))

    Step '3/5 确认'
    Say ('  数据将从：{0}' -f $cur)
    Say ('  搬回至  ：{0}' -f $SourcePath)
    if ($DryRun) { Say ''; Ok '这是 -DryRun 体检模式，未做任何改动。'; return }
    if (-not (Confirm-Action '确认还原吗？' 'n')) { throw '已取消。' }

    Step '4/5 检查 WorkBuddy 进程'
    Assert-WbExited

    Step '5/5 搬运并恢复'
    $stage = "$SourcePath.restore-$($script:Stamp)"
    Say "  暂存到：$stage"
    $null = New-Item -ItemType Directory -Path $stage -Force
    Invoke-RobocopyChecked -Src $cur -Dst $stage -ExpectedCount $stats.Count -ExpectedBytes $stats.Bytes
    Say '  校验中...'
    Assert-CopyMatches -Src $cur -Dst $stage

    Remove-DirJunction $SourcePath
    Say '  已删除目录联接'
    Rename-Item -LiteralPath $stage -NewName (Split-Path -Leaf $SourcePath) -ErrorAction Stop
    Ok "  已恢复为普通目录：$SourcePath"

    Say ''
    if (Confirm-Action "是否删除目标盘上的原数据？`n  $cur" 'n') {
        $null = Remove-RealDirectory $cur
        Ok '  已删除目标盘原数据。'
    } else {
        Warn "  已保留：$cur"
    }

    Say ''
    Ok '还原完成，可以重新启动 WorkBuddy。'
    Say "  日志：$($script:LogFile)"
}

# ---------------------------------------------------------------- 修复流程

function Invoke-Repair {
    Step '1/3 检查联接状态'
    $exists = Test-Path -LiteralPath $SourcePath
    if (-not $exists) {
        Ok '  源目录不存在（未做过迁移，或联接已被删除），无需修复。'
        Say '  可直接运行本脚本进行迁移。'
        return
    }
    if (-not (Test-IsRedirect $SourcePath)) {
        Ok '  源目录是普通目录，状态正常，无需修复。'
        return
    }

    $cur = Get-RedirectTarget $SourcePath
    $targetOk = (-not [string]::IsNullOrWhiteSpace($cur)) -and (Test-Path -LiteralPath $cur)
    if ($targetOk) {
        Ok ('  联接状态正常，指向：{0}' -f $cur)
        $s = Get-TreeStats -Path $cur -Label '联接目标'
        Say ('  其中 {0} 个文件 / {1}' -f $s.Count, (Format-Size $s.Bytes))
        Say '  无需修复。如需换盘，请用 -Restore 还原后再迁移。'
        return
    }

    Warn ('  悬空联接：指向的目标不存在（{0}）' -f $cur)
    Say ''
    Say '  说明：这种状态下 WorkBuddy 新建 worktree 会失败。'
    Say '  修复 = 只删除联接本身，不会删除任何真实文件。'
    if ($DryRun) { Say ''; Ok '这是 -DryRun 模式，未做改动。'; return }
    if (-not ($Force -or (Confirm-Action '  确认删除这个悬空联接吗？' 'n'))) { throw '已取消。' }

    Step '2/3 检查进程'
    Assert-WbExited

    Step '3/3 删除悬空联接'
    Remove-DirJunction $SourcePath
    Ok '  已删除悬空联接。'
    Say ''
    Say '  接下来：'
    Say '    - 若想继续迁移，直接重新运行本脚本（不带 -Repair）'
    Say '    - 若想恢复数据，把备份复制到目标路径后再建联接'
    Say "  日志：$($script:LogFile)"
}

# ---------------------------------------------------------------- 入口

try {
    Say '============================================================'
    Say '  WorkBuddy Worktrees 目录迁移工具'
    Say '============================================================'
    Say "  源目录：$SourcePath"
    Write-Log "启动：SourcePath=$SourcePath TargetRoot=$TargetRoot Restore=$Restore DryRun=$DryRun"

    if ($Repair) { Invoke-Repair } elseif ($Restore) { Invoke-Restore } else { Invoke-Migrate }
    exit 0
} catch {
    Fail ''
    Fail ('执行失败：' + $_.Exception.Message)
    Say "日志：$($script:LogFile)"
    exit 1
}
