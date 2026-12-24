"""Fetch pinned dependencies before CI builds. Retry only Git transport failures."""

import re
import subprocess
import time


TRANSPORT_ERROR = re.compile(
    r"(?:.*[/\\])?build\.zig\.zon:\d+:\d+: error: unable to "
    r"(?:discover remote git server capabilities|unpack git files): "
    r"(?:ProtocolError|ReadFailed|ConnectionTimedOut|ConnectionResetByPeer)"
)


def retryable(output):
    errors = [line.strip() for line in output.splitlines() if "error:" in line]
    return bool(errors) and all(TRANSPORT_ERROR.fullmatch(line) for line in errors)


def fetch():
    command = ["zig", "build", "--fetch=needed", "-j1", "--color", "off"]
    for delay in (0, 5, 15, 40):
        if delay:
            print(f"Git transport failed. Retrying package fetch in {delay} seconds.", flush=True)
            time.sleep(delay)
        result = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, encoding="utf-8", errors="replace")
        print(result.stdout, end="", flush=True)
        if result.returncode == 0 or not retryable(result.stdout):
            return result.returncode
    return result.returncode


if __name__ == "__main__":
    raise SystemExit(fetch())
