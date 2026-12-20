"""Exercise the release gate without credentials, network access or real assets."""

from copy import deepcopy
import json
import os
from pathlib import Path
import runpy
from unittest.mock import patch

root = Path(__file__).resolve().parents[2]
publish = runpy.run_path(root / 'scripts/publish-release.py')['publish']
sha = 'a' * 40
message = 'chore: release Flua 1.2.3\n\n' + 'b' * 64 + '  dist/Flua.zip\n' + 'c' * 64 + '  dist/appcast.xml'
draft = {
    'databaseId': 123, 'tagName': 'v1.2.3', 'isDraft': True, 'isPrerelease': False,
    'assets': [
        {'name': name, 'digest': 'sha256:' + digit * 64, 'size': 42, 'state': 'uploaded'}
        for name, digit in [('appcast.xml', 'c'), ('Flua.zip', 'b')]
    ]
}


def check(release=draft, tag=sha, latest='v1.2.2', commit=message, event='push', branch='main', expected='blocked'):
    env = dict(GITHUB_EVENT_NAME=event, GITHUB_REF=f'refs/heads/{branch}', GITHUB_SHA=sha)
    with patch.dict(os.environ, env), patch('plistlib.loads', return_value={'CFBundleShortVersionString': '1.2.3'}), \
         patch('subprocess.check_output', side_effect=[tag, json.dumps(release), commit, latest]), \
         patch('subprocess.run') as run:
        try:
            publish()
        except SystemExit:
            assert expected == 'blocked'
        else:
            assert expected != 'blocked'
        if expected == 'publish':
            run.assert_called_once_with(['gh', 'api', '--method', 'PATCH', 'repos/{owner}/{repo}/releases/123',
                                         '-F', 'draft=false', '-f', 'make_latest=true', '--jq', '.html_url'], check=True)
        else:
            run.assert_not_called()


check(expected='publish')
check(event='pull_request')
check(branch='topic')
check(tag='wrong')
check(latest='v1.2.10')
check(commit='chore: release Flua 1.2.3')
check(release=dict(draft, isDraft=False), expected='unchanged')
check(release=dict(draft, isPrerelease=True))
check(release=dict(draft, tagName='v1.2.4'))
check(release=dict(draft, assets=draft['assets'][:1]))
for field, value in [('state', 'new'), ('size', 0), ('digest', None), ('digest', 'sha256:' + 'd' * 64)]:
    modified = deepcopy(draft)
    modified['assets'][0][field] = value
    check(release=modified)
print('PASS: only a complete matching release draft can be published')
