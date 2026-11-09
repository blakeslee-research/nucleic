"""Helper for scripts/drills/mirror-drill.sh (B9 two-Mac session-mirror drill).

Run as `python3 -I mirror_drill_report.py <command> ...`; the shell script also streams it to a
remote Mac with `ssh host python3 -I - <command> ...`. Standard library only.

Commands
  tree       --root R [--list] [--exclude GLOB]...   deterministic content listing + tree hash
  resets     --file F --session S [--field sent|rejected|reattach|samples|footprint]
  frames     --file F [--kind laneFrame] [--min-bytes N] [--field count|max]
  laps       --file F                                last `nodeStart laps:` line
  backup     --dir D --session S [--needle T] [--marker-name N]
  step       --results F --name N --status PASS|FAIL|SKIP [--evidence L]...
  report     --results F --out O [--meta k=v]...
"""
import argparse
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys

CHUNK = 1 << 20
EXEMPT_XATTR = 'com.apple.metadata:com_apple_backup_excludeItem'


# ---- tree listing ---------------------------------------------------------------------------

def _git_paths(root):
    """The files the lane follows: tracked plus untracked-unignored (LaneCapturer.lsFilesArguments)."""
    out = subprocess.run(
        ['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'],
        cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    if out.returncode != 0:
        raise RuntimeError('git ls-files failed: ' + out.stderr.decode('utf-8', 'replace').strip())
    return sorted({p for p in out.stdout.split(b'\0') if p})


def listing(root, excludes=()):
    """Sorted (path, size, sha256) tuples. A symlink hashes `link:<target>`; a tracked path that is
    missing on disk (deleted, not yet staged) and a gitlink directory are not listed."""
    rows = []
    for raw in _git_paths(root):
        path = raw.decode('utf-8', 'surrogateescape')
        if any(fnmatch.fnmatch(path, g) for g in excludes):
            continue
        full = os.path.join(root, path)
        try:
            st = os.lstat(full)
        except OSError:
            continue
        if os.path.islink(full):
            target = os.readlink(full)
            rows.append((path, len(target.encode('utf-8', 'surrogateescape')),
                         hashlib.sha256(b'link:' + target.encode('utf-8', 'surrogateescape')).hexdigest()))
        elif os.path.isfile(full):
            digest = hashlib.sha256()
            with open(full, 'rb') as handle:
                for block in iter(lambda: handle.read(CHUNK), b''):
                    digest.update(block)
            rows.append((path, st.st_size, digest.hexdigest()))
    return rows


def render_listing(rows):
    return ''.join('%s\t%d\t%s\n' % row for row in rows)


def tree_hash(rows):
    return hashlib.sha256(render_listing(rows).encode('utf-8', 'surrogateescape')).hexdigest()


def tree_summary(rows):
    return 'TREE %s files=%d bytes=%d' % (tree_hash(rows), len(rows), sum(r[1] for r in rows))


# ---- log parsing ----------------------------------------------------------------------------

FOOTPRINT = re.compile(r'process footprint: footprintBytes=(\d+|n/a)')
# The lanes line (1037 K): `laneResets` moved off the core line onto its own, so a minute is
# `process footprint:` (core), `process footprint detail:` and, when a lane reset, this one.
LANES_LINE = re.compile(r'process footprint lanes: ')
LANE_RESETS = re.compile(r'laneResets=\[([^\]]*)\]')
# An entry may carry ` ended=N refused=N end=<cause> attach=<outcome>` after its counters.
SERVING = re.compile(r'^session:([0-9A-Za-z]+)>([0-9A-Za-z]+) sent=(\d+)(?: .*)?$')
FOLLOWING = re.compile(
    r'^session:([0-9A-Za-z]+)<([0-9A-Za-z]+) rejected=(\d+) reattach=(\d+) '
    r'last=(.*?)(?: ended=\d+ refused=\d+ .*)?$')
# Entries begin at `session:`/`root:`/`lease:`; a trailing `+N more` is not an entry.
ENTRY_SPLIT = re.compile(r',(?=(?:session|root|lease):|\+\d+ more)')
LARGE_FRAME = re.compile(r'large frame: (\S+) (\d+) bytes')
LAPS_PREFIX = 'nodeStart laps:'


def _lane_fields(text, session):
    """The `laneResets=[...]` counters in `text` for the lane of `session` (matched by the lane's
    8-character session prefix, case-insensitively); None when `text` has no such list."""
    resets = LANE_RESETS.search(text)
    if not resets:
        return None
    fields = {'sent': 0, 'rejected': 0, 'reattach': 0, 'last': None, 'lanes': 0}
    wanted = session.lower()
    # `last=` text may hold commas, so split only where a new entry begins.
    for entry in ENTRY_SPLIT.split(resets.group(1)):
        entry = entry.strip()
        serving, following = SERVING.match(entry), FOLLOWING.match(entry)
        hit = serving or following
        if not hit or not wanted.startswith(hit.group(1).lower()):
            continue
        fields['lanes'] += 1
        if serving:
            fields['sent'] += int(serving.group(3))
        else:
            fields['rejected'] += int(following.group(3))
            fields['reattach'] += int(following.group(4))
            fields['last'] = following.group(5)
    return fields


def parse_footprint_line(line, session):
    """Fields of one `process footprint:` (core) line for the lane of `session`, or None when it
    is not one. Counters are cumulative per process; an absent laneResets entry means zero. The
    lane counters are read from the line when it still carries `laneResets` (older logs); newer
    ones put them on the `process footprint lanes:` line, see `parse_lanes_line`."""
    match = FOOTPRINT.search(line)
    if not match:
        return None
    result = {'footprintBytes': None if match.group(1) == 'n/a' else int(match.group(1)),
              'sent': 0, 'rejected': 0, 'reattach': 0, 'last': None, 'lanes': 0}
    result.update(_lane_fields(line, session) or {})
    return result


def parse_lanes_line(line, session):
    """The lane counters of one `process footprint lanes:` line for `session`, or None."""
    if not LANES_LINE.search(line):
        return None
    return _lane_fields(line, session)


def last_footprint(lines, session):
    """The latest footprint sample and how many there were. A sample starts at a
    `process footprint:` line; the `process footprint lanes:` line that follows it (past the
    `detail:` line) adds the lane counters, so one minute reads the same in either log shape."""
    samples = []
    for line in lines:
        sample = parse_footprint_line(line, session)
        if sample:
            samples.append(sample)
            continue
        lanes = parse_lanes_line(line, session)
        if lanes is not None and samples:
            samples[-1].update(lanes)
    return (samples[-1] if samples else None), len(samples)


def parse_frames(lines, kind='laneFrame', min_bytes=1 << 20):
    """(count, max) of `large frame: <kind> <n> bytes` lines with n over `min_bytes`."""
    sizes = []
    for line in lines:
        match = LARGE_FRAME.search(line)
        if match and match.group(1) == kind and int(match.group(2)) > min_bytes:
            sizes.append(int(match.group(2)))
    return len(sizes), (max(sizes) if sizes else 0)


def last_laps(lines):
    found = [l[l.index(LAPS_PREFIX):].strip() for l in lines if LAPS_PREFIX in l]
    return found[-1] if found else None


# ---- backups ----------------------------------------------------------------------------------

def is_exempt(path, marker_name=None):
    """'yes' / 'no' / 'unknown'. Exempt = the backup-exclusion xattr on the directory (what
    `isExcludedFromBackup` writes) or, when `marker_name` is given, that file inside it."""
    if marker_name and os.path.exists(os.path.join(path, marker_name)):
        return 'yes'
    try:
        names = subprocess.run(['xattr', path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                               check=False).stdout.decode('utf-8', 'replace').split()
    except OSError:
        return 'unknown'
    return 'yes' if EXEMPT_XATTR in names else 'no'


def backup_report(directory, session, needle=None, marker_name=None):
    """Summarise the mirror-backup directories that belong to `session` (every one when the name
    does not carry the id). Returns key/value pairs for the shell script."""
    if not os.path.isdir(directory):
        return {'present': 'no', 'bytes': 0, 'files': 0, 'exempt': 'unknown', 'needle': 'no', 'dir': ''}
    subdirs = sorted(d for d in os.listdir(directory) if os.path.isdir(os.path.join(directory, d)))
    mine = [d for d in subdirs if session.lower() in d.lower()] or subdirs
    total = files = 0
    found = False
    exempt = set()
    for sub in mine:
        base = os.path.join(directory, sub)
        exempt.add(is_exempt(base, marker_name))
        for here, _, names in os.walk(base):
            for name in names:
                full = os.path.join(here, name)
                try:
                    total += os.lstat(full).st_size
                except OSError:
                    continue
                files += 1
                if needle and not os.path.islink(full):
                    try:
                        with open(full, 'rb') as handle:
                            found = found or needle.encode() in handle.read(CHUNK * 8)
                    except OSError:
                        pass
    state = 'yes' if exempt == {'yes'} else ('unknown' if 'unknown' in exempt else 'no')
    if not mine:
        state = 'unknown'
    return {'present': 'yes' if mine else 'no', 'bytes': total, 'files': files, 'exempt': state,
            'needle': 'yes' if found else 'no', 'dir': ','.join(os.path.join(directory, d) for d in mine)}


# ---- step rendering ---------------------------------------------------------------------------

def render_step(name, status, evidence=()):
    lines = ['%-5s %s' % (status, name)]
    lines += ['        ' + e for e in evidence]
    return '\n'.join(lines)


def render_report(steps, meta=()):
    out = ['# Mirror drill report', '']
    out += ['- **%s**: %s' % (k, v) for k, v in meta]
    verdict = 'FAIL' if any(s['status'] == 'FAIL' for s in steps) else 'PASS'
    out += ['- **verdict**: %s' % verdict, '', '| Step | Result |', '| --- | --- |']
    out += ['| %s | %s |' % (s['name'], s['status']) for s in steps]
    out.append('')
    for s in steps:
        out += ['### %s: %s' % (s['status'], s['name']), '']
        out += ['    ' + e for e in s['evidence']] or ['    (no evidence)']
        out.append('')
    return '\n'.join(out)


def load_steps(path):
    if not os.path.exists(path):
        return []
    with open(path, encoding='utf-8') as handle:
        return [json.loads(l) for l in handle if l.strip()]


# ---- cli --------------------------------------------------------------------------------------

def read_lines(path):
    with open(path, encoding='utf-8', errors='replace') as handle:
        return handle.read().splitlines()


def main(argv):
    parser = argparse.ArgumentParser(prog='mirror_drill_report')
    sub = parser.add_subparsers(dest='cmd', required=True)
    p = sub.add_parser('tree'); p.add_argument('--root', required=True)
    p.add_argument('--list', action='store_true'); p.add_argument('--exclude', action='append', default=[])
    p = sub.add_parser('resets'); p.add_argument('--file', required=True)
    p.add_argument('--session', required=True)
    p.add_argument('--field', choices=['sent', 'rejected', 'reattach', 'samples', 'footprint'])
    p = sub.add_parser('frames'); p.add_argument('--file', required=True)
    p.add_argument('--kind', default='laneFrame'); p.add_argument('--min-bytes', type=int, default=1 << 20)
    p.add_argument('--field', choices=['count', 'max'])
    p = sub.add_parser('laps'); p.add_argument('--file', required=True)
    p = sub.add_parser('backup'); p.add_argument('--dir', required=True)
    p.add_argument('--session', required=True); p.add_argument('--needle')
    p.add_argument('--marker-name')
    p = sub.add_parser('step'); p.add_argument('--results', required=True)
    p.add_argument('--name', required=True); p.add_argument('--status', required=True, choices=['PASS', 'FAIL', 'SKIP'])
    p.add_argument('--evidence', action='append', default=[])
    p = sub.add_parser('report'); p.add_argument('--results', required=True)
    p.add_argument('--out', required=True); p.add_argument('--meta', action='append', default=[])
    a = parser.parse_args(argv)

    if a.cmd == 'tree':
        try:
            rows = listing(a.root, a.exclude)
        except (RuntimeError, OSError) as error:
            print('ERROR %s' % error, file=sys.stderr)
            return 2
        if a.list:
            sys.stdout.write(render_listing(rows))
        print(tree_summary(rows))
    elif a.cmd == 'resets':
        last, samples = last_footprint(read_lines(a.file), a.session)
        values = dict(last or {'footprintBytes': None, 'sent': 0, 'rejected': 0, 'reattach': 0, 'last': None})
        values['samples'] = samples
        if a.field:
            key = 'footprintBytes' if a.field == 'footprint' else a.field
            print(values[key])
        else:
            print(' '.join('%s=%s' % (k, values[k]) for k in
                           ('samples', 'footprintBytes', 'sent', 'rejected', 'reattach', 'last')))
    elif a.cmd == 'frames':
        count, biggest = parse_frames(read_lines(a.file), a.kind, a.min_bytes)
        print(count if a.field == 'count' else biggest if a.field == 'max' else 'count=%d max=%d' % (count, biggest))
    elif a.cmd == 'laps':
        print(last_laps(read_lines(a.file)) or 'none')
    elif a.cmd == 'backup':
        for key, value in backup_report(a.dir, a.session, a.needle, a.marker_name).items():
            print('%s=%s' % (key, value))
    elif a.cmd == 'step':
        print(render_step(a.name, a.status, a.evidence), flush=True)
        with open(a.results, 'a', encoding='utf-8') as handle:
            handle.write(json.dumps({'name': a.name, 'status': a.status, 'evidence': a.evidence}) + '\n')
    elif a.cmd == 'report':
        meta = [tuple(m.split('=', 1)) if '=' in m else (m, '') for m in a.meta]
        with open(a.out, 'w', encoding='utf-8') as handle:
            handle.write(render_report(load_steps(a.results), meta))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
