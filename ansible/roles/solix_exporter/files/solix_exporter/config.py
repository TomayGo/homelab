import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID, uuid4


@dataclass(frozen=True, repr=False)
class Config:
    mac: str
    client_id: UUID
    stale_timeout_seconds: int = 75
    poll_interval_seconds: int = 10

    session_max_age_seconds: int = 86400
    device_name: str = ""
    listen: str = "127.0.0.1"
    port: int = 9976

    def __post_init__(self):
        if self.mac and not re.fullmatch(
            r"(?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}", self.mac
        ):
            raise ValueError("MAC 形式不正")
        if self.client_id.version != 4 or not 60 <= self.stale_timeout_seconds <= 90:
            raise ValueError("UUID または鮮度期限不正")
        if not 0 < self.poll_interval_seconds < self.stale_timeout_seconds:
            raise ValueError("収集間隔不正")

        if (
            type(self.session_max_age_seconds) is not int
            or self.session_max_age_seconds <= 0
        ):
            raise ValueError("セッション期限不正")


def load(path: Path, pair=False):
    data = json.loads(path.read_text(encoding="utf-8"))
    data.setdefault("mac", "")
    identity = Path(data.pop("client_id_path", path.parent / "client_id"))
    legacy = data.pop("client_id", None)
    if identity.exists():
        client_id = UUID(identity.read_text(encoding="ascii").strip())
    elif legacy:
        client_id = UUID(legacy)
    elif pair:
        client_id = uuid4()
    else:
        raise KeyError("client_id")
    config = Config(client_id=client_id, **data)
    if pair and not identity.exists():
        with os.fdopen(
            os.open(identity, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w"
        ) as out:
            out.write(str(client_id))
            out.flush()
            os.fsync(out.fileno())
    return config
