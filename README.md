# GPU unlock on an MSI Vector GP76

Results and maintenance tools for a tested **RTX 3080 Ti Laptop GPU with 16 GB VRAM**. The configured laptop unlocks automatically from its internal EFI system partition, then starts Windows with **Secure Boot, BitLocker protection, and Memory Integrity enabled**. Daily startup does not require the test USB.

This is a record of one experimental setup, with diagnostic and benchmark source. It is not a general-purpose installer. Machine-specific administrative helpers and recovery material stay local; this public repository does not flash a BIOS, modify drivers, or install an unlocker.

## Tested configuration

| Item | Tested value |
| --- | --- |
| Laptop | MSI Vector GP76 12UHSO |
| GPU | NVIDIA RTX 3080 Ti Laptop, 16 GB, PCI device `10de:2420` |
| NVIDIA driver | 621.14 |
| Unlocker | `nv-uefi-unlocker` v2.1.11 |
| MSI Center GPU Switch | **Discrete Graphics Mode** |
| Windows Fast Startup | **Disabled** |
| Secure Boot / BitLocker / Memory Integrity | **On** |
| Normal boot | Internal `NV Unlock GP76` entry, five-second automatic countdown |
| Verification date | November 8, 2026, America/New_York |

Leave MSI Center in Discrete Graphics Mode for the tested configuration. GPU power-off, sleep or hibernation can clear the volatile unlock; restarting through the unlocker applies it again. Sleep/resume and long-duration stability have not been validated.

## Measured results

Matched PyTorch matrix multiplication on the same laptop and driver:

| Compute mode | Stock TFLOPS | Final protected boot TFLOPS | Change |
| --- | ---: | ---: | ---: |
| FP16, FP32 accumulation | 45.11 | 70.90 | **+57.2%** |
| BF16, FP32 accumulation | 46.39 | 80.23 | **+72.9%** |
| Strict FP32 control | 14.14 | 14.28 | +1.0% |

The final check was a normal USB-free restart with BitLocker already protecting the drive. No suspension or boot-order change was requested for that check, and Windows started without a recovery-key prompt. Fresh firmware logs showed automatic execution and successful handoff; numerical checks passed. No GPU/WHEA warnings/errors or thermal-slowdown samples were observed during the final benchmark.

These GEMM measurements apply to the tested v2.1.11 and driver 621.14 combination. Measuring a later driver or unlocker build requires a new matched pair. See [results and methodology](docs/RESULTS.md) and the [sanitized result data](docs/results.json).

## Boot chain and security

```text
UEFI with Secure Boot on
  -> Microsoft-signed Ubuntu shim on the internal EFI partition
  -> locally MOK-signed v2.1.11 unlocker with an SBAT section
  -> original Windows Boot Manager
  -> Windows / BitLocker
```

The initial setup required physical MOK certificate enrollment and limited BitLocker suspensions for setup reboots. Protection was restored and a further fully protected restart was tested. The local private signing key was deleted after signing. The firmware Secure Boot `db` still matched its pre-setup hash, and shim signature enforcement remained active.

Adding a MOK extends the trusted boot chain. Windows automatically selected TPM PCRs **0, 2, 4, 11**, instead of the original **7, 11**, for this chain; no BitLocker PCR policy was manually changed. Boot/firmware updates or switching boot paths can trigger recovery. Keep the recovery key accessible outside the PC, and never publish it. [Microsoft explains these TPM validation profiles](https://learn.microsoft.com/en-us/troubleshoot/windows-server/setup-upgrade-and-drivers/pcr7-configuration-binding-not-possible).

On this GP76, changing boot order from Windows did not persist: firmware restored Windows Boot Manager first. Selecting **NV Unlock GP76** first directly in BIOS **Boot / UEFI Hard Disk Drive BBS Priorities** fixed it, and a later normal restart retained that priority. [MSI boot-order guide](https://us.msi.com/support/technical_details/NB_BIOS_Boot_Order).

The loader still reports a **scrubber timeout** and proceeds. Its remaining transaction and handoff completed, and the measured checks passed. That warning and the limited test duration remain part of this experimental result.

## Included tools

| Script | Purpose |
| --- | --- |
| `Get-StartupStatus.ps1` | Read-only GPU inventory, benchmark driver comparison, and BitLocker startup evidence |
| `Benchmark-Tensor.py` | Run a matched CUDA GEMM benchmark and compare saved reports offline |
| `Export-Results.ps1` | Validate and export completed, protected-startup results |
| `Validate-PublicProject.ps1` | Check publication paths, privacy, source syntax, benchmark values and manual-only Actions |
| `Cleanup-Project.ps1` | Recycle exact, verified scratch files from the private cleanup manifest |
| `Sync-Project.ps1` | Validate and sync public files through the GitHub review branch |

```powershell
# Read status and recent startup events. Use an Administrator shell for live protection queries.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Get-StartupStatus.ps1

# Use an existing CUDA-enabled PyTorch environment; this runs a GPU workload.
New-Item -ItemType Directory -Force .\.local\results | Out-Null
python .\scripts\Benchmark-Tensor.py --label current --output .\.local\results\benchmark.json

# Validate the public source without running a GPU benchmark or an Actions workflow.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Validate-PublicProject.ps1

# Preview only: no cleanup, result refresh, network access, commit or push.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Sync-Project.ps1

# Run the daily maintenance pipeline and prepare changed public files for review.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Sync-Project.ps1 -Push -RefreshResults
```

### Read the startup report

The PowerShell tools support Windows PowerShell 5.1 and PowerShell 7. In `current_boot`, the script identifies the BitLocker protector when exactly one matching event appears in the first minute after Windows starts. Missing or ambiguous events leave the protector, event ID and event time as JSON `null`. The live `bitlocker_protection` query requires Administrator access.

The `bitlocker_boot_history` section counts recorded TPM v2 and recovery-password startups over 14 days by default. Use `-BootHistoryDays` to change the window. A count of zero with a `null` timestamp means the log had no matching event in that window. If the history query fails, the entire section is `null` and `notes` explains why. Use throughput and firmware evidence to verify the tensor unlock.

Use `gpu_inventory` to match an upstream report to your hardware. It lists each NVIDIA GPU's name, PCI vendor and device ID, total VRAM in MiB, driver version, and active display state. The GP76's RTX 3080 Ti Laptop reports `10de:2420` and `16384` MiB. Check the laptop model and tested boot configuration as well when reading compatibility reports.

The `benchmark_reference` section pairs the published driver and unlocker versions with the live NVIDIA driver for a GPU whose name matches the benchmark. `driver_matches` is `false` when those driver versions differ and `null` when a single matching GPU with a readable version cannot be identified.

### Compare saved benchmark reports

Compare the raw JSON files from two `Benchmark-Tensor.py` runs offline using the Python standard library. Add `--table` to see median TFLOPS, the slowest and fastest rounds, and the percentage change for FP16, BF16, and the FP32 control. Omit `--table` for JSON output.

```powershell
python .\scripts\Benchmark-Tensor.py --compare .\.local\results\baseline.json .\.local\results\candidate.json --table
```

The table counts how many rounds have timing data across both reports. For each recorded `median_ms`, the comparison uses the matrix dimensions and elapsed time to verify the saved TFLOPS. A mismatch identifies the report, mode and round. Older rounds with only a throughput value still contribute to the median and range.

The two reports must agree on GPU name, NVIDIA driver, PyTorch and CUDA versions, and workload settings. Each mode must pass its numerical checks and have matching output sample hashes.

The comparison rejects conflicting PCI device IDs or VRAM sizes even if one of the readings is missing. A field appears in the matched setup only when both reports record it before and after each run. The table marks incomplete fields as `unavailable`. For a new unlocker build, keep the driver and runtime fixed and record the build used for each private run. See [results and methodology](docs/RESULTS.md).

The public aggregate comes from a completed protected-startup report. Before replacing `docs/results.json`, the exporter checks field types, protected-boot evidence and whether each saved gain agrees with its two throughput values. A newer published aggregate takes precedence over an older local report. The same data checks apply when Git validates staged or fetched results.

## Recovery and local material

Use **F11 -> Windows Boot Manager** for stock startup if the custom entry fails; a recovery-key prompt is possible after a boot-path change. [Recovery notes](docs/RECOVERY.md) explain the local rollback procedure.

The ignored `test-v2.1.11/` directory contains the operational helpers, verified EFI/BCD backup, original USB-data backup, signed/unsigned boot kits, raw logs, and detailed private records. The public repository excludes these files, all signing certificates/keys, firmware binaries, machine identifiers and personal USB contents. A public clone alone cannot recreate the installed boot chain.

## Cleanup and regular sync

Completed disposable task artifacts are cleaned automatically after verification, preferably to the Recycle Bin. Active tools, source, reference inputs, user outputs, shared models and recovery backups are preserved. New scratch cleanup is limited to exact verified files in `.local/tmp/`; see [maintenance](docs/MAINTENANCE.md) and [AGENTS.md](AGENTS.md).

Regular sync runs locally at **09:15 America/New_York**. It fetches once and pushes validated public changes to `sync/gpu-project/review`. The same branch is reused, and a repeated run with the same files skips the push. To publish to protected `main`, open a pull request from the review branch and choose **Create a merge commit** so the published commits stay in the local history.

A per-project lock prevents overlapping runs. Sync checks both branches before refreshing results or recycling scratch files. It validates fetched commits before checkout and staged and unpublished files before push. It can fast-forward to a pull-request merge whose incoming commits contain exactly the local files. Unexpected review-branch commits, incoming executable or maintenance-policy changes, divergence, and unfinished Git operations require review.

Only files in `public-files.json` can be synced. The repository’s validation workflow runs **manually**. GitHub can run its separate CodeQL checks automatically. Local scheduled work requires this PC and the desktop app to be running. [OpenAI scheduled-task guidance](https://developers.openai.com/training/walkthroughs/scheduled-tasks).

## Upstream projects and licensing

- [physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker): the actual v2.1.11 implementation used in the tests.
- [J0s3f/nv-unlock-secureboot-esp](https://github.com/J0s3f/nv-unlock-secureboot-esp): shim/MOK and internal-ESP reference procedure.
- [JustAResearcher/gpu-unlock-ada](https://github.com/JustAResearcher/gpu-unlock-ada): the research project that prompted the investigation.

Original documentation and scripts here use the MIT license. Third-party firmware and executables are not redistributed; upstream licenses still apply.
