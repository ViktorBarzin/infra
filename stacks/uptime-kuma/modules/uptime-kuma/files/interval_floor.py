"""Interval floor for hand-made Uptime Kuma monitors.

internal-monitor-sync runs this after its own targets. Every active monitor
that checks more often than FLOOR seconds is moved to FLOOR, so a monitor made
in the UI with the UI default stops writing a heartbeat row every minute.

Left alone:
- paused monitors (an edit would restart them);
- push monitors (their interval is the expected push period);
- monitors a sync owns: the names in local.internal_monitors and anything
  prefixed "[External] " or "[Internal] ";
- names on the allowlist (local.fast_monitor_names), the monitors that are
  deliberately faster.
Monitors at or above FLOOR are never changed. Only `interval` is edited.
"""

import time
from collections.abc import Callable, Iterable, Mapping
from typing import Protocol

FLOOR = 600
OWNED_PREFIXES = ("[External] ", "[Internal] ")


class KumaApi(Protocol):
    def edit_monitor(self, id_: int, **kwargs: object) -> object: ...


def _type_name(monitor: Mapping[str, object]) -> str:
    kind = monitor.get("type")
    return str(getattr(kind, "value", kind)).lower()


def plan_interval_floor(
    monitors: Iterable[Mapping[str, object]],
    keep_names: set[str],
    owned_names: set[str],
    floor: int = FLOOR,
) -> list[tuple[int, str, int]]:
    """Return (id, name, old interval) for each monitor to raise to `floor`."""
    plan = []
    for m in monitors:
        name = str(m.get("name", ""))
        interval = m.get("interval")
        if not m.get("active") or _type_name(m) == "push":
            continue
        if name in keep_names or name in owned_names or name.startswith(OWNED_PREFIXES):
            continue
        if not isinstance(interval, int) or interval >= floor:
            continue
        plan.append((int(m["id"]), name, interval))
    return plan


def apply_interval_floor(
    api: KumaApi,
    monitors: Iterable[Mapping[str, object]],
    keep_names: set[str],
    owned_names: set[str],
    floor: int = FLOOR,
    log: Callable[[str], object] = print,
    pause: float = 0.3,
) -> int:
    """Raise every monitor plan_interval_floor picks; return how many."""
    monitors = list(monitors)
    present = {str(m.get("name", "")) for m in monitors}
    for name in sorted(keep_names - present):
        log(f"WARN: fast-monitor allowlist name {name!r} matches no monitor (renamed?)")
    plan = plan_interval_floor(monitors, keep_names, owned_names, floor)
    for id_, name, old in plan:
        log(f"Interval floor: {name} (id={id_}) {old}s -> {floor}s")
        api.edit_monitor(id_, interval=floor)
        if pause:
            time.sleep(pause)
    log(f"Interval floor: {len(plan)} monitor(s) raised to {floor}s")
    return len(plan)
