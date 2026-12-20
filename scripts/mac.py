#!/usr/bin/env python3
"""iOS compile check on a Mac over SSH (the `mac` host in ~/.ssh/config), in place of ios-check.yaml.

    python scripts/mac.py build      # flutter build ios --release --no-codesign of HEAD

Nothing opens on the Mac's screen. The script goes through the Mac's own `~/.mac-dev/bin/mac-run`, shared by every
project (see the global mac-mini skill): it sets up that Mac's tools, refuses a build on battery below 30% and keeps
the Mac awake for the run. Only Kazumi's own steps are here.

HEAD reaches the Mac's repo (the `mac` remote) as a snapshot: one parentless commit holding HEAD's tree. The Mac
needs no history, and the full history can't be pushed there anyway: the global pre-push hook refuses older commits
that credit Claude as co-author, and every commit is new to that remote. Uncommitted changes are left out.

The Mac needs the Flutter version pubspec.yaml names in `$TOOLS/flutter-<version>`, plus cmake and ninja in
`$TOOLS/cmake` and `$TOOLS/ninja` for ech_http's native build hook.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

BUILD = r"""
set -euo pipefail
export PATH="$TOOLS/flutter-{flutter}/bin:$TOOLS/cmake/bin:$TOOLS/ninja:$PATH"
for tool in flutter cmake ninja; do
  command -v "$tool" > /dev/null || { echo "missing on the Mac: $tool"; exit 1; }
done
HERE=~/.mac-dev/kazumi
LOGS=$HERE/logs
mkdir -p "$LOGS"
cd $HERE/Kazumi
git fetch -q origin build
git checkout -q -f --detach FETCH_HEAD
git log --format=%s -1
if ! nice -n 10 flutter pub get > "$LOGS/pub.log" 2>&1; then
  tail -20 "$LOGS/pub.log"
  exit 1
fi
if ! nice -n 10 flutter build ios --release --no-codesign > "$LOGS/build.log" 2>&1; then
  # pipefail would end the script here, silently, when nothing matches.
  grep -iE "error" "$LOGS/build.log" | head -30 || true
  echo "build failed: $LOGS/build.log on the Mac"
  exit 1
fi
tail -1 "$LOGS/build.log"
"""


def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True,
                          check=True).stdout.strip()


def flutter_version() -> str:
    pubspec = (ROOT / "pubspec.yaml").read_text(encoding="utf-8")
    # Upstream writes a floor (">=3.50.3"); the build uses exactly that version.
    match = re.search(r"^  flutter: ['\"]?(?:>=)?\s*(\d+\.\d+\.\d+)", pubspec, re.M)
    if not match:
        sys.exit("pubspec.yaml names no Flutter version under environment")
    return match.group(1)


def push_snapshot() -> None:
    if git("status", "--porcelain", "--untracked-files=no"):
        print("note: uncommitted changes are not in this build", file=sys.stderr)
    head = git("rev-parse", "--short", "HEAD")
    snapshot = git("commit-tree", "HEAD^{tree}", "-m", f"snapshot of {head}")
    subprocess.run(["git", "push", "-q", "--force", "mac", f"{snapshot}:refs/heads/build"], cwd=ROOT,
                   check=True)
    print(f"building {head}", flush=True)


def on_mac(script: str, kind: str = "build") -> None:
    # Bytes, not text: on Windows a text pipe sends \r\n, and bash then reads `set -e\r`.
    result = subprocess.run(["ssh", "-o", "BatchMode=yes", "mac", "~/.mac-dev/bin/mac-run", kind],
                            input=script.encode())
    if result.returncode:
        sys.exit(result.returncode)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("build")
    parser.parse_args()
    push_snapshot()
    on_mac(BUILD.replace("{flutter}", flutter_version()))


if __name__ == "__main__":
    main()
