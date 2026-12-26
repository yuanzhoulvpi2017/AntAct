"""Prepare a user-local, unpacked extension and register its native messaging host."""

import json
import os
from pathlib import Path
import shlex
import sys
import tempfile

if __name__ == "__main__" and sys.flags.isolated:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
from driver import SNAPSHOT, TARGET, SENSITIVE, SUPPORT, VISUAL
from native import NAME, ORIGIN

SOURCE = Path(__file__).resolve().parent


def install(root, chrome, *, visual=False):
    extension = root / "Extension"
    hosts = chrome / "NativeMessagingHosts"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if root.is_symlink() or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077:
        raise PermissionError("AntAct browser bridge directory must be private")
    extension.mkdir(mode=0o700, exist_ok=True)
    hosts.mkdir(mode=0o700, parents=True, exist_ok=True)

    def put(path, text, mode=0o600):
        with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as file:
            file.write(text)
        os.chmod(file.name, mode)
        os.replace(file.name, path)

    for file in ("worker.js", "start.html", "page.js"):
        put(extension / file, (SOURCE / "extension" / file).read_text())
    # Chrome does not allow "debugger" in optional_permissions. Keep it
    # entirely out of the normal installation, including upgrades.
    config = json.loads((SOURCE / "extension/manifest.json").read_text())
    if visual:
        config["permissions"].append("debugger")
    put(extension / "manifest.json", json.dumps(config, ensure_ascii=False, indent=2))
    # Use exactly the same DOM snapshot and control checks in both drivers.
    put(
        extension / "inspect.js",
        f"globalThis.antactDOM = {{snapshot:{SNAPSHOT},target:{TARGET},sensitive:{SENSITIVE},visual:{VISUAL}}};\n",
    )
    put(root / "native.py", (SOURCE / "native.py").read_text())
    put(
        root / "host",
        "#!/bin/sh\nexec " + shlex.join([sys.executable, "-I", "-B", "-u", str(root / "native.py")]) + ' "$@"\n',
        0o700,
    )
    manifest = dict(
        name=NAME,
        description="AntAct Voice",
        path=str(root / "host"),
        type="stdio",
        allowed_origins=[ORIGIN],
    )
    put(hosts / (NAME + ".json"), json.dumps(manifest, indent=2) + "\n")
    return extension


if __name__ == "__main__":
    print(install(SUPPORT, Path.home() / "Library/Application Support/Google/Chrome", visual="--visual" in sys.argv))
