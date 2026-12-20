"""Publish the verified release draft after both CI jobs pass."""

import json
import os
from pathlib import Path
import plistlib
import re
import subprocess


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def version_number(version):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise SystemExit('Invalid release version.')
    return tuple(map(int, version.split('.')))


def publish():
    if os.environ.get('GITHUB_EVENT_NAME') != 'push' or os.environ.get('GITHUB_REF') != 'refs/heads/main':
        raise SystemExit('Only a push to main can publish a release.')
    sha = os.environ['GITHUB_SHA']
    version = plistlib.loads(Path('Resources/Info.plist').read_bytes())['CFBundleShortVersionString']
    candidate = version_number(version)
    tag = f'v{version}'
    repo = 'repos/{owner}/{repo}'
    if output('gh', 'api', f'{repo}/commits/refs/tags/{tag}', '--jq', '.sha') != sha:
        raise SystemExit(f'{tag} does not point to the tested commit.')
    release = json.loads(output('gh', 'release', 'view', tag, '--json',
                                'databaseId,tagName,isDraft,isPrerelease,assets'))
    if release['tagName'] != tag or release['isPrerelease']:
        raise SystemExit('Unexpected release or prerelease.')
    if not release['isDraft']:
        print(f'{tag} is already published.')
        return

    assets = {asset['name']: asset for asset in release['assets']}
    if len(release['assets']) != 2 or set(assets) != {'Flua.zip', 'appcast.xml'}:
        raise SystemExit('Expected exactly Flua.zip and appcast.xml.')
    checksums = []
    for name in ('Flua.zip', 'appcast.xml'):
        asset = assets[name]
        digest = asset['digest'] or ''
        if asset['state'] != 'uploaded' or not asset['size'] or not re.fullmatch('sha256:[0-9a-f]{64}', digest):
            raise SystemExit(f'Incomplete upload for {name}.')
        checksums.append(f'{digest[7:]}  dist/{name}')
    if output('git', 'log', '-1', '--format=%B', sha) != f'chore: release Flua {version}\n\n' + '\n'.join(checksums):
        raise SystemExit('Release version or asset checksums differ from the tested commit.')

    latest = output('gh', 'release', 'view', '--json', 'tagName', '--jq', '.tagName')
    if candidate <= version_number(latest.removeprefix('v')):
        raise SystemExit(f'Refusing to replace {latest} with {tag}.')
    subprocess.run(['gh', 'api', '--method', 'PATCH', f"{repo}/releases/{release['databaseId']}",
                    '-F', 'draft=false', '-f', 'make_latest=true', '--jq', '.html_url'], check=True)


if __name__ == '__main__':
    publish()
