import contextlib
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest


SPEC = importlib.util.spec_from_file_location(
    "check_benchmarks", Path(__file__).resolve().parents[1] / "check_benchmarks.py")
gates = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gates)

APP = """\
APP_BENCHMARK name=cold_launch_to_populated_sidebar_fixture p50_ms=1
APP_BENCHMARK name=selection_to_detail p95_ms=1
APP_BENCHMARK name=selection_to_render_memory p95_ms=1
APP_BENCHMARK name=selection_to_render_disk p95_ms=1
APP_BENCHMARK name=selection_to_render_cold p95_ms=1
APP_MEMORY name=repeated_selection delta_bytes=100
"""
CONTROLS = {"app_list_search_full_rebuild", "update_repository_catalog_decode"}
COMPLEXITY = "BENCHMARK_CONFIGURATION configuration=Release samples=30\n" + "".join(
    f"BENCHMARK name={name} p95_ms={2 if name in CONTROLS else 1} "
    f"iterations=30 checksum={work * 30} min_ms=0.5 median_ms=1 avg_ms=1 max_ms=50\n"
    for name, work in gates.COMPLEXITY_WORK_PER_SAMPLE.items()
)


class BenchmarkGateTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.report = self.root / "report.txt"
        self.log = self.root / "report.log"
        self.log.write_text("")
        self.baseline = self.root / "baseline.txt"
        self.baseline.write_text(APP)

    def check(self, text=APP, mode="app"):
        self.report.write_text(text)
        with contextlib.redirect_stdout(io.StringIO()):
            return gates.check(mode, self.report, log=self.log, baseline=self.baseline)

    def test_valid_reports_pass(self):
        self.assertTrue(self.check())
        self.assertTrue(self.check(COMPLEXITY, "complexity"))
        self.assertTrue(self.check(mode="compare"))
        self.baseline.write_text(APP.replace("APP_", "MIGRATION_"))
        self.assertTrue(self.check(mode="compare"))

    def test_missing_malformed_nonfinite_and_negative_metrics_are_errors(self):
        for value in ("", "oops", "nan", "inf", "-1"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.check(APP.replace("p50_ms=1", "p50_ms=" + value))
        with self.assertRaises(ValueError):
            self.check(APP.replace("p50_ms=1", "median_ms=1"))
        with self.assertRaises(ValueError):
            self.check("\n".join(APP.splitlines()[1:]))
        with self.assertRaises(ValueError):
            self.check(COMPLEXITY.replace("p95_ms=1", "p95_ms=invalid", 1), "complexity")

    def test_duplicate_measurements_are_errors(self):
        with self.assertRaises(ValueError):
            self.check(APP + APP.splitlines()[0])
        with self.assertRaises(ValueError):
            self.check(APP.replace("p50_ms=1", "p50_ms=1 p50_ms=2"))

    def test_complexity_comparison_rejects_unpaired_or_different_work(self):
        self.baseline.write_text(COMPLEXITY)
        self.report.write_text(COMPLEXITY.replace("median_ms=1", "median_ms=0.75"))
        with contextlib.redirect_stdout(io.StringIO()) as output:
            gates.compare_complexity([self.baseline], [self.report])
        self.assertIn("-25.00%", output.getvalue())
        # The leading result can arrive over 2,000 times faster and still take time.
        self.report.write_text(COMPLEXITY.replace(
            "min_ms=0.5 median_ms=1", "min_ms=0.0004 median_ms=0.00049", 1))
        with contextlib.redirect_stdout(io.StringIO()) as output:
            gates.compare_complexity([self.baseline], [self.report])
        self.assertIn("-99.95%", output.getvalue())
        with self.assertRaises(ValueError):
            gates.compare_complexity([self.baseline, self.report], [self.report])
        with self.assertRaises(ValueError):
            gates.compare_complexity([self.baseline], [self.baseline])
        self.report.write_text(COMPLEXITY + COMPLEXITY.splitlines()[1].replace(
            "app_data_store_update_batch", "extra_work"))
        with self.assertRaises(ValueError):
            gates.compare_complexity([self.baseline], [self.report])

    def test_partial_or_incomparable_workloads_cannot_pass_as_faster(self):
        for report in (
            COMPLEXITY.replace("configuration=Release", "configuration=Debug"),
            COMPLEXITY.replace("iterations=30", "iterations=29", 1),
            COMPLEXITY.replace("checksum=15000", "checksum=14999"),
            COMPLEXITY.replace("checksum=7500", "checksum=0"),
            COMPLEXITY.replace("checksum=30000", "checksum=nan", 1),
            COMPLEXITY.replace("checksum=73140", "checksum=73139", 1),
            COMPLEXITY.replace("checksum=30000", "checksum=30", 1),
            COMPLEXITY.replace("app_list_search_typing", "unexpected_fixture"),
            COMPLEXITY.replace("median_ms=1", "median_ms=5", 1),
            COMPLEXITY.replace("avg_ms=1", "avg_ms=nan", 1),
            COMPLEXITY.replace("min_ms=0.5", "min_ms=3", 1),
            COMPLEXITY.replace("max_ms=50", "max_ms=0.5", 1),
        ):
            with self.subTest(report=report), self.assertRaises(ValueError):
                self.check(report, "complexity")

    def test_absolute_and_relative_budgets_are_enforced(self):
        self.assertFalse(self.check(APP.replace(
            "selection_to_render_cold p95_ms=1",
            "selection_to_render_cold p95_ms=101")))
        self.assertFalse(self.check(COMPLEXITY.replace(
            "app_data_store_update_batch p95_ms=1", "app_data_store_update_batch p95_ms=41"),
            "complexity"))
        self.assertFalse(self.check(COMPLEXITY.replace(
            "app_list_search_refilter p95_ms=1", "app_list_search_refilter p95_ms=1.5"),
            "complexity"))
        self.assertFalse(self.check(APP.replace("p50_ms=1", "p50_ms=1.1504"), "compare"))

    def test_zero_comparison_baseline_is_an_error(self):
        self.baseline.write_text(APP.replace("p50_ms=1", "p50_ms=0"))
        with self.assertRaises(ValueError):
            self.check(mode="compare")
        with self.assertRaises(ValueError):
            self.check(COMPLEXITY.replace("p95_ms=1", "p95_ms=0")
                       .replace("p95_ms=2", "p95_ms=0"), "complexity")

    def test_missing_log_cannot_pass_and_runtime_warnings_fail(self):
        self.log.unlink()
        for mode in ("app", "compare"):
            with self.subTest(mode=mode), self.assertRaises(FileNotFoundError):
                self.check(mode=mode)
        for warning in ("reentrant operation in its NSTableView delegate",
                        "Publishing changes from within view updates"):
            self.log.write_text(warning)
            self.assertFalse(self.check())
            self.assertFalse(self.check(mode="compare"))

    def test_memory_checks_all_samples_and_allows_reduction(self):
        self.assertFalse(self.check(APP.replace("delta_bytes=100", "delta_bytes=25165825")))
        self.assertFalse(self.check(APP.replace("delta_bytes=100", "delta_bytes=25165825")
                                   + "APP_MEMORY name=repeated_selection_2 delta_bytes=0\n"))
        self.assertTrue(self.check(APP.replace("delta_bytes=100", "delta_bytes=-100")))
        with self.assertRaises(ValueError):
            self.check(APP.replace("delta_bytes=100", "samples=1"))


if __name__ == "__main__":
    unittest.main()
