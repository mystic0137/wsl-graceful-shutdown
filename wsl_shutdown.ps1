# WSL2 Graceful Shutdown Script
# Purpose: Cleanly terminate WSL2 VM and deregister HNS endpoints before Windows power state transition
# Prevents DRIVER_POWER_STATE_FAILURE (0x9F) caused by orphaned HNS ports on switch 30BE601B

$LogPath = "C:\Windows\Logs\wsl_shutdown.log"

function Write-Log {
    param([string]$Message)
    "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') - $Message" | Add-Content -Path $LogPath -ErrorAction SilentlyContinue
}

Write-Log "=== WSL2 Shutdown Script Started ==="
Write-Log "Attempting graceful wsl --shutdown"

$wslResult = Start-Process "wsl.exe" -ArgumentList "--shutdown" -Wait -PassThru -NoNewWindow
Write-Log "wsl --shutdown exit code: $($wslResult.ExitCode)"
if ($wslResult.ExitCode -notin @(0, -1)) {
    Write-Log "Unexpected exit code - WSL2 may be in bad state"
}

$timeout = 10
$elapsed = 0
while ((Get-Process -Name "vmwp" -ErrorAction SilentlyContinue) -and ($elapsed -lt $timeout)) {
    Start-Sleep -Seconds 1
    $elapsed++
    Write-Log "Waiting for vmwp.exe to exit... ($elapsed/$timeout)"
}

if (-not (Get-Process -Name "vmwp" -ErrorAction SilentlyContinue)) {
    Write-Log "vmwp.exe exited cleanly. HNS cleanup handled by WSL2."
    exit 0
}

Write-Log "vmwp.exe still running after timeout - initiating forced cleanup"

$wslVmId = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Lxss" `
    -ErrorAction SilentlyContinue).PSChildName | Select-Object -First 1
Write-Log "WSL2 VM scope: $wslVmId"

try {
    $rawOutput = hnsdiag list endpoints -df 2>$null
    $endpoints = $rawOutput | ConvertFrom-Json -ErrorAction Stop
    foreach ($ep in $endpoints) {
        if ($ep.VirtualMachine -like "*$wslVmId*" -or
            $ep.AdditionalParams.SwitchId -eq "30BE601B-A2AB-4EDC-9AD5-9D2600CF7CF0") {
            Write-Log "Deleting HNS endpoint: $($ep.ID)"
            hnsdiag delete endpoints $ep.ID 2>$null
        }
    }
} catch {
    Write-Log "HNS endpoint cleanup failed: $_"
}

Write-Log "Force killing vmwp.exe"
Stop-Process -Name "vmwp" -Force -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
Write-Log "=== WSL2 Shutdown Script Completed ==="
exit 0