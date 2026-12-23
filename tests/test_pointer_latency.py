"""Feed synthetic timings into the parser without opening a system listener."""
from contextlib import redirect_stdout
import io
import unittest
from unittest.mock import patch

import pointer_latency as probe


class PointerTimingTests(unittest.TestCase):
    def test_truncated_batch(self):
        with self.assertRaises(RuntimeError):
            probe.read_batch(io.BytesIO(probe.HEADER.pack(0, 1, 0)))

    def test_budget(self):
        report = probe.summary([8_333_333, 8_333_334, 100_000_000, 110_000_000])
        self.assertIn("over 8.33ms=75.00%", report)
        self.assertIn(">=100ms=2", report)

    @patch.object(probe, "discover_control_socket", return_value="unused")
    @patch.object(probe, "rpc")
    @patch.object(probe.subprocess, "Popen")
    def test_single_mode(self, popen, rpc, discover):
        rpc.return_value = dict(pid=1, prerequisitesReady=1, tapReady=1, mode="vhid")
        ms = probe.MS
        proc = popen.return_value.__enter__.return_value
        proc.poll.return_value = None
        # The first interval is warmup. A 350ms-old event overlaps it, while
        # all 300 events aged 175ms are entirely in the confirmed interval.
        proc.stdout = io.BytesIO(
            probe.HEADER.pack(250*ms, 0, 0) +
            probe.HEADER.pack(500*ms, 301, 0) +
            probe.SAMPLE.pack(150*ms, 350*ms) +
            probe.SAMPLE.pack(325*ms, 175*ms) * 300)
        ticks = [0] + [250*ms] * 3 + [500*ms] * 3
        report = io.StringIO()
        with patch.object(probe.time, "monotonic_ns", side_effect=ticks), redirect_stdout(report):
            self.assertEqual(probe.main(5, "vhid"), 0)
        self.assertIn("excluded=1", report.getvalue())
        self.assertIn("vhid: n=300 median=175.000ms", report.getvalue())
        proc.terminate.assert_called_once()
        for call in rpc.call_args_list:
            self.assertEqual(call.args, ("unused", {"cmd": "status"}))


if __name__ == "__main__":
    unittest.main()
