"""Extract two pinned macOS dylibs, without installing Python packages or running setup.py."""

import hashlib
import io
from pathlib import Path
import subprocess
import sys
import zipfile

# Versions and dylib hashes from PycKamil/skyfall config/runtime.lock.
WHEEL = "https://files.pythonhosted.org/packages/52/6d/2341e0fb16e79f9e7cd694ed283cd36585b295746e27b3a6275e50ee41cd/litert_lm_api_nightly-0.21.0.dev20261217-py3-none-macosx_12_0_arm64.whl"
CORE = "https://storage.googleapis.com/litert/binaries/nightly/archive/litert_prebuilts_20261218.zip"
CORE_SIZE = 597460593


class RemoteZip(io.RawIOBase):
    """Read only the needed member and directory of Google's multi-platform archive."""

    def __init__(self):
        self.position = 0
        self.start = 0
        self.block = b""

    def seek(self, offset, whence=0):
        self.position = (0, self.position, CORE_SIZE)[whence] + offset
        return self.position

    def tell(self):
        return self.position

    def seekable(self):
        return True

    def read(self, size=-1):
        pos = self.position
        end = CORE_SIZE if size < 0 else min(CORE_SIZE, pos + size)
        if pos >= end:
            return b""
        if pos < self.start or end > self.start + len(self.block):
            self.start = max(0, pos - 131072)
            stop = min(CORE_SIZE, max(end, pos + 1048576))
            self.block = subprocess.check_output(
                [
                    "curl",
                    "-fsSL",
                    "--retry",
                    "3",
                    "--range",
                    f"{self.start}-{stop - 1}",
                    "--max-filesize",
                    str(stop - self.start),
                    CORE,
                ]
            )
            if len(self.block) != stop - self.start:
                raise ValueError("Unexpected archive range")
        self.position = end
        return self.block[pos - self.start : end - self.start]


def verify(data, digest):
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError("Runtime digest mismatch")
    return data


def main(out):
    out.mkdir(parents=True, exist_ok=True)
    wheel = out / "litert.whl"
    if not wheel.exists():
        subprocess.run(["curl", "-fsSL", "--retry", "3", WHEEL, "-o", str(wheel) + ".part"], check=True)
        Path(str(wheel) + ".part").replace(wheel)
    verify(wheel.read_bytes(), "7f857609007c86bdaa64dbf00c51f046297a26746ef905ed0e8e3cde076ac575")
    for archive, member, sha in [
        (
            wheel,
            "litert_lm/liblitert-lm.dylib",
            "2cf700abd2b3ccce104a8728689c2e2e9ca2bdcbc530707f3ae6f132ad56c5a8",
        ),
        (
            RemoteZip(),
            "macos_arm64/libLiteRtDispatch_AppleCoreAI.dylib",
            "cbc11f6b32e828cf7664760e52b01db5e51fd0e012e2a0dfea034b26bb388f91",
        ),
    ]:
        path = out / Path(member).name
        if not path.exists():
            with zipfile.ZipFile(archive) as z:
                data = verify(z.read(member), sha)
                path.write_bytes(data)
        verify(path.read_bytes(), sha)
        print("Verified", path.name)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
