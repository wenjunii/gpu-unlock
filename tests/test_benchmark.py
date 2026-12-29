"""Exercise the benchmark and its stop conditions without CUDA, NVML or report files."""

import importlib.util
import io
import json
import sys
import unittest
from contextlib import nullcontext
from pathlib import Path
from unittest.mock import MagicMock, Mock, mock_open, patch


script = Path(__file__).resolve().parents[1] / "scripts" / "Benchmark-Tensor.py"
spec = importlib.util.spec_from_file_location("benchmark", script)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)

IDLE = (True, 49, 19.0, 6, 0)
GPU = "Test 3080 Ti Laptop"
TELEMETRY = f"{GPU}, bus, 100.00, P0, 49, 19, 0, 0, 0x242010de, 16384 MiB"


def input_report(data):
    path = Mock()
    path.open = mock_open(read_data=json.dumps(data))
    return path


def output_report(path):
    path.open.assert_called_once_with("x", encoding="utf-8")
    return json.loads(path.open.return_value.write.call_args.args[0])


class MonitorTests(unittest.TestCase):
    def test_worker_reports_combined_triggers(self):
        monitor = bench.ShortMonitor(lambda: (False, 60, 80.0, 25, 0xA0))
        monitor.position = ("timing", "fp16", 2)
        with patch.object(monitor.stop, "wait", side_effect=[False, True]):
            monitor.watch()
        monitor.position = ("counter_check", "fp16", 2)
        with self.assertRaisesRegex(RuntimeError, "Monitoring stopped"):
            monitor.check()
        data = monitor.diagnostic("current")
        self.assertEqual(data["phase"], "timing")
        self.assertEqual(data["last_sample"]["triggers"], [
            "software_thermal_slowdown", "hardware_power_brake", "ac_lost", "temperature_limit",
        ])

    def test_stale_telemetry_does_not_pass(self):
        monitor = bench.ShortMonitor(lambda: IDLE)
        with patch.object(bench.time, "monotonic", side_effect=[10, 12.01]):
            monitor.poll()
            with self.assertRaisesRegex(RuntimeError, "stale"):
                monitor.check()
        self.assertEqual(monitor.diagnostic("current")["reason"], "stale_telemetry")

    def test_diagnostic_option_requires_short_mode(self):
        args = ["benchmark", "--save-stopped", "--label", "current", "--output", "test.json"]
        self.assert_rejected_before_run(args, "requires --short")

    def test_missing_directory_blocks_gpu_work(self):
        args = ["benchmark", "--short", "--save-stopped", "--label", "current", "--output", "test.json"]
        with patch.object(Path, "is_dir", return_value=False):
            self.assert_rejected_before_run(args, "Output directory")

    def test_existing_diagnostic_blocks_gpu_work(self):
        args = ["benchmark", "--short", "--save-stopped", "--label", "current", "--output", "test.json"]
        with patch.object(Path, "exists", autospec=True, side_effect=lambda path: path.name == "test.stopped.json"):
            self.assert_rejected_before_run(args, "diagnostic already exists")

    def assert_rejected_before_run(self, args, message):
        with patch.object(sys, "argv", args), \
                patch.object(sys, "stderr", new_callable=io.StringIO) as err, \
                patch.object(bench, "run_benchmark") as run:
            with self.assertRaises(SystemExit):
                bench.main()
            self.assertIn(message, err.getvalue())
            run.assert_not_called()


class BenchmarkTests(unittest.TestCase):
    def setUp(self):
        # Exercise the real measurement loop with deterministic timing and no devices.
        torch = MagicMock()
        torch.__version__ = "test"
        torch.testing.assert_close = Mock()
        torch.version.cuda = "test"
        torch.cuda.device_count.return_value = 1
        torch.cuda.is_available.return_value = True
        torch.isfinite.return_value.all.return_value.item.return_value = True
        torch.cuda.get_device_name.return_value = GPU
        torch.cuda.Event.return_value.elapsed_time.return_value = 20.0
        observed = (torch.randn() @ torch.randn_like()).cpu().double()
        reference = torch.randn().cpu().double() @ torch.randn_like().cpu().double()
        (observed - reference).abs().max().item.return_value = 0.0
        torch.empty_like()[:64, :64].float().cpu().contiguous().numpy().tobytes.return_value = b"sample"
        self.sample = Mock(return_value=IDLE)
        self.counters = Mock(return_value={"HW Thermal Slowdown": "0"})
        self.output, self.stopped = Mock(), Mock()
        self.output.open = mock_open()
        self.stopped.open = mock_open()
        for replacement in (
            patch.dict(sys.modules, {"torch": torch}),
            patch.object(bench, "telemetry", return_value=TELEMETRY),
            patch.object(bench, "windows_sensors", return_value=nullcontext(self.sample)),
            patch.object(bench, "slowdown_counters", self.counters),
            patch.object(bench.ShortMonitor, "cool", autospec=True, side_effect=lambda m: m.poll()),
            patch.object(bench.ShortMonitor, "watch"),  # Poll synchronously at round boundaries.
            patch.object(bench.time, "sleep"),
            patch.object(sys, "stdout", new_callable=io.StringIO),
            patch.object(sys, "stderr", new_callable=io.StringIO),
        ):
            replacement.start()
            self.addCleanup(replacement.stop)

    def run_short(self):
        bench.run_benchmark("current", self.output, short=True, stopped_path=self.stopped)

    def test_complete_report_and_strict_comparison(self):
        self.run_short()
        self.stopped.open.assert_not_called()
        report = output_report(self.output)
        self.assertEqual(report["samples_per_round_by_mode"], bench.SHORT_COUNTS)
        original = input_report(report)
        table = bench.compare_reports(original, input_report(report), table=True)
        self.assertIn("18/18", table)
        report["modes"]["fp16"]["timings_ms"][0][0] = -1
        with self.assertRaisesRegex(ValueError, "positive finite"):
            bench.compare_reports(original, input_report(report))

    def test_stop_during_bf16_preserves_only_checked_fp16(self):
        self.sample.side_effect = [IDLE] * 4 + [(True, 59, 103.5, 50, 0x48)]
        with self.assertRaisesRegex(RuntimeError, "hardware_thermal_slowdown"):
            self.run_short()
        self.output.open.assert_not_called()
        data = output_report(self.stopped)
        self.assertEqual((data["status"], data["mode"], data["round"]), ("stopped", "bf16", 1))
        self.assertEqual(data["phase"], "cooling")
        self.assertEqual(data["peak_w"], 103.5)
        self.assertEqual(data["last_sample"]["triggers"], ["hardware_slowdown", "hardware_thermal_slowdown"])
        self.assertEqual(data["setup"]["driver_before"], "100.00")
        self.assertNotIn("telemetry_before", data)
        self.assertNotIn("bus", json.dumps(data))
        self.assertEqual(list(data["completed_modes"]), ["fp16"])
        self.assertEqual(len(data["completed_modes"]["fp16"]["timings_ms"]), 3)
        with self.assertRaisesRegex(ValueError, "stopped-run diagnostic"):
            bench.read_report(input_report(data), "Baseline")

    def test_counter_change_after_all_modes_still_rejects_run(self):
        self.counters.side_effect = [self.counters.return_value] * 10 + [{"HW Thermal Slowdown": "1"}]
        with self.assertRaisesRegex(RuntimeError, "HW Thermal Slowdown"):
            self.run_short()
        self.output.open.assert_not_called()
        data = output_report(self.stopped)
        self.assertEqual(data["phase"], "final_checks")
        self.assertEqual(data["changed_counters"], ["HW Thermal Slowdown"])
        self.assertEqual(len(data["completed_modes"]), 3)
        with self.assertRaisesRegex(ValueError, "stopped-run diagnostic"):
            bench.read_report(input_report(data), "Candidate")

    def test_sensor_exception_is_redacted(self):
        self.sample.side_effect = RuntimeError("private-marker")
        with self.assertRaisesRegex(RuntimeError, "private-marker"):
            self.run_short()
        data = output_report(self.stopped)
        self.assertEqual(data["reason"], "sensor_error")
        self.assertIsNone(data["last_sample"])
        self.assertIsNone(data["peak_c"])
        self.assertIsNone(data["peak_w"])
        self.assertNotIn("private-marker", json.dumps(data))

    def test_failed_numerical_check_excludes_the_mode(self):
        sys.modules["torch"].isfinite.return_value.all.return_value.item.side_effect = [True, False]
        with self.assertRaisesRegex(RuntimeError, "non-finite"):
            self.run_short()
        data = output_report(self.stopped)
        self.assertEqual((data["mode"], data["phase"]), ("bf16", "numerical_check"))
        self.assertEqual(list(data["completed_modes"]), ["fp16"])
        self.output.open.assert_not_called()

    def test_existing_diagnostic_does_not_mask_temperature_stop(self):
        self.sample.return_value = (True, 60, 55, 7, 0)
        self.stopped.open.side_effect = FileExistsError()
        with self.assertRaisesRegex(RuntimeError, "temperature_limit"):
            self.run_short()
        self.output.open.assert_not_called()
        self.stopped.open.assert_called_once_with("x", encoding="utf-8")

    def test_ac_loss_writes_nothing_by_default(self):
        self.sample.return_value = (False, 45, 17, 5, 0)
        with patch.object(bench, "save_report") as save:
            with self.assertRaisesRegex(RuntimeError, "ac_lost"):
                bench.run_benchmark("current", self.output, short=True)
            save.assert_not_called()

    def test_legacy_comparison_rejects_different_workload_and_driver(self):
        bench.run_benchmark("stock", self.output)
        report = output_report(self.output)
        original = input_report(report)
        for mode in report["modes"].values():
            del mode["timings_ms"]
        result = bench.compare_reports(original, input_report(report))
        self.assertEqual(result["modes"]["fp16"]["change_percent"], 0)
        with self.assertRaisesRegex(ValueError, "samples_per_round"):
            bench.compare_reports(original, input_report(dict(report, samples_per_round=10)))
        for field in ("telemetry_before", "telemetry_after"):
            report[field] = TELEMETRY.replace("100.00", "101.00")
        with self.assertRaisesRegex(ValueError, "driver_version"):
            bench.compare_reports(original, input_report(report))


if __name__ == "__main__":
    unittest.main()
