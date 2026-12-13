"""Build a ZIP and checksum directly from a committed Gui AI Executor tree."""

import argparse
import hashlib
from pathlib import Path, PurePosixPath
import re
import subprocess
import zipfile


ROOT = Path(__file__).resolve().parents[1]


def git(*arguments: str) -> bytes:
    return subprocess.check_output(['git', '-C', str(ROOT), *arguments])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    commit = git('rev-parse', 'HEAD').decode('ascii').strip()
    version = git('cat-file', 'blob', f'{commit}:VERSION').decode('ascii').strip()
    if not re.fullmatch(r'\d+\.\d+\.\d+(?:-[A-Za-z0-9.-]+)?', version):
        parser.error('VERSION is not a supported release version')

    entries = []
    for item in git('ls-tree', '-rz', '--full-tree', commit).split(b'\0'):
        if not item:
            continue
        metadata, raw_name = item.split(b'\t', 1)
        mode, kind, oid = metadata.decode('ascii').split()
        name = raw_name.decode('utf-8')
        path = PurePosixPath(name)
        if mode not in {'100644', '100755'} or kind != 'blob' or path.is_absolute() or '..' in path.parts:
            parser.error(f'Unexpected tracked entry: {name}')
        if set(path.parts) & {'.git', '.gui-executor', 'runtime', 'ThirdParty', 'release-build'}:
            parser.error(f'Local or vendor state is tracked: {name}')
        entries.append((name, oid))

    if 'LICENSE' not in {name for name, _ in entries}:
        parser.error('The committed tree has no LICENSE')
    args.output.mkdir(parents=True, exist_ok=True)
    archive = args.output / f'Gui-AI-Executor-OSS-{version}.zip'
    with zipfile.ZipFile(archive, 'w') as bundle:
        for name, oid in entries:
            entry = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            entry.external_attr = 0o100644 << 16
            bundle.writestr(entry, git('cat-file', 'blob', oid), zipfile.ZIP_DEFLATED, compresslevel=9)

    with zipfile.ZipFile(archive) as bundle:
        if bundle.testzip() is not None:
            raise RuntimeError('Archive integrity check failed')
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (args.output / 'SHA256SUMS.txt').write_bytes(f'{digest}  {archive.name}\n'.encode('ascii'))
    print(f'{archive.name} ({len(entries)} files) {digest} from {commit}')


if __name__ == '__main__':
    main()
