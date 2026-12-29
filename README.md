# GPU unlock on an MSI Vector GP76

Benchmark results and maintenance tools for an **RTX 3080 Ti Laptop GPU with 16 GB VRAM**. This laptop runs the unlocker from the internal EFI system partition before starting Windows. Secure Boot, BitLocker protection and Memory Integrity were on after verification. Normal startup uses no USB drive.

**December 28, 2026 update.** The short FP16 test on driver **621.47** measured **36.63 TFLOPS stock and 50.94 unlocked (+39.1%)**. Only FP16 has a stock comparison. Two longer stock attempts stopped on hardware thermal slowdown flags. [See the test windows and limitations](docs/RESULTS.md).

**BitLocker prompted on both changes of startup path.** Skipping the unlock and returning to the usual path each changed the TPM measurements on this laptop. Keep the recovery key accessible outside the PC and private. See [startup checks and recovery](docs/RECOVERY.md).

This repository documents one experimental setup. It contains diagnostic and benchmark source. The installer, boot files, signing material and recovery backups stay private.

## Tested configuration

| Item | Tested value |
| --- | --- |
| Laptop | MSI Vector GP76 12UHSO |
| GPU | NVIDIA RTX 3080 Ti Laptop, 16 GB, PCI device `10de:2420` |
| NVIDIA driver | 621.14 for the full comparison, 621.47 for the short follow-up |
| Unlocker | `nv-uefi-unlocker` v2.1.11 |
| MSI Center GPU Switch | **Discrete Graphics Mode** |
| Windows Fast Startup | **Disabled** |
| Secure Boot / BitLocker / Memory Integrity | **On** |
| Normal boot | Internal `NV Unlock GP76` entry, five-second automatic countdown |
| Full protected-restart verification | November 8, 2026 |

Leave MSI Center in Discrete Graphics Mode for the tested configuration. GPU power-off, sleep or hibernation can clear the volatile unlock; restarting through the unlocker applies it again. Sleep/resume and long-duration stability have not been validated.

## Full comparison on driver 621.14

The November test used three rounds of 60 timed matrix multiplies per mode. Compare rows within this table. The December test used a different driver and shorter measurement windows.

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
| `Get-StartupStatus.ps1` | Check GPU and driver details, recent TPM starts after recovery, and PCR mismatch events |
| `Benchmark-Tensor.py` | Run a CUDA matrix benchmark, save optional stop diagnostics, or compare saved reports offline |
| `Export-Results.ps1` | Export the protected baseline or print a separate short comparison for review |
| `Validate-PublicProject.ps1` | Check publication paths, privacy, source syntax, benchmark values and manual-only Actions |
| `Cleanup-Project.ps1` | Recycle exact, verified scratch files from the private cleanup manifest |
| `Sync-Project.ps1` | Validate and sync public files through the GitHub review branch |

```powershell
# Read status and recent startup events. Use an Administrator shell for live protection queries.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Get-StartupStatus.ps1

# Validate the public source without running a GPU benchmark or an Actions workflow.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Validate-PublicProject.ps1

# Preview only: no cleanup, result refresh, network access, commit or push.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Sync-Project.ps1

# Run the daily maintenance pipeline and prepare changed public files for review.
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Sync-Project.ps1 -Push -RefreshResults
```

### Read the startup report

The PowerShell tools support Windows PowerShell 5.1 and PowerShell 7. In `current_boot`, the script identifies the BitLocker protector when exactly one matching event appears in the first minute after Windows starts. Missing or ambiguous events leave the protector, event ID and event time as JSON `null`. The live `bitlocker_protection` query requires Administrator access.

The same section reports `bitlocker_input_ms` and `pcr_mismatch` when the matching events are available. The mismatch contains only the PCR index and expected and observed event counts. These independent fields can be `null`. A recovery event alone cannot tell you whether the GPU unlock ran.

The `bitlocker_boot_history` section counts recorded TPM v2 and recovery-password startups over 14 days by default. Use `-BootHistoryDays` to change the window. If the history query fails, the entire section is `null` and `notes` explains why.

After a recovery prompt, check `tpm_v2_starts_after_latest_recovery`. A positive value means Windows recorded that many later TPM starts. Zero means none followed the latest recovery in the log. A value of `null` means the window contains no recovery-password start. The history also counts PCR mismatch events separately and reports the latest readable details when unambiguous. See [how to interpret the events](docs/RECOVERY.md).

Use `gpu_inventory` to match an upstream report to your hardware. It lists each NVIDIA GPU's name, PCI vendor and device ID, total VRAM in MiB, driver version, and active display state. The GP76's RTX 3080 Ti Laptop reports `10de:2420` and `16384` MiB. Check the laptop model and tested boot configuration as well when reading compatibility reports.

The `benchmark_reference` section pairs the published driver and unlocker versions with the live NVIDIA driver for a GPU whose name matches the benchmark. `driver_matches` is `false` when those driver versions differ and `null` when a single matching GPU with a readable version cannot be identified.

### Run a short benchmark on Windows

This command runs a GPU workload. Use an existing CUDA-enabled PyTorch environment on AC power with one NVIDIA GPU. The short mode needs Windows power status, the NVIDIA Management Library (NVML) and readable `nvidia-smi` counters. It does not change power settings. The label describes the run and cannot switch or verify the boot path.

```powershell
New-Item -ItemType Directory -Force .\.local\results | Out-Null
python .\scripts\Benchmark-Tensor.py --short --save-stopped --label current --output .\.local\results\short.json
```

Short mode waits for cooling before each round and stops at 60°C, on loss of AC, on a thermal or hardware slowdown or power brake signal, or if monitoring fails. These are conservative test limits for this laptop. A stop leaves no completed report. Investigate repeated warnings before retrying. Omitting `--short` selects the original longer workload without the short-mode monitor. [Method and stop conditions](docs/RESULTS.md).

With `--save-stopped`, a stop during monitoring writes a separate private `short.stopped.json` beside the requested output. The command still exits with an error. Only fully checked modes appear in `completed_modes`. Both `--compare` and `Export-Results.ps1` reject stopped runs. Omit the flag to leave no file on a stop.

Use a fresh output name for each attempt. The script checks that the directory exists and that neither requested file already exists before starting GPU work. If a run stops, inspect the diagnostic offline with PowerShell.

```powershell
$stop = Get-Content -LiteralPath .\.local\results\short.stopped.json -Raw | ConvertFrom-Json
$stop | Select-Object reason, phase, mode, round, peak_c, peak_w, changed_counters
$stop.last_sample | Select-Object temp_c, power_w, gpu_percent, ac, triggers
```

### Compare saved benchmark reports

Compare the raw JSON files from two `Benchmark-Tensor.py` runs offline using the Python standard library. Add `--table` to see median TFLOPS, the slowest and fastest rounds, and the percentage change for FP16, BF16, and the FP32 control. Omit `--table` for JSON output.

```powershell
python .\scripts\Benchmark-Tensor.py --compare .\.local\results\baseline.json .\.local\results\candidate.json --table
```

The comparison checks the warmup and sample counts for every mode. When raw timings are present, it recomputes each median and checks throughput against the matrix dimensions. Older rounds with only a throughput value still contribute to the median and range. Use the same test mode for both runs. A partial report or a mix of full and short sample counts will be rejected.

The two reports must agree on GPU name, NVIDIA driver, PyTorch and CUDA versions, and workload settings. Each mode must pass its numerical checks and have matching output sample hashes.

The comparison rejects conflicting PCI device IDs or VRAM sizes even if one of the readings is missing. A field appears in the matched setup only when both reports record it before and after each run. The table marks incomplete fields as `unavailable`. For a new unlocker build, keep the driver and runtime fixed and record the build used for each private run. See [results and methodology](docs/RESULTS.md).

The public aggregate comes from a completed protected-startup report. Before replacing `docs/results.json`, the exporter checks field types, protected-boot evidence and whether each saved gain agrees with its two throughput values. A newer published aggregate takes precedence over an older local report. The same data checks apply when Git validates staged or fetched results.

## Recovery and local material

Use **F11 -> Windows Boot Manager** for stock startup if the custom entry fails; a recovery-key prompt is possible after a boot-path change. [Recovery notes](docs/RECOVERY.md) explain the local rollback procedure.

The ignored `test-v2.1.11/` directory contains the operational helpers, verified EFI/BCD backup, original USB-data backup, signed/unsigned boot kits, raw logs, and detailed private records. The public repository excludes these files, all signing certificates/keys, firmware binaries, machine identifiers and personal USB contents. A public clone alone cannot recreate the installed boot chain.

## Cleanup and regular sync

Run the [offline regression tests](docs/MAINTENANCE.md#offline-regression-tests) after changes to the benchmark or startup parser. They use simulated hardware and sample Windows events.

Completed disposable task artifacts are cleaned automatically after verification, preferably to the Recycle Bin. Active tools, source, reference inputs, user outputs, shared models and recovery backups are preserved. New scratch cleanup is limited to exact verified files in `.local/tmp/`; see [maintenance](docs/MAINTENANCE.md) and [AGENTS.md](AGENTS.md).

Regular sync runs locally at **09:15 America/New_York**. It fetches once and pushes validated public changes to `sync/gpu-project/review`. The same branch is reused, and a repeated run with the same files skips the push. To publish to protected `main`, open a pull request from the review branch and choose **Create a merge commit** so the published commits stay in the local history.

A per-project lock prevents overlapping runs. Sync checks both branches before refreshing results or recycling scratch files. It validates fetched commits before checkout and staged and unpublished files before push. It can fast-forward to a pull-request merge whose incoming commits contain exactly the local files. Unexpected review-branch commits, incoming executable or maintenance-policy changes, divergence, and unfinished Git operations require review.

Only files in `public-files.json` can be synced. The repository’s validation workflow runs **manually**. GitHub can run its separate CodeQL checks automatically. Local scheduled work requires this PC and the desktop app to be running. [OpenAI scheduled-task guidance](https://developers.openai.com/training/walkthroughs/scheduled-tasks).

## Upstream projects and licensing

- [physicsdolphin/nv-uefi-unlocker](https://github.com/physicsdolphin/nv-uefi-unlocker): the actual v2.1.11 implementation used in the tests.
- [J0s3f/nv-unlock-secureboot-esp](https://github.com/J0s3f/nv-unlock-secureboot-esp): shim/MOK and internal-ESP reference procedure.
- [JustAResearcher/gpu-unlock-ada](https://github.com/JustAResearcher/gpu-unlock-ada): the research project that prompted the investigation.

Original documentation and scripts here use the MIT license. Third-party firmware and executables are not redistributed; upstream licenses still apply.
