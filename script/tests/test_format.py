import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


class FormatScriptTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.script = self.root / "script" / "format.sh"
        self.script.parent.mkdir()
        shutil.copy2(Path(__file__).resolve().parents[1] / "format.sh", self.script)
        self.source = self.root / "Latest" / "A Folder" / "Shared.swift"
        self.other = self.root / "Tests" / "Shared.swift"
        for path in (self.source, self.other):
            path.parent.mkdir(parents=True)
            path.write_text("original\n")
        (self.root / ".swift-format").write_text("{}")
        subprocess.run(["git", "init", "-q"], cwd=self.root, check=True)
        # Keep the process boundary and working directory real. The formatter
        # stub records exactly how often it was invoked and which files changed.
        formatter = self.root / "xcrun"
        formatter.write_text("""#!/bin/bash
set -eu
echo call >> "$CALLS"
for file in "$@"; do
  case "$file" in
    *.swift) printf 'formatted\\n' > "$file" ;;
  esac
done
exit "$FORMAT_STATUS"
""")
        formatter.chmod(0o755)
        self.calls = self.root / "calls"

    def run_formatter(self, *arguments, status=0):
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                   CALLS=str(self.calls), FORMAT_STATUS=str(status))
        return subprocess.run([str(self.script), *arguments], capture_output=True, text=True,
                              env=env, timeout=10)

    def test_check_compares_all_sources_in_one_call_without_changing_them(self):
        result = self.run_formatter("--check")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(self.calls.read_text(), "call\n")
        for path in (self.source, self.other):
            self.assertIn(str(path.relative_to(self.root)), result.stderr)
            self.assertEqual(path.read_text(), "original\n")
        self.assertEqual(list((self.root / "build").iterdir()), [])

    def test_format_and_check_respect_ignored_and_deleted_files(self):
        deleted = self.root / "Latest" / "Deleted.swift"
        deleted.touch()
        subprocess.run(["git", "add", "Latest"], cwd=self.root, check=True)
        deleted.unlink()
        (self.root / ".gitignore").write_text("Ignored.swift\n")
        ignored = self.root / "Tests" / "Ignored.swift"
        ignored.write_text("ignored")
        result = self.run_formatter()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.source.read_text(), "formatted\n")
        self.assertEqual(self.other.read_text(), "formatted\n")
        self.assertEqual(ignored.read_text(), "ignored")
        self.assertFalse(deleted.exists())
        result = self.run_formatter("--check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("2 Swift files", result.stdout)

    def test_errors_leave_originals_untouched(self):
        self.assertEqual(self.run_formatter("--check", "extra").returncode, 2)
        self.assertFalse(self.calls.exists())
        self.assertEqual(self.run_formatter("--check", status=42).returncode, 42)
        self.assertEqual(self.source.read_text(), "original\n")
        self.assertEqual(list((self.root / "build").iterdir()), [])
