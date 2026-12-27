#!/usr/bin/env python3
"""Runs only a compiled fixture backend. It never edits macOS networking."""
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import tempfile
import time
import unittest

SOURCE = Path(__file__).with_name("GameNetworkHelper.c")


class NetworkWindowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="MiPlay-Network-Helper-Build-")
        cls.binary = Path(cls.build.name) / "FixtureHelper"
        subprocess.run([
            "clang", "-std=c11", "-fblocks", "-Wall", "-Wextra", "-Werror",
            "-DMIPLAY_NETWORK_HELPER_TESTING", "-framework", "SystemConfiguration",
            "-framework", "CoreFoundation", "-framework", "Network", str(SOURCE), "-o", str(cls.binary),
        ], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="MiPlay-Network-Window-")
        self.root = Path(self.directory.name)
        self.backend = self.root / "backend.plist"
        self.stop = self.root / "stop"
        self.first_frame = self.root / "first-frame"
        self.initial = {"wifi-id": True, "ethernet-id": True, "disabled-id": False}
        self.write_backend()

    def tearDown(self):
        self.stop.touch(exist_ok=True)
        self.wait_for(lambda: not (self.root / "journal.plist").exists(), timeout=7)
        self.directory.cleanup()

    def write_backend(self, **extra):
        self.backend.write_bytes(plistlib.dumps({"Location": "current-set-id", "Services": self.initial, **extra}))

    def state(self):
        return plistlib.loads(self.backend.read_bytes())

    def invoke(self, arguments):
        return subprocess.run([
            str(self.binary), "--test-root", str(self.root), "--stop-path", str(self.stop),
            *arguments,
        ], capture_output=True, text=True, timeout=10)

    def start(self, duration=0.3, first_frame=False, first_frame_delay=None):
        arguments = [
            "--duration", str(duration),
        ]
        if first_frame:
            arguments.extend(["--first-frame-path", str(self.first_frame)])
        if first_frame_delay is not None:
            arguments.extend(["--first-frame-delay", str(first_frame_delay)])
        return self.invoke(arguments)

    def report_first_frame(self):
        self.first_frame.write_text(f"MIPLAY_FIRST_FRAME pid={os.getpid()} presented_time={time.monotonic()}\n")

    def wait_for(self, predicate, timeout=5):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return True
            time.sleep(0.02)
        return predicate()

    def assert_restored(self):
        self.assertTrue(self.wait_for(lambda: not (self.root / "journal.plist").exists()))
        self.assertEqual(self.state()["Services"], self.initial)

    def test_timeout_restores_only_originally_enabled_services(self):
        result = self.start(first_frame=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "MIPLAY_OFFLINE_READY\n")
        self.assertEqual(self.state()["Services"], {key: False for key in self.initial})
        self.assert_restored()

    def test_first_frame_restores_after_two_seconds(self):
        result = self.start(8, first_frame=True, first_frame_delay=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        observed = time.monotonic()
        self.report_first_frame()
        time.sleep(1.75)
        self.assertTrue((self.root / "journal.plist").exists())
        self.assertTrue(all(not value for value in self.state()["Services"].values()))
        self.assert_restored()
        elapsed = time.monotonic() - observed
        self.assertGreaterEqual(elapsed, 1.95)
        self.assertLess(elapsed, 4)

    def test_default_and_explicit_zero_delay_restore_immediately_after_first_frame(self):
        for delay in (None, 0):
            with self.subTest(delay=delay):
                self.first_frame.unlink(missing_ok=True)
                result = self.start(4, first_frame=True, first_frame_delay=delay)
                self.assertEqual(result.returncode, 0, result.stderr)
                time.sleep(0.15)
                self.assertTrue((self.root / "journal.plist").exists())
                self.assertTrue(all(not value for value in self.state()["Services"].values()))
                observed = time.monotonic()
                self.report_first_frame()
                self.assert_restored()
                self.assertLess(time.monotonic() - observed, 0.6)

    def test_custom_first_frame_delays_survive_worker_reexec(self):
        for delay in (1.5, 0.2):
            with self.subTest(delay=delay):
                self.first_frame.unlink(missing_ok=True)
                result = self.start(4, first_frame=True, first_frame_delay=delay)
                self.assertEqual(result.returncode, 0, result.stderr)
                observed = time.monotonic()
                self.report_first_frame()
                time.sleep(delay * 0.65)
                self.assertTrue((self.root / "journal.plist").exists())
                self.assertTrue(all(not value for value in self.state()["Services"].values()))
                self.assert_restored()
                elapsed = time.monotonic() - observed
                self.assertGreaterEqual(elapsed, delay - 0.025)
                self.assertLess(elapsed, delay + 0.8)

    def test_first_frame_delay_can_exceed_duration_in_any_argument_order(self):
        for timing_arguments in (
            ["--duration", "0.3", "--first-frame-delay", "1.5"],
            ["--first-frame-delay", "1.5", "--duration", "0.3"],
        ):
            with self.subTest(arguments=timing_arguments):
                self.first_frame.unlink(missing_ok=True)
                result = self.invoke([
                    *timing_arguments, "--first-frame-path", str(self.first_frame),
                ])
                self.assertEqual(result.returncode, 0, result.stderr)
                observed = time.monotonic()
                self.report_first_frame()
                self.assert_restored()
                self.assertLess(time.monotonic() - observed, 0.9)

    def test_invalid_timing_arguments_do_not_change_network_state(self):
        for flag in ("--duration", "--first-frame-delay"):
            invalid_values = ("-1", "nan", "inf", "-inf", "120.01", "", "abc", "1second")
            if flag == "--duration":
                invalid_values += ("0",)
            for value in invalid_values:
                with self.subTest(flag=flag, value=value):
                    result = self.invoke([flag, value])
                    self.assertEqual(result.returncode, 64, result.stderr)
                    self.assertEqual(result.stdout, "")
                    self.assertFalse((self.root / "journal.plist").exists())
                    self.assertEqual(self.state()["Services"], self.initial)
            with self.subTest(flag=flag, value="missing"):
                self.assertEqual(self.invoke([flag]).returncode, 64)
                self.assertFalse((self.root / "journal.plist").exists())
                self.assertEqual(self.state()["Services"], self.initial)

    def test_invalid_first_frame_markers_are_ignored(self):
        self.assertEqual(self.start(8, first_frame=True).returncode, 0)
        invalid = [
            b"", b"not a presentation event",
            b"MIPLAY_FIRST_FRAME pid=0 presented_time=1\n",
            b"MIPLAY_FIRST_FRAME pid=12 presented_time=0\n",
            b"MIPLAY_FIRST_FRAME pid=12 presented_time=nan\n",
            b"MIPLAY_FIRST_FRAME pid=12 presented_time=1 trailing-data\n",
            b"x" * 257,
        ]
        for content in invalid:
            with self.subTest(content=content):
                self.first_frame.write_bytes(content)
                time.sleep(0.1)
                self.assertTrue((self.root / "journal.plist").exists())
        self.first_frame.unlink()
        valid_target = self.root / "elsewhere"
        valid_target.write_text("MIPLAY_FIRST_FRAME pid=12 presented_time=1\n")
        self.first_frame.symlink_to(valid_target)
        time.sleep(2.2)
        self.assertTrue((self.root / "journal.plist").exists())
        self.assertTrue(all(not value for value in self.state()["Services"].values()))
        self.stop.touch()
        self.assert_restored()

    def test_first_frame_does_not_extend_timeout(self):
        self.assertEqual(self.start(0.35, first_frame=True, first_frame_delay=2).returncode, 0)
        observed = time.monotonic()
        self.report_first_frame()
        self.assert_restored()
        self.assertLess(time.monotonic() - observed, 0.9)

    def test_stop_during_first_frame_delay_restores_immediately(self):
        self.assertEqual(self.start(8, first_frame=True, first_frame_delay=2).returncode, 0)
        self.report_first_frame()
        time.sleep(1.2)
        self.assertTrue((self.root / "journal.plist").exists())
        stopped = time.monotonic()
        self.stop.touch()
        self.assert_restored()
        self.assertLess(time.monotonic() - stopped, 0.7)

    def test_later_frame_marker_does_not_restart_delay(self):
        self.assertEqual(self.start(8, first_frame=True, first_frame_delay=2).returncode, 0)
        observed = time.monotonic()
        self.report_first_frame()
        time.sleep(1.3)
        self.report_first_frame()
        self.assert_restored()
        self.assertLess(time.monotonic() - observed, 2.7)

    def test_stop_marker_restores_early(self):
        result = self.start(8)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.stop.touch()
        self.assert_restored()

    def test_preexisting_stop_never_disables_network_services(self):
        self.stop.touch()
        result = self.start(8)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MIPLAY_OFFLINE_READY", result.stdout)
        self.assertEqual(self.state().get("DisableAttempts", 0), 0)
        self.assert_restored()

    def test_stop_after_snapshot_cleans_journal_without_disabling_services(self):
        self.write_backend(CancelAfterSnapshot=str(self.stop))
        result = self.start(8)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MIPLAY_OFFLINE_READY", result.stdout)
        self.assertTrue(self.stop.exists())
        self.assertEqual(self.state().get("DisableAttempts", 0), 0)
        self.assert_restored()

    def test_partial_disable_failure_rolls_back(self):
        self.write_backend(FailDisable="ethernet-id")
        result = self.start()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MIPLAY_OFFLINE_READY", result.stdout)
        self.assert_restored()

    def test_route_still_online_rolls_back_before_ready(self):
        self.write_backend(ForceOnline=True)
        result = self.start()
        self.assertNotEqual(result.returncode, 0)
        self.assert_restored()

    def test_initial_unknown_path_waits_for_explicit_unsatisfied_update(self):
        self.write_backend(UnknownPathFor=0.12, PathStatus="unsatisfied")
        started = time.monotonic()
        result = self.start(8)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertGreaterEqual(time.monotonic() - started, 0.1)
        self.assertEqual(result.stdout, "MIPLAY_OFFLINE_READY\n")
        self.stop.touch()
        self.assert_restored()

    def test_unknown_satisfied_and_satisfiable_paths_never_report_ready(self):
        for status in ("unknown", "satisfied", "satisfiable"):
            with self.subTest(status=status):
                self.write_backend(PathStatus=status)
                result = self.start()
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("MIPLAY_OFFLINE_READY", result.stdout)
                self.assertEqual(self.state()["DisableAttempts"], 1)
                self.assert_restored()

    def test_legacy_reachability_does_not_override_unsatisfied_system_path(self):
        self.write_backend(ForceOnline=True, PathStatus="unsatisfied")
        result = self.start(8)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "MIPLAY_OFFLINE_READY\n")
        self.assertTrue(all(not value for value in self.state()["Services"].values()))
        self.stop.touch()
        self.assert_restored()

    def test_service_reenabled_after_disable_prevents_ready(self):
        self.write_backend(ReenableAfterDisable="wifi-id", PathStatus="unsatisfied")
        result = self.start()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MIPLAY_OFFLINE_READY", result.stdout)
        self.assertEqual(self.state()["DisableAttempts"], 1)
        self.assert_restored()

    def test_path_monitor_failure_does_not_disable_services(self):
        self.write_backend(FailPathMonitor=True)
        result = self.start()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MIPLAY_OFFLINE_READY", result.stdout)
        self.assertEqual(self.state().get("DisableAttempts", 0), 0)
        self.assert_restored()

    def test_overlapping_window_preserves_first_owner(self):
        first = self.start(8)
        self.assertEqual(first.returncode, 0, first.stderr)
        journal = (self.root / "journal.plist").read_bytes()
        second = self.start()
        self.assertNotEqual(second.returncode, 0)
        self.assertEqual((self.root / "journal.plist").read_bytes(), journal)
        self.assertTrue(all(not value for value in self.state()["Services"].values()))
        self.stop.touch()
        self.assert_restored()

    def test_worker_signal_restores(self):
        self.assertEqual(self.start(8).returncode, 0)
        journal = plistlib.loads((self.root / "journal.plist").read_bytes())
        os.kill(journal["PID"], signal.SIGTERM)
        self.assert_restored()

    def test_dead_owner_is_recovered_before_next_snapshot(self):
        self.assertEqual(self.start(8).returncode, 0)
        journal = plistlib.loads((self.root / "journal.plist").read_bytes())
        os.kill(journal["PID"], signal.SIGKILL)
        self.assertTrue(self.wait_for(lambda: subprocess.run(
            ["ps", "-p", str(journal["PID"]), "-o", "stat="], capture_output=True, text=True
        ).stdout.strip() in {"", "Z", "Z+"}))
        restarted = self.start(8)
        self.assertEqual(restarted.returncode, 0, restarted.stderr)
        snapshot = plistlib.loads((self.root / "journal.plist").read_bytes())
        self.assertEqual(set(snapshot["Services"]), {key for key, enabled in self.initial.items() if enabled})
        self.stop.touch()
        self.assert_restored()

    def test_cancelled_request_still_recovers_dead_owner_without_disabling_again(self):
        self.assertEqual(self.start(8).returncode, 0)
        journal = plistlib.loads((self.root / "journal.plist").read_bytes())
        os.kill(journal["PID"], signal.SIGKILL)
        self.assertTrue(self.wait_for(lambda: subprocess.run(
            ["ps", "-p", str(journal["PID"]), "-o", "stat="], capture_output=True, text=True
        ).stdout.strip() in {"", "Z", "Z+"}))
        self.assertEqual(self.state()["DisableAttempts"], 1)
        self.stop.touch()
        restarted = self.start(8)
        self.assertNotEqual(restarted.returncode, 0)
        self.assertNotIn("MIPLAY_OFFLINE_READY", restarted.stdout)
        self.assert_restored()
        self.assertEqual(self.state()["DisableAttempts"], 1)


    def invoke_hosts(self, hosts, arguments):
        return subprocess.run([
            str(self.binary), "--test-root", str(self.root), "--test-hosts", str(hosts),
            "--stop-path", str(self.stop), *arguments,
        ], capture_output=True, text=True, timeout=10)

    def test_hosts_mode_blocks_both_regions_and_first_frame_restores(self):
        hosts = self.root / "hosts"
        initial = "127.0.0.1 localhost\n"
        hosts.write_text(initial)
        result = self.invoke_hosts(hosts, [
            "--duration", "8", "--first-frame-path", str(self.first_frame),
            "--block-host", "globaldp-prod-cn01.bhsr.com",
            "--block-host", "globaldp-prod-os01.starrails.com",
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("MIPLAY_OFFLINE_READY", result.stdout)
        self.assertTrue(self.wait_for(lambda: "globaldp-prod-cn01.bhsr.com" in hosts.read_text()))
        text = hosts.read_text()
        self.assertIn("0.0.0.0 globaldp-prod-cn01.bhsr.com", text)
        self.assertIn("0.0.0.0 globaldp-prod-os01.starrails.com", text)
        self.report_first_frame()
        self.assertTrue(self.wait_for(lambda: "MiPlay HSR network window" not in hosts.read_text()))
        self.assertEqual(hosts.read_text(), initial)

    def test_hosts_mode_timeout_restores(self):
        hosts = self.root / "hosts"
        initial = "127.0.0.1 localhost\n"
        hosts.write_text(initial)
        result = self.invoke_hosts(hosts, [
            "--duration", "0.3", "--block-host", "globaldp-prod-cn01.bhsr.com",
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.wait_for(lambda: hosts.read_text() == initial, timeout=3))

    def test_hosts_mode_rejects_unknown_host_without_writing(self):
        hosts = self.root / "hosts"
        initial = "127.0.0.1 localhost\n"
        hosts.write_text(initial)
        result = self.invoke_hosts(hosts, [
            "--duration", "1", "--block-host", "evil.example.com",
        ])
        self.assertEqual(result.returncode, 64)
        self.assertEqual(hosts.read_text(), initial)

    def test_hosts_mode_cleans_stale_marker(self):
        hosts = self.root / "hosts"
        initial = "127.0.0.1 localhost\n"
        hosts.write_text(initial + "# >>> MiPlay HSR network window >>>\n0.0.0.0 stale.example\n# <<< MiPlay HSR network window <<<\n")
        result = self.invoke_hosts(hosts, [
            "--duration", "0.3", "--block-host", "globaldp-prod-cn01.bhsr.com",
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.wait_for(lambda: "MiPlay HSR network window" not in hosts.read_text(), timeout=3))
        self.assertNotIn("stale.example", hosts.read_text())
        self.assertEqual(hosts.read_text(), initial)

if __name__ == "__main__":
    unittest.main(verbosity=2)
