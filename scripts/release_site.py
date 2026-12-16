"""Prepare installer metadata for the protected site workflow. No Pages writes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

SCRIPTS = Path(__file__).resolve().parent
PLATFORM = 'https://github.com/vanRoojen-LLC/mac-relay-platform.git'
WEB = 'https://mac-relay.com'
RELEASES = 'https://github.com/tvanroo/imsg-relay/releases/download'
FEED = 'site/public/appcast.xml'
DATA = 'site/src/data/site.ts'
CASK = 'release/Casks/mac-relay.rb'
BASELINE = 'site/guides/original-guides.json'
SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'
VERSION = r'(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)'


def require(ok, message):
    if not ok:
        raise ValueError(message)


def download(version):
    return f'{RELEASES}/mac-relay-v{version}/Mac-Relay-{version}-arm64.dmg'


def git(root, *args):
    return subprocess.check_output(
        ['git', '-C', str(root), *args], text=True, stderr=subprocess.DEVNULL
    ).strip()


def clean_platform(root):
    require(Path(git(root, 'rev-parse', '--show-toplevel')).resolve() == root, 'Expected platform root')
    require(git(root, 'remote', 'get-url', 'origin') == PLATFORM, 'Unexpected platform repository')
    require(not git(root, 'status', '--porcelain', '--untracked-files=all'), 'Platform must be clean')
    commit = git(root, 'rev-parse', 'HEAD')
    upstream = git(root, 'ls-remote', '--exit-code', PLATFORM, 'refs/heads/main')
    require(upstream.split()[0] == commit, 'Start from current platform main')
    for name in [FEED, DATA, CASK, BASELINE, 'site/scripts/guide-release.mjs',
                 'site/scripts/guide-validation.mjs', 'site/docs/guide-release.md']:
        path = root / name
        require(path.is_file() and path.resolve() == path, f'Missing or indirect file {name}')
        require(git(root, 'ls-files', '--error-unmatch', name) == name, f'Not tracked: {name}')
    protected_slugs(root)
    return commit


def protected_slugs(root):
    guides = json.loads((root / BASELINE).read_text())['guides']
    slugs = {row['slug'] for row in guides}
    require(len(slugs) == len(guides) >= 18 and all(
        re.fullmatch(r'[a-z0-9-]+', row['slug']) and row['path'] == '/guides/' + row['slug'] + '/'
        for row in guides), 'Missing or invalid protected guide mappings')
    return slugs


def inspect_feed(data):
    require(b'<!-- sparkle-signatures:' in data, 'Expected a signed feed')
    channel = ET.fromstring(data).find('channel')
    require(channel is not None and channel.findtext('link') == WEB + '/appcast.xml',
            'Expected production feed')
    items = channel.findall('item')
    require(len(items) == 1, 'Review multi-item feed manually')
    item = items[0]
    version = item.findtext(SPARKLE + 'shortVersionString', '')
    build = item.findtext(SPARKLE + 'version', '')
    require(re.fullmatch(VERSION, version) and re.fullmatch('[1-9][0-9]*', build), 'Invalid feed version')
    enclosure = item.find('enclosure')
    require(enclosure is not None and enclosure.get('url') == download(version)
            and enclosure.get(SPARKLE + 'edSignature'), 'Invalid enclosure or signature')
    return version, int(build), int(enclosure.get('length', '0'))


def replace_one(text, pattern, value):
    result, n = re.subn(pattern, lambda m: m[1] + value + m[2], text)
    require(n == 1, 'Unexpected metadata layout or conflicting versions')
    return result


def updated_metadata(original, version, build, digest):
    prior, number, _ = inspect_feed(original[FEED])
    require(build > number and tuple(map(int, version.split('.'))) > tuple(map(int, prior.split('.'))),
            'Refusing stale or duplicate release')
    old = re.escape(prior)
    data = original[DATA].decode()
    cask = original[CASK].decode()
    status = r"(export const DMG_SHA256_STATUS = \{\s*version:\s*')" + old + r"(',\s*digest:\s*')"
    match = re.search(status + r"([a-f0-9]{64})'", data)
    require(match, 'Cannot verify prior site digest')
    previous_sha = match[3]
    data = replace_one(data, r"(export const DOWNLOAD_DMG_URL\s*=\s*')" +
                       re.escape(download(prior)) + r"(';)", download(version))
    data = replace_one(data, r"(export const RELEASE_TAG = 'mac-relay-v)" + old + r"(';)", version)
    data = replace_one(data, status, version)
    data = replace_one(data, r"(export const DMG_SHA256_STATUS = \{\s*version:\s*'" +
                       re.escape(version) + r"',\s*digest:\s*')" + previous_sha + r"(')", digest)
    cask = replace_one(cask, r'(?m)^(  version ")' + old + r'(")$', version)
    cask = replace_one(cask, r'(?m)^(  sha256 ")' + previous_sha + r'(")$', digest)
    return {DATA: data.encode(), CASK: cask.encode()}


def fetch(url):
    return subprocess.check_output(['curl', '--proto', '=https', '--proto-redir', '=https',
                                    '--retry', '2', '--max-time', '60', '-fsSL', url])


def verify_live(root, version, build, size, digest):
    feed = (root / FEED).read_bytes()
    require(inspect_feed(feed) == (version, build, size) and fetch(WEB + '/appcast.xml') == feed,
            'Live feed does not match the release')
    page = fetch(WEB + '/download/').decode()
    require(digest in page and download(version) in page, 'Wrong installer on download page')
    slugs = protected_slugs(root)
    for slug in sorted(slugs):
        name = f'/guides/{slug}/index.md'
        expected = (root / 'site/dist' / name.lstrip('/')).read_bytes()
        require(expected.strip() and fetch(WEB + name) == expected, f'Guide export mismatch: {slug}')
    print(f'Feed, download page and {len(slugs)} protected Markdown exports match.')


def prepare(root, dmg, version, build, digest):
    before = clean_platform(root)
    original = {key: (root / key).read_bytes() for key in (DATA, CASK, FEED)}
    updates = updated_metadata(original, version, build, digest)
    subprocess.run([SCRIPTS / 'publish-release.sh', '--mode', 'verify-only', '--repo',
                    'tvanroo/imsg-relay', '--version', version, '--build-number', str(build),
                    '--notary-profile', 'imsg-notary', '--dmg', dmg], check=True)
    with tempfile.TemporaryDirectory() as tmp:
        output = Path(tmp) / 'appcast.xml'
        # The signing script handles scoped BSM injection and signature verification.
        subprocess.run([SCRIPTS / 'generate-appcast.sh', '--env', 'prod', '--dmg', dmg,
                        '--version', version, '--build-number', str(build), '--out', output],
                       check=True)
        updates[FEED] = output.read_bytes()
    require(inspect_feed(updates[FEED]) == (version, build, dmg.stat().st_size),
            'Generated feed does not match requested release')
    require(hashlib.sha256(dmg.read_bytes()).hexdigest() == digest, 'Installer changed during signing')
    require(clean_platform(root) == before, 'Platform changed during preparation')
    written = []
    try:
        for name, data in updates.items():
            path = root / name
            require(path.read_bytes() == original[name], 'Metadata changed during preparation')
            staged = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
            staged_path = Path(staged.name)
            try:
                with staged:
                    staged.write(data)
                staged_path.chmod(path.stat().st_mode & 0o777)
                staged_path.replace(path)
            finally:
                staged_path.unlink(missing_ok=True)
            written.append(name)
    except BaseException:
        for name in written:
            path = root / name
            if path.read_bytes() == updates[name]:
                path.write_bytes(original[name])
        raise
    print('Prepared three metadata files. No commit, push or deployment.')
    print('Review the diff and follow site/docs/guide-release.md for the exact approved build.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('version')
    parser.add_argument('build', type=int)
    parser.add_argument('dmg', nargs='?', type=Path)
    parser.add_argument('--verify-live', action='store_true', help='Read-only post-release checks')
    args = parser.parse_args()
    require(re.fullmatch(VERSION, args.version) and args.build > 1, 'Invalid release identity')
    require(os.environ.get('PLATFORM_DIR'), 'Set PLATFORM_DIR to a clean, reviewed platform checkout')
    root = Path(os.environ['PLATFORM_DIR']).resolve(strict=True)
    dmg = (args.dmg or SCRIPTS.parent / 'dist' / Path(download(args.version)).name).resolve(strict=True)
    require(dmg.name == Path(download(args.version)).name, 'Unexpected installer filename')
    digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
    require(hashlib.sha256(fetch(download(args.version))).hexdigest() == digest,
            'Published installer differs from local artifact')
    if args.verify_live:
        clean_platform(root)
        verify_live(root, args.version, args.build, dmg.stat().st_size, digest)
    else:
        prepare(root, dmg, args.version, args.build, digest)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, ET.ParseError, subprocess.CalledProcessError) as error:
        sys.exit(f'Release site check failed: {error}')
