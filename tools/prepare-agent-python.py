"""Restore pinned CPython dependencies, verifying every file before writing.

Default: download the pinned Swai commit archive. --from-checkout uses an existing
checkout with the same file hashes. --verify is offline and makes no changes.
"""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / 'runtime' / 'python-deps.json'


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--from-checkout', type=Path)
    parser.add_argument('--verify', action='store_true')
    args = parser.parse_args()
    manifest = json.loads(MANIFEST.read_text(encoding='utf-8'))
    with tempfile.TemporaryDirectory(prefix='hdcctl-python-deps-') as temp:
        archive = None
        if not args.verify and not args.from_checkout:
            target = Path(temp) / 'source.zip'
            urllib.request.urlretrieve(manifest['archive_url'], target)
            archive = zipfile.ZipFile(target)
        try:
            for entry in manifest['files']:
                destination = (ROOT / entry['destination']).resolve()
                if not destination.is_relative_to(ROOT) or '..' in PurePosixPath(entry['source']).parts:
                    raise ValueError('Dependency manifest contains an escaping path')
                if args.verify:
                    data = destination.read_bytes()
                elif args.from_checkout:
                    data = (args.from_checkout / entry['source']).read_bytes()
                else:
                    member = manifest['archive_prefix'] + entry['source']
                    if archive.getinfo(member).file_size != entry['bytes']:
                        raise ValueError('Archive file size differs: ' + member)
                    data = archive.read(member)
                if len(data) != entry['bytes'] or digest(data) != entry['sha256']:
                    raise ValueError('Dependency checksum differs: ' + entry['destination'])
                if not args.verify:
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    staging = destination.with_name(destination.name + '.prepare-tmp')
                    staging.write_bytes(data)
                    staging.replace(destination)
        finally:
            if archive:
                archive.close()
    print(f"Verified {len(manifest['files'])} pinned Python dependency files" + ('' if args.verify else ' and installed them'))


if __name__ == '__main__':
    main()
