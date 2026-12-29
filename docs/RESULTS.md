# Results and validation limits

Both tests used one MSI Vector GP76 12UHSO with a 16 GB RTX 3080 Ti Laptop GPU. The configuration used Discrete Graphics, Secure Boot, BitLocker protection and Memory Integrity, with Windows Fast Startup disabled.

## December 28, 2026 follow-up

Short test on driver 621.47. Peak readings were 59 C and 190.14 W.

| Mode | Stock TFLOPS | Unlocked TFLOPS | Change |
| --- | ---: | ---: | ---: |
| FP16, first 10 per round | 36.63 | 50.94 | +39.1% |
| BF16 | Unavailable | 51.28 | Unavailable |
| Strict FP32 | Unavailable | 10.89 | Unavailable |

The stock test finished three FP16 rounds before a hardware thermal slowdown flag stopped the next mode. The flag appeared at 61°C and recurred at 62°C on a second attempt. The cause is unresolved. Only the completed FP16 rounds from the first attempt contribute to the stock column.

Before running the short unlocked test, we selected the first ten timed operations from each saved stock FP16 round. Both sides used ten warmups, the same matrix size, seed, runtime and driver, with NVIDIA power management set to Normal. The output sample hashes matched. The stock rounds continued for another 50 operations each, so cooling and total work differed. The +39.1% estimate describes short FP16 operations. It cannot establish a driver effect, sustained throughput or an application speedup.

The unlocked test passed its numerical checks in all three modes. No thermal slowdown or power brake was reported during that test. A brief power reading exceeded the reported 175 W maximum limit. The observed peak is a telemetry reading, and the duration of that draw is unknown. Longer tests remain paused. Both boot-path changes prompted for BitLocker recovery. The [protected baseline](results.json) remains the November run.

### Short mode in the public script

Each mode runs three rounds. FP16 and BF16 use ten warmups and ten timed multiplies per round. Strict FP32 uses two warmups and two timed multiplies. Each score is the median across the three round throughputs. The script stores the individual CUDA timings so an offline comparison can check the medians.

On Windows, `--short` samples AC status and NVML about every 40 ms. Before each round it waits at least seven seconds for eight recent samples at or below 54°C and below 55 W, with mean GPU utilization at or below 20%. It gives up after one minute. Cooling waits occur outside the CUDA event pairs.

The monitor stops at 60°C, on loss of AC, on hardware or thermal slowdown and power brake signals, on a change to the corresponding thermal or brake counters, or on stale or missing telemetry. It cannot interrupt an operation already submitted to the GPU. These checks do not enforce a wattage limit. The long mode retains its original workload.

### Reading a stopped run

For a new short test, `--save-stopped` enables a separate `.stopped.json` file if a monitored run fails. This option has no effect on the workload or temperature threshold. A failure before the monitor is available, an interrupted process, or an unwritable destination can leave no diagnostic.

- `phase`, `mode` and `round` locate the stop. A round number starts at one and is absent outside a round.
- `last_sample` includes the last available reading, even when it triggered the stop. Check `triggers` for all simultaneous signals. When the sensor fails or telemetry goes stale, the last reading can predate the failure. `changed_counters` names any detected thermal or power brake counter changes.
- `setup` records the workload and runtime once available. `driver_before` is the initial reading only. `completed_modes` preserves timings and numerical checks for modes that finished before the stop. A final monitor failure can leave all three modes here.

Keep these diagnostics private. Even a file with three completed modes has `status` set to `stopped` and cannot be used as a completed benchmark or a protected result. The historical December stock data came from a separate test procedure.

## November 8, 2026 baseline on driver 621.14

- Existing PyTorch 2.5.1+cu121 environment with the installed NVIDIA driver.
- `8192 x 8192` matrix multiplication, seed 1234, 10 warmup operations, 60 timed samples per round and three rounds per mode. The score is the median round throughput.
- TF32 disabled for the FP32 control and FP16/BF16 reduced-precision reductions disabled.
- Separate `128 x 128` operations checked against a CPU FP64 reference.
- Large outputs checked for finite values, and SHA256 of a `64 x 64` output sample matched stock for all three modes.
- AC power connected; desktop active and clocks not pinned. Stock and unlocked measurements necessarily came from different boots.

For a later build or driver, collect a fresh pair of raw reports under the same power and graphics settings. Use `Benchmark-Tensor.py --compare` to check that the GPU, driver, runtime, workload and output samples match before reading the percentage changes. Keep the build, boot conditions and raw reports with your private run records.

### Protected restart

| Mode | Stock TFLOPS | Unlocked TFLOPS | Gain |
| --- | ---: | ---: | ---: |
| FP16 | 45.1067 | 70.8980 | 57.18% |
| BF16 | 46.3900 | 80.2269 | 72.94% |
| Strict FP32 control | 14.1449 | 14.2845 | 0.99% |

The final benchmark peaked at 77.94 C and 175.77 W, with zero reported thermal-slowdown samples and no new GPU/WHEA warnings/errors during that boot's check. These measurements describe the observed short run, not a durability guarantee.

The protected restart began with BitLocker protection On, used the internal default entry with no USB or one-time override, and returned to Windows without a recovery prompt. Secure Boot, shim signature enforcement, BitLocker protection and Memory Integrity were verified afterward. Firmware `db` matched its pre-setup hash. Windows selected PCR 0/2/4/11 automatically for the custom chain.

## Limits

The loader's scrubber timed out and the loader proceeded, as in the earlier stock-Secure-Boot-off unlock test. The remaining transaction completed, selectors survived the firmware reset/handoff, and all DMA was released according to the log.

This does not validate every element of the large output against the CPU, every application, sleep/resume, long-duration stability, future drivers, anti-cheat compatibility, or other laptops. Application gains depend on how much work uses the affected tensor paths. No Windows register-readback driver was loaded for these checks.

Machine identifiers, raw EFI/BCD data, certificates, user paths, USB contents and private recovery records have been excluded from the [aggregate JSON](results.json).
