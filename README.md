# wsl-graceful-shutdown

A Windows Group Policy shutdown script that prevents `DRIVER_POWER_STATE_FAILURE` (BSOD `0x9F`) caused by orphaned Hyper-V network switch state during WSL2 teardown.

---

## The Problem

BSoDs on shutdown/sleep with stop code `DRIVER_POWER_STATE_FAILURE (0x9F)`.

Standard debugging path — driver updates, BIOS updates — ruled out hardware. Event Viewer at the exact crash timestamp pointed to Hyper-V. Controlled WSL shutdowns before powering off confirmed the hypothesis: Windows was crashing *because WSL2 was still up when the power state transition fired*.

---
# Investigation

WSL2 networking operates through Hyper-V virtual networking components:

```text
WSL2 distro (Linux)
    └── virtual NIC (HNS endpoint)
         └── Hyper-V virtual switch (vmwp.exe / vmswitch)
              └── Windows host network stack
```

Event Viewer consistently logged the following error at shutdown/sleep timestamps:

```text
Log:      System
Source:   Microsoft-Windows-Hyper-V-VmSwitch
Event ID: 68
Level:    Error
User:     SYSTEM

Failed to create port BBEDDB16-1023-4BE4-8BC6-347605CEED80
(Friendly Name: BBEDDB16-1023-4BE4-8BC6-347605CEED80)
on switch 30BE601B-A2AB-4EDC-9AD5-9D2600CF7CF0
(Friendly Name: FSE Switch).
Status = Object Name already exists.
UniqueEvent = 30.
```

The status code:

```text
0xC0000035 = STATUS_OBJECT_NAME_COLLISION
```

indicates Hyper-V attempted to recreate a virtual switch port that already existed in switch state — a stale object from an incomplete prior teardown.

The switch friendly name `FSE Switch` suggests involvement of third-party networking software (VPN, virtualization layer) rather than stock WSL2 networking alone, though the failure path is the same regardless of origin.

This confirmed the hypothesis: WSL2's virtual switch was not being torn down cleanly before Windows entered the critical power transition window. The individual HNS endpoints inside WSL2 received the shutdown signal; the switch (`vmwp.exe`) did not — it was waiting on WSL2 to release it first. Windows has a hard timeout on power state transitions. Any component that doesn't ACK within the window triggers `0x9F` and a forced BSOD. The switch never explicitly refused shutdown — it simply never received the signal in time.

Preemptive `wsl --shutdown` tears down the VM before Windows initiates the transition, giving the switch time to deregister its HNS endpoints and exit cleanly.

---

## What the Script Does

1. Issues `wsl --shutdown` and waits for it to return.
2. Polls for `vmwp.exe` exit for up to **10 seconds** — matching Windows' own timeout threshold before it escalates to BSOD.
3. If `vmwp.exe` exits within the window → clean path, script exits `0`.
4. If `vmwp.exe` is still alive after 10s → falls back to:
   - Enumerate all HNS endpoints via `hnsdiag`
   - Delete any endpoint tied to the WSL2 VM or the known switch ID
   - Force-kill `vmwp.exe`
5. All activity is logged to `C:\Windows\Logs\wsl_shutdown.log` for post-mortem.

---

## Deployment

This script runs as a **Local Group Policy shutdown script**, which fires synchronously before Windows proceeds with the power state transition.

> **Windows 11 Home does not have Local Group Policy Editor (`gpedit.msc`).** This was the reason for upgrading to **Windows 11 Pro** rather than fighting with registry hacks or Task Scheduler workarounds that don't reliably fire at the right point in the shutdown sequence.

### Steps

1. Copy the script to a stable path:
```
   C:\Windows\System32\GroupPolicy\Machine\Scripts\Shutdown\wsl_shutdown.ps1
```

2. Open `gpedit.msc` → navigate to:
```
   Computer Configuration
     └── Windows Settings
           └── Scripts (Startup/Shutdown)
                 └── Shutdown
```

3. Add the script. Set script parameters to `-ExecutionPolicy Bypass` if your policy restricts unsigned scripts.

4. Verify it runs on next shutdown by checking the log:
```powershell
   Get-Content C:\Windows\Logs\wsl_shutdown.log
```

---

## Log Output (Clean Path)

```
2025-01-15 23:41:02 - === WSL2 Shutdown Script Started ===
2025-01-15 23:41:02 - Attempting graceful wsl --shutdown
2025-01-15 23:41:04 - wsl --shutdown exit code: 0
2025-01-15 23:41:05 - vmwp.exe exited cleanly. HNS cleanup handled by WSL2.
```

## Log Output (Forced Cleanup Path)

```
2025-01-15 23:41:02 - === WSL2 Shutdown Script Started ===
2025-01-15 23:41:02 - Attempting graceful wsl --shutdown
2025-01-15 23:41:04 - wsl --shutdown exit code: 0
2025-01-15 23:41:05 - Waiting for vmwp.exe to exit... (1/10)
...
2025-01-15 23:41:14 - vmwp.exe still running after timeout - initiating forced cleanup
2025-01-15 23:41:14 - Deleting HNS endpoint: {uuid}
2025-01-15 23:41:14 - Force killing vmwp.exe
2025-01-15 23:41:16 - === WSL2 Shutdown Script Completed ===
```

---

## Requirements

- Windows 11 Pro (Group Policy support required)
- WSL2 with Hyper-V backend
- PowerShell execution policy that permits the script, or `-ExecutionPolicy Bypass` set in GPO parameters
- `hnsdiag.exe` — ships with Windows; verify at `C:\Windows\System32\hnsdiag.exe`

---

## Notes

- The switch ID `30BE601B-A2AB-4EDC-9AD5-9D2600CF7CF0` is hardcoded from logs captured during the crash investigation. It may differ across machines. Check your own Event Viewer (`System` log, source `Hyper-V-VmSwitch`) if the script's forced cleanup path isn't matching your endpoints.
- The 10-second poll timeout is intentional — it mirrors Windows' own driver power transition timeout. Exceeding it before the script acts defeats the purpose.
- Log writes use `-ErrorAction SilentlyContinue` because the log directory may not be writable in all shutdown contexts. A failed log write must never block the cleanup path.