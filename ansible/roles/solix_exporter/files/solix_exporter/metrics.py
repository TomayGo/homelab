import time

from prometheus_client import CollectorRegistry, Counter, Histogram
from prometheus_client.core import GaugeMetricFamily


def gauge(name, value, **labels):
    family = GaugeMetricFamily("solix_" + name, name, labels=list(labels))
    family.add_metric(list(labels.values()), value)
    return family


class Metrics:
    def __init__(self, timeout=75, clock=time.monotonic):
        self.timeout = timeout
        self.clock = clock
        self.connected = self.authenticated = self.pairing = False
        self.rssi = None
        self.snapshot = None
        self.registry = CollectorRegistry()
        self.registry.register(self)
        self.reconnects = Counter(
            "solix_ble_reconnects", "BLE 再接続", registry=self.registry
        )
        self.errors = Counter(
            "solix_poll_errors", "収集エラー", ["reason"], registry=self.registry
        )
        self.duration = Histogram(
            "solix_poll_duration_seconds", "4040 から c840 まで", registry=self.registry
        )

    def disconnected(self):
        self.connected = self.authenticated = False

    def success(self, values):
        self.snapshot = self.clock(), time.time(), values.copy(), self.rssi

    def collect(self):
        snap = self.snapshot
        valid = snap is not None and self.clock() - snap[0] < self.timeout
        yield gauge("ble_connected", int(self.connected))
        yield gauge("authenticated", int(self.authenticated))
        yield gauge("pairing_required", int(self.pairing))
        yield gauge("telemetry_valid", int(valid))
        yield gauge("last_success_timestamp_seconds", snap[1] if snap else 0)
        if not valid:
            return
        _, _, data, rssi = snap
        if rssi is not None:
            yield gauge("ble_rssi_dbm", rssi)
        if "firmware" in data:
            yield gauge("device_info", 1, model="A1762", firmware=data["firmware"])
        for key, name in (
            ("charge", "battery_charge_ratio"),
            ("health", "battery_health_ratio"),
            ("temperature", "device_temperature_celsius"),
        ):
            if key in data:
                yield gauge(name, data[key])
        for prefix, name, label, choices in (
            ("input", "input_power_watts", "source", ("ac", "solar", "total")),
            ("output", "output_power_watts", "port", ("ac", "dc", "usb", "total")),
            ("enabled", "output_enabled", "port", ("ac", "dc")),
        ):
            family = GaugeMetricFamily("solix_" + name, name, labels=[label])
            for choice in choices:
                key = f"{prefix}_{choice}"
                if key in data:
                    family.add_metric([choice], data[key])
            if family.samples:
                yield family
        source = data.get("source")
        if source is not None:
            family = GaugeMetricFamily(
                "solix_charge_source", "充電元", labels=["source"]
            )
            for choice in ("none", "ac", "dc_solar", "unknown"):
                if source != "unknown" or choice == "unknown":
                    family.add_metric([choice], int(source == choice))
            yield family
            if source != "unknown" and "remaining" in data:
                mode = "discharge" if source == "none" else "charge"
                yield gauge("remaining_time_seconds", data["remaining"], mode=mode)
