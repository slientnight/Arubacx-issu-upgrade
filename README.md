# AOS-CX ISSU Upgrade Helper

PowerShell script for running Aruba AOS-CX ISSU operations against one or more switches over the REST API.

## What the script does

- Relaunches itself under PowerShell 7 when `pwsh` is available.
- Logs in to each switch over the Aruba REST API.
- Detects whether the target is `VSF`, `VSX`, or `Standalone`.
- Starts ISSU only for `VSF` topologies in this workflow.
- Polls progress, handles reconnects, and prints a live batch dashboard.

## Requirements

- PowerShell 7 (`pwsh`) is recommended.
- Network connectivity to the target switches over HTTPS.
- Aruba AOS-CX credentials with permission to perform ISSU operations.

## Example usage

### Batch mode with a switch list

```powershell
pwsh ./AOSCX-issu-update.ps1 `
  -SwitchListPath ./switches.txt `
  -Username admin `
  -Password 'SuperSecret!' `
  -ThrottleLimit 4 `
  -PollSeconds 20 `
  -MaxMinutes 120 `
  -RollbackTimerMinutes 30
```

### Batch mode with auto-confirm enabled

```powershell
pwsh ./AOSCX-issu-update.ps1 `
  -SwitchListPath ./switches.txt `
  -Username admin `
  -Password 'SuperSecret!' `
  -AutoConfirm
```

### Worker mode for a single switch

```powershell
pwsh ./AOSCX-issu-update.ps1 `
  -Worker `
  -NoRelaunch `
  -SwitchIP 10.0.0.10 `
  -SwitchName core-vsf-1 `
  -Username admin `
  -Password 'SuperSecret!'
```

## `switches.txt` format

The script accepts one switch per line using either comma-separated or whitespace-separated values:

```text
# IP only
10.0.0.10

# IP and display name with a comma
10.0.0.11,core-vsf-2

# IP and display name with whitespace
10.0.0.12 edge-vsf-1
```

Blank lines and lines starting with `#` are ignored.

## Common parameters

- `-SwitchListPath`: path to the batch input file. Defaults to `switches.txt` beside the script.
- `-RestApiVersion`: Aruba REST API version path. Default is `v10.16`.
- `-ThrottleLimit`: maximum number of concurrent switch jobs.
- `-PollSeconds`: interval between ISSU status polls.
- `-MaxMinutes`: overall timeout per switch.
- `-RollbackTimerMinutes`: rollback timer sent when ISSU starts.
- `-AutoConfirm`: sends ISSU confirmation automatically when needed.

## Notes

- If `-Username` or `-Password` is omitted outside worker mode, the script prompts for credentials.
- Non-`VSF` switches are detected and reported as skipped in this workflow.
