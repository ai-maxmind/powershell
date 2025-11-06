# =========================================
# Redis Manager - Stable PlainText Version
# =========================================
# PowerShell script to install, manage, backup, and monitor Redis on Windows
# Requires Administrator privileges

#Requires -RunAsAdministrator
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function EnsureAdmin {
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentUser)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host "Please run PowerShell as Administrator!" -ForegroundColor Red
        exit
    }
}

function GetRedisCli {
    $cli = "C:\Redis\redis-cli.exe"
    if (Test-Path $cli) { return $cli }
    $fromPath = Get-Command redis-cli -ErrorAction SilentlyContinue
    if ($fromPath) { return "redis-cli" }
    return $null
}

function InstallRedis {
    EnsureAdmin
    $redisVersion = "3.0.504"
    $redisZipUrl = "https://github.com/microsoftarchive/redis/releases/download/win-${redisVersion}/Redis-x64-${redisVersion}.zip"
    $installPath = "C:\Redis"
    $zipPath = "$env:TEMP\redis.zip"

    if (Get-Service -Name "Redis" -ErrorAction SilentlyContinue) {
        Write-Host "Redis is already installed!" -ForegroundColor Yellow
        return
    }

    Write-Host "`nInstalling Redis $redisVersion ..." -ForegroundColor Cyan
    if (-not (Test-Path $installPath)) {
        New-Item -ItemType Directory -Path $installPath | Out-Null
    }

    Write-Host "Downloading Redis..." -ForegroundColor Yellow
    try {
        Invoke-WebRequest -Uri $redisZipUrl -OutFile $zipPath -UseBasicParsing
    } catch {
        Write-Host "Failed to download Redis!" -ForegroundColor Red
        return
    }

    Write-Host "Extracting Redis..." -ForegroundColor Yellow
    Expand-Archive -LiteralPath $zipPath -DestinationPath $installPath -Force
    Remove-Item $zipPath -Force

    $configPath = Join-Path $installPath "redis.windows.conf"
    if (Test-Path $configPath) {
        (Get-Content $configPath) `
            -replace "save 900 1", "# save 900 1" `
            -replace "save 300 10", "# save 300 10" `
            -replace "save 60 10000", "# save 60 10000" `
            -replace "# appendonly no", "appendonly yes" |
            Set-Content $configPath
    }

    $exePath = Join-Path $installPath "redis-server.exe"
    Write-Host "Installing Redis service..." -ForegroundColor Yellow
    Start-Process $exePath "--service-install $configPath --service-name Redis" -Wait
    Start-Process $exePath "--service-start" -Wait

    $currentPath = [Environment]::GetEnvironmentVariable("Path", [EnvironmentVariableTarget]::Machine)
    if ($currentPath -notlike "*$installPath*") {
        [Environment]::SetEnvironmentVariable("Path", "$currentPath;$installPath", [EnvironmentVariableTarget]::Machine)
        Write-Host "Added Redis to PATH" -ForegroundColor Green
    }

    Start-Sleep -Seconds 2
    $service = Get-Service -Name "Redis" -ErrorAction SilentlyContinue
    if ($service -and $service.Status -eq "Running") {
        Write-Host "Redis installed and running!" -ForegroundColor Green
    } else {
        Write-Host "Redis installed but not running." -ForegroundColor Yellow
    }
}

function UninstallRedis {
    EnsureAdmin
    Write-Host "Uninstalling Redis..." -ForegroundColor Yellow

    # Try stopping known Redis services
    $possibleServiceNames = @('Redis','redis','RedisServer')
    foreach ($name in $possibleServiceNames) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc) {
            if ($svc.Status -ne 'Stopped') {
                try { Stop-Service -Name $name -Force -ErrorAction Stop } catch { }
            }
        }
    }

    $exePath = "C:\Redis\redis-server.exe"
    if (Test-Path $exePath) {
        try {
            # Attempt to uninstall the Windows service via the redis-server executable
            & $exePath --service-uninstall 2>$null
        } catch { }
    }

    # Ensure no running redis-server processes are locking files
    try {
        $procs = Get-Process -Name 'redis-server' -ErrorAction SilentlyContinue
        if ($procs) {
            foreach ($p in $procs) {
                try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { }
            }
        }
    } catch { }

    try { Start-Process -FilePath 'taskkill.exe' -ArgumentList '/IM','redis-server.exe','/F' -NoNewWindow -Wait -ErrorAction SilentlyContinue } catch { }

    if (Test-Path 'C:\Redis') {
        try {
            Remove-Item 'C:\Redis' -Recurse -Force -ErrorAction Stop
        } catch [System.UnauthorizedAccessException] {
            Write-Host "Permission denied when removing files. Attempting to take ownership and grant rights..." -ForegroundColor Yellow

            if (Test-Path $exePath) {
                try { Start-Process -FilePath 'takeown.exe' -ArgumentList '/F', $exePath -Wait -NoNewWindow -ErrorAction SilentlyContinue } catch { }
                try { Start-Process -FilePath 'icacls.exe' -ArgumentList $exePath, '/grant', "$($env:USERNAME):F", '/C' -Wait -NoNewWindow -ErrorAction SilentlyContinue } catch { }
            }

            try { Start-Process -FilePath 'takeown.exe' -ArgumentList '/F', 'C:\Redis', '/R', '/D', 'Y' -Wait -NoNewWindow -ErrorAction SilentlyContinue } catch { }
            try { Start-Process -FilePath 'icacls.exe' -ArgumentList 'C:\Redis', '/grant', "$($env:USERNAME):(OI)(CI)F", '/T', '/C' -Wait -NoNewWindow -ErrorAction SilentlyContinue } catch { }

            try {
                Remove-Item 'C:\Redis' -Recurse -Force -ErrorAction Stop
            } catch {
                Write-Host "Failed to remove C:\Redis after adjusting permissions: $($_.Exception.Message)" -ForegroundColor Red
                Write-Host "If the folder is still in use, try rebooting or removing the folder manually." -ForegroundColor Yellow
                return
            }
        } catch {
            Write-Host "Failed to remove C:\Redis: $($_.Exception.Message)" -ForegroundColor Red
            return
        }
    }

    Write-Host "Redis uninstalled successfully!" -ForegroundColor Green
}

function MonitorRedis {
    $cli = GetRedisCli
    if (-not $cli) {
        Write-Host "redis-cli not found!" -ForegroundColor Red
        return
    }

    Write-Host "`nMonitoring Redis Performance (Press Ctrl+C to stop)..." -ForegroundColor Cyan
    Start-Sleep -Seconds 1

    while ($true) {
        try {
            $info = & $cli info all 2>$null
            if (-not $info) {
                Write-Host "Cannot connect to Redis server." -ForegroundColor Red
                Start-Sleep -Seconds 3
                continue
            }

            function SafeExtract($pattern) {
                $line = ($info | Select-String $pattern -ErrorAction SilentlyContinue)
                if ($line) { return ($line -split ":", 2)[1].Trim() }
                return "N/A"
            }

            $clients = SafeExtract "^connected_clients"
            $ops = SafeExtract "^instantaneous_ops_per_sec"
            $hits = SafeExtract "^keyspace_hits"
            $misses = SafeExtract "^keyspace_misses"
            $mem = SafeExtract "^used_memory_human"
            $uptime = SafeExtract "^uptime_in_seconds"

            Clear-Host
            Write-Host "=== Redis Monitor ===" -ForegroundColor Green
            Write-Host "Connected Clients : $clients"
            Write-Host "Ops/sec           : $ops"
            Write-Host "Memory Used       : $mem"
            Write-Host "Keyspace Hits     : $hits"
            Write-Host "Keyspace Misses   : $misses"
            Write-Host "Uptime (sec)      : $uptime"
            Write-Host "Time              : $(Get-Date -Format 'HH:mm:ss')" -ForegroundColor Gray

            Start-Sleep -Seconds 2
        } catch {
            Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
            Start-Sleep -Seconds 3
        }
    }
}

function AccessRedis {
    Write-Host "Opening Redis CLI..." -ForegroundColor Cyan
    $redisCliPath = GetRedisCli
    if ($redisCliPath) {
        Start-Process $redisCliPath
    } else {
        Write-Host "redis-cli.exe not found!" -ForegroundColor Red
    }
}

function BackupRedis {
    EnsureAdmin
    $backupDir = "C:\Redis\backups"
    if (-not (Test-Path $backupDir)) { New-Item -ItemType Directory -Path $backupDir | Out-Null }

    $timestamp = (Get-Date).ToString("yyyyMMdd_HHmmss")
    $backupFile = "$backupDir\dump_$timestamp.rdb"

    Write-Host "Backing up Redis data..." -ForegroundColor Yellow
    $cli = GetRedisCli
    if ($cli) { & $cli SAVE | Out-Null }

    $dumpFile = "C:\Redis\dump.rdb"
    if (Test-Path $dumpFile) {
        Copy-Item $dumpFile $backupFile -Force
        Write-Host "Backup created: $backupFile" -ForegroundColor Green
    } else {
        Write-Host "Backup failed: dump.rdb not found." -ForegroundColor Red
    }
}

function RestoreRedis {
    EnsureAdmin
    $backupDir = "C:\Redis\backups"
    if (-not (Test-Path $backupDir)) {
        Write-Host "No backups found!" -ForegroundColor Red
        return
    }

    $backups = Get-ChildItem $backupDir -Filter "*.rdb" | Sort-Object LastWriteTime -Descending
    if ($backups.Count -eq 0) {
        Write-Host "No backup files available!" -ForegroundColor Red
        return
    }

    Write-Host "`nAvailable backups:" -ForegroundColor Cyan
    $i = 1
    foreach ($b in $backups) {
        Write-Host "$i. $($b.Name)"
        $i++
    }
    $choice = Read-Host "Select backup number to restore"
    $selected = $backups[$choice - 1]

    if (-not $selected) {
        Write-Host "Invalid choice!" -ForegroundColor Red
        return
    }

    Stop-Service Redis -ErrorAction SilentlyContinue
    Copy-Item $selected.FullName "C:\Redis\dump.rdb" -Force
    Start-Service Redis

    Write-Host "Restored Redis from backup: $($selected.Name)" -ForegroundColor Green
}

function ViewRedisLogs {
    $logFile = "C:\Redis\redis.log"
    if (-not (Test-Path $logFile)) {
        New-Item -ItemType File -Path $logFile | Out-Null
    }
    Write-Host "Viewing Redis logs (Ctrl+C to stop)..." -ForegroundColor Cyan
    Get-Content $logFile -Wait -Tail 20
}

function Show-Menu {
    Clear-Host
    Write-Host "============================="
    Write-Host "     Redis Management Menu   "
    Write-Host "============================="
    Write-Host "1. Install Redis"
    Write-Host "2. Uninstall Redis"
    Write-Host "3. Start Redis Service"
    Write-Host "4. Stop Redis Service"
    Write-Host "5. Restart Redis Service"
    Write-Host "6. Check Redis Status"
    Write-Host "7. Open Redis Folder"
    Write-Host "8. Monitor Redis Performance"
    Write-Host "9. Access Redis CLI"
    Write-Host "10. Backup Redis Data"
    Write-Host "11. Restore Redis Data"
    Write-Host "12. View Redis Logs (Realtime)"
    Write-Host "0. Exit"
    Write-Host "============================="
}

function Main {
    do {
        Show-Menu
        $choice = Read-Host "Enter your choice"
        switch ($choice) {
            1 { InstallRedis }
            2 { UninstallRedis }
            3 { Start-Service Redis; Write-Host "Redis started!" -ForegroundColor Green }
            4 { Stop-Service Redis; Write-Host "Redis stopped!" -ForegroundColor Yellow }
            5 { Restart-Service Redis; Write-Host "Redis restarted!" -ForegroundColor Cyan }
            6 { $s = Get-Service -Name "Redis" -ErrorAction SilentlyContinue; if ($s) { Write-Host "Redis status: $($s.Status)" } else { Write-Host "Not installed!" -ForegroundColor Red } }
            7 { Invoke-Item "C:\Redis" }
            8 { MonitorRedis }
            9 { AccessRedis }
            10 { BackupRedis }
            11 { RestoreRedis }
            12 { ViewRedisLogs }
            0 { Write-Host "Exiting..." -ForegroundColor Cyan; exit }
            Default { Write-Host "Invalid choice. Try again." -ForegroundColor Red }
        }
        Pause
    } while ($true)
}

Main