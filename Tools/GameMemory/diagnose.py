#!/usr/bin/env python3
"""Read bounded MiPlay memory telemetry and diagnose native automatic/manual relief."""

from __future__ import annotations

import argparse
import datetime as dt
import fcntl
import json
import math
import os
from pathlib import Path
import stat
import subprocess
import sys
import uuid
from dataclasses import dataclass, field
from typing import Any


DEFAULT_ROOT = Path.home() / "Library/Application Support/MiPlay/Diagnostics/GameMemory"
GAME_IDS = ("GenshinImpact", "HonkaiStarRail", "ZenlessZoneZero")
LOG_NAMES = ("events.1.jsonl", "events.jsonl")
MAX_LOG_BYTES = 512 * 1024
MAX_GOAL_BYTES = 64 * 1024 * 1024
MAX_DIRECTORY_ENTRIES = 512
MAX_SESSIONS = 128
METADATA_LIMIT = 16 * 1024
MAX_RECORD_BYTES = 16 * 1024
MAX_EVENTS = 8192
MAX_WARNINGS = 20


class DiagnosticError(Exception):
    """A bounded, user-readable diagnostic or safety failure."""


def normalized_uuid(value: Any) -> str:
    if not isinstance(value, str):
        raise DiagnosticError("session ID must be a UUID string")
    try:
        parsed = uuid.UUID(value)
    except (ValueError, AttributeError) as exc:
        raise DiagnosticError("session ID must be a UUID string") from exc
    # A short hex string, braces, or a URN is not the on-disk protocol spelling.
    if value.lower() != str(parsed):
        raise DiagnosticError("session ID must use the full hyphenated UUID spelling")
    return str(parsed)


def _private_owner(info: os.stat_result, label: str, *, directory: bool = False) -> None:
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if not expected(info.st_mode):
        raise DiagnosticError(f"{label}: expected a {'directory' if directory else 'regular file'}")
    if info.st_uid != os.getuid():
        raise DiagnosticError(f"{label}: not owned by the current user")
    if stat.S_IMODE(info.st_mode) != (0o700 if directory else 0o600):
        raise DiagnosticError(f"{label}: must be private (0700 directory / 0600 file)")
    if not directory and info.st_nlink != 1:
        raise DiagnosticError(f"{label}: hard-linked files are not accepted")


def open_directory(path: Path, *, private: bool = False) -> int:
    """Open every component with O_NOFOLLOW, retaining a descriptor for relative IO."""
    path = Path(os.path.abspath(os.fspath(path)))
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    descriptor = os.open(path.anchor, flags)
    try:
        for component in path.parts[1:]:
            following = os.open(component, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = following
        if private:
            _private_owner(os.fstat(descriptor), str(path), directory=True)
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def read_private_file(directory: int, name: str, limit: int, *, optional: bool = False) -> bytes | None:
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    try:
        descriptor = os.open(name, flags, dir_fd=directory)
    except FileNotFoundError:
        if optional:
            return None
        raise DiagnosticError(f"missing {name}") from None
    except OSError as exc:
        raise DiagnosticError(f"cannot safely open {name}: {exc.strerror}") from exc
    try:
        info = os.fstat(descriptor)
        _private_owner(info, name)
        if info.st_size > limit:
            raise DiagnosticError(f"{name}: exceeds {limit} byte read limit")
        chunks = bytearray()
        while len(chunks) <= limit:
            part = os.read(descriptor, min(65536, limit + 1 - len(chunks)))
            if not part:
                break
            chunks.extend(part)
        if len(chunks) > limit:
            raise DiagnosticError(f"{name}: grew beyond {limit} byte read limit")
        return bytes(chunks)
    finally:
        os.close(descriptor)


def read_json(directory: int, name: str, *, optional: bool = False) -> dict[str, Any] | None:
    content = read_private_file(directory, name, METADATA_LIMIT, optional=optional)
    if content is None:
        return None
    try:
        result = json.loads(content)
    except (ValueError, UnicodeDecodeError, RecursionError) as exc:
        raise DiagnosticError(f"{name}: invalid JSON") from exc
    if not isinstance(result, dict):
        raise DiagnosticError(f"{name}: expected a JSON object")
    return result


def load_launch(directory: int, path: Path) -> dict[str, Any]:
    launch = read_json(directory, "launch.json")
    assert launch is not None
    if type(launch.get("schemaVersion")) is not int or launch["schemaVersion"] != 1:
        raise DiagnosticError("launch.json: unsupported schemaVersion")
    session = normalized_uuid(launch.get("sessionID"))
    if normalized_uuid(path.name) != session:
        raise DiagnosticError("launch.json session does not match its directory")
    if launch.get("gameID") not in GAME_IDS or path.parent.name != launch["gameID"]:
        raise DiagnosticError("launch.json game ID does not match its directory")
    if launch.get("graphicsBackend") not in ("dxmt", "gptk"):
        raise DiagnosticError("launch.json: unsupported graphics backend")
    if type(launch.get("useDirectX12")) is not bool:
        raise DiagnosticError("launch.json: useDirectX12 must be boolean")
    if "automaticMemoryRelief" in launch and type(launch["automaticMemoryRelief"]) is not bool:
        raise DiagnosticError("launch.json: automaticMemoryRelief must be boolean when present")
    if parse_created_at(launch.get("createdAt")) is None:
        raise DiagnosticError("launch.json: createdAt must be an ISO8601 timestamp with timezone")
    return launch


def parse_created_at(value: Any) -> dt.datetime | None:
    if not isinstance(value, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed if parsed.tzinfo is not None else None
    except ValueError:
        return None


def _number(value: Any, *, nonnegative: bool = True) -> float | int | None:
    if isinstance(value, bool) or not isinstance(value, (float, int)):
        return None
    if isinstance(value, int) and abs(value) > (1 << 64) - 1:
        return None
    if isinstance(value, float) and not math.isfinite(value):
        return None
    if nonnegative and value < 0:
        return None
    return value


def _lookup(value: dict[str, Any], path: tuple[str, ...]) -> Any:
    for key in path:
        if not isinstance(value, dict):
            return None
        value = value.get(key)
    return value


def _selected_layer_is_alive(value: Any) -> bool:
    # NSNumber may encode an Objective-C boolean expression as integer 0/1.
    # Do not coerce other numbers, strings, or truthy containers into evidence.
    return (type(value) is bool and value) or (type(value) is int and value == 1)


def read_events(directory: int, session: str) -> tuple[list[dict[str, Any]], list[str]]:
    events: list[dict[str, Any]] = []
    warnings: list[str] = []
    seen: set[bytes] = set()
    suppressed = 0
    def warn(message: str) -> None:
        nonlocal suppressed
        if len(warnings) < MAX_WARNINGS:
            warnings.append(message)
        else:
            suppressed += 1
    for name in LOG_NAMES:
        try:
            content = read_private_file(directory, name, MAX_LOG_BYTES, optional=True)
        except DiagnosticError as exc:
            warn(str(exc))
            continue
        if content is None:
            continue
        # A concurrent append may leave a partial final record; never parse it as complete.
        lines = content.splitlines(keepends=True)
        for index, raw in enumerate(lines):
            if not raw.endswith(b"\n"):
                warn(f"{name}: ignored incomplete final record")
                continue
            if len(raw) > MAX_RECORD_BYTES:
                warn(f"{name}:{index + 1}: ignored oversized record")
                continue
            if raw in seen:
                continue
            seen.add(raw)
            try:
                event = json.loads(raw)
                if not isinstance(event, dict) or type(event.get("version")) is not int or event["version"] != 1:
                    raise ValueError("unsupported record version")
                if normalized_uuid(event.get("session")) != session:
                    raise ValueError("session mismatch")
                if not isinstance(event.get("type"), str):
                    raise ValueError("missing event type")
            except (ValueError, UnicodeDecodeError, DiagnosticError, RecursionError):
                warn(f"{name}:{index + 1}: ignored invalid or foreign-session record")
                continue
            if len(events) >= MAX_EVENTS:
                warn(f"retained record count exceeds {MAX_EVENTS}; later records were omitted")
                break
            events.append(event)
    # Rotation is read oldest first; a stable sort handles a rename between opening files.
    events.sort(key=lambda item: _number(item.get("uptime_ns")) or 0)
    if suppressed:
        warnings.append(f"{suppressed} additional read warnings suppressed")
    return events, warnings


def process_start_seconds(pid: int) -> float | None:
    """ps lstart is second-granularity corroboration, not a cryptographic PID identity."""
    environment = dict(os.environ, LC_ALL="C", LANG="C")
    try:
        result = subprocess.run(
            ["/bin/ps", "-p", str(pid), "-o", "lstart="],
            check=False, capture_output=True, text=True, timeout=2, env=environment,
        )
        if result.returncode != 0:
            return None
        # Parse English month names without depending on the caller's Python locale.
        pieces = result.stdout.split()
        if len(pieces) != 5:
            return None
        months = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
        hour, minute, second = (int(part) for part in pieces[3].split(":"))
        local = dt.datetime(int(pieces[4]), months.index(pieces[1]) + 1, int(pieces[2]), hour, minute, second)
        return local.timestamp()
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def active_status(directory: int, session: str) -> tuple[bool, str, dict[str, Any] | None]:
    status = read_json(directory, "status.json", optional=True)
    if status is None:
        return False, "monitor status is missing", None
    if type(status.get("version")) is not int or status["version"] != 1:
        return False, "unsupported monitor status version", status
    if normalized_uuid(status.get("session")) != session:
        return False, "monitor status session mismatch", status
    pid = status.get("pid")
    start_ns = status.get("process_start_unix_ns")
    if type(pid) is not int or pid <= 1 or type(start_ns) is not int or start_ns <= 0:
        return False, "monitor process identity is missing", status
    try:
        os.kill(pid, 0)
    except OSError:
        return False, "monitor process is not accessible/alive", status
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    try:
        lock = os.open("session.lock", flags, dir_fd=directory)
    except OSError as exc:
        return False, f"session lock is unavailable ({exc.strerror})", status
    try:
        lock_info = os.fstat(lock)
        _private_owner(lock_info, "session.lock")
        if lock_info.st_size > 128:
            return False, "session lock identity exceeds its size limit", status
        owner = os.read(lock, 128)
        if owner.strip() != str(pid).encode("ascii"):
            return False, "session lock PID does not match monitor status", status
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            pass
        else:
            fcntl.flock(lock, fcntl.LOCK_UN)
            return False, "session lock is not held", status
        actual_start = process_start_seconds(pid)
        if actual_start is None:
            return False, "cannot verify monitor process start time", status
        if abs(actual_start - start_ns / 1_000_000_000) > 1.1:
            return False, "monitor process start time mismatch (possible PID reuse)", status
        return True, "held session lock and live matching process (ps precision: 1 second)", status
    finally:
        os.close(lock)


@dataclass
class Session:
    path: Path
    launch: dict[str, Any]
    events: list[dict[str, Any]] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)
    active: bool = False
    activity_reason: str = "not checked"
    status: dict[str, Any] | None = None

    @property
    def identifier(self) -> str:
        return normalized_uuid(self.launch["sessionID"])


def load_session(path: Path) -> Session:
    path = Path(os.path.abspath(os.fspath(path)))
    # Explicit paths receive the same parent ownership checks as discovered sessions.
    for parent in (path.parent.parent, path.parent):
        parent_descriptor = open_directory(parent)
        try:
            parent_info = os.fstat(parent_descriptor)
            if parent_info.st_uid != os.getuid() or parent_info.st_mode & 0o022:
                raise DiagnosticError(f"{parent}: session parent must be owned by the current user and not writable by others")
        finally:
            os.close(parent_descriptor)
    descriptor = open_directory(path, private=True)
    try:
        launch = load_launch(descriptor, path)
        result = Session(path, launch)
        result.events, result.warnings = read_events(descriptor, result.identifier)
        try:
            result.active, result.activity_reason, result.status = active_status(descriptor, result.identifier)
        except DiagnosticError as exc:
            result.activity_reason = str(exc)
            result.warnings.append(f"unsafe/invalid monitor status: {exc}")
        return result
    finally:
        os.close(descriptor)


def discover_sessions(root: Path) -> tuple[list[Session], list[str]]:
    sessions: list[Session] = []
    warnings: list[str] = []
    try:
        descriptor = open_directory(root)
    except FileNotFoundError:
        return sessions, warnings
    try:
        root_info = os.fstat(descriptor)
        if root_info.st_uid != os.getuid() or root_info.st_mode & 0o022:
            raise DiagnosticError("diagnostics root must be owned by the current user and not writable by others")
        for game in GAME_IDS:
            try:
                game_fd = os.open(game, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=descriptor)
            except FileNotFoundError:
                continue
            except OSError as exc:
                warnings.append(f"{game}: cannot safely open directory ({exc.strerror})")
                continue
            try:
                game_info = os.fstat(game_fd)
                if game_info.st_uid != os.getuid() or game_info.st_mode & 0o022:
                    warnings.append(f"{game}: directory is not owned/protected by the current user")
                    continue
                names = os.listdir(game_fd)
                if len(names) > MAX_DIRECTORY_ENTRIES:
                    raise DiagnosticError(f"{game}: more than {MAX_DIRECTORY_ENTRIES} entries; refusing unbounded discovery")
                for name in names:
                    try:
                        normalized_uuid(name)
                    except DiagnosticError:
                        continue
                    if len(sessions) >= MAX_SESSIONS:
                        raise DiagnosticError(f"more than {MAX_SESSIONS} sessions; use an explicit session path")
                    try:
                        sessions.append(load_session(root / game / name))
                    except (DiagnosticError, OSError) as exc:
                        warnings.append(f"{game}/{name}: {exc}")
            finally:
                os.close(game_fd)
    finally:
        os.close(descriptor)
    sessions.sort(key=lambda item: parse_created_at(item.launch["createdAt"]), reverse=True)
    return sessions, warnings


def select_session(root: Path, selector: str | None) -> Session:
    if selector and (os.path.sep in selector or Path(selector).is_absolute()):
        return load_session(Path(selector).expanduser())
    sessions, warnings = discover_sessions(root)
    if selector:
        identifier = normalized_uuid(selector)
        matches = [item for item in sessions if item.identifier == identifier]
        if len(matches) != 1:
            raise DiagnosticError("session is missing or ambiguous; provide its full directory path")
        return matches[0]
    if not sessions:
        suffix = f" ({'; '.join(warnings[:3])})" if warnings else ""
        raise DiagnosticError(f"no readable sessions; rebuild MiPlay and start a new game session{suffix}")
    # Default reporting is deterministic; an explicit selector is mandatory for writes.
    return sessions[0]


def byte_string(value: Any, *, signed: bool = False) -> str:
    number = _number(value, nonnegative=not signed)
    if number is None:
        return "missing"
    sign = "+" if signed and number >= 0 else ""
    magnitude = abs(number)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if magnitude < 1024 or unit == "TiB":
            return f"{sign}{number:.2f} {unit}" if unit != "B" else f"{sign}{number:.0f} B"
        magnitude /= 1024
        number /= 1024
    raise AssertionError("unreachable")


def event_time(event: dict[str, Any]) -> str:
    unix_ns = _number(event.get("unix_ns"))
    if unix_ns is None:
        return "missing wall-clock timestamp"
    try:
        return dt.datetime.fromtimestamp(unix_ns / 1_000_000_000, dt.timezone.utc).isoformat(timespec="seconds")
    except (OverflowError, OSError, ValueError):
        return "invalid wall-clock timestamp"


def metric_span(samples: list[dict[str, Any]], path: tuple[str, ...]) -> dict[str, Any]:
    values = [(sample, _number(_lookup(sample, path))) for sample in samples]
    available = [(sample, value) for sample, value in values if value is not None]
    if not available:
        return {"first": None, "last": None, "delta": None, "available": 0, "missing": len(values)}
    return {
        "first": available[0][1], "last": available[-1][1],
        "delta": available[-1][1] - available[0][1] if len(available) >= 2 else None,
        "available": len(available), "missing": len(values) - len(available),
        "first_time": event_time(available[0][0]), "last_time": event_time(available[-1][0]),
    }


def _frame_string(frames: Any) -> str:
    if not isinstance(frames, dict):
        return "missing"
    def numeric(name: str, unit: str = "", decimals: int = 2) -> str:
        value = _number(frames.get(name))
        return "missing" if value is None else f"{value:.{decimals}f}{unit}"
    return (
        f"scope={frames.get('scope', 'missing')}, generation={frames.get('generation', 'missing')}; "
        f"window={numeric('window_seconds', 's')}, selected_layer_alive={frames.get('selected_layer_alive', 'missing')}; "
        f"count={numeric('count', decimals=0)}, avg={numeric('avg_ms', 'ms')}, "
        f"p95~={numeric('p95_approx_ms', 'ms')}, max={numeric('max_ms', 'ms')}, "
        f"present_rate={numeric('fps')}/s; >33/50/100ms="
        f"{numeric('over_33ms', decimals=0)}/{numeric('over_50ms', decimals=0)}/{numeric('over_100ms', decimals=0)}; "
        f"invalid/dropped/nonmonotonic={numeric('invalid', decimals=0)}/{numeric('dropped', decimals=0)}/{numeric('nonmonotonic', decimals=0)}"
    )


def automatic_observation(session: Session) -> dict[str, Any]:
    """Keep launch intent separate from native authorization and dynamic policy."""
    dynamic = next((event for event in reversed(session.events) if "auto_policy" in event), None)
    if dynamic is not None:
        policy = dynamic["auto_policy"]
        if not isinstance(policy, dict):
            return {"enabled": None, "state": "unknown (invalid native auto_policy)", "record": dynamic}
        enabled, suspended = policy.get("enabled"), policy.get("suspended")
        if type(enabled) is not bool or type(suspended) is not bool:
            state = "unknown (native enabled/suspended fields are missing or invalid)"
            enabled = None
        elif not enabled:
            state = "observation only"
        elif suspended:
            state = "automatically paused for this session"
        else:
            reason = policy.get("reason")
            state = {
                "warmup": "automatic warmup", "insufficient_frame_history": "automatic waiting for frame history",
                "no_memory": "automatic waiting for memory metrics", "inflight": "automatic/manual relief in progress",
                "cooldown": "automatic cooldown", "backoff": "automatic backoff",
                "no_trigger": "automatic enabled; no trigger", "memory_pressure": "automatic memory-pressure trigger",
                "sustained_growth": "automatic sustained-growth trigger",
            }.get(reason, "automatic enabled; dynamic reason unknown")
        return {"enabled": enabled, "state": state, "policy": policy, "record": dynamic}
    # Old native starts explicitly recorded false; older statuses may omit it.
    start = next((event for event in reversed(session.events) if event.get("type") == "start" and "automatic_relief" in event), None)
    if start is not None:
        enabled = start.get("automatic_relief")
        source = "start record"
    elif session.status is not None and "automatic_relief" in session.status:
        enabled = session.status["automatic_relief"]
        source = "status.json"
    else:
        return {"enabled": None, "state": "legacy observation/unknown (no native automatic fields)"}
    if type(enabled) is not bool:
        return {"enabled": None, "state": f"unknown (invalid automatic_relief in {source})"}
    return {"enabled": enabled,
            "state": "automatic authorized; dynamic state unavailable" if enabled else "observation only",
            "record": start, "source": source}


def _automatic_report_lines(session: Session) -> list[str]:
    intended = session.launch.get("automaticMemoryRelief")
    intent = "enabled by launch (new default)" if intended is True else "observation requested" if intended is False else "not recorded (legacy)"
    actual = automatic_observation(session)
    lines = [f"Launch automatic memory relief preference: {intent}",
             f"Native automatic state (last observed): {actual['state']}"]
    permission = actual["enabled"]
    lines.append("Native automatic authorization: " + ("enabled" if permission is True else "disabled" if permission is False else "unknown"))
    record = actual.get("record")
    if record is not None:
        lines.append(f"Automatic state observation time: {event_time(record)}")
    policy = actual.get("policy")
    if policy is not None:
        lines.append(f"  Native policy reason: {policy.get('reason', 'missing')}; suspension reason: {policy.get('suspension_reason') or 'none/missing'}")
        backoff = _number(policy.get("backoff_seconds"))
        wait = None
        retry = _number(policy.get("next_retry_uptime_ns"))
        observed = _number(record.get("uptime_ns"))
        if retry is not None and observed is not None:
            wait = max(0, retry - observed) / 1_000_000_000
        backoff_text = f"{backoff:g}s" if backoff is not None else "missing"
        wait_text = f"{wait:.1f}s after that observation" if wait is not None else "not scheduled/unknown"
        lines.append(f"  Automatic backoff: {backoff_text}; next retry: {wait_text} (retained observation, not a live countdown)")
        growth = _number(policy.get("growth_samples"))
        lines.append(f"  Post-warmup footprint baseline: {byte_string(policy.get('baseline_phys_footprint_bytes'))}; sustained-growth samples: {growth if growth is not None else 'missing'}")
    if not session.active:
        lines.append("Automatic state is historical/unverified because this monitor is not active; no current execution is implied.")
    return lines


def render_report(session: Session) -> str:
    samples = [event for event in session.events if event.get("type") == "sample"]
    lines = [
        f"Session: {session.identifier}", f"Directory: {session.path}",
        f"Game: {session.launch['gameID']} | backend: {session.launch['graphicsBackend']} | DX12: {session.launch['useDirectX12']}",
        f"Created: {session.launch['createdAt']}",
        f"Monitor: {'active' if session.active else 'inactive/unverified'} ({session.activity_reason})",
        f"Retained records: {len(session.events)}; samples: {len(samples)} (two bounded rotation files only)",
    ]
    lines.extend(_automatic_report_lines(session))
    if session.events:
        lines.append(f"Retained time range: {event_time(session.events[0])} -> {event_time(session.events[-1])}")
    else:
        lines.append("Retained time range: missing; no native metrics were recorded")
    for label, path in (
        ("Process physical footprint", ("memory", "phys_footprint_bytes")),
        ("Process resident", ("memory", "resident_bytes")),
        ("Process compressed", ("memory", "compressed_bytes")),
        ("Metal allocated", ("metal", "allocated_bytes")),
        ("Metal recommended working set", ("metal", "recommended_working_set_bytes")),
    ):
        span = metric_span(samples, path)
        lines.append(
            f"{label}: {byte_string(span['first'])} -> {byte_string(span['last'])}; "
            f"delta={byte_string(span['delta'], signed=True)}; observations={span['available']}, missing/null={span['missing']}"
        )
        if span["available"]:
            lines.append(f"  Metric observation range: {span['first_time']} -> {span['last_time']}")
    pressures: dict[str, int] = {}
    pressure_order: list[str] = []
    for sample in samples:
        value = sample.get("pressure")
        label = value if value in ("normal", "warning", "critical", "unknown") else "missing/null"
        pressures[label] = pressures.get(label, 0) + 1
        pressure_order.append(label)
    pressure_change = f"{pressure_order[0]} -> {pressure_order[-1]}" if pressure_order else "missing"
    lines.append("System memory pressure: " + pressure_change + "; samples: " + (", ".join(f"{key}={value}" for key, value in pressures.items()) or "missing"))
    lines.append("Latest selected Metal-layer present interval window: " + _frame_string(samples[-1].get("frames") if samples else None))
    lines.append("Present intervals cover the first observed Metal layer, not game/HUD FPS. A rebuilt layer is not substituted. Percentiles are per-window approximations and are not combined across windows.")
    relief = [event for event in session.events if event.get("type") == "relief_result"]
    pending = [event for event in session.events if event.get("type") == "relief_started"]
    for event in pending:
        lines.append(f"Relief started: {event_time(event)}; source={event.get('source', 'legacy/unknown')}; trigger={event.get('trigger', 'legacy/unknown')}; nonce={event.get('nonce', 'missing')}")
    if not relief:
        lines.append("Relief: no completed automatic/manual relief result in retained records; evidence insufficient.")
        if pending:
            lines.append(f"Relief start records retained: {len(pending)}; a 30-second result may still be pending or rotated out.")
    for index, result in enumerate(relief, 1):
        before = result.get("before") if isinstance(result.get("before"), dict) else {}
        after = result.get("after") if isinstance(result.get("after"), dict) else {}
        lines.append(f"Relief #{index}: {event_time(result)}; source={result.get('source', 'legacy/unknown')}; trigger={result.get('trigger', 'legacy/unknown')}; native outcome={result.get('outcome', 'missing')}; window={result.get('window_seconds', 'missing')}s")
        lines.append(f"  Allocator reported returned bytes: {byte_string(result.get('relief_returned_bytes'))}; this is not measured process-memory reduction.")
        duration = _number(result.get("duration_ms"))
        duration_text = f"{duration:.3f}ms" if duration is not None else "missing"
        lines.append(f"  Allocator call duration: {duration_text}; immediate footprint: {byte_string(result.get('footprint_immediate_after_bytes'))}")
        for label, path in (("Footprint", ("memory", "phys_footprint_bytes")), ("Metal allocated", ("metal", "allocated_bytes"))):
            first = _number(_lookup(before, path))
            last = _number(_lookup(after, path))
            delta = last - first if first is not None and last is not None else None
            lines.append(f"  {label} before/after: {byte_string(first)} -> {byte_string(last)}; delta={byte_string(delta, signed=True)}")
        lines.append("  Frames before: " + _frame_string(before.get("frames")))
        lines.append("  Frames after:  " + _frame_string(after.get("frames")))
        lines.append(f"  Pressure before/after: {before.get('pressure') or 'missing'} -> {after.get('pressure') or 'missing'}")
        outcome = result.get("outcome")
        explanation = {
            "no_benefit": "No observed benefit. Inspect the recorded automatic backoff/state above.",
            "frame_regression": "Frame regression was observed. Inspect the recorded automatic suspension/state above.",
            "inconclusive": "Evidence insufficient. Inspect the recorded automatic backoff/state above.",
            "observed_improvement": "A decrease was observed; changing workload can also change memory. This does not establish a causal benefit or guarantee smooth frames.",
        }.get(outcome, "Unknown result; evidence insufficient. Inspect the recorded automatic policy state above.")
        if outcome == "observed_improvement":
            required_frames = (before.get("frames"), after.get("frames"))
            valid_frames = all(
                isinstance(frames, dict)
                and frames.get("scope") == "first_observed_metal_layer"
                and frames.get("generation") == 1
                and _selected_layer_is_alive(frames.get("selected_layer_alive"))
                and (_number(frames.get("count")) or 0) >= 30
                and all(_number(frames.get(key)) is not None for key in ("avg_ms", "p95_approx_ms", "max_ms"))
                for frames in required_frames
            )
            valid_memory = all(_number(_lookup(snapshot, ("memory", "phys_footprint_bytes"))) is not None for snapshot in (before, after))
            if not valid_frames or not valid_memory or result.get("window_seconds") != 30:
                explanation = "Evidence insufficient in the retained before/after fields to assess the native improvement label. Inspect the recorded automatic policy state above."
        lines.append("  Assessment: " + explanation)
    rejections = [event for event in session.events if event.get("type") == "request_rejected"]
    for result in rejections:
        lines.append(f"Relief rejected: {event_time(result)}; reason={result.get('reason', 'missing')}")
    lines.append("Physical footprint and Metal allocation use different accounting; neither is assumed equal to HUD App, and they must not be added together.")
    lines.append("New MiPlay launches request automatic relief by default; native authorization and policy state above determine this session. Reporting never submits a request. Pausing after a costly call or frame regression cannot guarantee zero stutter.")
    lines.extend("Warning: " + warning for warning in session.warnings)
    return "\n".join(lines)


def request_relief(session: Session, goal_bytes: int = MAX_GOAL_BYTES) -> str:
    if type(goal_bytes) is not int or not 0 < goal_bytes <= MAX_GOAL_BYTES:
        raise DiagnosticError(f"goal must be between 1 and {MAX_GOAL_BYTES} bytes")
    descriptor = open_directory(session.path, private=True)
    try:
        launch = load_launch(descriptor, session.path)
        if normalized_uuid(launch["sessionID"]) != session.identifier:
            raise DiagnosticError("session metadata changed")
        active, reason, _ = active_status(descriptor, session.identifier)
        if not active:
            raise DiagnosticError(f"refusing relief for inactive/unverified session: {reason}")
        for name in ("relief.request", "relief.processing"):
            try:
                os.stat(name, dir_fd=descriptor, follow_symlinks=False)
            except FileNotFoundError:
                continue
            raise DiagnosticError(f"{name} already exists; refusing to overwrite a pending or rejected request")
        nonce = str(uuid.uuid4())
        # Preserve launch spelling for peers that compare the UUID text literally.
        content = f"v1:{launch['sessionID']}:{nonce}:{goal_bytes}\n".encode("ascii")
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC
        try:
            request = os.open("relief.request", flags, 0o600, dir_fd=descriptor)
        except FileExistsError as exc:
            raise DiagnosticError("relief.request already exists; request was not overwritten") from exc
        try:
            info = os.fstat(request)
            _private_owner(info, "relief.request")
            view = memoryview(content)
            while view:
                written = os.write(request, view)
                if written <= 0:
                    raise DiagnosticError("could not write complete relief request")
                view = view[written:]
            os.fsync(request)
        finally:
            os.close(request)
        os.fsync(descriptor)
        return nonce
    finally:
        os.close(descriptor)


def make_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT, help="diagnostics root (default: MiPlay Application Support)")
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("list", help="list retained sessions; never request relief")
    report = subparsers.add_parser("report", help="report a session; defaults to the newest readable session")
    report.add_argument("--session", help="full session directory path or full UUID")
    relief = subparsers.add_parser("relief", help="explicitly request one manual allocator relief attempt, sharing the native automatic cooldown")
    relief.add_argument("--session", required=True, help="active session directory path or full UUID")
    relief.add_argument("--goal-bytes", type=int, default=MAX_GOAL_BYTES, help="positive byte goal, maximum/default 67108864")
    return parser


def main(argv: list[str] | None = None) -> int:
    arguments = make_parser().parse_args(argv)
    try:
        if arguments.command == "list":
            sessions, warnings = discover_sessions(arguments.root.expanduser())
            if not sessions:
                print("No readable sessions. Rebuild MiPlay and start a new game session to record telemetry.")
            for session in sessions:
                state = "active" if session.active else "inactive/unverified"
                print(f"{session.identifier} | {session.launch['gameID']} | {session.launch['graphicsBackend']} | DX12={session.launch['useDirectX12']} | {state} | {session.launch['createdAt']}")
                print(f"  {session.path}")
                print(f"  Native automatic state (last observed): {automatic_observation(session)['state']}")
                if not session.active:
                    print(f"  {session.activity_reason}")
                for warning in session.warnings:
                    print(f"  Warning: {warning}")
            for warning in warnings:
                print(f"Warning: {warning}", file=sys.stderr)
        elif arguments.command == "report":
            print(render_report(select_session(arguments.root.expanduser(), arguments.session)))
        else:
            session = select_session(arguments.root.expanduser(), arguments.session)
            nonce = request_relief(session, arguments.goal_bytes)
            print(f"Explicit relief request queued: session={session.identifier}, nonce={nonce}, goal={arguments.goal_bytes} bytes")
            print("Wait at least 30 seconds, then run report for the observed before/after result. The native monitor enforces a 300-second cooldown.")
        return 0
    except (DiagnosticError, OSError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
