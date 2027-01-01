import os
import subprocess
import time
from datetime import datetime
from zoneinfo import ZoneInfo


class ClockError(RuntimeError):
    pass


def chrony_synced():
    def query(command):
        return subprocess.run(
            ["chronyc", "-n", command],
            capture_output=True,
            text=True,
            check=True,
            timeout=1,
            env={**os.environ, "LC_ALL": "C"},
        ).stdout.splitlines()

    try:
        selected = any(row.startswith(("^*", "=*")) for row in query("sources"))
        return selected and any(
            row.partition(":")[0].strip() == "Leap status"
            and row.partition(":")[2].strip() == "Normal"
            for row in query("tracking")
        )
    except (OSError, subprocess.SubprocessError, UnicodeError):
        return False


def clock_payload(synchronized=chrony_synced, clock=time.time):
    if not synchronized():
        raise ClockError("chrony 未同期")
    now = clock()
    if not 1767225600 <= now < 2**32:
        raise ClockError("Unix 時刻が範囲外")
    tokyo = datetime.fromtimestamp(now, ZoneInfo("Asia/Tokyo"))
    west = -int(tokyo.utcoffset().total_seconds())
    return (
        b"\xa1\x04"
        + int(now).to_bytes(4, "little")
        + b"\xa3\x04"
        + west.to_bytes(4, "little", signed=True)
        + b"\xa5\x05JST-9"
    )
