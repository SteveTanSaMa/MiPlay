"""Protocol and bounded-reader tests; all fixtures live in temporary directories."""

from __future__ import annotations

import contextlib
import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import unittest
from unittest import mock
import uuid


SPEC = importlib.util.spec_from_file_location("miplay_memory_diagnose", Path(__file__).with_name("diagnose.py"))
assert SPEC is not None and SPEC.loader is not None
diagnose = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = diagnose
SPEC.loader.exec_module(diagnose)


class DiagnosticTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="miplay-memory-cli-test-")
        # macOS /var may be an alias of /private/var; fixtures use their physical path.
        self.root = Path(self.temporary.name).resolve()
        os.chmod(self.root, 0o700)
        self.identifier = str(uuid.uuid4())
        self.path = self.make_session(self.identifier)

    def tearDown(self):
        self.temporary.cleanup()

    def write(self, name, content, path=None):
        destination = (path or self.path) / name
        destination.write_bytes(content.encode() if isinstance(content, str) else content)
        os.chmod(destination, 0o600)
        return destination

    def make_session(self, identifier, game="ZenlessZoneZero"):
        path = self.root / game / identifier
        path.mkdir(parents=True, mode=0o700)
        os.chmod(path.parent, 0o700)
        metadata = {
            "schemaVersion": 1, "sessionID": identifier, "gameID": game,
            "graphicsBackend": "gptk", "useDirectX12": True,
            "createdAt": "2026-11-21T12:00:00Z",
        }
        self.write("launch.json", json.dumps(metadata), path)
        return path

    def event(self, event_type="sample", **extra):
        return {"version": 1, "session": self.identifier, "type": event_type,
                "pid": os.getpid(), "uptime_ns": 10, "unix_ns": 1_795_262_400_000_000_000, **extra}

    def log(self, name, events):
        return self.write(name, "".join(json.dumps(event) + "\n" for event in events))

    def load(self):
        return diagnose.load_session(self.path)

    @contextlib.contextmanager
    def active_monitor(self, start=1_795_262_400):
        status = {"version": 1, "session": self.identifier, "pid": os.getpid(),
                  "active": True, "process_start_unix_ns": start * 1_000_000_000}
        self.write("status.json", json.dumps(status))
        self.write("session.lock", f"{os.getpid()}\n")
        with (self.path / "session.lock").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            with mock.patch.object(diagnose, "process_start_seconds", return_value=float(start)):
                yield
            fcntl.flock(lock, fcntl.LOCK_UN)

    def test_explicit_request_has_exact_protocol_private_mode_and_unique_nonce(self):
        with self.active_monitor():
            session = self.load()
            self.assertTrue(session.active)
            nonce = diagnose.request_relief(session)
        content = (self.path / "relief.request").read_bytes()
        self.assertEqual(content, f"v1:{self.identifier}:{nonce}:{64 * 1024 * 1024}\n".encode("ascii"))
        self.assertEqual(str(uuid.UUID(nonce)), nonce)
        self.assertEqual(stat.S_IMODE((self.path / "relief.request").stat().st_mode), 0o600)

    def test_pending_request_is_never_overwritten(self):
        self.write("relief.request", "pending\n")
        with self.active_monitor(), self.assertRaisesRegex(diagnose.DiagnosticError, "already exists"):
            diagnose.request_relief(self.load())
        self.assertEqual((self.path / "relief.request").read_text(), "pending\n")

    def test_uppercase_launch_uuid_is_preserved_in_request(self):
        self.identifier = str(uuid.uuid4()).upper()
        self.path = self.make_session(self.identifier)
        with self.active_monitor():
            nonce = diagnose.request_relief(self.load())
        self.assertEqual((self.path / "relief.request").read_text(),
                         f"v1:{self.identifier}:{nonce}:{64 * 1024 * 1024}\n")

    def test_processing_request_blocks_second_submission(self):
        self.write("relief.processing", "pending\n")
        with self.active_monitor(), self.assertRaisesRegex(diagnose.DiagnosticError, "relief.processing"):
            diagnose.request_relief(self.load())
        self.assertFalse((self.path / "relief.request").exists())

    def test_symlink_pending_request_does_not_touch_target(self):
        target = self.write("safe-target", "original\n")
        (self.path / "relief.request").symlink_to(target)
        with self.active_monitor(), self.assertRaisesRegex(diagnose.DiagnosticError, "already exists"):
            diagnose.request_relief(self.load())
        self.assertEqual(target.read_text(), "original\n")

    def test_invalid_goals_do_not_write(self):
        session = self.load()
        for goal in (0, -1, 64 * 1024 * 1024 + 1, True):
            with self.subTest(goal=goal), self.assertRaisesRegex(diagnose.DiagnosticError, "goal"):
                diagnose.request_relief(session, goal)
        self.assertFalse((self.path / "relief.request").exists())

    def test_inactive_session_refuses_request(self):
        with self.assertRaisesRegex(diagnose.DiagnosticError, "inactive/unverified"):
            diagnose.request_relief(self.load())
        self.assertFalse((self.path / "relief.request").exists())

    def test_live_pid_without_held_lock_is_not_active(self):
        with self.active_monitor():
            pass
        with mock.patch.object(diagnose, "process_start_seconds", return_value=1_795_262_400):
            session = self.load()
        self.assertFalse(session.active)
        self.assertIn("not held", session.activity_reason)

    def test_pid_start_mismatch_refuses_reused_pid(self):
        with self.active_monitor(), mock.patch.object(diagnose, "process_start_seconds", return_value=1_795_262_500):
            session = self.load()
            self.assertFalse(session.active)
            self.assertIn("start time mismatch", session.activity_reason)
            with self.assertRaisesRegex(diagnose.DiagnosticError, "PID reuse"):
                diagnose.request_relief(session)

    def test_missing_start_identity_does_not_fall_back_to_pid_only(self):
        self.write("status.json", json.dumps({"version": 1, "session": self.identifier, "pid": os.getpid()}))
        self.assertFalse(self.load().active)

    def test_lock_pid_mismatch_refuses_request(self):
        with self.active_monitor():
            self.write("session.lock", "123456789\n")
            with self.assertRaisesRegex(diagnose.DiagnosticError, "lock PID"):
                diagnose.request_relief(self.load())

    def test_launch_session_mismatch_refuses_directory(self):
        metadata = json.loads((self.path / "launch.json").read_text())
        metadata["sessionID"] = str(uuid.uuid4())
        self.write("launch.json", json.dumps(metadata))
        with self.assertRaisesRegex(diagnose.DiagnosticError, "does not match"):
            self.load()

    def test_metadata_changed_after_selection_is_revalidated_before_write(self):
        session = self.load()
        self.write("launch.json", "{}")
        with self.assertRaises(diagnose.DiagnosticError):
            diagnose.request_relief(session)
        self.assertFalse((self.path / "relief.request").exists())

    def test_symlink_session_directory_is_rejected(self):
        linked_root = self.root / "linked"
        linked_root.symlink_to(self.root / "ZenlessZoneZero", target_is_directory=True)
        with self.assertRaises(OSError):
            diagnose.load_session(linked_root / self.identifier)

    def test_symlink_launch_metadata_is_rejected(self):
        metadata = self.path / "launch.json"
        target = self.path / "metadata"
        metadata.rename(target)
        metadata.symlink_to(target)
        with self.assertRaisesRegex(diagnose.DiagnosticError, "safely open"):
            self.load()

    def test_metadata_shared_permissions_are_rejected(self):
        os.chmod(self.path / "launch.json", 0o644)
        with self.assertRaisesRegex(diagnose.DiagnosticError, "must be private"):
            self.load()

    def test_metadata_requires_exact_mode_not_readonly_0400(self):
        os.chmod(self.path / "launch.json", 0o400)
        with self.assertRaisesRegex(diagnose.DiagnosticError, "must be private"):
            self.load()

    def test_hardlinked_metadata_is_rejected(self):
        os.link(self.path / "launch.json", self.path / "metadata-alias")
        with self.assertRaisesRegex(diagnose.DiagnosticError, "hard-linked"):
            self.load()

    def test_session_directory_shared_permissions_are_rejected(self):
        os.chmod(self.path, 0o755)
        with self.assertRaisesRegex(diagnose.DiagnosticError, "must be private"):
            self.load()

    def test_explicit_path_parent_writable_by_others_is_rejected(self):
        os.chmod(self.path.parent, 0o777)
        with self.assertRaisesRegex(diagnose.DiagnosticError, "session parent"):
            self.load()

    def test_foreign_owner_is_rejected(self):
        descriptor = diagnose.open_directory(self.path, private=True)
        try:
            with mock.patch.object(diagnose.os, "getuid", return_value=os.getuid() + 1), self.assertRaisesRegex(diagnose.DiagnosticError, "owned"):
                diagnose.read_private_file(descriptor, "launch.json", 16384)
        finally:
            os.close(descriptor)

    def test_rotation_reads_both_once_and_ignores_partial_or_foreign_records(self):
        first = self.event(uptime_ns=1, memory={"phys_footprint_bytes": 1024})
        last = self.event(uptime_ns=3, memory={"phys_footprint_bytes": 512})
        foreign = self.event(uptime_ns=2, session=str(uuid.uuid4()))
        self.log("events.1.jsonl", [first])
        self.log("events.jsonl", [first, foreign, last])
        with (self.path / "events.jsonl").open("ab") as stream:
            stream.write(b'{"type":"sample"')
        session = self.load()
        self.assertEqual([event["uptime_ns"] for event in session.events], [1, 3])
        self.assertEqual(len(session.warnings), 2)

    def test_oversized_log_is_skipped_with_explicit_warning(self):
        self.write("events.jsonl", b"x" * (diagnose.MAX_LOG_BYTES + 1))
        session = self.load()
        self.assertEqual(session.events, [])
        self.assertTrue(any("exceeds" in warning for warning in session.warnings))

    def test_symlink_log_is_never_followed(self):
        target = self.write("other", json.dumps(self.event()) + "\n")
        (self.path / "events.jsonl").symlink_to(target)
        session = self.load()
        self.assertEqual(session.events, [])
        self.assertTrue(any("safely open" in warning for warning in session.warnings))

    def test_fifo_log_is_rejected_without_blocking(self):
        os.mkfifo(self.path / "events.jsonl", 0o600)
        session = self.load()
        self.assertEqual(session.events, [])
        self.assertTrue(any("regular file" in warning for warning in session.warnings))

    def test_null_missing_and_zero_remain_distinct(self):
        self.log("events.jsonl", [
            self.event(uptime_ns=1, memory={"phys_footprint_bytes": None}),
            self.event(uptime_ns=2, memory={}),
            self.event(uptime_ns=3, memory={"phys_footprint_bytes": 0}),
        ])
        session = self.load()
        span = diagnose.metric_span(session.events, ("memory", "phys_footprint_bytes"))
        self.assertEqual(span["first"], 0)
        self.assertEqual(span["missing"], 2)
        self.assertIsNone(span["delta"])
        self.assertIn("delta=missing; observations=1, missing/null=2", diagnose.render_report(session))

    def test_invalid_numeric_metrics_are_missing_without_crashing(self):
        for value in (True, float("nan"), float("inf"), 10 ** 300, -1, "1000"):
            with self.subTest(value=str(value)[:30]):
                self.assertIsNone(diagnose._number(value))

    def test_allocator_return_bytes_do_not_imply_measured_benefit(self):
        self.log("events.jsonl", [self.event("relief_result", outcome="no_benefit", window_seconds=30,
            relief_returned_bytes=1000000,
            before={"memory": {"phys_footprint_bytes": 1000}, "metal": {"allocated_bytes": 100}},
            after={"memory": {"phys_footprint_bytes": 2000}, "metal": {"allocated_bytes": None}})])
        report = diagnose.render_report(self.load())
        self.assertIn("not measured process-memory reduction", report)
        self.assertIn("No observed benefit", report)
        self.assertIn("delta=+1000 B", report)
        self.assertIn("Metal allocated before/after: 100 B -> missing; delta=missing", report)

    def test_report_exposes_missing_frames_and_no_results(self):
        self.log("events.jsonl", [self.event(memory={"phys_footprint_bytes": 1000}, frames={"count": 0, "avg_ms": None})])
        report = diagnose.render_report(self.load())
        self.assertIn("avg=missing", report)
        self.assertIn("evidence insufficient", report)
        self.assertIn("must not be added together", report)

    def test_improvement_label_without_frame_or_memory_evidence_is_inconclusive(self):
        self.log("events.jsonl", [self.event("relief_result", outcome="observed_improvement", window_seconds=30)])
        report = diagnose.render_report(self.load())
        self.assertIn("Evidence insufficient in the retained before/after fields", report)

    def improvement_result(self, selected_layer_alive):
        frames = {"scope": "first_observed_metal_layer", "generation": 1,
                  "selected_layer_alive": selected_layer_alive, "count": 60,
                  "avg_ms": 16.0, "p95_approx_ms": 17.0, "max_ms": 18.0}
        return self.event("relief_result", outcome="observed_improvement", window_seconds=30,
                          before={"memory": {"phys_footprint_bytes": 100 * 1024 * 1024}, "frames": frames},
                          after={"memory": {"phys_footprint_bytes": 90 * 1024 * 1024}, "frames": frames})

    def auto_policy(self, **changes):
        return {"enabled": True, "suspended": False, "suspension_reason": None,
                "reason": "no_trigger", "baseline_phys_footprint_bytes": 100 * 1024 * 1024,
                "growth_samples": 0, "backoff_seconds": 300, "next_retry_uptime_ns": None,
                **changes}

    def launch_auto_preference(self, value):
        metadata = json.loads((self.path / "launch.json").read_text())
        metadata["automaticMemoryRelief"] = value
        self.write("launch.json", json.dumps(metadata))

    def test_legacy_logs_do_not_infer_automatic_enabled_from_new_default(self):
        self.log("events.jsonl", [self.event()])
        report = diagnose.render_report(self.load())
        self.assertIn("Launch automatic memory relief preference: not recorded (legacy)", report)
        self.assertIn("Native automatic state (last observed): legacy observation/unknown", report)
        self.assertIn("Native automatic authorization: unknown", report)
        self.assertNotIn("Native automatic authorization: enabled", report)

    def test_old_explicit_observe_start_remains_observation_only(self):
        self.log("events.jsonl", [self.event("start", automatic_relief=False)])
        report = diagnose.render_report(self.load())
        self.assertIn("Native automatic state (last observed): observation only", report)
        self.assertIn("Native automatic authorization: disabled", report)

    def test_launch_intent_does_not_override_native_observation_only(self):
        self.launch_auto_preference(True)
        self.log("events.jsonl", [self.event("start", automatic_relief=False)])
        report = diagnose.render_report(self.load())
        self.assertIn("preference: enabled by launch (new default)", report)
        self.assertIn("Native automatic authorization: disabled", report)

    def test_launch_preference_is_optional_but_must_be_boolean(self):
        self.load()
        for value in (True, False):
            self.launch_auto_preference(value)
            self.assertEqual(self.load().launch["automaticMemoryRelief"], value)
        for value in (1, "true", None):
            with self.subTest(value=value):
                self.launch_auto_preference(value)
                with self.assertRaisesRegex(diagnose.DiagnosticError, "automaticMemoryRelief"):
                    self.load()

    def test_native_authorization_is_not_enough_to_claim_dynamic_state(self):
        self.log("events.jsonl", [self.event("start", automatic_relief=True)])
        report = diagnose.render_report(self.load())
        self.assertIn("automatic authorized; dynamic state unavailable", report)

    def test_status_authorization_fallback_requires_native_boolean(self):
        for value, expected in ((True, "enabled"), (False, "disabled"), (1, "unknown"), ("true", "unknown")):
            with self.subTest(value=value):
                self.write("status.json", json.dumps({"version": 1, "session": self.identifier,
                    "pid": os.getpid(), "automatic_relief": value}))
                self.assertIn("Native automatic authorization: " + expected, diagnose.render_report(self.load()))

    def test_latest_native_policy_reports_backoff_relative_to_observed_uptime(self):
        self.log("events.jsonl", [
            self.event("start", uptime_ns=1, automatic_relief=True),
            self.event(uptime_ns=20_000_000_000, auto_policy=self.auto_policy(reason="warmup")),
            self.event("auto_policy", uptime_ns=100_000_000_000,
                       auto_policy=self.auto_policy(reason="backoff", backoff_seconds=1200,
                                                    next_retry_uptime_ns=1_300_000_000_000)),
        ])
        report = diagnose.render_report(self.load())
        self.assertIn("Native automatic state (last observed): automatic backoff", report)
        self.assertIn("Automatic backoff: 1200s; next retry: 1200.0s after that observation", report)
        self.assertIn("not a live countdown", report)
        self.assertIn("historical/unverified", report)

    def test_native_paused_state_and_reason_override_start_authorization(self):
        self.log("events.jsonl", [
            self.event("start", uptime_ns=1, automatic_relief=True),
            self.event("auto_policy", uptime_ns=2,
                       auto_policy=self.auto_policy(suspended=True, suspension_reason="frame_regression")),
        ])
        report = diagnose.render_report(self.load())
        self.assertIn("automatically paused for this session", report)
        self.assertIn("suspension reason: frame_regression", report)

    def test_manual_allocator_duration_pause_is_reported_without_automatic_trigger(self):
        self.log("events.jsonl", [
            self.event("relief_result", uptime_ns=1, source="manual", trigger="explicit_request",
                       outcome="observed_improvement", duration_ms=9.1),
            self.event("auto_policy", uptime_ns=2,
                       auto_policy=self.auto_policy(suspended=True, reason="suspended",
                                                    suspension_reason="allocator_duration")),
        ])
        report = diagnose.render_report(self.load())
        self.assertIn("source=manual; trigger=explicit_request", report)
        self.assertIn("automatically paused for this session", report)
        self.assertIn("suspension reason: allocator_duration", report)

    def test_policy_gates_are_distinct_from_authorization(self):
        for reason, expected in (("warmup", "automatic warmup"),
                                 ("insufficient_frame_history", "automatic waiting for frame history"),
                                 ("no_memory", "automatic waiting for memory metrics"),
                                 ("inflight", "automatic/manual relief in progress"),
                                 ("cooldown", "automatic cooldown"),
                                 ("memory_pressure", "automatic memory-pressure trigger"),
                                 ("sustained_growth", "automatic sustained-growth trigger")):
            with self.subTest(reason=reason):
                self.log("events.jsonl", [self.event(auto_policy=self.auto_policy(reason=reason))])
                report = diagnose.render_report(self.load())
                self.assertIn("Native automatic state (last observed): " + expected, report)
                self.assertIn("Native automatic authorization: enabled", report)

    def test_disabled_policy_does_not_inherit_stale_enabled_state(self):
        self.log("events.jsonl", [
            self.event("start", uptime_ns=1, automatic_relief=True),
            self.event(uptime_ns=2, auto_policy=self.auto_policy(enabled=False, reason="disabled")),
        ])
        self.assertIn("Native automatic authorization: disabled", diagnose.render_report(self.load()))

    def test_observation_only_authorization_is_retained_after_manual_suspension(self):
        self.log("events.jsonl", [self.event(auto_policy=self.auto_policy(
            enabled=False, suspended=True, reason="disabled", suspension_reason="allocator_duration"))])
        report = diagnose.render_report(self.load())
        self.assertIn("Native automatic state (last observed): observation only", report)
        self.assertIn("Native automatic authorization: disabled", report)
        self.assertIn("suspension reason: allocator_duration", report)

    def test_malformed_latest_policy_is_unknown_not_stale_enabled(self):
        for value in (None, {}, {"enabled": 1, "suspended": False}, {"enabled": True, "suspended": "false"}):
            with self.subTest(value=value):
                self.log("events.jsonl", [self.event("start", uptime_ns=1, automatic_relief=True),
                                         self.event(uptime_ns=2, auto_policy=value)])
                report = diagnose.render_report(self.load())
                self.assertIn("Native automatic authorization: unknown", report)

    def test_automatic_and_manual_trigger_records_remain_distinguishable(self):
        self.log("events.jsonl", [
            self.event("relief_started", uptime_ns=1, source="automatic", trigger="memory_pressure", nonce="auto-1"),
            self.event("relief_result", uptime_ns=2, source="automatic", trigger="memory_pressure", outcome="no_benefit"),
            self.event("relief_started", uptime_ns=3, source="manual", trigger="explicit_request", nonce=str(uuid.uuid4())),
            self.event("relief_result", uptime_ns=4, source="manual", trigger="explicit_request", outcome="inconclusive"),
        ])
        report = diagnose.render_report(self.load())
        self.assertIn("source=automatic; trigger=memory_pressure", report)
        self.assertIn("source=manual; trigger=explicit_request", report)
        self.assertIn("native outcome=no_benefit", report)
        self.assertIn("native outcome=inconclusive", report)

    def test_improvement_accepts_selected_layer_alive_boolean_true_or_exact_integer_one(self):
        for alive in (True, 1):
            with self.subTest(alive=alive, type=type(alive).__name__):
                self.log("events.jsonl", [self.improvement_result(alive)])
                report = diagnose.render_report(self.load())
                self.assertIn("Assessment: A decrease was observed", report)
                self.assertNotIn("Evidence insufficient in the retained before/after fields", report)

    def test_improvement_rejects_dead_or_non_boolean_selected_layer_alive(self):
        for alive in (False, 0, "1", "true", 2, -1, 1.0, 0.0, None, {}, [1]):
            with self.subTest(alive=alive, type=type(alive).__name__):
                self.log("events.jsonl", [self.improvement_result(alive)])
                report = diagnose.render_report(self.load())
                self.assertIn("Evidence insufficient in the retained before/after fields", report)
                self.assertNotIn("Assessment: A decrease was observed", report)

    def test_pressure_changes_and_unknown_values_are_reported_independently(self):
        self.log("events.jsonl", [self.event(uptime_ns=1, pressure="normal"),
                                 self.event(uptime_ns=2, pressure="unknown"),
                                 self.event(uptime_ns=3, pressure="warning")])
        report = diagnose.render_report(self.load())
        self.assertIn("System memory pressure: normal -> warning", report)
        self.assertIn("unknown=1", report)

    def test_session_uuid_ambiguity_requires_path(self):
        self.make_session(self.identifier, "GenshinImpact")
        with self.assertRaisesRegex(diagnose.DiagnosticError, "ambiguous"):
            diagnose.select_session(self.root, self.identifier)
        self.assertEqual(diagnose.select_session(self.root, str(self.path)).path, self.path)

    def test_session_uuid_abbreviation_is_rejected(self):
        with self.assertRaisesRegex(diagnose.DiagnosticError, "UUID"):
            diagnose.select_session(self.root, self.identifier[:8])

    def test_list_and_report_never_request_relief(self):
        for command in (["--root", str(self.root), "list"], ["--root", str(self.root), "report"]):
            with self.subTest(command=command), mock.patch.object(diagnose, "request_relief", side_effect=AssertionError("implicit request")), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(diagnose.main(command), 0)
        self.assertFalse((self.path / "relief.request").exists())

    def test_no_sessions_list_does_not_create_directories(self):
        root = self.root / "missing"
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(diagnose.main(["--root", str(root), "list"]), 0)
        self.assertFalse(root.exists())


if __name__ == "__main__":
    unittest.main()
