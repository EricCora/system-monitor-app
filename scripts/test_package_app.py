#!/usr/bin/env python3
"""Check that package_app.sh bundles the binaries SwiftPM just built."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parent / "package_app.sh"
PRODUCTS = ("PulseBarApp", "PulseBarPrivilegedHelper")


def write_executable(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class PackageAppBuildDirectoryTests(unittest.TestCase):
    def test_bundles_binaries_from_reported_bin_path_not_stale_legacy_path(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            script = root / "scripts" / "package_app.sh"
            script.parent.mkdir()
            shutil.copy(SCRIPT, script)

            current_dir = root / ".build" / "out" / "Products" / "Release"
            legacy_dir = root / ".build" / "arm64-apple-macosx" / "release"
            for product in PRODUCTS:
                write_executable(current_dir / product, f"current {product}\n")
                write_executable(legacy_dir / product, f"stale {product}\n")

            tools = root / "tools"
            write_executable(
                tools / "swift",
                "#!/bin/sh\n"
                'for arg in "$@"; do\n'
                f'  [ "$arg" = "--show-bin-path" ] && echo "{current_dir}"\n'
                "done\n"
                "exit 0\n",
            )
            write_executable(tools / "codesign", "#!/bin/sh\nexit 0\n")

            environment = dict(os.environ, PATH=f"{tools}{os.pathsep}{os.environ['PATH']}")
            result = subprocess.run(
                ["bash", str(script), "--dist-only"],
                capture_output=True,
                text=True,
                env=environment,
                timeout=60,
            )
            self.assertEqual(result.returncode, 0, result.stderr)

            macos_dir = root / "dist" / "PulseBar.app" / "Contents" / "MacOS"
            self.assertEqual((macos_dir / "PulseBar").read_text(), "current PulseBarApp\n")
            self.assertEqual(
                (macos_dir / "PulseBarPrivilegedHelper").read_text(),
                "current PulseBarPrivilegedHelper\n",
            )


if __name__ == "__main__":
    unittest.main()
