"""Check our own DMG after copying the app to a new, non-ASCII path."""

import argparse
import shutil
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


def check(dmg, chrome):
    with tempfile.TemporaryDirectory(prefix="AntAct-") as directory:
        work = Path(directory).resolve()
        home = work / "Clean Mac 测试"
        home.mkdir()
        mount = work / "mount"
        app = home / "Applications/AntAct.app"
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-quiet", "-mountpoint",
                        mount, dmg], check=True)
        try:
            assert (mount / "Applications").is_symlink()
            subprocess.run(["ditto", mount / "AntAct.app", app], check=True)
        finally:
            subprocess.run(["hdiutil", "detach", "-quiet", mount], check=True)

        def run(*args):
            subprocess.run(args, check=True, timeout=100, cwd=home,
                           env=dict(HOME=str(home), PATH="/usr/bin:/bin:/usr/sbin:/sbin",
                                    LANG="en_US.UTF-8"))

        binary = app / "Contents/MacOS/AntAct"
        resources = app / "Contents/Resources"
        python = resources / "python/bin/python3.12"
        run("codesign", "--verify", "--deep", "--strict", app)
        assert b"/usr/bin/ssh" not in binary.read_bytes()
        for item in resources.rglob("*"):
            if item.is_symlink():
                assert item.resolve().is_relative_to(app)
            assert not item.name.endswith(".env") and item.name not in (".venv", "__pycache__")
        run(binary, "--check-panel")
        run(python, "-I", "-B", HERE / "test_package.py", app)
        # Run both agents from the relocated bundle. Intercept model traffic and
        # verify that only the visual worker receives the current JPEG.
        for suite in ("test_desktop.py", "test_providers.py", "test_agent_options.py"):
            run(python, "-I", "-B", "-c",
                "import sys,runpy;sys.path[:0]=sys.argv[1:3];del sys.argv[1:3];"
                "runpy.run_path(sys.argv.pop(1),run_name='__main__')",
                resources / "voice", HERE.parent, HERE.parent / "tests" / suite)
        if chrome:
            for name in ["fixture.py", "test_driver.py"]:
                shutil.copy2(HERE.parent / "browser" / name, home)
            # Import the installed driver, using only the mock site from the source tree.
            run(python, "-I", "-B", "-c",
                "import sys,runpy;sys.path[:0]=sys.argv[1:];"
                "runpy.run_module('test_driver',run_name='__main__')",
                resources / "voice/browser", home)
        run("codesign", "--verify", "--deep", "--strict", app)
        print("PASS relocated", dmg.name, flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dmg", type=Path, nargs="+")
    parser.add_argument("--chrome", action="store_true", help="Test isolated headless Chrome")
    options = parser.parse_args()
    for path in options.dmg:
        check(path.resolve(), options.chrome)
