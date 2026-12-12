#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --check ) ]]; then
  echo "Usage: $0 [--check]" >&2
  exit 2
fi

# Both modes use the same files, configuration and parallel formatter.
# Check copies so the original working tree stays untouched, even on errors.
exec /usr/bin/python3 - "$@" <<'PY'
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

roots = ("Latest", "Tests", "UpdateInstaller", "script")
manifest = subprocess.check_output([
    "git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--",
    *(root + "/*.swift" for root in roots),
])
files = [Path(os.fsdecode(name)) for name in manifest.split(b"\0") if name]
files = [path for path in files if path.is_file() and not path.is_symlink()]
if not files:
    sys.exit("No Swift sources found.")

command = [
    "xcrun", "swift-format", "format", "--configuration", str(Path(".swift-format").resolve()),
    "--in-place", "--parallel", *files,
]
if "--check" not in sys.argv:
    sys.exit(subprocess.run(command).returncode)

Path("build").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix="format-", dir="build") as directory:
    scratch = Path(directory)
    for path in files:
        copy = scratch / path
        copy.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, copy)
    status = subprocess.run(command, cwd=scratch).returncode
    if status:
        sys.exit(status)
    for path in files:
        if path.read_bytes() != (scratch / path).read_bytes():
            print(f"Needs formatting: {path}", file=sys.stderr)
            status = 1
    if status:
        sys.exit(status)
print(f"Formatting check passed ({len(files)} Swift files).")
PY
