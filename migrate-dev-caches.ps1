#requires -Version 5.1
<#
把 Rust / Go 全局缓存目录迁移到其他磁盘，并在原路径建立 Junction。

在用户目录根部创建 Junction 可能被安全软件拦截；本脚本需要以管理员权限运行，
并由用户负责放行安全软件。脚本在移动任何数据前会先做一次根部 Junction 测试。

当前若处于“环境变量重定位”状态，脚本会先建好全部 Junction 并验证，
再移除 CARGO_HOME / RUSTUP_HOME / PATH / go env GOPATH,GOCACHE 的重定向。
任何 Junction 创建失败时不会清理环境变量，工具链仍可用。

迁移项：
  <Profile>\.cargo          -> <TargetRoot>\rust\cargo
  <Profile>\.rustup         -> <TargetRoot>\rust\rustup
  <Profile>\go              -> <TargetRoot>\go\gopath
  <Profile>\AppData\Local\go-build -> <TargetRoot>\go\build-cache

不迁移 GOROOT（C:\Go\go）。
默认只预演；实际执行需要 -Execute，-Force 跳过确认。
#>
[CmdletBinding()]
param(
    [string]$TargetRoot = 'G:\DevData',
    [string]$UserProfile = $env:USERPROFILE,
    [switch]$Execute,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$script:LogPath = Join-Path $env:TEMP ('migrate-dev-caches-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
$LocalAppData = Join-Path $UserProfile 'AppData\Local'

function Write-Line {
    param([string]$Text)
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Text
    Write-Host $line
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
}
function Say  { param([string]$Text) Write-Line $Text }
function Ok   { param([string]$Text) Write-Line ('OK   ' + $Text) }
function Warn { param([string]$Text) Write-Line ('WARN ' + $Text) }
function Fail { param([string]$Text) Write-Line ('FAIL ' + $Text); throw $Text }

function Get-LongPath {
    param([string]$Path)
    if ($Path.StartsWith('\\?\')) { return $Path }
    return '\\?\' + $Path
}

function Get-DirStats {
    param([string]$Path)
    $root = Get-LongPath $Path
    $files = 0
    [long]$bytes = 0
    foreach ($f in [System.IO.Directory]::EnumerateFiles($root, '*', [System.IO.SearchOption]::AllDirectories)) {
        $files++
        try { $bytes += [System.IO.FileInfo]::new($f).Length } catch { }
    }
    [pscustomobject]@{ Files = $files; Bytes = $bytes }
}

function Test-IsReparsePoint {
    param([string]$Path)
    $attr = [System.IO.File]::GetAttributes((Get-LongPath $Path))
    return (($attr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Get-FreeBytes {
    param([string]$Path)
    $root = [System.IO.Path]::GetPathRoot($Path)
    return ([System.IO.DriveInfo]::new($root)).AvailableFreeSpace
}

function Remove-LongDirectory {
    param([string]$Path)
    $lp = Get-LongPath $Path
    & cmd.exe /c ('rd /s /q "{0}"' -f $lp) | Out-Null
    if ([System.IO.Directory]::Exists($lp)) {
        Say ('删除未完成，清理只读属性后重试: ' + $Path)
        try {
            foreach ($f in [System.IO.Directory]::EnumerateFiles($lp, '*', [System.IO.SearchOption]::AllDirectories)) {
                try { [System.IO.File]::SetAttributes($f, [System.IO.FileAttributes]::Normal) } catch { }
            }
        } catch { }
        & cmd.exe /c ('rd /s /q "{0}"' -f $lp) | Out-Null
    }
    if ([System.IO.Directory]::Exists($lp)) { Fail ('无法删除源目录: ' + $Path) }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = [Security.Principal.WindowsPrincipal]::new($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-JunctionAllowed {
    $test = Join-Path $UserProfile ('__jtest_' + [guid]::NewGuid().ToString('N'))
    try {
        New-Junction $test $env:TEMP
        [System.IO.Directory]::Delete($test, $false)
        Ok '用户目录根部 Junction 创建测试通过'
    } catch {
        if (Test-Path -LiteralPath $test) {
            try { [System.IO.Directory]::Delete($test, $false) } catch { }
        }
        Fail ('无法在用户目录根部创建 Junction（需要管理员权限/安全软件放行）: ' + $_.Exception.Message)
    }
}

function New-Junction {
    param([string]$Source, [string]$Target)
    if (Test-Path -LiteralPath $Source) { Fail ('源路径已存在: ' + $Source) }
    $parent = Split-Path -Parent $Source
    if (-not [System.IO.Directory]::Exists($parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }

    try {
        $null = New-Item -ItemType Junction -Path $Source -Target $Target -ErrorAction Stop
    } catch {
        $msg = $_.Exception.Message
        if (Test-Path -LiteralPath $Source) {
            $it = Get-Item -LiteralPath $Source -Force
            if ($it.LinkType -eq 'Junction' -and (@($it.Target) -contains $Target)) {
                Ok ('Junction: ' + $Source + ' -> ' + $Target)
                return
            }
        }
        Warn ('New-Item Junction 失败，尝试 mklink /J: ' + $msg)
        $out = & cmd.exe /c ('mklink /J "{0}" "{1}"' -f $Source, $Target) 2>&1
        $out | ForEach-Object { Write-Line ('  ' + [string]$_) }
        if ($LASTEXITCODE -ne 0) { Fail ('无法创建 Junction: ' + $Source) }
    }

    $it = Get-Item -LiteralPath $Source -Force
    if ($it.LinkType -ne 'Junction') { Fail ('创建结果不是 Junction: ' + $Source) }
    if (-not (@($it.Target) -contains $Target)) { Fail ('Junction 目标不匹配: ' + $Source) }
    if (-not [System.IO.Directory]::Exists((Get-LongPath $Source))) { Fail ('Junction 不可访问: ' + $Source) }
    Ok ('Junction: ' + $Source + ' -> ' + $Target)
}

function Get-UserEnv {
    param([string]$Name)
    return [Environment]::GetEnvironmentVariable($Name, 'User')
}

function Get-UserPathEntries {
    $p = Get-UserEnv 'Path'
    if (-not $p) { return @() }
    return @($p -split ';' | Where-Object { $_ -ne '' })
}

function Remove-UserEnv {
    param([string]$Name)
    if (Get-UserEnv $Name) {
        [Environment]::SetEnvironmentVariable($Name, $null, 'User')
        Ok ('移除用户环境变量 ' + $Name)
    }
}

function Restore-UserPath {
    param([string]$OldEntry, [string]$NewEntry)
    $parts = Get-UserPathEntries
    $parts = @($parts | ForEach-Object { if ($_ -ieq $NewEntry) { $OldEntry } else { $_ } })
    if (-not ($parts -contains $OldEntry)) { $parts = @($OldEntry) + $parts }
    $newPath = ($parts | Select-Object -Unique) -join ';'
    $cur = Get-UserEnv 'Path'
    if ($newPath -ne $cur) {
        [Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
        Ok ('用户 PATH 恢复: ' + $NewEntry + ' -> ' + $OldEntry)
    }
}

function Get-GoEnvValue {
    param([string]$Name)
    $out = & go env $Name 2>$null
    if ($LASTEXITCODE -ne 0) { Fail ('go env ' + $Name + ' 失败') }
    return (($out | Out-String).Trim())
}

function Clear-GoEnvValue {
    param([string]$Name)
    $out = & go env -u $Name 2>&1
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Line ('  ' + [string]$_) }
    if ($code -ne 0) { Fail ('go env -u ' + $Name + ' 失败') }
    Ok ('清除 go env ' + $Name)
}

function Test-TargetValid {
    param($Item)
    if (-not [System.IO.Directory]::Exists($Item.Target)) { return $false }
    switch ($Item.Key) {
        'cargo' { return (Test-Path -LiteralPath (Join-Path $Item.Target 'bin\cargo.exe')) }
        'rustup' { return (Test-Path -LiteralPath (Join-Path $Item.Target 'settings.toml')) }
        'gopath' { return (Test-Path -LiteralPath (Join-Path $Item.Target 'pkg')) }
        'gocache' { return ((Get-ChildItem -LiteralPath $Item.Target -Force -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0) }
    }
    return $false
}

$items = @(
    [pscustomobject]@{ Key = 'cargo';  Name = 'Cargo';          Source = (Join-Path $UserProfile '.cargo');  Target = (Join-Path $TargetRoot 'rust\cargo');  PathOld = (Join-Path $UserProfile '.cargo\bin'); PathNew = (Join-Path $TargetRoot 'rust\cargo\bin'); EnvName = 'CARGO_HOME';  GoName = $null;    Bytes = 0L; SourceExists = $false; SourceIsJunction = $false; JunctionOk = $false; TargetExists = $false; TargetValid = $false; NeedsMove = $false; NeedsJunction = $false },
    [pscustomobject]@{ Key = 'rustup'; Name = 'Rustup';         Source = (Join-Path $UserProfile '.rustup'); Target = (Join-Path $TargetRoot 'rust\rustup'); PathOld = $null; PathNew = $null; EnvName = 'RUSTUP_HOME'; GoName = $null;    Bytes = 0L; SourceExists = $false; SourceIsJunction = $false; JunctionOk = $false; TargetExists = $false; TargetValid = $false; NeedsMove = $false; NeedsJunction = $false },
    [pscustomobject]@{ Key = 'gopath'; Name = 'Go GOPATH';      Source = (Join-Path $UserProfile 'go');      Target = (Join-Path $TargetRoot 'go\gopath');   PathOld = $null; PathNew = $null; EnvName = $null;         GoName = 'GOPATH';  Bytes = 0L; SourceExists = $false; SourceIsJunction = $false; JunctionOk = $false; TargetExists = $false; TargetValid = $false; NeedsMove = $false; NeedsJunction = $false },
    [pscustomobject]@{ Key = 'gocache'; Name = 'Go build cache'; Source = (Join-Path $LocalAppData 'go-build'); Target = (Join-Path $TargetRoot 'go\build-cache'); PathOld = $null; PathNew = $null; EnvName = $null;         GoName = 'GOCACHE'; Bytes = 0L; SourceExists = $false; SourceIsJunction = $false; JunctionOk = $false; TargetExists = $false; TargetValid = $false; NeedsMove = $false; NeedsJunction = $false }
)

try {
    Say '=== 预检查 ==='
    if (-not [System.IO.Directory]::Exists($UserProfile)) { Fail ('用户目录不存在: ' + $UserProfile) }
    if ($env:USERPROFILE -ne $UserProfile) {
        Fail ('请以 ' + $UserProfile + ' 对应账户提升权限；当前 USERPROFILE=' + $env:USERPROFILE)
    }
    $sourceRoot = [System.IO.Path]::GetPathRoot($UserProfile)
    $targetDrive = [System.IO.Path]::GetPathRoot($TargetRoot)
    if ($sourceRoot -eq $targetDrive) { Fail '目标盘不能与源盘相同' }

    $procNames = @('cargo','rustc','rustup','rust-analyzer','rls','clippy-driver','go','gopls','compile','link','dlv','staticcheck','gofmt','sccache')
    $running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $procNames -contains $_.ProcessName.ToLowerInvariant() })
    if ($running.Count -gt 0) {
        $desc = ($running | ForEach-Object { $_.ProcessName + '#' + $_.Id }) -join ', '
        Fail ('检测到 Rust/Go 进程，请先关闭: ' + $desc)
    }
    Ok '未检测到 cargo/rustc/go/gopls/rust-analyzer 进程'

    $goEnv = @{
        GOPATH = (Get-GoEnvValue 'GOPATH')
        GOCACHE = (Get-GoEnvValue 'GOCACHE')
        GOMODCACHE = (Get-GoEnvValue 'GOMODCACHE')
        GOROOT = (Get-GoEnvValue 'GOROOT')
    }

    $cargoHome = Get-UserEnv 'CARGO_HOME'
    if ($cargoHome -and $cargoHome -ne (Join-Path $TargetRoot 'rust\cargo')) { Fail ('CARGO_HOME 已指向其他位置: ' + $cargoHome) }
    $rustupHome = Get-UserEnv 'RUSTUP_HOME'
    if ($rustupHome -and $rustupHome -ne (Join-Path $TargetRoot 'rust\rustup')) { Fail ('RUSTUP_HOME 已指向其他位置: ' + $rustupHome) }
    if ($goEnv.GOPATH -ne (Join-Path $UserProfile 'go') -and $goEnv.GOPATH -ne (Join-Path $TargetRoot 'go\gopath')) { Fail ('GOPATH 已指向其他位置: ' + $goEnv.GOPATH) }
    if ($goEnv.GOCACHE -ne (Join-Path $LocalAppData 'go-build') -and $goEnv.GOCACHE -ne (Join-Path $TargetRoot 'go\build-cache')) { Fail ('GOCACHE 已指向其他位置: ' + $goEnv.GOCACHE) }

    foreach ($item in $items) {
        $item.SourceExists = [System.IO.Directory]::Exists($item.Source)
        $item.TargetExists = [System.IO.Directory]::Exists($item.Target)
        if ($item.SourceExists -and (Test-IsReparsePoint $item.Source)) {
            $item.SourceIsJunction = $true
            $it = Get-Item -LiteralPath $item.Source -Force
            if (@($it.Target) -contains $item.Target) {
                $item.JunctionOk = $true
            } else {
                Fail ('源目录是其他 Junction: ' + $item.Source + ' -> ' + (@($it.Target) -join ','))
            }
        }
        $item.TargetValid = Test-TargetValid $item

        if (-not $item.JunctionOk) {
            if (-not $item.SourceExists -and -not $item.TargetExists) { Fail ('源目录和目标目录都不存在: ' + $item.Source) }
            if ($item.SourceExists -and $item.TargetExists) {
                $dstStats = Get-DirStats $item.Target
                if ($dstStats.Files -gt 0) { Fail ('源目录和目标目录同时存在且目标非空: ' + $item.Target) }
            }
            if (-not $item.SourceExists -and $item.TargetExists -and -not $item.TargetValid) { Fail ('目标目录存在但内容不完整: ' + $item.Target) }
            if ($item.SourceExists -and -not $item.TargetExists) {
                $stats = Get-DirStats $item.Source
                $item.Bytes = $stats.Bytes
                $item.NeedsMove = $true
                Ok ($item.Name + ' 待迁移: ' + $stats.Files.ToString('N0') + ' 文件, ' + [math]::Round($stats.Bytes / 1GB, 2) + ' GB')
            } elseif (-not $item.SourceExists -and $item.TargetExists) {
                $item.NeedsJunction = $true
                Ok ($item.Name + ' 数据已在目标，待建 Junction')
            }
        } else {
            Ok ($item.Name + ' 已是有效 Junction')
        }
    }

    $moveItems = @($items | Where-Object { $_.NeedsMove })
    $totalBytes = 0L
    foreach ($i in $moveItems) { $totalBytes += $i.Bytes }
    if ($moveItems.Count -gt 0) {
        $freeBytes = Get-FreeBytes $TargetRoot
        Say ('目标: ' + $TargetRoot)
        Say ('需要: ' + [math]::Round($totalBytes / 1GB, 2) + ' GB；目标可用: ' + [math]::Round($freeBytes / 1GB, 2) + ' GB')
        if ($freeBytes -lt ($totalBytes * 1.02 + 1GB)) { Fail '目标盘空间不足（预留 2% + 1 GB）' }
    }

    $needJunction = @($items | Where-Object { -not $_.JunctionOk }).Count -gt 0
    $isAdmin = Test-Admin
    if ($Execute -and -not $isAdmin) {
        Fail '创建用户目录根部 Junction 需要管理员权限。请以管理员身份运行本脚本。'
    }
    if (-not $isAdmin) { Warn '当前不是管理员；-Execute 需要提升权限。' }

    if (-not $Execute) {
        Say ''
        Say '=== 预演模式，未修改任何文件 ==='
        foreach ($item in $items) {
            if ($item.JunctionOk) { $action = '跳过（Junction 已就绪）' }
            elseif ($item.NeedsMove) { $action = '迁移数据 + 创建 Junction' }
            else { $action = '创建 Junction' }
            Say ('  ' + $item.Name + ': ' + $action)
        }
        Say ('  环境变量清理: CARGO_HOME/RUSTUP_HOME/PATH/GOPATH/GOCACHE（全部 Junction 验证后）')
        Say '以管理员身份执行: .\migrate-dev-caches.ps1 -Execute -Force'
        Say ('日志: ' + $script:LogPath)
        exit 0
    }

    if (-not $Force) {
        $answer = Read-Host '确认创建 Junction 并清理环境变量重定向? 输入 YES'
        if ($answer -ne 'YES') { Say '已取消'; exit 1 }
    }

    if ($needJunction) { Test-JunctionAllowed }

    if (-not [System.IO.Directory]::Exists($TargetRoot)) {
        $null = New-Item -ItemType Directory -Path $TargetRoot -Force
    }

    foreach ($item in $items) {
        Say ''
        Say ('=== ' + $item.Name + ' ===')

        if ($item.JunctionOk) {
            Ok ('已有有效 Junction，跳过: ' + $item.Source)
            continue
        }

        if ($item.SourceExists) {
            if ($item.TargetExists) {
                $dstStats = Get-DirStats $item.Target
                if ($dstStats.Files -ne 0) { Fail ('目标目录非空: ' + $item.Target) }
                Remove-Item -LiteralPath $item.Target -Recurse -Force
            }
            $parent = Split-Path -Parent $item.Target
            if (-not [System.IO.Directory]::Exists($parent)) {
                $null = New-Item -ItemType Directory -Path $parent -Force
            }

            Say ('复制: ' + $item.Source + ' -> ' + $item.Target)
            & robocopy $item.Source $item.Target /E /COPY:DAT /DCOPY:DAT /R:1 /W:2 /MT:8 /NP /NFL /NDL /XJ
            $code = $LASTEXITCODE
            Say ('robocopy 退出码: ' + $code)
            if ($code -ge 8) { Fail ('robocopy 失败，源目录保留: ' + $item.Source) }

            $srcStats = Get-DirStats $item.Source
            $dstStats = Get-DirStats $item.Target
            Say ('源:   ' + $srcStats.Files.ToString('N0') + ' 文件, ' + $srcStats.Bytes.ToString('N0') + ' 字节')
            Say ('目标: ' + $dstStats.Files.ToString('N0') + ' 文件, ' + $dstStats.Bytes.ToString('N0') + ' 字节')
            if ($srcStats.Files -ne $dstStats.Files -or $srcStats.Bytes -ne $dstStats.Bytes) {
                Fail ('复制校验失败，源目录保留；目标目录: ' + $item.Target)
            }
            Ok '复制校验通过'

            Say '删除源目录...'
            Remove-LongDirectory $item.Source
            $item.SourceExists = $false
        }

        New-Junction $item.Source $item.Target
        $item.JunctionOk = $true
    }

    Say ''
    Say '=== 校验全部 Junction ==='
    foreach ($item in $items) {
        if (-not (Test-Path -LiteralPath $item.Source)) { Fail ('Junction 不存在: ' + $item.Source) }
        $it = Get-Item -LiteralPath $item.Source -Force
        if ($it.LinkType -ne 'Junction') { Fail ('不是 Junction: ' + $item.Source) }
        if (-not (@($it.Target) -contains $item.Target)) { Fail ('Junction 目标不匹配: ' + $item.Source) }
        if (-not (Test-TargetValid $item)) { Fail ('目标内容校验失败: ' + $item.Target) }
        Ok ($item.Source + ' -> ' + $item.Target)
    }

    Say ''
    Say '=== 清理环境变量重定向 ==='
    Remove-UserEnv 'CARGO_HOME'
    Remove-UserEnv 'RUSTUP_HOME'
    Restore-UserPath (Join-Path $UserProfile '.cargo\bin') (Join-Path $TargetRoot 'rust\cargo\bin')
    Clear-GoEnvValue 'GOPATH'
    Clear-GoEnvValue 'GOCACHE'

    $gopath = Get-GoEnvValue 'GOPATH'
    $gocache = Get-GoEnvValue 'GOCACHE'
    $gomod = Get-GoEnvValue 'GOMODCACHE'
    $allowedGopath = @((Join-Path $UserProfile 'go'), (Join-Path $TargetRoot 'go\gopath'))
    $allowedGocache = @((Join-Path $LocalAppData 'go-build'), (Join-Path $TargetRoot 'go\build-cache'))
    $allowedGomod = @((Join-Path $UserProfile 'go\pkg\mod'), (Join-Path $TargetRoot 'go\gopath\pkg\mod'))
    if (-not ($allowedGopath -contains $gopath)) { Fail ('GOPATH 异常: ' + $gopath) }
    if (-not ($allowedGocache -contains $gocache)) { Fail ('GOCACHE 异常: ' + $gocache) }
    if (-not ($allowedGomod -contains $gomod)) { Fail ('GOMODCACHE 异常: ' + $gomod) }

    Say ''
    Say '=== 清理后验证 ==='
    Remove-Item Env:CARGO_HOME -ErrorAction SilentlyContinue
    Remove-Item Env:RUSTUP_HOME -ErrorAction SilentlyContinue
    $oldBin = Join-Path $UserProfile '.cargo\bin'
    $newBin = Join-Path $TargetRoot 'rust\cargo\bin'
    $env:PATH = $oldBin + ';' + (($env:PATH -split ';' | Where-Object { $_ -ine $newBin }) -join ';')

    $checks = @(
        @{ Name = 'cargo --version'; Action = { & cargo --version } },
        @{ Name = 'rustc --version'; Action = { & rustc --version } },
        @{ Name = 'rustup show home'; Action = { & rustup show home } },
        @{ Name = 'rustup show active-toolchain'; Action = { & rustup show active-toolchain } },
        @{ Name = 'go version'; Action = { & go version } },
        @{ Name = 'go env GOPATH GOCACHE GOMODCACHE GOROOT'; Action = { & go env GOPATH GOCACHE GOMODCACHE GOROOT } }
    )
    foreach ($c in $checks) {
        $out = & $c.Action 2>&1
        $out | ForEach-Object { Write-Line ('  ' + [string]$_) }
        if ($LASTEXITCODE -ne 0) { Warn ($c.Name + ' 退出码 ' + $LASTEXITCODE) } else { Ok $c.Name }
    }

    $rustupHome = (& rustup show home).Trim()
    $allowedRustupHome = @((Join-Path $UserProfile '.rustup'), (Join-Path $TargetRoot 'rust\rustup'))
    if (-not ($allowedRustupHome -contains $rustupHome)) { Fail ('rustup home 异常: ' + $rustupHome) }
    $cargoCmd = (Get-Command cargo -ErrorAction SilentlyContinue).Source
    $allowedCargo = @((Join-Path $UserProfile '.cargo\bin\cargo.exe'), (Join-Path $TargetRoot 'rust\cargo\bin\cargo.exe'))
    if (-not ($allowedCargo -contains $cargoCmd)) { Fail ('cargo 路径异常: ' + $cargoCmd) }

    $cFree = ([System.IO.DriveInfo]::new('C:\')).AvailableFreeSpace
    $tFree = ([System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($TargetRoot))).AvailableFreeSpace
    Say ('C: 可用: ' + [math]::Round($cFree / 1GB, 2) + ' GB')
    Say ('目标盘可用: ' + [math]::Round($tFree / 1GB, 2) + ' GB')
    Say ('日志: ' + $script:LogPath)
    Say 'Junction 迁移完成'
    exit 0
} catch {
    Write-Line ('ERROR: ' + $_.Exception.Message)
    Say ('日志: ' + $script:LogPath)
    exit 1
}
