#!/usr/bin/env python3
"""Bounded, read-only performance comparison for an explicitly selected game PID.

Example (run both builds in the same scene for 20-30 minutes):
  python3 Tools/GameMemory/collect_session.py --pid 1234 --label stable-dxmt \
      --output /private/tmp/miplay-stable-observation --duration 1800

The output directory must be new. Only numeric metrics and fixed status codes
are retained; arbitrary console text, paths, and environment values are omitted.
Memory is proc_pid_rusage(RUSAGE_INFO_V0) physical footprint / resident bytes.
These are separate from HUD App and Metal memory and must never be added.
No native auto-monitor, memory relief, task port, or game signals are used.

Apple sources (checked 2026-11-21):
https://developer.apple.com/documentation/xcode/monitoring-your-metal-apps-graphics-performance
  Current console layout: first frame, graphics memory, process memory,
  then pairs of present interval and GPU time. Header memory units are not
  specified there, so those values remain reported floats, never converted.
https://developer.apple.com/videos/play/tech-talks/110339/ (5:55)
  Present interval / GPU time are milliseconds. Its older header layout differs;
  we use only the current documentation's header, never the old missed-frame field.
https://developer.apple.com/documentation/xcode/understanding-metal-performance-hud-metrics
  Present intervals measure displayed drawable timing, not simulation frame rate.
Local Apple MetalPerformanceHUD(1) and metalperftrace(1), May 2026:
  Console logging is deprecated. metalperftrace listen --json --pid streams
  live per-layer metrics without collecting unbounded trace files.

The default Metal source is Apple's PID-filtered metalperftrace listener. It
does not require the HUD overlay. The optional --hud-console source reads the
legacy HUD console stream. --hud-log tails a single-launch file from its end
and cannot verify PID provenance. Use the same source for both measurements.
"""
from __future__ import annotations

import argparse
import bisect
from collections import Counter
from dataclasses import dataclass, field
import errno
import json
import math
import os
from pathlib import Path
import pty
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time
import tty
from typing import Any

MAX_LOG_BYTES = 512 * 1024
MAX_LINE_BYTES = 64 * 1024
MAX_METAL_RECORD_BYTES = 512 * 1024
MAX_PAIRS = 2048
MEMORY_INTERVAL = 10.0
LABELS = ("stable-dxmt", "stable-gptk-dx12", "wine1122-x86_64-gptk-dx12", "wine1122-arm64-dxmt", "wine1122-arm64-vkd3d")
HISTOGRAM_BOUNDS = tuple(i / 2 for i in range(1, 201)) + (125, 150, 200, 250, 333, 500, 1000, 2000, 5000, 10000, 60000)


class CollectionError(Exception):
    """Fixed, user-readable collection failure; no raw subprocess text."""


def number(value: Any) -> float | None:
    if type(value) not in (int, float):
        return None
    try:
        result = float(value)
    except OverflowError:
        return None
    return result if math.isfinite(result) else None


class MetalJSONStream:
    """Accept compact and pretty-printed objects, bounding partial input."""

    def __init__(self) -> None:
        self.buffer: list[str] = []
        self.size = 0
        self.depth = 0
        self.quoted = self.escape = self.discard = False
        self.counters: Counter[str] = Counter()

    def consume(self, line: str) -> list[dict[str, Any]]:
        records = []
        start = 0
        for index, char in enumerate(line):
            if self.depth == 0:
                if char == "{":
                    self.depth = 1
                    start = index
                continue
            if self.quoted:
                if self.escape:
                    self.escape = False
                elif char == "\\":
                    self.escape = True
                elif char == '"':
                    self.quoted = False
            elif char == '"':
                self.quoted = True
            elif char == "{":
                self.depth += 1
            elif char == "}":
                self.depth -= 1
                if not self.depth:
                    self.append(line[start:index + 1])
                    if not self.discard:
                        try:
                            records.append(json.loads("".join(self.buffer)))
                        except (ValueError, RecursionError):
                            self.counters["invalid_objects"] += 1
                    self.buffer.clear()
                    self.size = 0
                    self.discard = False
        if self.depth:
            self.append(line[start:] + "\n")
        elif not records and line and not line.isspace() and not line.lstrip().startswith(("{", "}")):
            self.counters["non_object_lines"] += 1
        return records

    def append(self, part: str) -> None:
        if self.discard:
            return
        self.size += len(part.encode("utf-8"))
        if self.size > MAX_METAL_RECORD_BYTES:
            self.buffer.clear()
            self.discard = True
            self.counters["oversized_objects"] += 1
        else:
            self.buffer.append(part)


@dataclass
class MetalAggregate:
    count: int = 0
    total_ms: float = 0.0
    minimum: float | None = None
    maximum: float | None = None

    def add(self, record: Any) -> None:
        if not isinstance(record, dict):
            return
        count = record.get("Count")
        total, minimum, maximum = (number(record.get(key)) for key in ("Total (ms)", "Min (ms)", "Max (ms)"))
        if type(count) is not int or not 0 < count <= 1_000_000 or any(
                value is None or not 0 <= value <= 1_000_000_000 for value in (total, minimum, maximum)):
            return
        if minimum > maximum or not minimum - 0.001 <= total / count <= maximum + 0.001:
            return
        self.count += count
        self.total_ms += total
        self.minimum = minimum if self.minimum is None else min(self.minimum, minimum)
        self.maximum = maximum if self.maximum is None else max(self.maximum, maximum)

    def summary(self) -> dict[str, Any]:
        return {"count": self.count, "mean_ms": self.total_ms / self.count if self.count else None,
                "min_ms": self.minimum, "max_ms": self.maximum, "p95_ms_approx": None,
                "p99_ms_approx": None, "percentile_method": "aggregated_source_no_quantiles"}


class MetalStats:
    """Use a single presented layer per window, checking identity where reported."""

    def __init__(self, pid: int) -> None:
        self.pid = pid
        self.layer_key: tuple[int, int, int, str] | None = None
        self.last_end: int | None = None
        self.used_unidentified_layer = False
        self.frame_count = 0
        self.total_seconds = 0.0
        self.present = MetalAggregate()
        self.gpu = MetalAggregate()
        self.counters: Counter[str] = Counter()
        self.last_metal_allocated_mib: float | None = None
        self.latest_window: dict[str, Any] | None = None

    def consume(self, record: dict[str, Any]) -> None:
        if type(record.get("PID")) is not int or record["PID"] != self.pid:
            self.counters["wrong_pid_records"] += 1
            return
        layers = record.get("Layers")
        if not isinstance(layers, list):
            self.counters["unsupported_records"] += 1
            return
        candidates = []
        for layer in layers:
            if not isinstance(layer, dict):
                continue
            config, window = layer.get("Configuration"), layer.get("Performance Stats")
            if not isinstance(window, dict):
                continue
            start, end = (window.get(key) for key in ("Start Mach Continuous Time", "End Mach Continuous Time"))
            if (any(type(value) is not int or not 0 < value <= 2**64 - 1
                    for value in (start, end)) or start >= end):
                continue
            layer_key = None
            if isinstance(config, dict):
                started, width, height = (config.get(key) for key in (
                    "Start Mach Continuous Time", "Width (pixels)", "Height (pixels)"))
                name = config.get("Name")
                if (type(started) is int and 0 < started <= 2**64 - 1
                        and all(type(value) is int and 0 < value <= 32768 for value in (width, height))
                        and isinstance(name, str) and len(name) <= 1024):
                    layer_key = (started, width, height, name)
            presented = window.get("Presented Frame Stats")
            if not isinstance(presented, dict):
                continue
            count, duration, fps = (
                presented.get("Frame Count"), number(window.get("Duration MCT Seconds")), number(presented.get("FPS")))
            if (type(count) is not int or not 0 < count <= 1_000_000
                    or duration is None or not 0 < duration <= 7200 or fps is None or not 0 < fps <= 100000
                    or not math.isclose(count / duration, fps, rel_tol=.01)):
                continue
            candidates.append((layer_key, window, presented, count, duration))
        if not candidates:
            self.counters["missing_presenting_layer_records"] += 1
            return
        if self.layer_key is None and all(candidate[0] is not None for candidate in candidates):
            self.layer_key = max(candidates, key=lambda item: (item[0][1] * item[0][2], item[3]))[0]
        selected = [candidate for candidate in candidates if candidate[0] is not None and candidate[0] == self.layer_key]
        # The live listener may emit stats without Configuration when attached
        # after the layer was created. Accept such a window only with one
        # presenting layer and expose the weaker identity scope in the report.
        if not selected and len(candidates) == 1 and candidates[0][0] is None:
            selected = candidates
        if len(selected) != 1:
            self.counters["selected_layer_missing_or_ambiguous_records"] += 1
            return
        layer_key, window, presented, count, duration = selected[0]
        start, end = window["Start Mach Continuous Time"], window["End Mach Continuous Time"]
        if self.last_end is not None and start < self.last_end:
            self.counters["overlapping_or_stale_window_records"] += 1
            return
        self.last_end = end
        self.used_unidentified_layer |= layer_key is None
        self.frame_count += count
        self.total_seconds += duration
        self.present.add(window.get("Frame-On-Glass Interval Stats"))
        self.gpu.add(presented.get("On-GPU Walltime Stats"))
        display_window, gpu_window = MetalAggregate(), MetalAggregate()
        display_window.add(window.get("Frame-On-Glass Interval Stats"))
        gpu_window.add(presented.get("On-GPU Walltime Stats"))
        self.latest_window = {"duration_seconds": duration, "fps": count / duration,
                              "present_interval": display_window.summary(), "gpu_time": gpu_window.summary()}
        resource = record.get("Resource Usage")
        if isinstance(resource, dict):
            allocated = number(resource.get("Metal Device Allocated Size (MiB)"))
            if allocated is not None and 0 <= allocated <= 1_000_000:
                self.last_metal_allocated_mib = allocated
        self.counters["accepted_windows"] += 1

    def summary(self, histogram: bool = False) -> dict[str, Any]:
        del histogram
        return {"source": "apple_metalperftrace_listen",
                "usable_for_comparison": bool(self.frame_count and self.present.count),
                "scope": ("sole_presenting_layer_in_unidentified_time_windows"
                          if self.used_unidentified_layer else "first_largest_presenting_metal_layer"),
                "layer_pixels": list(self.layer_key[1:3]) if self.layer_key else None,
                "presented_frame_count": self.frame_count, "sampled_window_seconds": self.total_seconds,
                "sampled_present_rate_fps": self.frame_count / self.total_seconds if self.total_seconds else None,
                "present_interval": self.present.summary(), "gpu_time": self.gpu.summary(),
                "last_metal_device_allocated_mib": self.last_metal_allocated_mib, "latest_window": self.latest_window,
                "counters": dict(self.counters)}


@dataclass
class Distribution:
    count: int = 0
    total: float = 0.0
    maximum: float | None = None
    bins: list[int] = field(default_factory=lambda: [0] * (len(HISTOGRAM_BOUNDS) + 1))
    over_33_ms: int = 0
    over_50_ms: int = 0
    over_100_ms: int = 0

    def add(self, value: float) -> None:
        self.count += 1
        self.total += value
        self.maximum = value if self.maximum is None else max(self.maximum, value)
        self.bins[bisect.bisect_left(HISTOGRAM_BOUNDS, value)] += 1
        self.over_33_ms += value > 33
        self.over_50_ms += value > 50
        self.over_100_ms += value > 100

    def percentile(self, quantile: float) -> float | None:
        if not self.count:
            return None
        target = math.ceil(self.count * quantile)
        accumulated = 0
        for index, count in enumerate(self.bins):
            accumulated += count
            if accumulated >= target:
                return HISTOGRAM_BOUNDS[index] if index < len(HISTOGRAM_BOUNDS) else None
        return None

    def summary(self, histogram: bool = False) -> dict[str, Any]:
        result = {"count": self.count, "mean_ms": self.total / self.count if self.count else None,
                  "p95_ms_approx": self.percentile(.95), "p99_ms_approx": self.percentile(.99),
                  "max_ms": self.maximum, "over_33_ms": self.over_33_ms,
                  "over_50_ms": self.over_50_ms, "over_100_ms": self.over_100_ms,
                  "percentile_method": "fixed_bucket_upper_bound"}
        if histogram:
            result["histogram_upper_bounds_ms"] = HISTOGRAM_BOUNDS
            result["histogram_counts"] = self.bins
        return result


class HUDStats:
    def __init__(self) -> None:
        self.present = Distribution()
        self.gpu = Distribution()
        self.counters: Counter[str] = Counter()
        self.last_end: int | None = None
        self.graphics_memory_reported: float | None = None
        self.process_memory_reported: float | None = None
        self.ambiguous_sequence = False

    def consume(self, message: str) -> None:
        if not message.startswith("metal-HUD:"):
            self.counters["non_hud_records"] += 1
            return
        fields = message[len("metal-HUD:"):].strip().split(",")
        if len(fields) < 5 or len(fields) > 3 + 2 * MAX_PAIRS or (len(fields) - 3) % 2:
            self.counters["unsupported_records"] += 1
            return
        try:
            if not fields[0].strip().isascii() or not fields[0].strip().isdecimal():
                raise ValueError
            first = int(fields[0])
            values = [float(value) for value in fields[1:]]
            if first > 2**53 or any(not math.isfinite(value) or value < 0 or value > 1e18 for value in values):
                raise ValueError
            if any(value > 60000 for value in values[2:]):
                raise ValueError
        except (ValueError, OverflowError):
            self.counters["unsupported_records"] += 1
            return
        count = (len(fields) - 3) // 2
        if self.ambiguous_sequence:
            self.counters["ignored_after_sequence_reset"] += 1
            return
        if self.last_end is not None and first < self.last_end:
            # Multiple layers, reset, or duplicate records cannot be distinguished
            # by this unstructured format. Stop instead of merging their timings.
            self.ambiguous_sequence = True
            self.counters["overlap_or_reset_records"] += 1
            return
        if self.last_end is not None and first > self.last_end:
            self.counters["missing_frame_numbers"] += first - self.last_end
        self.last_end = first + count
        self.graphics_memory_reported, self.process_memory_reported = values[:2]
        for index in range(2, len(values), 2):
            present, gpu = values[index:index + 2]
            if present > 0:
                self.present.add(present)
                self.gpu.add(gpu)
            else:
                self.counters["invalid_present_intervals"] += 1
        self.counters["accepted_records"] += 1

    def summary(self, histogram: bool = False) -> dict[str, Any]:
        usable = bool(self.present.count) and not self.ambiguous_sequence
        return {"source": "apple_current_console_layout", "usable_for_comparison": usable,
                "scope": "one_unverified_hud_frame_sequence",
                "sampled_present_rate_fps": 1000 * self.present.count / self.present.total if usable else None,
                "present_interval": self.present.summary(histogram), "gpu_time": self.gpu.summary(histogram),
                "last_graphics_memory_reported": self.graphics_memory_reported,
                "last_process_memory_reported": self.process_memory_reported,
                "hud_memory_unit": "reported_unit_unspecified", "counters": dict(self.counters)}


class MemoryStats:
    def __init__(self) -> None:
        self.metrics: dict[str, dict[str, Any]] = {}

    def add(self, sample: dict[str, Any], elapsed: float) -> None:
        for name in ("phys_footprint_bytes", "resident_bytes"):
            value = sample.get(name)
            if type(value) is not int or value < 0:
                continue
            metric = self.metrics.setdefault(name, {"count": 0, "first": value, "last": value,
                "min": value, "max": value, "first_elapsed_seconds": elapsed, "last_elapsed_seconds": elapsed,
                "sum_t": 0.0, "sum_v": 0.0, "sum_tt": 0.0, "sum_tv": 0.0})
            metric["count"] += 1
            metric["last"] = value
            metric["last_elapsed_seconds"] = elapsed
            metric["min"], metric["max"] = min(metric["min"], value), max(metric["max"], value)
            metric["sum_t"] += elapsed
            metric["sum_v"] += value
            metric["sum_tt"] += elapsed * elapsed
            metric["sum_tv"] += elapsed * value

    def summary(self) -> dict[str, Any]:
        result = {}
        for name, metric in self.metrics.items():
            count = metric["count"]
            denominator = count * metric["sum_tt"] - metric["sum_t"]**2
            result[name] = {key: value for key, value in metric.items() if not key.startswith("sum_")}
            result[name]["delta_bytes"] = metric["last"] - metric["first"] if count > 1 else None
            result[name]["linear_growth_bytes_per_minute"] = (
                60 * (count * metric["sum_tv"] - metric["sum_t"] * metric["sum_v"]) / denominator
                if count > 1 and denominator > 0 else None)
        return result


def validate_identity(sample: dict[str, Any], pid: int, uid: int, initial: dict[str, Any] | None = None) -> str | None:
    if "error" in sample:
        return sample["error"] if sample["error"] in {"process_unavailable", "process_exited", "owner_mismatch", "identity_changed", "identity_unavailable", "sampling_failed"} else "invalid_helper_record"
    keys = ("pid", "uid", "process_start_unix_ns", "process_start_abstime", "phys_footprint_bytes", "resident_bytes")
    if sample.get("version") != 1 or any(type(sample.get(key)) is not int or sample[key] < 0 for key in keys):
        return "invalid_helper_record"
    if sample["pid"] != pid or sample["uid"] != uid:
        return "owner_or_pid_changed"
    if not sample["process_start_unix_ns"] or not sample["process_start_abstime"]:
        return "identity_unavailable"
    if initial is not None and any(sample[key] != initial[key] for key in ("pid", "uid", "process_start_unix_ns", "process_start_abstime")):
        return "pid_reused"
    return None


def compile_helper(directory: Path) -> Path:
    executable = directory / "process_sample"
    try:
        result = subprocess.run(["/usr/bin/clang", "-O2", "-Wall", "-Wextra", "-Werror",
            str(Path(__file__).with_name("process_sample.c")), "-o", str(executable)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise CollectionError("native_helper_compiler_unavailable") from exc
    if result.returncode:
        raise CollectionError("native_helper_compilation_failed")
    return executable


def sample_native(helper: Path, pid: int) -> dict[str, Any]:
    try:
        result = subprocess.run([str(helper), str(pid)], stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, timeout=3, check=False)
        if len(result.stdout) > 8192:
            return {"error": "invalid_helper_record"}
        record = json.loads(result.stdout)
        return record if isinstance(record, dict) else {"error": "invalid_helper_record"}
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return {"error": "sampling_failed"}


def create_private_directory(path: Path) -> int:
    path = Path(os.path.abspath(path))
    if path == Path(path.anchor):
        raise CollectionError("output_must_be_new_directory")
    descriptor = os.open(path.anchor, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        for component in path.parts[1:-1]:
            next_descriptor = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = next_descriptor
        os.mkdir(path.name, 0o700, dir_fd=descriptor)
        result = os.open(path.name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC, dir_fd=descriptor)
        return result
    finally:
        os.close(descriptor)


class RotatingWriter:
    def __init__(self, directory: int, maximum: int = MAX_LOG_BYTES) -> None:
        self.directory, self.maximum, self.size = directory, maximum, 0
        self.descriptor = self._open()

    def _open(self) -> int:
        return os.open("events.jsonl", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                       0o600, dir_fd=self.directory)

    def write(self, record: dict[str, Any]) -> None:
        encoded = json.dumps(record, separators=(",", ":"), allow_nan=False).encode() + b"\n"
        if len(encoded) > self.maximum:
            raise CollectionError("oversized_metric_record")
        if self.size + len(encoded) > self.maximum:
            os.close(self.descriptor)
            os.replace("events.jsonl", "events.1.jsonl", src_dir_fd=self.directory, dst_dir_fd=self.directory)
            self.descriptor, self.size = self._open(), 0
        view = memoryview(encoded)
        while view:
            count = os.write(self.descriptor, view)
            if count <= 0:
                raise CollectionError("metric_write_failed")
            view = view[count:]
        self.size += len(encoded)

    def close(self) -> None:
        if self.descriptor >= 0:
            os.close(self.descriptor)
            self.descriptor = -1


def write_summary(directory: int, summary: dict[str, Any]) -> None:
    encoded = json.dumps(summary, separators=(",", ":"), allow_nan=False).encode() + b"\n"
    if len(encoded) > 64 * 1024:
        raise CollectionError("summary_too_large")
    descriptor = os.open("summary.tmp", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                         0o600, dir_fd=directory)
    try:
        with os.fdopen(descriptor, "wb") as output:
            output.write(encoded)
        os.replace("summary.tmp", "summary.json", src_dir_fd=directory, dst_dir_fd=directory)
    except BaseException:
        try:
            os.unlink("summary.tmp", dir_fd=directory)
        except OSError:
            pass
        raise


class BoundedLineSource:
    """Bounded nonblocking pipe / file tail; never retains arbitrary input text."""
    def __init__(self, kind: str, command: list[str] | None = None, path: Path | None = None,
                 line_buffered: bool = False) -> None:
        self.kind = kind
        self.process: subprocess.Popen[bytes] | None = None
        self.selector = selectors.DefaultSelector()
        self.descriptor: int | None = None
        self.terminal = None
        self.buffer = bytearray()
        self.discarding = False
        self.counters: Counter[str] = Counter()
        try:
            if path is not None:
                self.descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
                info = os.fstat(self.descriptor)
                if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                    raise CollectionError("hud_log_not_owned_regular_file")
                os.lseek(self.descriptor, 0, os.SEEK_END)
            else:
                stdout = subprocess.PIPE
                terminal_input = None
                try:
                    if line_buffered:
                        # metalperftrace delays writing several updates to a pipe.
                        # A terminal requests live line buffering without collecting a trace.
                        master, terminal_input = pty.openpty()
                        self.terminal = os.fdopen(master, "rb", buffering=0)
                        tty.setraw(terminal_input)
                        stdout = terminal_input
                    self.process = subprocess.Popen(command, stdout=stdout, stderr=subprocess.PIPE,
                        stdin=subprocess.DEVNULL, bufsize=0)
                finally:
                    if terminal_input is not None:
                        os.close(terminal_input)
                output = self.terminal if self.terminal is not None else self.process.stdout
                assert output is not None and self.process.stderr is not None
                for stream in (output, self.process.stderr):
                    os.set_blocking(stream.fileno(), False)
                    self.selector.register(stream, selectors.EVENT_READ, stream is self.process.stderr)
        except BaseException:
            self.close()
            raise

    def _lines(self, chunk: bytes) -> list[str]:
        lines = []
        for part in chunk.splitlines(keepends=True):
            complete = part.endswith(b"\n")
            if len(self.buffer) + len(part) > MAX_LINE_BYTES:
                self.buffer.clear()
                self.discarding = True
                self.counters["oversized_lines"] += 1
            if not self.discarding:
                self.buffer.extend(part)
            if complete:
                if not self.discarding:
                    try:
                        lines.append(self.buffer.decode("utf-8").rstrip("\r\n"))
                    except UnicodeDecodeError:
                        self.counters["invalid_utf8_lines"] += 1
                self.buffer.clear()
                self.discarding = False
        return lines

    def poll(self) -> list[str]:
        lines: list[str] = []
        for _ in range(16):
            if self.descriptor is not None:
                ready = [(self.descriptor, False)]
                # If the same file is truncated, resume at its new beginning.
                if os.fstat(self.descriptor).st_size < os.lseek(self.descriptor, 0, os.SEEK_CUR):
                    os.lseek(self.descriptor, 0, os.SEEK_SET)
                    self.buffer.clear()
                    self.counters["file_truncated"] += 1
            else:
                ready = [(key.fileobj.fileno(), key.data) for key, _ in self.selector.select(0)]
            if not ready:
                break
            read_any = False
            for descriptor, is_stderr in ready:
                try:
                    chunk = os.read(descriptor, 8192)
                except BlockingIOError:
                    continue
                except OSError as error:
                    if self.terminal is None or descriptor != self.terminal.fileno() or error.errno != errno.EIO:
                        raise
                    chunk = b""  # Darwin PTY can report EIO when its slave closes.
                if not chunk:
                    if self.descriptor is None:
                        try:
                            self.selector.unregister(descriptor)
                        except KeyError:
                            pass
                    continue
                read_any = True
                if is_stderr:
                    self.counters["stderr_bytes_discarded"] += len(chunk)
                else:
                    lines.extend(self._lines(chunk))
            if not read_any:
                break
        return lines

    def close(self) -> None:
        # Only processes spawned by this object are signalled, never the game PID.
        if self.process is not None:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    self.process.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait(timeout=2)
            for stream in (self.process.stdout, self.process.stderr):
                if stream is not None:
                    stream.close()
        if self.descriptor is not None:
            os.close(self.descriptor)
            self.descriptor = None
        if self.terminal is not None:
            self.terminal.close()
            self.terminal = None
        self.selector.close()

    def status(self) -> dict[str, Any]:
        return {"kind": self.kind, "exit_code": self.process.poll() if self.process else None,
                "pid_provenance": "unverified_single_launch_file" if self.descriptor is not None else "filtered_pid",
                "counters": dict(self.counters)}


def consume_unified(line: str, pid: int, stats: HUDStats) -> None:
    try:
        record = json.loads(line)
    except ValueError:
        stats.counters["unsupported_transport_records"] += 1
        return
    if not isinstance(record, dict):
        stats.counters["unsupported_transport_records"] += 1
        return
    source_pid = record.get("processID", record.get("processIdentifier"))
    if type(source_pid) is not int or source_pid != pid or record.get("subsystem") != "com.apple.metal.hud":
        stats.counters["wrong_pid_or_subsystem_records"] += 1
        return
    message = record.get("eventMessage")
    if not isinstance(message, str):
        stats.counters["unsupported_transport_records"] += 1
        return
    stats.consume(message)


def run_collection(args: argparse.Namespace) -> dict[str, Any]:
    if sys.platform != "darwin":
        raise CollectionError("macos_required")
    with tempfile.TemporaryDirectory(prefix="miplay-process-sample-") as temporary:
        helper = compile_helper(Path(temporary))
        initial = sample_native(helper, args.pid)
        error = validate_identity(initial, args.pid, os.getuid())
        if error:
            raise CollectionError(error)
        directory = create_private_directory(args.output)
        try:
            writer = RotatingWriter(directory)
        except BaseException:
            os.close(directory)
            raise
        source: BoundedLineSource | None = None
        source_error: str | None = None
        frames: HUDStats | MetalStats
        metal_stream = MetalJSONStream()
        using_metal = args.hud_log is None and not args.hud_console
        frames = MetalStats(args.pid) if using_metal else HUDStats()
        memory = MemoryStats()
        started, stop_reason = time.monotonic(), "duration_completed"
        metadata = {"schemaVersion": 1, "label": args.label, "pid": args.pid, "uid": initial["uid"],
                    "process_start_unix_ns": initial["process_start_unix_ns"],
                    "process_start_abstime": initial["process_start_abstime"],
                    "collector_requests_memory_relief": False,
                    "memory_source": "proc_pid_rusage_RUSAGE_INFO_V0", "interval_seconds": MEMORY_INTERVAL}
        def event(kind: str, **metrics: Any) -> None:
            writer.write({"type": kind, "unix_ns": time.time_ns(), "elapsed_seconds": time.monotonic() - started,
                          **metadata, **metrics})
        try:
            event("start", requested_duration_seconds=args.duration)
            try:
                if args.hud_log is not None:
                    source = BoundedLineSource("hud_file_tail", path=args.hud_log)
                elif args.hud_console:
                    source = BoundedLineSource("apple_unified_log", command=["/usr/bin/log", "stream", "--style", "ndjson",
                        "--level", "debug", "--predicate", f'processIdentifier == {args.pid} AND subsystem == "com.apple.metal.hud"'])
                else:
                    source = BoundedLineSource("apple_metalperftrace", command=["/usr/bin/metalperftrace", "listen",
                        "--json", "--interval", str(int(MEMORY_INTERVAL)), "--pid", str(args.pid)], line_buffered=True)
            except (OSError, CollectionError):
                source_error = "frame_source_unavailable"
            next_sample = started
            while time.monotonic() - started < args.duration:
                now = time.monotonic()
                sample = None
                if now >= next_sample:
                    sample = sample_native(helper, args.pid)
                    error = validate_identity(sample, args.pid, os.getuid(), initial)
                    if error:
                        stop_reason = error
                        break
                    next_sample = now + MEMORY_INTERVAL
                if source:
                    for line in source.poll():
                        if isinstance(frames, MetalStats):
                            for record in metal_stream.consume(line):
                                frames.consume(record)
                        elif args.hud_log is not None:
                            frames.consume(line)
                        else:
                            consume_unified(line, args.pid, frames)
                if sample is not None:
                    elapsed = time.monotonic() - started
                    memory.add(sample, elapsed)
                    event("sample", memory={key: sample[key] for key in ("phys_footprint_bytes", "resident_bytes")}, frames=frames.summary())
                time.sleep(min(.1, max(0, args.duration - (time.monotonic() - started))))
        except KeyboardInterrupt:
            stop_reason = "collector_interrupted"
        finally:
            source_status = source.status() if source else {"error": source_error}
            if source:
                source.close()
            if using_metal:
                source_status["json_stream_counters"] = dict(metal_stream.counters)
            frame_summary = frames.summary(histogram=True)
            summary = {**metadata, "type": "end", "stop_reason": stop_reason,
                "elapsed_seconds": time.monotonic() - started, "memory": memory.summary(),
                "frames": frame_summary, "frame_source": source_status,
                "frame_metrics_status": "available" if frame_summary["usable_for_comparison"] else "missing_or_unsupported",
                "retention": {"event_files": 2, "max_bytes_each": MAX_LOG_BYTES, "summary_max_bytes": 65536}}
            try:
                event("end", stop_reason=stop_reason, frame_metrics_status=summary["frame_metrics_status"])
                write_summary(directory, summary)
            finally:
                writer.close()
                os.close(directory)
        return summary


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pid", type=int, required=True, help="Actual native game PID, not wineboot/wineserver/launcher")
    parser.add_argument("--label", choices=LABELS, required=True)
    parser.add_argument("--output", type=Path, required=True, help="New private output directory; parent must exist")
    parser.add_argument("--duration", type=float, default=1800, help="Seconds, 1..7200 (default 1800)")
    hud = parser.add_mutually_exclusive_group()
    hud.add_argument("--hud-log", type=Path, help="Tail a caller-verified single-launch console file from its current end")
    hud.add_argument("--hud-console", action="store_true", help="Use legacy unified HUD logs instead of metalperftrace")
    args = parser.parse_args()
    if args.pid <= 0 or args.pid > 2**31 - 1 or not math.isfinite(args.duration) or not 1 <= args.duration <= 7200:
        parser.error("pid must be positive; duration must be 1..7200 seconds")
    def stop_collection(_signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, stop_collection)
    try:
        summary = run_collection(args)
    except KeyboardInterrupt:
        return 130
    except (CollectionError, OSError) as error:
        print(f"Collection failed: {error if isinstance(error, CollectionError) else 'filesystem_or_process_error'}", file=sys.stderr)
        return 1
    print(json.dumps({"stop_reason": summary["stop_reason"], "frame_metrics_status": summary["frame_metrics_status"],
                      "elapsed_seconds": summary["elapsed_seconds"]}, separators=(",", ":")))
    return 0 if summary["frame_metrics_status"] == "available" else 2


if __name__ == "__main__":
    raise SystemExit(main())
