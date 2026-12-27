[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('PreUninstall', 'Uninstall')]
    [string]$Phase,

    [Parameter(Mandatory = $true)]
    [string]$Dir,

    [switch]$Global
)

function Resolve-NormalizedPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (Test-Path -LiteralPath $full) {
        $item = Get-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $item.Target) {
            $target = @($item.Target)[0]
            if ($target) {
                if ($target.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
                    $target = '\\' + $target.Substring(8)
                }
                elseif ($target.StartsWith('\\?\') -or $target.StartsWith('\??\')) {
                    $target = $target.Substring(4)
                }
                if (-not [IO.Path]::IsPathRooted($target)) {
                    $target = Join-Path (Split-Path -Parent $full) $target
                }
                return [IO.Path]::GetFullPath($target).TrimEnd('\')
            }
        }
    }
    return $full
}

function Wait-ProcessById {
    param(
        [int[]]$ProcessIds,
        [int]$TimeoutSeconds = 10
    )
    $ids = @($ProcessIds | Where-Object { $_ -gt 0 } | Select-Object -Unique)
    if ($ids.Count -eq 0) { return @() }
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $alive = @(Get-Process -Id $ids -ErrorAction SilentlyContinue)
        if ($alive.Count -eq 0 -or (Get-Date) -ge $deadline) {
            return $alive
        }
        Start-Sleep -Milliseconds 200
    }
}

$installedRoot = Resolve-NormalizedPath $Dir
$appDir = Split-Path -Parent $installedRoot
$currentPath = Join-Path $appDir 'current'
$currentIsThisVersion = (Test-Path -LiteralPath $currentPath) -and ((Resolve-NormalizedPath $currentPath) -ieq $installedRoot)

$activeRoots = @($installedRoot)
if ($currentIsThisVersion) {
    $activeRoots += [IO.Path]::GetFullPath($currentPath).TrimEnd('\')
}

function Test-OwnedPath {
    param([string]$ExePath)
    if ([string]::IsNullOrWhiteSpace($ExePath)) { return $false }
    $fullExe = [IO.Path]::GetFullPath($ExePath)
    return @($activeRoots | Where-Object {
            $fullExe.StartsWith("$($_)\", [StringComparison]::OrdinalIgnoreCase)
        }).Count -gt 0
}

$weaselKeys = @(
    'HKLM:\SOFTWARE\Rime\Weasel',
    'HKLM:\SOFTWARE\WOW6432Node\Rime\Weasel'
)
$registeredRoots = @(
    $weaselKeys |
    Where-Object { Test-Path -LiteralPath $_ } |
    ForEach-Object { (Get-ItemProperty -LiteralPath $_ -Name 'WeaselRoot' -ErrorAction SilentlyContinue).WeaselRoot }
)
$ownsRegistration = @(
    $registeredRoots | Where-Object { $_ -and ((Resolve-NormalizedPath $_) -ieq $installedRoot) }
).Count -gt 0

switch ($Phase) {
    'PreUninstall' {
        # 1. 先退出 WeaselDeployer / WeaselSetup 及其子进程 (包内 7z / curl)
        $auxProcs = @(
            Get-Process -Name 'WeaselDeployer', 'WeaselSetup', '7z', 'curl' -ErrorAction SilentlyContinue |
            Where-Object {
                (Test-OwnedPath $_.Path) -or
                (-not $_.Path -and $ownsRegistration -and ($_.ProcessName -in @('WeaselDeployer', 'WeaselSetup')))
            }
        )
        foreach ($proc in $auxProcs) {
            if (($proc.ProcessName -in @('WeaselDeployer', 'WeaselSetup')) -and ($proc.MainWindowHandle -ne [IntPtr]::Zero)) {
                $proc.CloseMainWindow() | Out-Null
            }
        }
        $remainingAux = Wait-ProcessById -ProcessIds @($auxProcs | ForEach-Object { $_.Id }) -TimeoutSeconds 10
        if ($remainingAux.Count -gt 0) {
            $desc = ($remainingAux | ForEach-Object { "$($_.ProcessName).exe (PID $($_.Id))" }) -join ', '
            error "The following Weasel processes did not stop ($desc); refusing to continue uninstallation."
            exit 1
        }

        # 2. 检查是否有尚未退出的 rime-install.bat 控制台 (cmd.exe / bash.exe)
        $shimDir = [IO.Path]::GetFullPath((shimdir ([bool]$Global))).TrimEnd('\')
        $installMarkers = @($activeRoots | ForEach-Object { Join-Path $_ 'rime-install' })
        if ($currentIsThisVersion) {
            $installMarkers += Join-Path $shimDir 'rime-install'
        }
        $installShellIds = @(
            try {
                Get-CimInstance -ClassName Win32_Process -Filter "Name = 'cmd.exe' OR Name = 'bash.exe'" -ErrorAction Stop |
                Where-Object {
                    $cmdLine = $_.CommandLine
                    $cmdLine -and (@($installMarkers | Where-Object {
                                $cmdLine.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0
                            }).Count -gt 0)
                } |
                ForEach-Object { [int]$_.ProcessId }
            }
            catch {
                @()
            }
        )
        if ($installShellIds.Count -gt 0) {
            $remainingShells = Wait-ProcessById -ProcessIds $installShellIds -TimeoutSeconds 5
            if ($remainingShells.Count -gt 0) {
                $desc = ($remainingShells | ForEach-Object { "$($_.ProcessName).exe (PID $($_.Id))" }) -join ', '
                error "rime-install is still running ($desc); close it and retry uninstallation."
                exit 1
            }
        }

        # 3. 再停止 WeaselServer.exe (仅当存在归属本包的实例时才调用 /q)
        $allServers = @(Get-Process -Name 'WeaselServer' -ErrorAction SilentlyContinue)
        $ownedServers = @($allServers | Where-Object { (Test-OwnedPath $_.Path) -or ($ownsRegistration -and -not $_.Path) })
        $externalServers = @($allServers | Where-Object { $_.Path -and (-not (Test-OwnedPath $_.Path)) })
        $server = Join-Path $installedRoot 'WeaselServer.exe'
        if ($ownedServers.Count -gt 0) {
            if ((Test-Path -LiteralPath $server) -and ($ownsRegistration -or ($externalServers.Count -eq 0))) {
                & $server '/q'
                if ($LASTEXITCODE -ne 0) {
                    error "Unable to stop WeaselServer.exe (exit code $LASTEXITCODE)."
                    exit 1
                }
            }
            $remainingServers = Wait-ProcessById -ProcessIds @($ownedServers | ForEach-Object { $_.Id }) -TimeoutSeconds 10
            if ($remainingServers.Count -gt 0) {
                error 'WeaselServer.exe did not stop; refusing to continue uninstallation.'
                exit 1
            }
        }

        # 4. 等待或清理 Scoop shim 包装进程 (weasel-setup / weasel-deployer / weasel-server)
        $shimNames = @('weasel-setup', 'weasel-deployer', 'weasel-server')
        $activeShims = @(
            Get-Process -Name $shimNames -ErrorAction SilentlyContinue | Where-Object {
                $pPath = $_.Path
                if (-not $pPath) {
                    $false
                }
                elseif ([IO.Path]::GetFullPath($pPath) -ine (Join-Path $shimDir "$($_.ProcessName).exe")) {
                    $false
                }
                elseif ($currentIsThisVersion) {
                    $true
                }
                else {
                    $shimMeta = Join-Path $shimDir "$($_.ProcessName).shim"
                    $matched = $false
                    if (Test-Path -LiteralPath $shimMeta) {
                        $targetLine = Get-Content -LiteralPath $shimMeta -ErrorAction SilentlyContinue |
                        Where-Object { $_ -match '^\s*path\s*=' } |
                        Select-Object -First 1
                        if ($targetLine -match '=\s*"?([^"]+)"?') {
                            $matched = Test-OwnedPath $Matches[1].Trim()
                        }
                    }
                    $matched
                }
            }
        )
        if ($activeShims.Count -gt 0) {
            $remainingShims = Wait-ProcessById -ProcessIds @($activeShims | ForEach-Object { $_.Id }) -TimeoutSeconds 5
            if ($remainingShims.Count -gt 0) {
                $remainingShims | Stop-Process -Force -ErrorAction SilentlyContinue
                $remainingShims = Wait-ProcessById -ProcessIds @($remainingShims | ForEach-Object { $_.Id }) -TimeoutSeconds 3
                if ($remainingShims.Count -gt 0) {
                    $desc = ($remainingShims | ForEach-Object { "$($_.ProcessName).exe (PID $($_.Id))" }) -join ', '
                    error "Scoop shim processes did not stop ($desc); refusing to continue uninstallation."
                    exit 1
                }
            }
        }

        # 5. 移除开机自启注册表项
        if ($ownsRegistration) {
            $unreg = Join-Path $installedRoot 'uninstall-autostart.reg'
            if (Test-Path -LiteralPath $unreg) {
                reg import "$unreg" | Out-Null
            }
        }
    }

    'Uninstall' {
        if (-not $ownsRegistration) {
            exit 0
        }

        $setup = Join-Path $installedRoot 'WeaselSetup.exe'
        & $setup '/u'
        if ($LASTEXITCODE -ne 0) {
            error "Weasel input method removal failed (exit code $LASTEXITCODE)."
            exit 1
        }

        # 非管理员运行 WeaselSetup /u 时会经由 RestartAsAdmin 异步提权，需等待 UAC 与提权子进程结束
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $isAdmin) {
            Start-Sleep -Seconds 3
        }
        $setupDeadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $setupDeadline) {
            $uacActive = (-not $isAdmin) -and (@(Get-Process -Name 'consent' -ErrorAction SilentlyContinue).Count -gt 0)
            $activeSetups = @(
                Get-Process -Name 'WeaselSetup' -ErrorAction SilentlyContinue |
                Where-Object { (-not $_.Path) -or (Test-OwnedPath $_.Path) }
            )
            if (-not $uacActive -and $activeSetups.Count -eq 0) { break }
            Start-Sleep -Milliseconds 200
        }

        # 兜底停止 TSF 注销窗口期内可能被击键自动拉起的 WeaselServer.exe
        $respawnedServers = @(
            Get-Process -Name 'WeaselServer' -ErrorAction SilentlyContinue |
            Where-Object { (Test-OwnedPath $_.Path) -or (-not $_.Path) }
        )
        if ($respawnedServers.Count -gt 0) {
            $server = Join-Path $installedRoot 'WeaselServer.exe'
            if (Test-Path -LiteralPath $server) {
                & $server '/q'
                if ($LASTEXITCODE -ne 0) {
                    error "Unable to stop respawned WeaselServer.exe (exit code $LASTEXITCODE)."
                    exit 1
                }
            }
            $remainingRespawned = Wait-ProcessById -ProcessIds @($respawnedServers | ForEach-Object { $_.Id }) -TimeoutSeconds 10
            if ($remainingRespawned.Count -gt 0) {
                error 'Respawned WeaselServer.exe did not stop; refusing to continue uninstallation.'
                exit 1
            }
        }
    }
}

exit 0
