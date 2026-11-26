import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from collect_session import (
    MetalJSONStream, MetalStats, RotatingWriter, create_private_directory, validate_identity,
)


def trace_record(start, end, *, pid=123, generation=7, frame_count=120):
    return {"PID": pid, "Layers": [{
        "Configuration": {"Name": "layer with } and escaped \" quote", "Start Mach Continuous Time": generation,
                          "Width (pixels)": 240, "Height (pixels)": 135},
        "Performance Stats": {"Start Mach Continuous Time": start, "End Mach Continuous Time": end,
                              "Duration MCT Seconds": 2,
                              "Presented Frame Stats": {
                                  "FPS": frame_count / 2, "Frame Count": frame_count,
                                  "On-GPU Walltime Stats": {"Count": 120, "Total (ms)": 360,
                                                           "Min (ms)": 1, "Max (ms)": 5}},
                              "Frame-On-Glass Interval Stats": {"Count": 119, "Total (ms)": 2023,
                                                                "Min (ms)": 12, "Max (ms)": 29}},
    }], "Resource Usage": {"Metal Device Allocated Size (MiB)": 4}}


class MetalParserTests(unittest.TestCase):
    def test_multiline_and_compact_records(self):
        decoder = MetalJSONStream()
        first, second = trace_record(10, 29), trace_record(30, 49)
        result = []
        for line in json.dumps(first, indent=2).splitlines():
            result.extend(decoder.consume(line))
        result.extend(decoder.consume(json.dumps(second) + json.dumps(first)))
        self.assertEqual(result, [first, second, first])
        self.assertEqual(decoder.size, 0)

    def test_oversized_record_is_discarded_and_next_record_decodes(self):
        decoder = MetalJSONStream()
        with patch("collect_session.MAX_METAL_RECORD_BYTES", 64):
            self.assertEqual(decoder.consume('{"payload": "' + 'a' * 130), [])
            self.assertEqual(decoder.consume('"}'), [])
        self.assertEqual(decoder.counters["oversized_objects"], 1)
        self.assertEqual(decoder.consume('{"valid": true}'), [{"valid": True}])

    def test_stats_accept_single_layer_non_overlapping_windows(self):
        stats = MetalStats(123)
        stats.consume(trace_record(10, 29, pid=999))
        stats.consume(trace_record(10, 29))
        stats.consume(trace_record(20, 39))
        stats.consume(trace_record(30, 49, generation=8))
        stats.consume(trace_record(30, 49, frame_count=100))
        report = stats.summary()
        self.assertEqual(report["counters"], {"wrong_pid_records": 1, "accepted_windows": 2,
                                              "overlapping_or_stale_window_records": 1,
                                              "selected_layer_missing_or_ambiguous_records": 1})
        self.assertEqual(report["sampled_present_rate_fps"], 55)
        self.assertEqual(report["present_interval"]["mean_ms"], 17)
        self.assertEqual(report["gpu_time"]["mean_ms"], 3)
        self.assertIsNone(report["present_interval"]["p95_ms_approx"])

    def test_malformed_timing_cannot_turn_into_zero_or_fake_metric(self):
        stats = MetalStats(123)
        self.assertIsNone(stats.summary()["sampled_present_rate_fps"])
        record = trace_record(10, 29)
        window = record["Layers"][0]["Performance Stats"]
        window["Frame-On-Glass Interval Stats"]["Total (ms)"] = float("nan")
        stats.consume(record)
        self.assertIsNone(stats.summary()["present_interval"]["mean_ms"])
        self.assertFalse(stats.summary()["usable_for_comparison"])

    def test_live_attach_without_configuration_accepts_only_one_layer(self):
        stats = MetalStats(123)
        record = trace_record(10, 29)
        del record["Layers"][0]["Configuration"]
        stats.consume(record)
        ambiguous = trace_record(30, 49)
        del ambiguous["Layers"][0]["Configuration"]
        ambiguous["Layers"] *= 2
        stats.consume(ambiguous)
        summary = stats.summary()
        self.assertEqual(summary["counters"]["accepted_windows"], 1)
        self.assertEqual(summary["counters"]["selected_layer_missing_or_ambiguous_records"], 1)
        self.assertEqual(summary["scope"], "sole_presenting_layer_in_unidentified_time_windows")
        self.assertEqual(summary["sampled_present_rate_fps"], 60)


class CollectionBoundaryTests(unittest.TestCase):
    def test_detects_reused_pid(self):
        initial = {"version": 1, "pid": 123, "uid": 456, "process_start_unix_ns": 937,
                   "process_start_abstime": 43, "phys_footprint_bytes": 1000, "resident_bytes": 2000}
        self.assertIsNone(validate_identity(initial, 123, 456))
        self.assertEqual(validate_identity({**initial, "process_start_abstime": 47}, 123, 456, initial), "pid_reused")

    def test_retention_replaces_previous_file_and_limits_bytes(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp).resolve() / "sample"
            directory = create_private_directory(path)
            writer = RotatingWriter(directory, maximum=40)
            try:
                for index in range(20):
                    writer.write({"sample": index, "metric": 123})
                self.assertEqual(sorted(file.name for file in path.iterdir()), ["events.1.jsonl", "events.jsonl"])
                self.assertTrue(all(file.stat().st_size <= 40 for file in path.iterdir()))
                self.assertEqual(json.loads((path / "events.jsonl").read_text())["sample"], 19)
            finally:
                writer.close()
                os.close(directory)


if __name__ == "__main__":
    unittest.main()
