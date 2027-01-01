import argparse
import asyncio
import logging
import os
from pathlib import Path

from prometheus_client import start_http_server

from .collector import Collector
from .config import load
from .metrics import Metrics


def main():
    parser = argparse.ArgumentParser(description="A1762 BLE 監視")
    directory = Path(os.getenv("CREDENTIALS_DIRECTORY", "/etc/solix-ble-exporter"))
    parser.add_argument("--config", type=Path, default=directory / "config.json")
    parser.add_argument("--listen", default=None)
    parser.add_argument("--port", type=int, default=None)
    parser.add_argument("--pair", action="store_true")
    parser.add_argument(
        "--dump-tlv", action="store_true", help="未知 TLV の変化を 300 秒間記録"
    )
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO)
    try:
        config = load(args.config, args.pair)
    except (OSError, ValueError, TypeError, KeyError):
        parser.error("設定の読み込みまたは保存に失敗しました")
    metrics = Metrics(config.stale_timeout_seconds)
    if not args.pair:
        start_http_server(
            args.port or config.port,
            addr=args.listen or config.listen,
            registry=metrics.registry,
        )
    return asyncio.run(Collector(config, metrics, args.pair, args.dump_tlv).run())


if __name__ == "__main__":
    raise SystemExit(main())
