#!/usr/bin/env python3
"""Read-only session evidence inventory. Never creates a canonical transcript."""
import argparse
from collections import Counter
from contextlib import closing, contextmanager
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import sys
import tarfile

VERSION = '1.0'
NOT_RECOVERABLE = [
    'approvals', 'notes/setup logs', 'fileChange', 'usage/rate limits', 'deltas',
    'routing notes', 'original seqs/timestamps of Nucleic-injected events',
    'revertEpoch history',
]


def inside(path, root):
    return path.resolve().is_relative_to(root.resolve())


def real_prompt(obj):
    # Port of SessionController.isRealUserPrompt in SessionController.swift.
    if obj.get('type') != 'user' or obj.get('isMeta') is True:
        return False
    message = obj.get('message')
    content = message.get('content') if isinstance(message, dict) else None
    if isinstance(content, str):
        return True
    if isinstance(content, list) and all(isinstance(b, dict) for b in content):
        return (not any(b.get('type') == 'tool_result' for b in content)
                and any(b.get('type') == 'text' for b in content))
    return False


def blocks(obj):
    message = obj.get('message')
    content = message.get('content') if isinstance(message, dict) else None
    if isinstance(content, str):
        return [{'type': 'text', 'text': content}]
    return [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []


def hash_stream(stream):
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
        digest.update(chunk)
    return digest.hexdigest()


@contextmanager
def open_source(source):
    if source.get('member') is not None:
        with tarfile.open(source['path'], 'r:*') as archive:
            # Only regular members selected by scan_archive reach this function.
            with archive.extractfile(source['member']) as stream:
                yield stream
    else:
        with open(source['path'], 'rb') as stream:
            yield stream


def source_label(source):
    return source['path'] + ('::' + source['member'] if 'member' in source else '')


def analyze(source, native, backend_id, last_seq):
    result = dict(source)
    digest = hashlib.sha256()
    count = 0
    bad = 0
    sessions = set()
    first_timestamp = last_timestamp = None
    counts = Counter(dict.fromkeys(['real_user_prompts', 'assistant_text', 'thinking',
                                   'tool_use', 'tool_result', 'meta_lines'], 0))
    final_seq = None
    with open_source(source) as stream:
        for line in stream:
            digest.update(line)
            count += 1
            # Deliberately use the final physical line, not the greatest prior seq.
            final_seq = None
            try:
                obj = json.loads(line)
                if not isinstance(obj, dict):
                    raise ValueError('not an object')
            except (ValueError, UnicodeError):
                bad += 1
                continue
            seq = obj.get('seq')
            final_seq = seq if isinstance(seq, int) and not isinstance(seq, bool) else None
            if not native:
                continue
            if isinstance(obj.get('sessionId'), str):
                sessions.add(obj['sessionId'])
            if isinstance(obj.get('timestamp'), str):
                if first_timestamp is None:
                    first_timestamp = obj['timestamp']
                last_timestamp = obj['timestamp']
            counts['real_user_prompts'] += real_prompt(obj)
            counts['meta_lines'] += obj.get('isMeta') is True or obj.get('type') not in ('user', 'assistant')
            for block in blocks(obj):
                kind = block.get('type')
                if obj.get('type') == 'assistant' and kind in ('text', 'thinking', 'tool_use'):
                    counts[{'text': 'assistant_text', 'thinking': 'thinking', 'tool_use': 'tool_use'}[kind]] += 1
                if obj.get('type') == 'user' and kind == 'tool_result':
                    counts['tool_result'] += 1
    result.update(sha256=digest.hexdigest(), line_count=count, malformed_lines=bad)
    if native:
        result.update(sessionIds=sorted(sessions), first_timestamp=first_timestamp,
                      last_timestamp=last_timestamp, counts=dict(counts),
                      filename_matches_backend_session_id=bool(backend_id) and
                      Path(source.get('member', source['path'])).name == backend_id + '.jsonl')
    else:
        result.update(last_seq=final_seq, db_last_seq=last_seq,
                      matches_db_last_seq=final_seq is not None and final_seq == last_seq,
                      seq_difference=final_seq - last_seq if final_seq is not None else None)
    return result


def stat_info(path):
    st = path.lstat()
    return dict(path=str(path), size=st.st_size, mtime=st.st_mtime, ctime=st.st_ctime,
                type='symlink' if path.is_symlink() else 'directory' if path.is_dir() else 'file')


def scan_archive(path, sid, backend_id, last_seq):
    info = stat_info(path)
    with path.open('rb') as stream:
        info['sha256'] = hash_stream(stream)
    info['members'] = []
    native, canonical = [], []
    with tarfile.open(path, 'r:*') as archive:
        for member in archive:
            record = dict(name=member.name, type=('file' if member.isfile() else 'directory' if
                          member.isdir() else 'symlink' if member.issym() else 'other'),
                          size=member.size, mtime=member.mtime, sha256=None)
            if member.isfile():
                with archive.extractfile(member) as stream:
                    record['sha256'] = hash_stream(stream)
                source = dict(path=str(path), member=member.name)
                parts = Path(member.name).parts
                if member.name.removeprefix('./') in ('transcript.jsonl', sid + '/transcript.jsonl'):
                    canonical.append(analyze(source, False, backend_id, last_seq))
                if 'claude-home' in parts and 'projects' in parts and member.name.endswith('.jsonl'):
                    native.append(analyze(source, True, backend_id, last_seq))
            info['members'].append(record)
    names = [m['name'] for m in info['members']]
    info['has_transcript'] = bool(canonical)
    info['has_render_index_or_settled_sidecars'] = any(
        'render' in n.lower() or 'settled' in n.lower() for n in names)
    info['sidecars_without_transcript'] = info['has_render_index_or_settled_sidecars'] and not canonical
    newest = max((m['mtime'] for m in info['members']), default=None)
    info['newest_member_mtime'] = newest
    info['newest_member_minus_archive_mtime'] = newest - info['mtime'] if newest is not None else None
    return info, native, canonical


def walk_files(root, errors):
    if root.is_file():
        yield root
        return
    def onerror(error):
        errors.append(str(error))
    for parent, dirs, files in os.walk(root, followlinks=False, onerror=onerror):
        dirs[:] = sorted(d for d in dirs if not (Path(parent) / d).is_symlink())
        for name in sorted(files):
            path = Path(parent) / name
            if not path.is_symlink():
                yield path


def time_machine(path):
    # Time Machine uses both YYYY-MM-DD-HHMMSS and YYYY-MM-DD-HHMMSS.backup.
    dates = re.findall(r'(?<!\d)(20\d\d-\d\d-\d\d)(?:[-T]\d{6}|[-T]\d\d[-:]\d\d[-:]\d\d)', str(path))
    return [d for d in dates if d < '2026-09-24']


def preview(candidate, target, row):
    counts = candidate['counts']
    expected = dict(userText=counts['real_user_prompts'], assistantText=counts['assistant_text'],
                    thinking=counts['thinking'], toolCallStarted=0,
                    toolCallCompleted=counts['tool_use'], toolResult=counts['tool_result'])
    started = set()
    with (target / 'salvage-preview.md').open('w', encoding='utf-8') as output:
        output.write('# Native history salvage preview\n\nNot a recovered canonical transcript. '
                     'Backup recovery comes first. Counts are estimates of whole-message events; '
                     'no seqs are assigned.\n\nSource: ' + source_label(candidate) + '\n\n')
        with open_source(candidate) as stream:
            for line in stream:
                try:
                    obj = json.loads(line)
                except (ValueError, UnicodeError):
                    continue
                if not isinstance(obj, dict):
                    continue
                role = obj.get('type')
                for block in blocks(obj):
                    kind = block.get('type')
                    if role == 'user' and real_prompt(obj) and kind == 'text':
                        label, content = 'User', block.get('text', '')
                    elif role == 'assistant' and kind in ('text', 'thinking', 'tool_use'):
                        label = {'text': 'Assistant', 'thinking': 'Thinking', 'tool_use': 'Tool use'}[kind]
                        if kind == 'text':
                            content = block.get('text', '')
                        elif kind == 'thinking':
                            content = block.get('thinking', block.get('text', ''))
                        else:
                            content = json.dumps(block, ensure_ascii=False)
                        if kind == 'tool_use':
                            started.add(block.get('id', 'toolu-unknown'))
                    elif role == 'user' and kind == 'tool_result':
                        label, content = 'Tool result', json.dumps(block, ensure_ascii=False)
                    else:
                        continue
                    output.write('## ' + label + ' · ' + str(obj.get('timestamp', 'unknown time')) + '\n\n')
                    # Indentation keeps native Markdown/HTML inert in the readable dump.
                    output.write('\n'.join('    ' + l for l in str(content).split('\n')) + '\n\n')
    expected['toolCallStarted'] = len(started)
    write_json(target / 'salvage-summary.json', dict(
        provenance=dict(source=source_label(candidate), sha256=candidate['sha256'],
                        generatorVersion=VERSION, generatedAt=datetime.now(timezone.utc).isoformat(),
                        originalLastSeq=row.get('last_seq')),
        expected_canonical_counts_per_kind=expected, counts_are_estimates=True,
        not_recoverable=NOT_RECOVERABLE))


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')


def inventory(row, data, extras, host, target, salvage, copies):
    sid, backend = row['id'], row.get('backend_session_id')
    last_seq = row.get('last_seq', 0)
    sessions = data / 'sessions'
    errors, native, canonical, archives = [], [], [], []
    state = []
    if sessions.exists():
        for path in sorted(sessions.iterdir()):
            if path.name == sid or path.name.startswith(sid + '.') or path.name.startswith('.' + sid + '.'):
                state.append(stat_info(path))
            elif 'quarantine' in path.name and path.is_dir():
                state.extend(stat_info(p) for p in walk_files(path, errors) if sid in str(p))
    extra_storage = []
    roots = [sessions / sid] + extras
    files = set()
    for root in roots:
        if root.exists():
            files.update(walk_files(root, errors))
        elif root in extras:
            errors.append('Extra root not found: ' + str(root))
    archive_path = sessions / (sid + '.tar.gz')
    if archive_path.is_file():
        files.add(archive_path)
    if backend and host.exists():
        files.update(p for p in host.glob('*/' + backend + '.jsonl') if not p.is_symlink())
    transcript_path = row.get('transcript_path')
    custom = Path(transcript_path) if transcript_path else None
    if custom and not custom.is_absolute():
        custom = data / custom
    if custom and custom.is_file():
        files.add(custom)
    native_path = row.get('native_transcript_path')
    if native_path and Path(native_path).is_file():
        files.add(Path(native_path))
    for path in sorted(files):
        try:
            parts = path.parts
            if path.name == sid + '.tar.gz':
                try:
                    info, ns, cs = scan_archive(path, sid, backend, last_seq)
                except (OSError, ValueError, tarfile.TarError) as error:
                    info = stat_info(path)
                    with path.open('rb') as stream:
                        info['sha256'] = hash_stream(stream)
                    info.update(members=[], has_transcript=None,
                                has_render_index_or_settled_sidecars=None,
                                error=str(error))
                    ns, cs = [], []
                    errors.append(str(path) + ': ' + str(error))
                info['pre_2026_09_24_snapshot_dates'] = time_machine(path)
                archives.append(info)
                native.extend(ns)
                canonical.extend(cs)
            elif path == custom or path.suffix == '.jsonl' or ('mirrors' in parts and path.name.startswith(sid)):
                is_canonical = (path == custom or (path.name == 'transcript.jsonl' and sid in parts)
                                or ('mirrors' in parts and path.name.startswith(sid)))
                is_native = (path.name == str(backend) + '.jsonl' or
                             (sid in parts and 'claude-home' in parts and 'projects' in parts) or
                             (native_path and path == Path(native_path)))
                if is_canonical or is_native:
                    (canonical if is_canonical else native).append(
                        analyze(dict(path=str(path)), not is_canonical, backend, last_seq))
        except (OSError, ValueError, tarfile.TarError) as error:
            errors.append(str(path) + ': ' + str(error))
    for root in extras:
        if root.is_dir():
            def onerror(error):
                errors.append(str(error))
            for parent, dirs, _ in os.walk(root, followlinks=False, onerror=onerror):
                dirs[:] = sorted(d for d in dirs if not (Path(parent) / d).is_symlink())
                directory = Path(parent)
                if directory.name == sid:
                    record = stat_info(directory)
                    record['pre_2026_09_24_snapshot_dates'] = time_machine(directory)
                    extra_storage.append(record)
    for candidate in canonical:
        candidate['pre_2026_09_24_snapshot_dates'] = time_machine(candidate['path'])
    canonical.sort(key=lambda c: (c['matches_db_last_seq'], c['last_seq'] if c['last_seq'] is not None else -1), reverse=True)
    native.sort(key=lambda c: (c['filename_matches_backend_session_id'], c['counts']['real_user_prompts'], c['line_count']), reverse=True)
    standard = str(Path('sessions') / sid / 'transcript.jsonl')
    transcript = row.get('transcript_path')
    row['non_standard_transcript_path'] = transcript not in (standard, str(data / standard))
    result = dict(generator_version=VERSION, db_row=row, sessions_state=state,
                  extra_session_directories=extra_storage, archives=archives,
                  native_candidates=native, canonical_candidates=canonical, errors=errors,
                  recovery_advice='Recover from backups first; native salvage requires a later explicit owner action.')
    target.mkdir()
    if salvage and native:
        preview(native[0], target, row)
    elif salvage:
        (target / 'salvage-preview.md').write_text('No native candidate available.\n', encoding='utf-8')
        write_json(target / 'salvage-summary.json', dict(provenance=None, originalLastSeq=last_seq,
                   expected_canonical_counts_per_kind={}, not_recoverable=NOT_RECOVERABLE))
    if copies:
        for index, candidate in enumerate(canonical + native):
            destination = copies / sid / ('candidate-%03d.jsonl.evidence' % index)
            destination.parent.mkdir(parents=True, exist_ok=True)
            with open_source(candidate) as source, destination.open('xb') as output:
                shutil.copyfileobj(source, output, 1024 * 1024)
            candidate['evidence_copy'] = str(destination)
    write_json(target / 'inventory.json', result)
    return result


def cell(value):
    return str(value if value is not None else '—').replace('|', '\\|').replace('\n', ' ')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data-root', type=Path, default=Path.home() / 'Library/Application Support/Nucleic')
    selector = parser.add_mutually_exclusive_group(required=True)
    selector.add_argument('--project')
    selector.add_argument('--sessions')
    selector.add_argument('--all-missing', action='store_true')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--extra-root', type=Path, action='append', default=[])
    parser.add_argument('--salvage-preview', action='store_true')
    parser.add_argument('--copy-candidates-to', type=Path)
    args = parser.parse_args(argv)
    data, out = args.data_root.expanduser().resolve(), args.out.expanduser().resolve()
    extras = [p.expanduser().resolve() for p in args.extra_root]
    copies = args.copy_candidates_to.expanduser().resolve() if args.copy_candidates_to else None
    if inside(out, data):
        parser.error('--out must be outside the data root')
    if any(inside(out, root) or inside(root, out) for root in extras):
        parser.error('--out and --extra-root must not overlap')
    if copies and (not inside(copies, out) or copies == out):
        parser.error('--copy-candidates-to must be a subdirectory of --out')
    if out.exists() and any(out.iterdir()):
        parser.error('--out must be new or empty (prevents overwrites and symlink writes)')
    out.mkdir(parents=True, exist_ok=True)
    # Read the live DB only through the required read-only URI, including its WAL.
    with closing(sqlite3.connect((data / 'nucleic.sqlite').as_uri() + '?mode=ro', uri=True)) as source:
        with closing(sqlite3.connect(out / 'db.sqlite')) as snapshot:
            source.backup(snapshot)
    with closing(sqlite3.connect((out / 'db.sqlite').as_uri() + '?mode=ro', uri=True)) as snapshot:
        snapshot.row_factory = sqlite3.Row
        rows = [dict(row) for row in snapshot.execute('SELECT * FROM session')]
    if args.project:
        rows = [r for r in rows if r.get('project_id', '').lower() == args.project.lower()]
    if args.sessions:
        requested = list({s.strip().lower(): s.strip() for s in args.sessions.split(',') if s.strip()}.values())
        if not requested:
            parser.error('--sessions must include at least one id')
        by_id = {r['id'].lower(): r for r in rows}
        rows = [by_id.get(s.lower(), dict(id=s, last_seq=None, db_row_missing=True)) for s in requested]
    results = []
    for row in rows:
        sid = row['id']
        if not sid or sid in ('.', '..') or '/' in sid or '\\' in sid:
            raise ValueError('Unsafe session id: ' + repr(sid))
        if args.all_missing:
            if not row.get('last_seq', 0) or row.get('ephemeral') or row.get('moved_to_device_id'):
                continue
            present = (data / 'sessions' / sid / 'transcript.jsonl').is_file()
            archive = data / 'sessions' / (sid + '.tar.gz')
            if not present and archive.is_file():
                try:
                    with tarfile.open(archive, 'r:*') as stream:
                        present = any(m.isfile() and m.name.removeprefix('./') in
                                      ('transcript.jsonl', sid + '/transcript.jsonl') for m in stream)
                except (OSError, tarfile.TarError):
                    pass  # Inventory records the error; never treat it as healthy.
            if present:
                continue
        result = inventory(row, data, extras, Path.home() / '.claude/projects', out / sid,
                           args.salvage_preview, copies)
        results.append(result)
    lines = ['# Session storage inventory', '', 'Recover from backups first. Native salvage is a later explicit action.', '',
             '| id | title | last_seq | archive has transcript? | best canonical candidate / last seq | best native candidate |',
             '|---|---|---:|---|---|---|']
    for r in results:
        row = r['db_row']
        c = r['canonical_candidates'][0] if r['canonical_candidates'] else None
        n = r['native_candidates'][0] if r['native_candidates'] else None
        lines.append('| ' + ' | '.join(map(cell, [row['id'], row.get('title'), row.get('last_seq'),
            next((a['has_transcript'] for a in r['archives'] if a['path'] == str(data / 'sessions' / (row['id'] + '.tar.gz'))), None),
            source_label(c) + ' / ' + str(c['last_seq']) if c else None, source_label(n) if n else None])) + ' |')
    lines.extend(['', 'Selected sessions: ' + str(len(results)),
                  'Scan errors: ' + str(sum(len(r['errors']) for r in results)), ''])
    (out / 'summary.md').write_text('\n'.join(lines), encoding='utf-8')
    return 2 if any(not r['native_candidates'] and not r['canonical_candidates'] for r in results) else 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, sqlite3.Error, ValueError, tarfile.TarError) as error:
        print('Inventory failed: ' + str(error), file=sys.stderr)
        sys.exit(1)
