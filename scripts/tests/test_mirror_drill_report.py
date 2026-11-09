"""Run with python3 -I -m unittest discover -s scripts/tests (or this file by name)."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location(
    'mirror_drill_report',
    Path(__file__).resolve().parents[1] / 'drills' / 'mirror_drill_report.py')
M = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(M)

SESSION = 'caaf084b-1111-2222-3333-444455556666'
OWNER_LINE = ('2026-11-08 10:00:00.1 I  nucleic[1:2] [com.nucleic:footprint] process footprint: '
              'footprintBytes=123456 rssBytes=9 threads=3 fds=4 | outboxes=1 topLanes=none '
              'laneResets=[session:CAAF084B>291d146d sent=40,session:DEADBEEF>291d146d sent=7] '
              '| footprintSplit physFootprintBytes=1')
MIRROR_LINE = ('process footprint: footprintBytes=n/a rssBytes=9 | queues=unavailable laneResets='
               '[session:CAAF084B<291d146d rejected=2 reattach=3 last=stall, then more]')


def git(root, *args):
    subprocess.run(['git', *args], cwd=root, check=True, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL)


class TreeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = self.tmp.name
        git(self.root, 'init', '-q')
        Path(self.root, '.gitignore').write_text('build/\n')
        Path(self.root, 'a.txt').write_bytes(b'alpha')
        Path(self.root, 'sub').mkdir()
        Path(self.root, 'sub', 'b.txt').write_bytes(b'bravo')
        git(self.root, 'add', '-A')

    def test_listing_is_deterministic_and_sorted(self):
        Path(self.root, 'untracked.txt').write_bytes(b'u')
        first = M.listing(self.root)
        self.assertEqual(first, M.listing(self.root))
        paths = [r[0] for r in first]
        self.assertEqual(paths, sorted(paths))
        self.assertIn('untracked.txt', paths)
        self.assertEqual(M.tree_hash(first), M.tree_hash(M.listing(self.root)))
        row = dict((r[0], r) for r in first)['a.txt']
        self.assertEqual(row[1], 5)
        self.assertEqual(row[2], M.hashlib.sha256(b'alpha').hexdigest())

    def test_ignored_and_git_files_are_excluded(self):
        Path(self.root, 'build').mkdir()
        Path(self.root, 'build', 'out.o').write_bytes(b'x')
        paths = [r[0] for r in M.listing(self.root)]
        self.assertNotIn('build/out.o', paths)
        self.assertFalse(any(p.startswith('.git/') for p in paths))

    def test_content_deletion_and_symlink_change_the_listing(self):
        base = M.tree_hash(M.listing(self.root))
        Path(self.root, 'a.txt').write_bytes(b'alphA')  # same size, other bytes
        self.assertNotEqual(base, M.tree_hash(M.listing(self.root)))
        os.remove(os.path.join(self.root, 'sub', 'b.txt'))  # tracked, deleted on disk
        self.assertNotIn('sub/b.txt', [r[0] for r in M.listing(self.root)])
        os.symlink('a.txt', os.path.join(self.root, 'link'))
        rows = dict((r[0], r) for r in M.listing(self.root))
        self.assertEqual(rows['link'][1], len('a.txt'))

    def test_exclude_globs_and_summary(self):
        Path(self.root, 'x.log').write_bytes(b'1234')
        rows = M.listing(self.root, ['*.log'])
        self.assertNotIn('x.log', [r[0] for r in rows])
        self.assertRegex(M.tree_summary(rows), r'^TREE [0-9a-f]{64} files=\d+ bytes=\d+$')

    def test_not_a_repository_raises(self):
        with tempfile.TemporaryDirectory() as bare, self.assertRaises(RuntimeError):
            M.listing(bare)

    def test_cli_tree_prints_summary_last(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(M.main(['tree', '--root', self.root, '--list']), 0)
        lines = out.getvalue().splitlines()
        self.assertTrue(lines[-1].startswith('TREE '))
        self.assertTrue(lines[0].startswith('.gitignore\t'))


class LogParsingTests(unittest.TestCase):
    def test_serving_counts_for_the_session_only(self):
        parsed = M.parse_footprint_line(OWNER_LINE, SESSION)
        self.assertEqual((parsed['footprintBytes'], parsed['sent'], parsed['lanes']), (123456, 40, 1))

    def test_following_entry_and_na_footprint(self):
        parsed = M.parse_footprint_line(MIRROR_LINE, SESSION)
        self.assertIsNone(parsed['footprintBytes'])
        self.assertEqual((parsed['rejected'], parsed['reattach'], parsed['last']),
                         (2, 3, 'stall, then more'))

    def test_absent_entry_is_zero_and_non_footprint_lines_are_ignored(self):
        self.assertIsNone(M.parse_footprint_line('something else', SESSION))
        parsed = M.parse_footprint_line('process footprint: footprintBytes=5 rssBytes=1 | x', SESSION)
        self.assertEqual((parsed['sent'], parsed['lanes']), (0, 0))

    def test_last_footprint_takes_the_latest_sample(self):
        later = OWNER_LINE.replace('sent=40', 'sent=41')
        last, samples = M.last_footprint(['junk', OWNER_LINE, later], SESSION)
        self.assertEqual((last['sent'], samples), (41, 2))
        self.assertEqual(M.last_footprint([], SESSION), (None, 0))

    # 1037 K: a minute is the core line, the detail line, then (when a lane reset) the lanes line.
    CORE = ('2026-11-08 10:01:00.1 I  nucleic[1:2] [com.nucleic:footprint] process footprint: '
            'footprintBytes=222 rssBytes=9 threads=3 fds=4 | outboxes=1 | highWaterBy=none '
            '| highWater footprintBytes=300')
    DETAIL = ('2026-11-08 10:01:00.1 I  nucleic[1:2] [com.nucleic:footprint] process footprint '
              'detail: closureMemoHits=1 | footprintSplit physFootprintBytes=1')
    LANES = ('2026-11-08 10:01:00.1 I  nucleic[1:2] [com.nucleic:footprint] process footprint '
             'lanes: laneResets=[root:39E59D6F>aabbccdd sent=9,'
             'session:CAAF084B>291d146d sent=12 ended=3 refused=1 end=sink-closed '
             'attach=reset:first-attach,'
             'session:CAAF084B<291d146d rejected=2 reattach=3 last=stall ended=1 refused=0 '
             'end=stop-sent,+2 more]')

    def test_the_lanes_line_is_not_a_core_line_and_carries_the_counters(self):
        self.assertIsNone(M.parse_footprint_line(self.LANES, SESSION))
        self.assertIsNone(M.parse_footprint_line(self.DETAIL, SESSION))
        self.assertIsNone(M.parse_lanes_line(self.CORE, SESSION))
        lanes = M.parse_lanes_line(self.LANES, SESSION)
        # Entries with `ended=`/`end=` suffixes and a `root:` entry first still parse; `+2 more`
        # is not an entry; both CAAF084B entries (serving and following) are the session's.
        self.assertEqual((lanes['sent'], lanes['rejected'], lanes['reattach'], lanes['lanes']),
                         (12, 2, 3, 2))
        self.assertEqual(lanes['last'], 'stall')

    def test_last_footprint_joins_a_core_line_with_the_lanes_line_after_its_detail(self):
        older = self.CORE.replace('footprintBytes=222', 'footprintBytes=111')
        last, samples = M.last_footprint(
            ['junk', older, self.DETAIL, self.CORE, self.DETAIL, self.LANES], SESSION)
        self.assertEqual(samples, 2)
        self.assertEqual((last['footprintBytes'], last['sent'], last['rejected'], last['lanes']),
                         (222, 12, 2, 2))
        # A minute with no lanes line reads as zero, and does not inherit the previous minute's.
        quiet, count = M.last_footprint([self.CORE, self.DETAIL, self.LANES, self.CORE], SESSION)
        self.assertEqual((quiet['sent'], quiet['lanes'], count), (0, 0, 2))
        # A lanes line before any core line belongs to no sample.
        self.assertEqual(M.last_footprint([self.LANES], SESSION), (None, 0))

    def test_large_frames_count_only_the_kind_over_the_limit(self):
        lines = ['large frame: laneFrame 1048576 bytes',
                 'large frame: laneFrame 2000000 bytes (3 more since the last line)',
                 'large frame: laneFrame 5000000 bytes', 'large frame: other 9000000 bytes']
        self.assertEqual(M.parse_frames(lines), (2, 5000000))
        self.assertEqual(M.parse_frames(['nothing']), (0, 0))

    def test_last_laps(self):
        lines = ['x nodeStart laps: a=1ms b=2ms', 'y nodeStart laps: a=3ms clientBeforeFold=0']
        self.assertEqual(M.last_laps(lines), 'nodeStart laps: a=3ms clientBeforeFold=0')
        self.assertIsNone(M.last_laps(['none']))


class BackupTests(unittest.TestCase):
    def test_backup_report_sizes_needle_and_marker(self):
        with tempfile.TemporaryDirectory() as root:
            call = Path(root, 'CAAF084B', '1-2-abcd1234')
            call.mkdir(parents=True)
            (call / 'f.txt').write_text('uncommitted NEEDLE work')
            Path(root, 'OTHER', '1-1-x').mkdir(parents=True)
            (Path(root, 'OTHER', '1-1-x') / 'g').write_text('zzz')
            with patch.object(M, 'is_exempt', side_effect=lambda p, m: 'yes' if m else 'no'):
                got = M.backup_report(root, 'caaf084b', 'NEEDLE', '.exempt')
                self.assertEqual((got['present'], got['files'], got['needle'], got['exempt']),
                                 ('yes', 1, 'yes', 'yes'))
                self.assertEqual(got['bytes'], len('uncommitted NEEDLE work'))
                self.assertEqual(M.backup_report(root, 'caaf084b', 'ABSENT')['needle'], 'no')
                self.assertEqual(M.backup_report(root, 'caaf084b')['exempt'], 'no')
        self.assertEqual(M.backup_report('/nonexistent-dir', 's')['present'], 'no')

    def test_marker_file_makes_exempt_without_xattr(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, '.m').write_text('')
            self.assertEqual(M.is_exempt(d, '.m'), 'yes')


class RenderTests(unittest.TestCase):
    def test_step_rendering(self):
        text = M.render_step('1 baseline', 'PASS', ['trees equal', 'locked'])
        self.assertEqual(text.splitlines()[0], 'PASS  1 baseline')
        self.assertEqual(text.splitlines()[1], '        trees equal')
        self.assertTrue(M.render_step('x', 'FAIL').startswith('FAIL '))

    def test_report_verdict_and_roundtrip(self):
        with tempfile.TemporaryDirectory() as d:
            results, out = os.path.join(d, 'r.jsonl'), os.path.join(d, 'r.md')
            for name, status in (('one', 'PASS'), ('two', 'SKIP')):
                with contextlib.redirect_stdout(io.StringIO()):
                    M.main(['step', '--results', results, '--name', name, '--status', status,
                            '--evidence', 'e-' + name])
            M.main(['report', '--results', results, '--out', out, '--meta', 'session=s1'])
            text = Path(out).read_text()
            self.assertIn('**verdict**: PASS', text)
            self.assertIn('| one | PASS |', text)
            self.assertIn('session**: s1', text)
            with contextlib.redirect_stdout(io.StringIO()):
                M.main(['step', '--results', results, '--name', 'three', '--status', 'FAIL'])
            M.main(['report', '--results', results, '--out', out])
            self.assertIn('**verdict**: FAIL', Path(out).read_text())
            self.assertEqual(len(M.load_steps(results)), 3)
            json.loads(Path(results).read_text().splitlines()[0])

    def test_resets_cli_fields(self):
        with tempfile.TemporaryDirectory() as d:
            f = os.path.join(d, 'log')
            Path(f).write_text(OWNER_LINE + '\n')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                M.main(['resets', '--file', f, '--session', SESSION, '--field', 'sent'])
            self.assertEqual(out.getvalue().strip(), '40')


if __name__ == '__main__':
    unittest.main()
