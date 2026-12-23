#!/usr/bin/env python3
"""Record what a test run is made of, before and after the run.

    python3 -I tools/regress/hash_inputs.py --repo . --phase pre
        [--bin validation-out\\<run>\\bin] [--note TEXT] --out FILE

Writes one JSON object (schema acp-input-manifest/1):
  * git HEAD, whether the work tree is clean, and when it is not, the
    SHA-256 of `git diff HEAD --binary`, the list of changed paths and the
    SHA-256 of every untracked file, so a run from an uncommitted tree is
    still bound to exact bytes;
  * SHA-256 and size of every tracked file under ACP/, Tests/, tools/ and of
    the *.dpr / *.bat files at the repository root;
  * with --bin: SHA-256, size and modification time of every *.exe, *.dll
    and *.map below that folder (the executables a run actually used);
  * the phase you name (pre = taken before the run, post = after) and the
    UTC time of collection.
Take a "pre" manifest after the build and before the tests start, and a
"post" one after they end: when the executable hashes differ, the run did
not use the bytes the "pre" manifest describes. A hash taken after a
rebuild never describes an earlier run.
The tool only reads files and runs `git rev-parse`, `git status` and
`git diff`. It does not include any file content in the output.
"""
import argparse
import datetime
import hashlib
import json
import os
import subprocess
import sys

TRACKED_PREFIXES = ('ACP/', 'Tests/', 'tools/')
ROOT_SUFFIXES = ('.dpr', '.bat')
BIN_SUFFIXES = ('.exe', '.dll', '.map')


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def git(repo, *args):
    p = subprocess.run(['git', '-C', repo] + list(args), stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE)
    if p.returncode != 0:
        raise RuntimeError('git %s failed: %s' % (' '.join(args), p.stderr.decode(errors='replace').strip()))
    return p.stdout


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument('--repo', default='.')
    ap.add_argument('--phase', required=True, choices=['pre', 'post'])
    ap.add_argument('--bin', default=None)
    ap.add_argument('--note', default='')
    ap.add_argument('--out', required=True)
    a = ap.parse_args(argv)
    repo = os.path.abspath(a.repo)
    head = git(repo, 'rev-parse', 'HEAD').decode().strip()
    status = git(repo, 'status', '--porcelain').decode().splitlines()
    status = [l for l in status if 'validation-out' not in l]
    manifest = {
        'schema': 'acp-input-manifest/1',
        'phase': a.phase,
        'collected_utc': datetime.datetime.now(datetime.timezone.utc).isoformat(),
        'note': a.note,
        'git': {'head': head, 'clean': not status},
        'sources': [],
        'binaries': [],
    }
    if status:
        diff = git(repo, 'diff', 'HEAD', '--binary')
        manifest['git']['diff_sha256'] = hashlib.sha256(diff).hexdigest()
        manifest['git']['changed_paths'] = sorted(l[3:] for l in status)
        # Untracked files are not in the diff: hash them one by one.
        untracked = git(repo, 'ls-files', '--others', '--exclude-standard', '-z').decode('utf-8')
        manifest['git']['untracked'] = [
            {'path': u, 'sha256': sha256_file(os.path.join(repo, u))}
            for u in sorted(x for x in untracked.split('\0') if x and 'validation-out' not in x)
            if os.path.isfile(os.path.join(repo, u))]
    files = git(repo, 'ls-files', '-z').decode('utf-8').split('\0')
    for rel in sorted(f for f in files if f):
        if not (rel.startswith(TRACKED_PREFIXES) or
                ('/' not in rel and rel.lower().endswith(ROOT_SUFFIXES))):
            continue
        p = os.path.join(repo, rel)
        if os.path.isfile(p):
            manifest['sources'].append({'path': rel, 'sha256': sha256_file(p),
                                        'size': os.path.getsize(p)})
    if a.bin:
        for root, _dirs, names in os.walk(a.bin):
            for n in sorted(names):
                if n.lower().endswith(BIN_SUFFIXES):
                    p = os.path.join(root, n)
                    st = os.stat(p)
                    manifest['binaries'].append({
                        'path': os.path.relpath(p, a.bin).replace(os.sep, '/'),
                        'sha256': sha256_file(p), 'size': st.st_size,
                        'mtime_utc': datetime.datetime.fromtimestamp(
                            st.st_mtime, datetime.timezone.utc).isoformat()})
    with open(a.out, 'w', encoding='utf-8') as f:
        json.dump(manifest, f, indent=1)
    print('%s manifest: %d sources, %d binaries, head %s%s -> %s' % (
        a.phase, len(manifest['sources']), len(manifest['binaries']), head[:12],
        '' if manifest['git']['clean'] else ' (DIRTY, diff hashed)', a.out))
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
