"""Run with python3 -I -m unittest discover -s scripts/tests -p test_clean_test_scratch.py"""
import contextlib
import importlib.util
import io
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
import uuid

sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location(
    'scratch', Path(__file__).resolve().parents[1] / 'clean-test-scratch.py')
M = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(M)

NONE_RUNNING = lambda: []


class MoveStrayTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        (self.root / 'projects').mkdir()
        self.live = str(uuid.uuid4())
        db = sqlite3.connect(self.root / 'nucleic.sqlite')
        db.execute('CREATE TABLE project (id TEXT)')
        db.execute('INSERT INTO project VALUES (?)', (self.live.upper(),))
        db.commit()
        db.close()
        self.make(self.live, ['knowledge.sqlite'])
        self.strays = sorted(str(uuid.uuid4()) for _ in range(3))
        for name in self.strays:
            self.make(name, ['knowledge.sqlite', 'knowledge.sqlite-wal'])
        self.make(str(uuid.uuid4()), ['knowledge.sqlite', 'other.txt'])  # not a candidate
        self.make('not-a-uuid', ['knowledge.sqlite'])

    def make(self, name, files):
        d = self.root / 'projects' / name
        d.mkdir()
        for f in files:
            (d / f).write_bytes(b'x' * 10)

    def run_move(self, **kw):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = M.move_stray_knowledge_stores(self.root, running=NONE_RUNNING, **kw)
        return code, out.getvalue(), err.getvalue()

    def holding(self):
        return sorted(self.root.glob('stray-knowledge-stores-*'))

    def test_dry_run_moves_nothing(self):
        code, out, _ = self.run_move()
        self.assertEqual(code, 0)
        self.assertIn('3 stray directories', out)
        self.assertEqual(self.holding(), [])
        self.assertTrue(all((self.root / 'projects' / n).is_dir() for n in self.strays))

    def test_confirm_moves_only_strays_and_is_idempotent(self):
        code, out, _ = self.run_move(confirm=True)
        self.assertEqual(code, 0)
        self.assertIn('moved 3 directories (60 B) to ', out)
        self.assertTrue(out.strip().endswith('; skipped 0'))
        (holding,) = self.holding()
        self.assertEqual(sorted(p.name for p in holding.iterdir() if p.is_dir()), self.strays)
        remaining = {p.name for p in (self.root / 'projects').iterdir()}
        self.assertIn(self.live, remaining)
        self.assertIn('not-a-uuid', remaining)
        self.assertEqual(len(remaining), 3)
        lines = (holding / 'MANIFEST.tsv').read_text().splitlines()
        self.assertTrue(lines[0].startswith('# RESTORE:'))
        rows = [l.split('\t') for l in lines if not l.startswith('#')]
        self.assertEqual(sorted(r[0] for r in rows), self.strays)
        self.assertTrue(all(r[1] == '20' and r[2].endswith('Z') for r in rows))
        code, out, _ = self.run_move(confirm=True)
        self.assertIn('moved 0 directories', out)
        self.assertEqual(len((holding / 'MANIFEST.tsv').read_text().splitlines()), len(lines))

    def test_becoming_live_before_rename_is_skipped(self):
        victim = self.strays[0]
        real = M.load_known_project_ids
        calls = []

        def late(app_support):
            known = real(app_support)
            calls.append(1)
            if len(calls) > 1:  # after the initial listing
                known = known | {victim}
            return known
        M.load_known_project_ids = late
        self.addCleanup(setattr, M, 'load_known_project_ids', real)
        code, out, _ = self.run_move(confirm=True)
        self.assertIn('moved 2 directories', out)
        self.assertTrue(out.strip().endswith('skipped 1'))
        self.assertTrue((self.root / 'projects' / victim).is_dir())

    def test_refuses_while_app_running_unless_forced(self):
        sink = io.StringIO()
        with contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
            code = M.move_stray_knowledge_stores(
                self.root, confirm=True, running=lambda: ['Nucleic Canary'])
        self.assertEqual(code, 3)
        self.assertEqual(self.holding(), [])
        with contextlib.redirect_stdout(sink), contextlib.redirect_stderr(sink):
            code = M.move_stray_knowledge_stores(
                self.root, confirm=True, force=True, running=lambda: ['Nucleic'])
        self.assertEqual(code, 0)
        self.assertEqual(len(self.holding()), 1)

    def test_list_output_matches_detection(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(M.list_stray_knowledge_stores(self.root), 0)
        self.assertEqual(out.getvalue().split(),
                         [str(self.root / 'projects' / n) for n in self.strays])


if __name__ == '__main__':
    unittest.main()
