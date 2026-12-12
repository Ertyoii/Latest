import itertools
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parents[1]


class RunnerArgumentsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        commands = cls.commands = Path(directory.name)
        cases = {
            "Latest Unit Tests": ["VersionParserTest/testBuildNumberParsing()"],
            "Latest Tests": ["UpdateQueueTest/testFinishedUpdateOperationIsRemovedFromLookupIndex()",
                             "SidebarInteractionTest/testSelection()", "NewWindowTest/testOpen()"],
        }
        report = {"testNodes": [
            {"nodeType": "Unit test bundle", "name": target,
             "children": [{"nodeType": "Test Case", "nodeIdentifier": case} for case in methods]}
            for target, methods in cases.items()
        ]}
        result_tool = commands / "xcrun"
        result_tool.write_text(f"#!/bin/bash\necho '{json.dumps(report)}'\n")
        result_tool.chmod(0o755)
        for name in ("xcodebuild", "pkill", "rm", "mkdir"):
            command = commands / name
            body = '#!/bin/bash\nprintf "%s\\n" "$0" >> "$CALLS"\n'
            if name == "xcodebuild":
                body += ('printf "__CALL__\\n" >> "$ARGUMENTS"\n'
                         'printf "%s\\n" "$@" >> "$ARGUMENTS"\n'
                         'printf "%s:%s\\n" "$TEST_RUNNER_LATEST_UI_TESTS" "$LATEST_UI_TESTS" >> "$LANE"\n')
            command.write_text(body)
            command.chmod(0o755)

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.script = self.root / "script"
        self.script.mkdir()
        (self.script / "tests").mkdir()
        (self.root / "Tests").mkdir()
        shutil.copy2(SCRIPTS.parent / "Tests/LatestUI.xctestplan", self.root / "Tests")
        for name in ("test.sh", "build_and_run.sh", "check_test_selection.py"):
            shutil.copy2(SCRIPTS / name, self.script / name)
        checker = self.script / "check_structure.sh"
        checker.write_text("#!/bin/bash\nexit 0\n")
        checker.chmod(0o755)
        self.calls = self.root / "calls"
        self.arguments = self.root / "arguments"
        self.lane = self.root / "lane"
        self.environment = dict(os.environ, PATH=str(self.commands) + ":" + os.environ["PATH"],
                                CALLS=str(self.calls), ARGUMENTS=str(self.arguments),
                                LANE=str(self.lane), LATEST_UI_TESTS="1", TEST_RUNNER_LATEST_UI_TESTS="1")

    def run_script(self, name, *arguments):
        return subprocess.run([str(self.script / name), *arguments], env=self.environment,
                              capture_output=True, text=True, timeout=5)

    def test_build_help_and_invalid_arguments_have_no_side_effects(self):
        for arguments, status in ((["--help"], 0), (["typo"], 2),
                                  (["run", "--unknown"], 2), (["run", "--signed", "extra"], 2)):
            with self.subTest(arguments=arguments):
                result = self.run_script("build_and_run.sh", *arguments)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertFalse(self.calls.exists(), "Validation must precede build/kill/delete")

    def invocations(self):
        return [call.splitlines() for call in self.arguments.read_text().split("__CALL__\n")[1:]]

    def test_default_uses_only_the_unhosted_scheme(self):
        result = self.run_script("test.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.invocations()
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][calls[0].index("-scheme") + 1], "Latest Unit Tests")
        self.assertNotIn("-testPlan", calls[0])
        self.assertEqual(self.lane.read_text().strip(), "0:0")

    def test_hosted_plans_and_filters_are_preserved(self):
        for mode, plan, environment in (("--integration", "LatestIntegration", "0:0"),
                                        ("--ui", "LatestUI", "1:1")):
            with self.subTest(mode=mode):
                self.arguments.unlink(missing_ok=True)
                self.lane.unlink(missing_ok=True)
                suite = "SidebarInteractionTest" if mode == "--ui" else "UpdateQueueTest"
                filters = [f"-skip-testing:Latest Tests/{suite}/testExample",
                           f"-only-testing:Latest Tests/{suite}"]
                result = self.run_script("test.sh", mode, *filters)
                self.assertEqual(result.returncode, 0, result.stderr)
                calls = self.invocations()
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0][calls[0].index("-scheme") + 1], "Latest")
                self.assertEqual(calls[0][calls[0].index("-testPlan") + 1], plan)
                for argument in filters:
                    self.assertIn(argument, calls[0])
                self.assertEqual(self.lane.read_text().strip(), environment)

    def test_all_runs_three_lanes_sequentially_with_distinct_result_bundles(self):
        result = self.run_script("test.sh", "--all", "--coverage")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.invocations()
        self.assertEqual(len(calls), 3)
        self.assertEqual([call[call.index("-scheme") + 1] for call in calls],
                         ["Latest Unit Tests", "Latest", "Latest"])
        self.assertEqual([call[call.index("-testPlan") + 1] for call in calls[1:]],
                         ["LatestIntegration", "LatestUI"])
        bundles = [call[call.index("-resultBundlePath") + 1] for call in calls]
        self.assertEqual(len(set(bundles)), 3)
        self.assertEqual(self.lane.read_text().splitlines(), ["0:0", "0:0", "1:1"])
        for call in calls:
            self.assertEqual(call[call.index("-enableCodeCoverage") + 1], "YES")

    def test_background_runs_both_noninteractive_lanes(self):
        result = self.run_script("test.sh", "--background")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.lane.read_text().splitlines(), ["0:0", "0:0"])
        unit, integration = self.invocations()
        self.assertIn("Latest Unit Tests", unit)
        self.assertIn("LatestIntegration", integration)

    def test_all_routes_only_selected_classes_and_methods(self):
        unit = "-only-testing:Latest Unit Tests/VersionParserTest"
        background = "-only-testing:Latest Tests/UpdateQueueTest/testFinishedUpdateOperationIsRemovedFromLookupIndex"
        ui = "-only-testing:Latest Tests/SidebarInteractionTest"
        target = "-only-testing:Latest Tests"
        for selections, expected in (
            ([unit], [("Latest Unit Tests", unit)]),
            ([background], [("LatestIntegration", background)]),
            ([ui], [("LatestUI", ui)]),
            ([ui, background], [("LatestIntegration", background), ("LatestUI", ui)]),
            ([target], [("LatestIntegration", target), ("LatestUI", target)]),
        ):
            with self.subTest(selections=selections):
                self.arguments.unlink(missing_ok=True)
                result = self.run_script("test.sh", "--all", *selections)
                self.assertEqual(result.returncode, 0, result.stderr)
                calls = self.invocations()
                self.assertEqual(len(calls), len(expected))
                for call, (plan, selection) in zip(calls, expected):
                    self.assertIn(plan, call)
                    self.assertEqual([arg for arg in call if arg.startswith("-only-testing:")], [selection])

    def test_conflicting_modes_fail_in_either_order_before_commands(self):
        for pair in itertools.permutations(["--integration", "--ui", "--all", "--background"], 2):
            with self.subTest(pair=pair):
                result = self.run_script("test.sh", *pair)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(self.calls.exists())

    def test_one_valid_filter_does_not_hide_other_missing_tests(self):
        valid = "-only-testing:Latest Tests/UpdateQueueTest"
        for missing in ("Latest Tests/VersionParserTest", "Latest Tests/UpdateQueueTest/testTypo"):
            with self.subTest(missing=missing):
                result = self.run_script("test.sh", "--background", valid, "-only-testing:" + missing)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(missing, result.stderr)

    def test_ui_routing_follows_the_hosted_target_in_the_plan(self):
        path = self.root / "Tests/LatestUI.xctestplan"
        plan = json.loads(path.read_text())
        hosted = plan["testTargets"][0]
        hosted["selectedTests"].append("NewWindowTest")
        plan["testTargets"].insert(0, {"target": {"name": "Other"}, "selectedTests": []})
        path.write_text(json.dumps(plan))
        result = self.run_script("test.sh", "--all", "-only-testing:Latest Tests/NewWindowTest/testOpen")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.lane.read_text().splitlines(), ["1:1"])
        self.assertIn("LatestUI", self.invocations()[0])

    def test_incompatible_or_unknown_target_selection_fails_before_commands(self):
        for arguments in (("-only-testing:Latest Tests/Example",),
                          ("-skip-testing:Latest Tests/Example",),
                          ("--ui", "-only-testing:Latest Unit Tests/Example"),
                          ("--background", "-only-testing:Latest Tests/SidebarInteractionTest"),
                          ("--integration", "-only-testing:Latest Tests/SidebarInteractionTest"),
                          ("--ui", "-only-testing:Latest Tests/UpdateQueueTest"),
                          ("-only-testing:Unknown/Example",)):
            with self.subTest(arguments=arguments):
                result = self.run_script("test.sh", *arguments)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(self.calls.exists(), "Lane validation must precede any commands")


if __name__ == "__main__":
    unittest.main()
