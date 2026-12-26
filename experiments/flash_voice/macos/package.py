"""Build a relocatable self-contained Mac app on a Mac with Swift and uv."""
import argparse
import hashlib
import os
import platform
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
VOICE = HERE.parent
ROOT = VOICE.parents[1]
BUILD = ROOT / ".tools/mac-dist"
OUT = ROOT / "dist"
VERSION = "0.1.14"
PY = "3.12.13"
SOURCES = ["../screen_caption/Microphone", "../accessibility/AXCatalog",
           *(p.relative_to(VOICE).with_suffix("").as_posix() for p in sorted((VOICE / "client").glob("*/*.swift")))]
RESOURCES = ["backend.py", "models.json",
             *(p.relative_to(VOICE).as_posix() for p in sorted((VOICE / "agent").rglob("*.py"))),
             "browser/driver.py", "browser/native.py", "browser/install.py", "browser/extension"]


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def dependencies(arch, dest, work):
    cpu = {"arm64": "aarch64", "x86_64": "x86_64"}[arch]
    name = f"cpython-{PY}-macos-{cpu}-none"
    prefix = BUILD / "python" / name
    runtime = prefix / "bin/python3.12"
    if not runtime.exists():
        run("uv", "python", "install", "--no-bin", "--install-dir", prefix.parent, name)
    (dest / "bin").mkdir(parents=True)
    shutil.copy2(runtime, dest / "bin/python3.12")
    shutil.copytree(prefix / "lib", dest / "lib",
                    ignore=shutil.ignore_patterns("__pycache__", "site-packages", "pkgconfig"))
    site = dest / "lib/python3.12/site-packages"
    locks = []
    for project in [VOICE, VOICE / "browser"]:
        requirements = work / f"{project.name}.txt"
        run("uv", "export", "--project", project, "--frozen", "--no-dev",
            "--no-emit-project", "-o", requirements, stdout=subprocess.DEVNULL)
        if arch == "x86_64" and project == VOICE:
            # 51.0.1 has no Intel wheel. Keep this platform exception hash-pinned.
            lines = requirements.read_text().splitlines(keepends=True)
            start = next(i for i, line in enumerate(lines) if line.startswith("cryptography==51.0.1 "))
            end = next(i for i in range(start, len(lines)) if not lines[i].rstrip().endswith("\\"))
            lines[start:end + 1] = [(HERE / "intel.txt").read_text()]
            requirements.write_text("".join(lines))
        locks.extend(["-r", requirements])
    run("uv", "pip", "install", "--quiet", "--target", site, "--python", runtime,
        "--python-platform", f"{cpu}-apple-darwin", "--link-mode", "copy", "--require-hashes",
        "--only-binary=:all:", *locks)
    # uv entrypoints contain build-machine shebangs. AntAct invokes the packaged interpreter directly.
    if (site / "bin").exists():
        shutil.rmtree(site / "bin")
    for path in dest.rglob("*"):
        if path.is_symlink() and not path.resolve().is_relative_to(dest):
            raise RuntimeError(f"External symlink: {path}")


def sign(path, identity, identifier=None):
    # Never silently switch to an ad hoc signature when the certificate is
    # unavailable. An ad hoc designated requirement changes with every build.
    args = ["codesign", "--force", "--sign", identity, "--timestamp=none"]
    if identifier:
        args.extend(["--identifier", identifier])
    run(*args, path)
    run("codesign", "--verify", "--deep", "--strict", path)
    result = subprocess.check_output(["codesign", "-d", "-r-", path],
                                     stderr=subprocess.STDOUT, text=True)
    requirement = next(line.split("=>", 1)[1].strip() for line in result.splitlines()
                       if "designated =>" in line)
    if identity != "-" and "cdhash " in requirement:
        raise RuntimeError("Signing did not produce a stable designated requirement")
    return requirement


def add_signing_options(parser):
    signing = parser.add_mutually_exclusive_group()
    signing.add_argument("--identity", default=os.environ.get("ANTACT_SIGN_IDENTITY") or "Apple Development:",
                         help="Signing certificate name or SHA-1. Defaults to Apple Development.")
    signing.add_argument("--ad-hoc", action="store_const", dest="identity", const="-",
                         help="Temporary build only. Changes Keychain identity on update.")


def assemble(arch, app, work, identity):
    mac = app / "Contents/MacOS"
    res = app / "Contents/Resources"
    mac.mkdir(parents=True)
    (res / "voice/browser").mkdir(parents=True)
    dependencies(arch, res / "python", work)
    for item in RESOURCES:
        source = VOICE / item
        target = res / "voice" / item
        target.parent.mkdir(parents=True, exist_ok=True)
        if source.is_dir():
            shutil.copytree(source, target, ignore=shutil.ignore_patterns(".DS_Store"))
        else:
            shutil.copy2(source, target)

    info = dict(CFBundleIdentifier="com.antact.voice.local", CFBundleName="AntAct",
                CFBundleExecutable="AntAct", CFBundlePackageType="APPL", CFBundleIconFile="AntAct",
                CFBundleShortVersionString=VERSION, CFBundleVersion="15", LSUIElement=True,
                LSMinimumSystemVersion="26.0", NSHighResolutionCapable=True,
                NSMicrophoneUsageDescription="在这台 Mac 上听写和消除回声。麦克风音频不上传。",
                NSSpeechRecognitionUsageDescription="本机中文听写。定稿文字会发送给所选模型服务商。")
    (mac.parent / "Info.plist").write_bytes(plistlib.dumps(info))
    icons = work / "AntAct.iconset"
    icons.mkdir()
    cache = BUILD / f"modules-{arch}"
    run("swift", "-module-cache-path", cache, HERE / "Icon.swift", icons)
    run("iconutil", "-c", "icns", icons, "-o", res / "AntAct.icns")
    run("swiftc", "-swift-version", "5", "-parse-as-library", "-target", f"{arch}-apple-macosx26.0",
        "-D", "LOCAL_AGENT", "-module-cache-path", cache, "-O",
        *(VOICE / (s + ".swift") for s in SOURCES), "-o", mac / "AntAct")
    sign(app, identity)


def build_local(identity):
    """Build the native app for run.sh with the same code, identity and resources as the DMG."""
    arch = platform.machine()
    BUILD.mkdir(parents=True, exist_ok=True)
    out = ROOT / ".tools/flash"
    out.mkdir(parents=True, exist_ok=True)
    app = out / "AntAct.app"
    stamp = out / "local-build.sha256"
    digest = hashlib.sha256(f"{arch}:{identity}".encode())
    files = [VOICE / (s + ".swift") for s in SOURCES]
    files += [Path(__file__), HERE / "Icon.swift", HERE / "intel.txt"]
    for project in [VOICE, VOICE / "browser"]:
        files.extend([project / "pyproject.toml", project / "uv.lock"])
    for item in RESOURCES:
        path = VOICE / item
        files.extend(sorted(path.rglob("*")) if path.is_dir() else [path])
    for path in files:
        if path.is_file() and path.name != ".DS_Store":
            digest.update(str(path.relative_to(VOICE)).encode())
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    revision = digest.hexdigest()
    if (stamp.is_file() and stamp.read_text() == revision and
            (app / "Contents/MacOS/AntAct").is_file() and
            subprocess.run(["codesign", "--verify", "--strict", app]).returncode == 0):
        return
    print("正在从源码构建本机版 AntAct…", flush=True)
    with tempfile.TemporaryDirectory(prefix="local-", dir=out) as folder:
        work = Path(folder)
        candidate = work / "AntAct.app"
        assemble(arch, candidate, work, identity)
        # Keep the last working build available until the replacement is signed.
        if app.exists():
            app.rename(work / "previous.app")
        candidate.rename(app)
        stamp.write_text(revision)


def build(arch, identity):
    BUILD.mkdir(exist_ok=True, parents=True)
    OUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=f"{arch}-", dir=BUILD) as folder:
        work = Path(folder)
        image = work / "image"
        app = image / "AntAct.app"
        assemble(arch, app, work, identity)
        (image / "Applications").symlink_to("/Applications")
        test_home = work / "Clean Mac 测试"
        test_home.mkdir()
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(test_home), LANG="en_US.UTF-8",
                   ANTACT_PREVIEW=str(work))
        run(app / "Contents/MacOS/AntAct", "--check-panel", env=env, cwd=test_home, timeout=90)
        python = app / "Contents/Resources/python/bin/python3.12"
        run(python, "-I", "-B", HERE / "test_package.py", app, env=env, cwd=test_home, timeout=60)
        run("codesign", "--verify", "--deep", "--strict", app)
        for file in ["setup.png", "setup-dark.png"]:
            shutil.copyfile(work / file, BUILD / f"{arch}-{file}")
        dmg = work / f"AntAct-{VERSION}-{arch}.dmg"
        run("hdiutil", "create", "-quiet", "-fs", "HFS+", "-format", "UDZO",
            "-volname", "AntAct", "-srcfolder", image, dmg)
        run("hdiutil", "verify", "-quiet", dmg)
        target = OUT / dmg.name
        os.replace(dmg, target)
        print(target, hashlib.sha256(target.read_bytes()).hexdigest(), flush=True)


if __name__ == "__main__":
    # The /usr/bin/python3 shim may export a CommandLineTools SDKROOT even
    # when xcode-select points at Xcode, which breaks SwiftUI macro lookup.
    os.environ.pop("SDKROOT", None)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-only", action="store_true", help="Build the native run.sh app without a DMG")
    parser.add_argument("--arch", choices=["arm64", "x86_64", "both"], default=platform.machine())
    add_signing_options(parser)
    args = parser.parse_args()
    if args.app_only:
        build_local(args.identity)
        raise SystemExit
    for target_arch in (["arm64", "x86_64"] if args.arch == "both" else [args.arch]):
        build(target_arch, args.identity)
