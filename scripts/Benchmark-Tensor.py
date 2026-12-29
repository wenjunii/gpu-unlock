"""Run a matched CUDA GEMM benchmark or compare two saved reports on the CPU."""

import argparse
import ctypes
import csv
import hashlib
import json
import math
import os
import re
import statistics
import subprocess
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

RUN_LABELS = ("stock", "unlocked", "current")
MODES = ("fp16", "bf16", "fp32_control")
SHORT_COUNTS = {"fp16": 10, "bf16": 10, "fp32_control": 2}
MATCHED_FIELDS = (
    "gpu", "torch", "cuda", "shape", "warmups", "samples_per_round",
    "rounds", "seed", "tf32", "reduced_precision_reductions",
)
LEGACY_TELEMETRY_FIELDS = (
    "name", "pci.bus_id", "driver_version", "pstate", "temperature.gpu",
    "power.draw", "clocks.sm", "memory.used",
)
TELEMETRY_FIELDS = LEGACY_TELEMETRY_FIELDS + ("pci.device_id", "memory.total")


def report_gpu_metadata(report, role):
    snapshots = []
    for phase in ("telemetry_before", "telemetry_after"):
        snapshot = report.get(phase)
        if not isinstance(snapshot, str):
            raise ValueError(f"{role} report is missing {phase}.")
        rows = csv.reader(snapshot.splitlines(), skipinitialspace=True)
        matching_gpus = [
            dict(zip(TELEMETRY_FIELDS, row)) for row in rows
            if len(row) >= 3 and row[0].strip() == report["gpu"]
        ]
        if len(matching_gpus) != 1:
            raise ValueError(f"{role} report needs one identifiable GPU driver in {phase}.")
        gpu = matching_gpus[0]
        driver = gpu["driver_version"].strip()
        if not re.fullmatch(r"\d+(?:\.\d+)+", driver):
            raise ValueError(f"{role} report needs a readable driver version in {phase}.")

        # NVIDIA reports the device ID followed by the vendor ID.
        pci = re.fullmatch(r"0x([0-9a-f]{4})([0-9a-f]{4})", gpu.get("pci.device_id", "").strip(), re.I)
        vram = re.fullmatch(r"([0-9]{1,9})\s+MiB", gpu.get("memory.total", "").strip())
        snapshots.append({
            "driver_version": driver,
            "pci_id": f"{pci[2]}:{pci[1]}".lower() if pci else None,
            "vram_mib": (int(vram[1]) or None) if vram else None,
        })

    before, after = snapshots
    metadata = {}
    incomplete = set()
    for field, value in before.items():
        if value is not None and after[field] is not None and value != after[field]:
            raise ValueError(f"{role} report shows a change in {field} during the run.")
        # A single reading can contradict the other run even when it cannot
        # establish a match on its own.
        if value is None or after[field] is None:
            incomplete.add(field)
        observed = value if value is not None else after[field]
        if observed is not None:
            metadata[field] = observed
    return metadata, incomplete


def positive_number(value, description):
    message = f"{description} must be a positive finite number."
    if type(value) not in (int, float):
        raise ValueError(message)
    try:
        number = float(value)
    except OverflowError as error:
        raise ValueError(message) from error
    if not math.isfinite(number) or number <= 0:
        raise ValueError(message)
    return number


def gemm_tflops(shape, median_ms):
    return 2 * math.prod(shape) / (median_ms / 1000) / 1e12


@dataclass(frozen=True)
class ModeResult:
    median: float
    sample_hash: str
    minimum: float
    maximum: float
    timed_rounds: int


def read_mode(mode, round_count, shape, description, sample_count=None):
    if not isinstance(mode, dict):
        raise ValueError(f"{description} results are incomplete.")
    if mode.get("small_gemm_check_passed") is not True or mode.get("large_gemm_finite") is not True:
        raise ValueError(f"{description} needs passing numerical checks.")
    sample_hash = mode.get("output_sample_sha256")
    if not isinstance(sample_hash, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", sample_hash):
        raise ValueError(f"{description} needs a valid SHA-256 sample hash.")

    rounds = mode.get("rounds")
    if not isinstance(rounds, list) or len(rounds) != round_count:
        raise ValueError(f"{description} has an incomplete round count.")
    if "timings_ms" in mode:
        timings = mode["timings_ms"]
        if not isinstance(timings, list) or len(timings) != round_count:
            raise ValueError(f"{description} has incomplete timing data.")
    round_rates = []
    timed_rounds = 0
    for index, result in enumerate(rounds, start=1):
        context = f"{description} round {index}"
        if not isinstance(result, dict):
            raise ValueError(f"{context} has an invalid result.")
        rate = positive_number(result.get("tflops"), f"{context} TFLOPS")
        round_rates.append(rate)
        if "timings_ms" in mode:
            values = timings[index - 1]
            if not isinstance(values, list) or not values or (
                sample_count is not None and len(values) != sample_count
            ):
                raise ValueError(f"{context} has an unexpected sample count.")
            observed = statistics.median(positive_number(x, f"{context} sample") for x in values)
            saved = positive_number(result.get("median_ms"), f"{context} median_ms")
            if not math.isclose(observed, saved, rel_tol=1e-9):
                raise ValueError(f"{context} median_ms differs from the raw samples.")
        # Older reports can contain rates alone. Check every timing we do have.
        if "median_ms" in result:
            elapsed = positive_number(result["median_ms"], f"{context} median_ms")
            try:
                expected = gemm_tflops(shape, elapsed)
            except (OverflowError, ZeroDivisionError) as error:
                raise ValueError(f"{context} timing is outside the numeric range.") from error
            if not math.isclose(rate, expected, rel_tol=1e-9):
                raise ValueError(f"{context} TFLOPS does not match the matrix shape and median_ms.")
            timed_rounds += 1

    median = positive_number(mode.get("median_tflops"), f"{description} median TFLOPS")
    if not math.isclose(median, statistics.median(round_rates), rel_tol=1e-9):
        raise ValueError(f"{description} median TFLOPS differs from the recorded rounds.")
    return ModeResult(median, sample_hash.lower(), min(round_rates), max(round_rates), timed_rounds)


def read_counts(report, field, minimum, role):
    """Normalize old uniform counts and new per-mode counts without guessing."""
    key = field + "_by_mode"
    if (field in report) == (key in report):
        raise ValueError(f"{role} report needs exactly one of {field} or {key}.")
    counts = report[key] if key in report else dict.fromkeys(MODES, report[field])
    if not isinstance(counts, dict) or set(counts) != set(MODES) or any(
        type(count) is not int or count < minimum for count in counts.values()
    ):
        raise ValueError(f"{role} report requires valid {field} counts.")
    return counts


def read_report(path, role):
    try:
        with path.open(encoding="utf-8-sig") as handle:
            report = json.load(handle)
    except (OSError, ValueError) as error:
        raise ValueError(f"{role} report could not be read as JSON.") from error
    if not isinstance(report, dict) or report.get("label") not in RUN_LABELS:
        raise ValueError(f"{role} file needs a benchmark report with a valid run label.")
    for field in ("gpu", "torch", "cuda"):
        value = report.get(field)
        if not isinstance(value, str) or not value.strip():
            raise ValueError(f"{role} report is missing {field}.")
    shape = report.get("shape")
    if not isinstance(shape, list) or len(shape) != 3:
        raise ValueError(f"{role} report needs three matrix dimensions.")
    if any(type(dimension) is not int or dimension <= 0 for dimension in shape):
        raise ValueError(f"{role} report requires positive integer matrix dimensions.")
    if type(report.get("rounds")) is not int or report["rounds"] < 1:
        raise ValueError(f"{role} report requires a valid rounds count.")
    warmups = read_counts(report, "warmups", 0, role)
    samples = read_counts(report, "samples_per_round", 1, role)
    if type(report.get("seed")) is not int:
        raise ValueError(f"{role} report requires an integer seed.")
    for field in ("tf32", "reduced_precision_reductions"):
        if report.get(field) is not False:
            raise ValueError(f"{role} report requires {field} to be disabled.")

    setup = {field: report[field] for field in MATCHED_FIELDS if field in report}
    # Preserve the scalar JSON fields for legacy, uniform reports.
    for key, counts in (("warmups", warmups), ("samples_per_round", samples)):
        setup[key] = counts["fp16"] if len(set(counts.values())) == 1 else counts
    gpu_metadata, incomplete = report_gpu_metadata(report, role)
    setup.update(gpu_metadata)
    raw_modes = report.get("modes")
    if not isinstance(raw_modes, dict) or set(raw_modes) != set(MODES):
        raise ValueError(f"{role} report needs FP16, BF16, and FP32 control results.")
    modes = {}
    for mode in MODES:
        modes[mode] = read_mode(raw_modes[mode], report["rounds"], shape, f"{role} {mode}", samples[mode])
    return report["label"], setup, modes, incomplete


def compare_reports(baseline_path, candidate_path, *, table=False):
    baseline_label, baseline_setup, baseline_modes, baseline_incomplete = read_report(baseline_path, "Baseline")
    candidate_label, candidate_setup, candidate_modes, candidate_incomplete = read_report(candidate_path, "Candidate")
    shared_setup = {
        field: value for field, value in baseline_setup.items() if field in candidate_setup
    }
    mismatched_fields = [
        field for field, value in shared_setup.items() if value != candidate_setup[field]
    ]
    if mismatched_fields:
        raise ValueError(f"Benchmark settings differ in {', '.join(mismatched_fields)}.")
    for field in baseline_incomplete | candidate_incomplete:
        shared_setup.pop(field, None)

    modes = {}
    for mode in MODES:
        baseline = baseline_modes[mode]
        candidate = candidate_modes[mode]
        if baseline.sample_hash != candidate.sample_hash:
            raise ValueError(f"The output sample hash differs for {mode}.")
        change_percent = (candidate.median / baseline.median - 1) * 100
        if not math.isfinite(change_percent):
            raise ValueError(f"The throughput change is outside the numeric range for {mode}.")
        modes[mode] = {
            "baseline_tflops": baseline.median,
            "candidate_tflops": candidate.median,
            "change_percent": change_percent,
            "sample_hash_matched": True,
        }
    comparison = {
        "baseline_label": baseline_label,
        "candidate_label": candidate_label,
        "setup": shared_setup,
        "modes": modes,
    }
    if table:
        return comparison_table(comparison, baseline_modes, candidate_modes)
    return comparison


def comparison_table(comparison, baseline_modes, candidate_modes):
    def rate_range(result):
        return f"{result.median:.2f} [{result.minimum:.2f}, {result.maximum:.2f}]"

    setup = comparison["setup"]
    pci_id = setup.get("pci_id", "unavailable")
    vram = f"{setup['vram_mib']} MiB" if "vram_mib" in setup else "unavailable"
    lines = [
        f"{setup['gpu']} | Driver {setup['driver_version']}",
        f"PCI ID {pci_id} | VRAM {vram} | {setup['rounds']} rounds per mode",
        f"Baseline ({comparison['baseline_label']}) vs candidate ({comparison['candidate_label']})",
        "TFLOPS shown as median [min, max] across rounds",
        "",
        f"{'Mode':<13} {'Baseline':>22} {'Candidate':>22} {'Change':>9}",
    ]
    timed_rounds = 0
    for mode in MODES:
        baseline = baseline_modes[mode]
        candidate = candidate_modes[mode]
        timed_rounds += baseline.timed_rounds + candidate.timed_rounds
        change = comparison["modes"][mode]["change_percent"]
        name = mode.upper().replace("_CONTROL", " control")
        lines.append(f"{name:<13} {rate_range(baseline):>22} {rate_range(candidate):>22} {change:>+8.2f}%")

    total_rounds = 2 * len(MODES) * setup["rounds"]
    lines.append("")
    lines.append(f"Timings checked for {timed_rounds}/{total_rounds} rounds. All sample hashes matched.")
    return "\n".join(lines)


def telemetry():
    for fields in (TELEMETRY_FIELDS, LEGACY_TELEMETRY_FIELDS):
        result = subprocess.run(
            ["nvidia-smi", f"--query-gpu={','.join(fields)}", "--format=csv,noheader"],
            capture_output=True, text=True,
        )
        if result.returncode == 0:
            return result.stdout.strip()
    result.check_returncode()


@contextmanager
def windows_sensors():
    """Use Windows AC status and NVIDIA's installed NVML. No driver writes."""
    if os.name != "nt":
        raise RuntimeError("--short requires Windows AC status and NVML.")
    nvml = ctypes.WinDLL("nvml.dll", winmode=0x800)  # System32 only
    device = ctypes.c_void_p()

    def call(name, *args):
        status = getattr(nvml, name)(*args)
        if status:
            raise RuntimeError(f"{name} failed with NVML status {status}.")

    def read(name, *args, kind=ctypes.c_uint):
        value = kind()
        call("nvmlDeviceGet" + name, device, *args, ctypes.byref(value))
        return value.value

    def sample():
        power = (ctypes.c_ubyte * 12)()  # SYSTEM_POWER_STATUS
        if not ctypes.windll.kernel32.GetSystemPowerStatus(ctypes.byref(power)):
            raise RuntimeError("AC status unavailable.")
        usage = (ctypes.c_uint * 2)()
        call("nvmlDeviceGetUtilizationRates", device, ctypes.byref(usage))
        return (power[0] == 1, read("Temperature", 0), read("PowerUsage") / 1000,
                usage[0], read("CurrentClocksThrottleReasons", kind=ctypes.c_uint64))

    call("nvmlInit_v2")
    try:
        count = ctypes.c_uint()
        call("nvmlDeviceGetCount_v2", ctypes.byref(count))
        if count.value != 1:
            raise RuntimeError("Short mode requires exactly one physical NVIDIA GPU.")
        call("nvmlDeviceGetHandleByIndex_v2", 0, ctypes.byref(device))
        yield sample
    finally:
        call("nvmlShutdown")


def slowdown_counters():
    result = subprocess.run(["nvidia-smi", "-q", "-d", "PERFORMANCE"],
                            capture_output=True, text=True, check=True, timeout=10)
    counters = dict(re.findall(
        r"^\s*(HW Thermal Slowdown|SW Thermal Slowdown|HW Power Braking)\s*:\s*(\d+) us\s*$",
        result.stdout, re.MULTILINE,
    ))
    if len(counters) != 3:
        raise RuntimeError("Thermal and power brake counters unavailable.")
    return counters


class ShortMonitor:
    # NVML hardware slowdown, software/hardware thermal slowdown and power brake.
    STOP_REASONS = 0x08 | 0x20 | 0x40 | 0x80

    def __init__(self, sample):
        self.sample = sample
        self.stop = threading.Event()
        self.error = None
        self.peak_c = self.peak_w = self.count = 0
        self.latest = ()
        self.last_read = 0

    def poll(self):
        ac, temp, watts, usage, reasons = self.sample()
        if not ac or temp >= 60 or reasons & self.STOP_REASONS:
            raise RuntimeError(f"Short run stopped (AC={ac}, {temp} C, clock flags {reasons:#x}).")
        self.peak_c = max(self.peak_c, temp)
        self.peak_w = max(self.peak_w, watts)
        self.count += 1
        self.last_read = time.monotonic()
        self.latest = (*self.latest[-7:], (self.last_read, temp, watts, usage))

    def watch(self):
        try:
            while not self.stop.wait(0.04):
                self.poll()
        except Exception as error:
            self.error = error

    def check(self):
        if self.error is not None:
            raise RuntimeError(f"Monitoring stopped: {self.error}") from self.error
        if time.monotonic() - self.last_read > 2:
            raise RuntimeError("GPU telemetry is stale.")

    def cool(self):
        start = time.monotonic()
        while time.monotonic() - start < 60:
            self.check()
            recent = self.latest
            if (time.monotonic() - start >= 7 and len(recent) == 8
                    and all(t >= start and c <= 54 and w < 55 for t, c, w, _ in recent)
                    and statistics.mean(u for _, _, _, u in recent) <= 20):
                return
            time.sleep(0.15)
        raise RuntimeError("GPU did not cool or background load remained high.")

    def check_counters(self):
        if slowdown_counters() != self.before:
            raise RuntimeError("A thermal or power brake counter changed.")
        self.check()

    @contextmanager
    def active(self):
        self.before = slowdown_counters()
        self.poll()
        worker = threading.Thread(target=self.watch, daemon=True)
        worker.start()
        try:
            yield
            time.sleep(1)
            self.check_counters()
        finally:
            self.stop.set()
            worker.join()
        self.check()


def run_benchmark(run_label, output, *, short=False):
    if short:
        with windows_sensors() as sample:
            monitor = ShortMonitor(sample)
            with monitor.active():
                report = measure(run_label, monitor)
            report["monitor"] = dict(samples=monitor.count, peak_c=monitor.peak_c,
                                     peak_w=monitor.peak_w, stop_c=60)
    else:
        report = measure(run_label)
    # Never leave a success report when a guard or final check failed.
    with output.open("x", encoding="utf-8") as handle:
        json.dump(report, handle, indent=2, allow_nan=False)
    print(f"Saved {output}", flush=True)


def measure(run_label, monitor=None):
    import torch

    if not torch.cuda.is_available():
        raise RuntimeError("The existing PyTorch installation cannot use CUDA.")
    if torch.cuda.device_count() != 1:
        raise RuntimeError("Expected exactly one CUDA GPU; select the intended GPU first.")
    if "3080 Ti Laptop" not in torch.cuda.get_device_name(0):
        raise RuntimeError("Unexpected GPU; refusing to benchmark another device.")

    torch.backends.cuda.matmul.allow_tf32 = False
    torch.backends.cuda.matmul.allow_fp16_reduced_precision_reduction = False
    torch.backends.cuda.matmul.allow_bf16_reduced_precision_reduction = False
    n, warmups, samples, rounds = 8192, 10, 60, 3
    report = {
        "label": run_label,
        "utc": datetime.now(timezone.utc).isoformat(),
        "torch": torch.__version__,
        "cuda": torch.version.cuda,
        "gpu": torch.cuda.get_device_name(0),
        "shape": [n, n, n],
        "warmups": warmups,
        "samples_per_round": samples,
        "rounds": rounds,
        "seed": 1234,
        "tf32": False,
        "reduced_precision_reductions": False,
        "telemetry_before": telemetry(),
        "modes": {},
        "validation_scope": "CPU FP64 reference on a separate 128x128 GEMM; "
                            "finite check and sample hash for the large GEMM.",
    }

    if monitor:
        for key in ("warmups", "samples_per_round"):
            del report[key]
            report[key + "_by_mode"] = SHORT_COUNTS

    for label, dtype, tolerance in [
        ("fp16", torch.float16, 0.005),
        ("bf16", torch.bfloat16, 0.04),
        ("fp32_control", torch.float32, 0.0001),
    ]:
        if monitor:
            monitor.check()
            warmups = samples = SHORT_COUNTS[label]
        torch.manual_seed(1234)
        small_a = torch.randn(128, 128, device="cuda", dtype=dtype)
        small_b = torch.randn_like(small_a)
        observed = (small_a @ small_b).cpu().double()
        reference = small_a.cpu().double() @ small_b.cpu().double()
        torch.testing.assert_close(observed, reference, rtol=tolerance, atol=tolerance)
        max_abs_error = (observed - reference).abs().max().item()
        del small_a, small_b, observed, reference

        torch.manual_seed(1234)
        a = torch.randn(n, n, device="cuda", dtype=dtype)
        b = torch.randn_like(a)
        c = torch.empty_like(a)
        round_results, timings = [], []
        for round_index in range(rounds):
            if monitor:
                monitor.cool()
            for _ in range(warmups):
                if monitor:
                    monitor.check()
                torch.mm(a, b, out=c)
            torch.cuda.synchronize()
            milliseconds = []
            start = torch.cuda.Event(enable_timing=True)
            end = torch.cuda.Event(enable_timing=True)
            for _ in range(samples):
                if monitor:
                    monitor.check()
                start.record()
                torch.mm(a, b, out=c)
                end.record()
                end.synchronize()
                milliseconds.append(start.elapsed_time(end))
            if monitor:
                monitor.check_counters()
            timings.append(milliseconds)
            median_ms = statistics.median(milliseconds)
            tflops = gemm_tflops(report["shape"], median_ms)
            round_results.append({"median_ms": median_ms, "tflops": tflops})
            print(f"{label} round {round_index + 1}: {tflops:.2f} TFLOPS", flush=True)

        if not torch.isfinite(c).all().item():
            raise RuntimeError(f"{label}: non-finite large-GEMM output")
        sample_bytes = c[:64, :64].float().cpu().contiguous().numpy().tobytes()
        report["modes"][label] = {
            "rounds": round_results,
            "timings_ms": timings,
            "median_tflops": statistics.median(r["tflops"] for r in round_results),
            "small_gemm_max_abs_error": max_abs_error,
            "small_gemm_check_passed": True,
            "large_gemm_finite": True,
            "output_sample_sha256": hashlib.sha256(sample_bytes).hexdigest(),
        }
        del a, b, c
        torch.cuda.empty_cache()

    report["telemetry_after"] = telemetry()
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--label", choices=RUN_LABELS, help="Label a new CUDA benchmark.")
    parser.add_argument("--output", type=Path, help="Write a new raw benchmark report.")
    parser.add_argument("--short", action="store_true",
                        help="Use short Windows rounds with AC, cooling and slowdown checks.")
    parser.add_argument(
        "--compare", type=Path, nargs=2, metavar=("BASELINE", "CANDIDATE"),
        help="Compare two raw benchmark reports using only the Python standard library.",
    )
    parser.add_argument(
        "--table", action="store_true",
        help="Show medians, round ranges and timing coverage for --compare.",
    )
    args = parser.parse_args()
    if args.table and args.compare is None:
        parser.error("--table requires --compare BASELINE CANDIDATE.")
    if args.compare is not None:
        if args.short:
            parser.error("--short is only for a new benchmark.")
        if args.label is not None or args.output is not None:
            parser.error("Use --compare without --label or --output.")
        try:
            comparison = compare_reports(*args.compare, table=args.table)
        except (ValueError, csv.Error) as error:
            parser.error(str(error))
        print(comparison if args.table else json.dumps(comparison, indent=2, allow_nan=False))
        return

    if args.label is None or args.output is None:
        parser.error("A new benchmark requires --label and --output.")
    if args.output.exists():
        parser.error("Output already exists. Choose a new filename.")
    try:
        run_benchmark(args.label, args.output, short=args.short)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Benchmark stopped: {error}\n")


if __name__ == "__main__":
    main()
