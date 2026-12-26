"""Two local builds must share a unique test keychain item without any prompts."""

import argparse
import os
import tempfile
import uuid
from pathlib import Path

from package import BUILD, HERE, VOICE, add_signing_options, run, sign


def check(identity):
    if identity == "-":
        raise SystemExit("The upgrade test requires a signing certificate")
    BUILD.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=BUILD) as directory:
        work = Path(directory)
        paths = [work / "original", work / "updated"]
        requirements = []
        for index, path in enumerate(paths):
            flags = ["-D", "UPDATED"] if index else []
            run("swiftc", "-parse-as-library", "-D", "KEYCHAIN_TEST", *flags,
                "-module-cache-path", BUILD / "modules-tests",
                VOICE / "client/Core/ModelChoice.swift", VOICE / "client/Core/AgentKey.swift", HERE / "TestKey.swift", "-o", path)
            requirements.append(sign(path, identity, "com.antact.voice.test.upgrade"))
        assert paths[0].read_bytes() != paths[1].read_bytes()
        assert requirements[0] == requirements[1]
        env = dict(os.environ, ANTACT_TEST_ID=str(uuid.uuid4()))
        run(paths[0], env=env, timeout=15)
        run(paths[0], "--prepare", env=env, timeout=15)
        try:
            run(paths[1], env=env, timeout=15)
        finally:
            run(paths[0], "--clean", env=env, timeout=15)


if __name__ == "__main__":
    os.environ.pop("SDKROOT", None)
    parser = argparse.ArgumentParser(description=__doc__)
    add_signing_options(parser)
    check(parser.parse_args().identity)
