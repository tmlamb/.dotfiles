"""Read only host metadata. Never open an ext4 image or decide to delete one."""
import json
from pathlib import Path
import re
import sys
import time

KEEP = 15
MIN_AGE = 30 * 86400


def summary(meta, stat):
    git = meta.get('gitSummary')
    if not isinstance(git, dict) or meta.get('stoppedAtMtime') != str(stat.st_mtime_ns):
        return 'Git unknown (missing or stale snapshot)'
    counts = [git.get(key) for key in ('changes', 'stashes', 'commits')]
    if not all(type(n) is int and n >= 0 for n in counts):
        return 'Git unknown'
    changes, stashes, commits = counts
    parts = []
    if changes:
        parts.append(f'{changes} changed/untracked')
    if stashes:
        parts.append(f'{stashes} stashes')
    if commits:
        parts.append(f'{commits} local-only commits')
    if git.get('unknown') is not False:
        parts.append('publication unknown (no remote refs)')
    return ', '.join(parts) or 'No Git changes detected'


def inventory(root, single):
    now = time.time()
    records = []
    for directory in ([root] if single else root.glob('*')):
        if directory.is_symlink() or not re.fullmatch('[0-9a-f]{64}', directory.name):
            continue
        disk = directory / 'root.ext4'
        origin = directory / 'root.ext4.origin.json'
        if disk.is_symlink() or origin.is_symlink() or not disk.is_file():
            continue
        stat = disk.stat()
        try:
            meta = json.loads(origin.read_bytes())
            if not isinstance(meta, dict):
                meta = {}
        except (OSError, ValueError):
            meta = {}
        used = meta.get('lastUsed')
        used = max(stat.st_mtime, used / 1000 if type(used) is int else 0)
        label = json.dumps(meta.get('context') or meta.get('selected') or 'unknown')
        age = max(0, int((now - used) / 86400))
        size = stat.st_blocks * 512
        token = f'{stat.st_dev}:{stat.st_ino}:{stat.st_ctime_ns}'
        row = f'{directory.name}\t{token}\t{size}\t{age}d  {size / 2**30:.1f} GiB  {summary(meta, stat)}  {label}'
        records.append((used, row))
    if single:
        if not records:
            sys.exit('Missing or unsafe VM disk')
        print(records[0][1])
    elif len(records) > KEEP:
        records.sort(reverse=True)
        # Don't split ties at the protection boundary.
        cutoff = min(now - MIN_AGE, records[KEEP - 1][0])
        for used, row in reversed(records[KEEP:]):
            if used < cutoff:
                print(row)


if __name__ == '__main__':
    inventory(Path(sys.argv[1]), sys.argv[2:] == ['single'])
