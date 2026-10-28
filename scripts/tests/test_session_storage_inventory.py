"""Run with python3 -I -m unittest discover -s scripts/tests."""
import contextlib
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location(
    'inventory', Path(__file__).resolve().parents[1] / 'session-storage-inventory.py')
M = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(M)


def jsonl(*objects):
    return b''.join(json.dumps(o).encode() + b'\n' for o in objects)


def native(backend):
    return jsonl(
        dict(type='user', sessionId=backend, timestamp='2026-07-01T01:00:00Z', message=dict(content='Hello')),
        dict(type='user', isMeta=True, message=dict(content='injected')),
        dict(type='assistant', timestamp='2026-07-01T01:01:00Z', message=dict(content=[
            dict(type='text', text='Answer'), dict(type='thinking', thinking='Reason'),
            dict(type='tool_use', id='tool-1', name='Read', input={'path': 'a'})])),
        dict(type='user', message=dict(content=[dict(type='tool_result', tool_use_id='tool-1', content='file')])))


class InventoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.data = self.root / 'data'
        (self.data / 'sessions').mkdir(parents=True)
        self.home = self.root / 'home'
        self.home.mkdir()
        self.out = self.root / 'out'
        self.extra = self.root / 'backup/2026-09-23-120000.backup'
        self.extra.mkdir(parents=True)
        self.db = sqlite3.connect(self.data / 'nucleic.sqlite')
        self.addCleanup(self.db.close)
        # Actual v1 columns from GRDBMetadataStore, plus v3 archived.
        self.db.executescript('''CREATE TABLE session (
          id TEXT PRIMARY KEY, project_id TEXT NOT NULL, backend TEXT NOT NULL,
          backend_session_id TEXT, title TEXT NOT NULL, status TEXT NOT NULL,
          worktree_path TEXT, branch TEXT, base_sha TEXT, model TEXT,
          last_seq INTEGER NOT NULL DEFAULT 0, transcript_path TEXT NOT NULL,
          native_transcript_path TEXT, diff_files INTEGER, diff_added INTEGER,
          diff_removed INTEGER, ahead INTEGER, behind INTEGER,
          created_at DATETIME NOT NULL, updated_at DATETIME NOT NULL,
          archived INTEGER NOT NULL DEFAULT 0);''')
        self.db.commit()

    def row(self, sid, last=35, transcript=None):
        self.db.execute('''INSERT INTO session
          (id, project_id, backend, backend_session_id, title, status, last_seq,
           transcript_path, created_at, updated_at, archived)
          VALUES (?, 'project-1', 'claude', ?, ?, 'idle', ?, ?, '2026-07-01', '2026-09-24', 1)''',
          (sid, 'backend-' + sid, 'Title ' + sid, last,
           transcript or str(self.data / 'sessions' / sid / 'transcript.jsonl')))
        self.db.commit()

    def archive(self, sid, members, root=None):
        path = (root or self.data / 'sessions') / (sid + '.tar.gz')
        path.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(path, 'w:gz') as archive:
            for name, payload in members.items():
                info = tarfile.TarInfo(sid + '/' + name)
                info.size, info.mtime = len(payload), 100
                archive.addfile(info, io.BytesIO(payload))

    def run_tool(self, *args):
        with patch.object(M.Path, 'home', return_value=self.home), patch.object(
                tarfile.TarFile, 'extractall', side_effect=AssertionError('never extract')), patch.object(
                tarfile.TarFile, 'extract', side_effect=AssertionError('never extract')):
            return M.main(['--data-root', str(self.data), '--out', str(self.out), *args])

    def report(self, sid):
        return json.loads((self.out / sid / 'inventory.json').read_text())

    def hashes(self):
        return {str(p): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in self.data.rglob('*') if p.is_file()}

    def test_seven_shapes_and_host_candidates_read_only(self):
        for i in range(7):
            sid = 'session-' + str(i)
            self.row(sid, last=35 + i)
            members = {'claude-home/projects/cwd/backend-' + sid + '.jsonl': native('backend-' + sid)}
            if i % 2 == 0:
                members['transcript.render-index'] = b'index'
                members['settled-history.json'] = b'{}'
            if i == 3:
                members['claude-home/projects/other/subagent.jsonl'] = native('subagent')
            self.archive(sid, members)
            if i in (0, 6):
                host = self.home / '.claude/projects/cwd' / ('backend-' + sid + '.jsonl')
                host.parent.mkdir(parents=True, exist_ok=True)
                host.write_bytes(native('backend-' + sid))
        for suffix in ('.tar.gz.partial', '.slim', '.unpack', '.retired', '.read-123', '.restore-123', '.quarantine-2026'):
            (self.data / 'sessions' / ('.session-0' + suffix)).mkdir()
        before = self.hashes()
        self.assertEqual(self.run_tool('--all-missing'), 0)
        self.assertEqual(before, self.hashes())
        self.assertEqual(len(list(self.out.glob('*/inventory.json'))), 7)
        report = self.report('session-0')
        self.assertFalse(report['db_row']['non_standard_transcript_path'])
        self.assertEqual(len(report['native_candidates']), 2)
        self.assertEqual(len(report['sessions_state']), 8)
        archive = report['archives'][0]
        self.assertFalse(archive['has_transcript'])
        self.assertTrue(archive['sidecars_without_transcript'])
        self.assertEqual(archive['newest_member_mtime'], 100)
        self.assertTrue(all(m['sha256'] for m in archive['members']))
        candidate = report['native_candidates'][0]
        self.assertEqual(candidate['counts'], dict(real_user_prompts=1, assistant_text=1,
                         thinking=1, tool_use=1, tool_result=1, meta_lines=1))
        self.assertEqual(candidate['sessionIds'], ['backend-session-0'])
        self.assertEqual(candidate['first_timestamp'], '2026-07-01T01:00:00Z')
        self.assertEqual(candidate['last_timestamp'], '2026-07-01T01:01:00Z')
        self.assertIn('session-6', (self.out / 'summary.md').read_text())

    def test_backup_first_archive_directory_and_mirror(self):
        self.row('s')
        self.archive('s', {'transcript.jsonl': jsonl({'header': True}, {'seq': 35})}, self.extra)
        directory = self.extra / 'older/s'
        directory.mkdir(parents=True)
        (directory / 'transcript.jsonl').write_bytes(jsonl({'seq': 12}))
        mirror = self.extra / 'mirrors/peer'
        mirror.mkdir(parents=True)
        (mirror / 's.jsonl').write_bytes(jsonl({'seq': 30}))
        self.assertEqual(self.run_tool('--sessions', 's', '--extra-root', str(self.extra)), 0)
        candidates = self.report('s')['canonical_candidates']
        self.assertEqual(len(candidates), 3)
        self.assertTrue(candidates[0]['matches_db_last_seq'])
        self.assertEqual(candidates[0]['last_seq'], 35)
        self.assertEqual(candidates[0]['pre_2026_09_24_snapshot_dates'], ['2026-09-23'])

    def test_final_physical_line_not_max_seq(self):
        self.row('s')
        directory = self.extra / 's'
        directory.mkdir()
        (directory / 'transcript.jsonl').write_bytes(jsonl({'seq': 35}) + b'broken\n')
        self.assertEqual(self.run_tool('--sessions', 's', '--extra-root', str(self.extra)), 0)
        candidate = self.report('s')['canonical_candidates'][0]
        self.assertIsNone(candidate['last_seq'])
        self.assertEqual(candidate['malformed_lines'], 1)
        self.assertFalse(candidate['matches_db_last_seq'])

    def test_snapshot_includes_wal_and_real_row_columns(self):
        self.db.execute('PRAGMA journal_mode=WAL')
        self.row('s', transcript='/nonstandard/history.jsonl')
        self.assertEqual(self.run_tool('--project', 'project-1'), 2)
        row = self.report('s')['db_row']
        self.assertTrue(row['non_standard_transcript_path'])
        self.assertEqual(row['archived'], 1)
        self.assertIn('native_transcript_path', row)
        self.db.execute('UPDATE session SET last_seq=99')
        self.db.commit()
        with contextlib.closing(sqlite3.connect(self.out / 'db.sqlite')) as copy:
            self.assertEqual(copy.execute('SELECT last_seq FROM session').fetchone()[0], 35)

    def test_salvage_preview_provenance_and_evidence_copy(self):
        self.row('s')
        self.archive('s', {'claude-home/projects/cwd/backend-s.jsonl': native('backend-s')})
        self.assertEqual(self.run_tool('--sessions', 's', '--salvage-preview',
                         '--copy-candidates-to', str(self.out / 'evidence')), 0)
        summary = json.loads((self.out / 's/salvage-summary.json').read_text())
        self.assertEqual(summary['provenance']['originalLastSeq'], 35)
        self.assertEqual(summary['provenance']['generatorVersion'], M.VERSION)
        self.assertEqual(summary['expected_canonical_counts_per_kind'], dict(
            userText=1, assistantText=1, thinking=1, toolCallStarted=1, toolCallCompleted=1, toolResult=1))
        self.assertEqual(summary['not_recoverable'], M.NOT_RECOVERABLE)
        text = (self.out / 's/salvage-preview.md').read_text()
        self.assertIn('Hello', text)
        self.assertIn('Answer', text)
        self.assertNotIn('injected', text)
        self.assertFalse(list(self.out.rglob('transcript.jsonl')))
        copied = next((self.out / 'evidence').rglob('*.evidence'))
        self.assertEqual(copied.read_bytes(), native('backend-s'))

    def test_out_inside_data_root_and_symlink_refused(self):
        self.out = self.data / 'output'
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
            self.run_tool('--all-missing')
        self.assertEqual(error.exception.code, 2)
        self.assertFalse(self.out.exists())
        self.out = self.root / 'alias'
        self.out.symlink_to(self.data, target_is_directory=True)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.run_tool('--all-missing')

    def test_copy_outside_output_refused(self):
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.run_tool('--all-missing', '--copy-candidates-to', str(self.root / 'elsewhere'))
        self.assertFalse(self.out.exists())

    def test_exit_two_for_missing_and_unknown_requested_id(self):
        self.row('s')
        self.assertEqual(self.run_tool('--sessions', 's,unknown'), 2)
        self.assertTrue(self.report('unknown')['db_row']['db_row_missing'])
        self.assertEqual(self.report('s')['native_candidates'], [])

    def test_all_missing_excludes_healthy_and_zero_seq(self):
        self.row('healthy')
        self.row('zero', last=0)
        self.archive('healthy', {'transcript.jsonl': jsonl({'seq': 35})})
        self.assertEqual(self.run_tool('--all-missing'), 0)
        self.assertFalse((self.out / 'healthy').exists())
        self.assertFalse((self.out / 'zero').exists())

    def test_corrupt_archive_reported(self):
        self.row('s')
        (self.data / 'sessions/s.tar.gz').write_bytes(b'not gzip')
        self.assertEqual(self.run_tool('--all-missing'), 2)
        self.assertTrue(self.report('s')['errors'])
        self.assertIsNone(self.report('s')['archives'][0]['has_transcript'])
        self.assertEqual(self.report('s')['archives'][0]['sha256'], hashlib.sha256(b'not gzip').hexdigest())

    def test_archive_links_never_followed_or_extracted(self):
        self.row('s')
        path = self.data / 'sessions/s.tar.gz'
        with tarfile.open(path, 'w:gz') as archive:
            link = tarfile.TarInfo('s/transcript.jsonl')
            link.type = tarfile.SYMTYPE
            link.linkname = '/etc/passwd'
            archive.addfile(link)
            payload = b'harmless'
            unsafe = tarfile.TarInfo('../../never-created')
            unsafe.size = len(payload)
            archive.addfile(unsafe, io.BytesIO(payload))
        self.assertEqual(self.run_tool('--all-missing'), 2)
        record = self.report('s')['archives'][0]
        self.assertFalse(record['has_transcript'])
        self.assertIsNone(record['members'][0]['sha256'])
        self.assertFalse((self.root / 'never-created').exists())
        self.assertFalse((self.out / 'transcript.jsonl').exists())

    def test_backup_directory_without_transcript_is_recorded(self):
        self.row('s')
        (self.extra / 'sessions/s').mkdir(parents=True)
        self.assertEqual(self.run_tool('--sessions', 's', '--extra-root', str(self.extra)), 2)
        directories = self.report('s')['extra_session_directories']
        self.assertEqual(directories[0]['pre_2026_09_24_snapshot_dates'], ['2026-09-23'])

    def test_actual_cli_exit_codes(self):
        self.row('s')
        command = [sys.executable, '-I', str(Path(M.__file__)), '--data-root', str(self.data),
                   '--sessions', 's', '--out', str(self.out)]
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.archive('s', {'transcript.jsonl': jsonl({'seq': 35})})
        command[-1] = str(self.root / 'out2')
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_prompt_rule(self):
        for content, expected in [('text', True), ([{'type': 'text'}], True),
                                  ([{'type': 'text'}, {'type': 'tool_result'}], False),
                                  ([{'type': 'image'}], False), ([], False), ([42], False)]:
            self.assertEqual(M.real_prompt(dict(type='user', message=dict(content=content))), expected)
        self.assertFalse(M.real_prompt(dict(type='user', isMeta=True, message=dict(content='text'))))

    def test_preexisting_output_refused(self):
        self.out.mkdir()
        (self.out / 'keep').write_text('unchanged')
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            self.run_tool('--all-missing')
        self.assertEqual((self.out / 'keep').read_text(), 'unchanged')


if __name__ == '__main__':
    unittest.main()
