import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import unittest
from unittest.mock import patch

import mac_under_load as trial


class OverlapTests(unittest.TestCase):
    def test_bracketed_stream(self):
        count, gap = trial.coverage([t/10 for t in range(21)], 0.15, 1.85)
        self.assertEqual(count, 17)
        self.assertAlmostEqual(gap, 0.1)

    def test_rejects_idle_burst_stall_early_finish_and_late_start(self):
        ticks = [t/10 for t in range(21)]
        for bad in ([], [0.01]*40 + [2.0], ticks[:8]+ticks[15:], ticks[:-2], ticks[2:],
                    ticks[:10] + [0.77] + ticks[10:]):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                trial.coverage(bad, 0.15, 1.85)

    def test_pressure_readiness(self):
        for raw, label in [(b'1','normal'), (b'2','warning'), (b'4',None), (b'',None), (b'0',None)]:
            with patch.object(trial.sp, 'check_output', return_value=raw):
                if label:
                    self.assertEqual(trial.pressure(), label)
                else:
                    with self.assertRaises(RuntimeError):
                        trial.pressure()

    def test_reject_arguments_before_launch(self):
        with tempfile.TemporaryDirectory() as d:
            existing = Path(d)/'result.png'
            existing.write_bytes(b'keep')
            for args in [[], ['--control', d], ['--control','--png',str(existing)], [d],
                         [d,'--png','wrong.txt'], [d,'--png',str(existing)]]:
                p = sp.run([sys.executable, '-IB', str(Path(trial.__file__)), *args],
                           timeout=5, capture_output=True)
                self.assertEqual(p.returncode, 2)
                self.assertEqual(p.stdout, b'')
            self.assertEqual(existing.read_bytes(), b'keep')

    def test_real_cli_control_order_and_failed_command(self):
        binary = trial.ROOT/'.build/release/purrcorectl'
        self.assertTrue(os.access(binary, os.X_OK), 'Build release purrcorectl before integration tests')
        with patch.object(trial, 'pressure', return_value='normal'), patch.object(trial.time, 'sleep'):
            with patch.object(trial, 'COMPILE', ['/usr/bin/true']):
                result = trial.series(binary, None)
                self.assertEqual(''.join(line.split('|')[2].strip() for line in result.splitlines()
                                         if ' | A | ' in line or ' | B | ' in line), trial.ORDER)
            with patch.object(trial, 'COMPILE', ['/usr/bin/false']):
                with self.assertRaises(RuntimeError):
                    trial.series(binary, None)
