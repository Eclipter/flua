#!/usr/bin/env python3
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import zipfile

source = Path(__file__).resolve().parents[2]
version_paths = ('Resources/Info.plist', 'Sources/WallpaperExtension/Info.plist')
failures = ('build', 'codesign', 'ditto', 'keys', 'wrong-key', 'appcast', 'verify',
            'publish', 'destination', 'mismatch', 'invalid')

for failure in ('success', *failures):
    with tempfile.TemporaryDirectory(prefix='flua-release-tests-') as temporary:
        root = Path(temporary)
        (root / 'scripts').mkdir()
        (root / 'Makefile').write_text('.PHONY: release build\nrelease:\n\t@./scripts/release.sh\nbuild:\n\t@./scripts/build.sh\n')
        for relative in (*version_paths, 'scripts/release.sh', 'scripts/build.sh',
                         'scripts/publish-build-output.py', 'Sources/WallpaperExtension/build-and-test.sh'):
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source / relative, path)
        if failure in ('mismatch', 'invalid'):
            path = root / version_paths[1]
            metadata = plistlib.loads(path.read_bytes())
            metadata['CFBundleShortVersionString'] = '0.2.0' if failure == 'mismatch' else 'preview'
            path.write_bytes(plistlib.dumps(metadata))
            if failure == 'invalid':
                path = root / version_paths[0]
                metadata = plistlib.loads(path.read_bytes())
                metadata['CFBundleShortVersionString'] = 'preview'
                path.write_bytes(plistlib.dumps(metadata))
        originals = {relative: (root / relative).read_bytes() for relative in version_paths}
        original_info = plistlib.loads(originals[version_paths[0]])
        (root / 'Resources/AppIcon.icns').touch()
        (root / 'Sources/WallpaperExtension/PrototypeThumbnail.png').touch()
        (root / 'Sources/WallpaperExtension/verify-entrypoint.sh').write_text('test -f "$1"\n')
        scene_assets = root / 'Sources/Flua/SceneAssets'
        scene_assets.mkdir(parents=True)
        (scene_assets / 'current.png').touch()
        (root / 'Resources/Updates.plist').write_bytes(plistlib.dumps({
            'SUPublicEDKey': 'test-public-key',
            'SUFeedURL': 'https://github.com/Eclipter/flua/releases/latest/download/appcast.xml',
            'SURequireSignedFeed': True,
            'SUVerifyUpdateBeforeExtraction': True,
        }))
        fake_bin = root / 'bin'
        fake_bin.mkdir()
        (fake_bin / 'swift').write_text('''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

assert all(key not in os.environ for key in (
    'FLUA_CATALOG_PATH', 'FLUA_WALLPAPER_IDENTIFIER'))
scratch = Path(sys.argv[sys.argv.index('--scratch-path') + 1])
if os.environ.get('FLUA_SWIFT_SCRATCH_PATH'):
    app = os.environ['FLUA_APP_PATH']
    assert Path(app).name == 'Flua.app'
    assert Path(app).parent == scratch.parent
    assert scratch.parent.parent == Path.cwd() / 'build'
    if '--show-bin-path' not in sys.argv:
        assert not scratch.exists(), 'release must use a fresh SwiftPM scratch directory'
else:
    assert scratch == Path('.build/updates')
Path('build-called').touch()
if os.environ['FLUA_RELEASE_TEST_FAIL'] == 'build':
    raise SystemExit(1)
products = scratch / 'products'
bundle = products / 'Flua_Flua.bundle'
bundle.mkdir(parents=True, exist_ok=True)
(products / 'Flua').touch()
(bundle / 'current-resource.txt').touch()
if '--show-bin-path' in sys.argv:
    print(products.resolve())
''')
        (fake_bin / 'xcrun').write_text('''#!/usr/bin/env python3
from pathlib import Path
import sys

output = Path(sys.argv[sys.argv.index('-o') + 1])
output.touch()
if output.name == 'generate-fixtures':
    output.write_text('#!/bin/sh\\ntouch "$1/FluaMotion.mov" "$1/FluaStill.png"\\n')
    output.chmod(0o755)
''')
        (fake_bin / 'codesign').write_text('''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

failure = os.environ['FLUA_RELEASE_TEST_FAIL']
target = Path(sys.argv[-1])
if '--verify' in sys.argv:
    if failure == 'codesign' and target.name == 'Flua.app' and not target.parent.name.startswith('.flua-app.'):
        raise SystemExit(1)
    if ((failure == 'app-build' and target.name == 'Flua.app')
            or (failure == 'extension-build' and target.suffix == '.appex')):
        (target / 'Contents/Resources/failed-build.txt').touch()
        raise SystemExit(1)
''')
        (fake_bin / 'ditto').write_text('''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

if os.environ['FLUA_RELEASE_TEST_FAIL'] == 'ditto' and '-c' in sys.argv:
    Path(sys.argv[-1]).write_bytes(b'incomplete archive')
    raise SystemExit(1)
os.execv('/usr/bin/ditto', sys.argv)
''')
        for executable in fake_bin.iterdir():
            executable.chmod(0o755)
        sparkle = root / 'sparkle'
        sparkle_bin = sparkle / 'bin'
        sparkle_bin.mkdir(parents=True)
        (sparkle / 'Sparkle.framework').mkdir()
        (sparkle / 'LICENSE').touch()
        (root / 'scripts/sparkle.sh').write_text(f'#!/bin/sh\nprintf "%s\\n" "{sparkle}"\n')
        (root / 'scripts/sparkle.sh').chmod(0o755)
        (sparkle_bin / 'generate_keys').write_text('''#!/usr/bin/env python3
import os
if os.environ['FLUA_RELEASE_TEST_FAIL'] == 'keys':
    raise SystemExit(1)
print('wrong-public-key' if os.environ['FLUA_RELEASE_TEST_FAIL'] == 'wrong-key' else 'test-public-key')
''')
        (sparkle_bin / 'generate_keys').chmod(0o755)
        (sparkle_bin / 'generate_appcast').write_text('''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

args = sys.argv[1:]
assert args[args.index('--account') + 1] == 'local.flua.desktop'
assert args[args.index('--maximum-deltas') + 1] == '0'
prefix = args[args.index('--download-url-prefix') + 1]
assert prefix.startswith('https://github.com/Eclipter/flua/releases/download/v')
output = Path(args[args.index('-o') + 1])
if os.environ['FLUA_RELEASE_TEST_FAIL'] == 'appcast':
    output.write_text('<rss>partial')
    raise SystemExit(1)
length = output.with_name('Flua.zip').stat().st_size
output.write_text('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
                  f'<channel><item><enclosure url="{prefix}Flua.zip" length="{length}" '
                  'sparkle:edSignature="signed" /></item></channel></rss>')
''')
        (sparkle_bin / 'generate_appcast').chmod(0o755)
        (sparkle_bin / 'sign_update').write_text('''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

assert sys.argv[1:4] == ['--account', 'local.flua.desktop', '--verify']
assert Path(sys.argv[4]).is_file()
if Path(sys.argv[4]).name == 'Flua.zip':
    assert sys.argv[5:] == ['signed']
    if os.environ['FLUA_RELEASE_TEST_FAIL'] == 'verify':
        raise SystemExit(1)
''')
        (sparkle_bin / 'sign_update').chmod(0o755)
        (fake_bin / 'mv').write_text('''#!/usr/bin/env python3
import os
import sys

if (os.environ['FLUA_RELEASE_TEST_FAIL'] == 'publish' and sys.argv[-1] == 'dist/appcast.xml'
        and '/previous/' not in sys.argv[-2]):
    raise SystemExit(1)
os.execv('/bin/mv', sys.argv)
''')
        (fake_bin / 'mv').chmod(0o755)
        archive = root / 'dist/Flua.zip'
        feed = root / 'dist/appcast.xml'
        archive.parent.mkdir()
        archive.write_bytes(b'previous archive')
        feed.write_bytes(b'previous feed')
        originals_assets = (archive.read_bytes(), feed.read_bytes())
        environment = dict(os.environ, PATH=f'{fake_bin}:{os.environ["PATH"]}',
                           FLUA_APP_PATH='/invalid/test-app', FLUA_CATALOG_PATH='/invalid/test-catalog',
                           FLUA_WALLPAPER_IDENTIFIER='invalid.test.provider',
                           FLUA_SWIFT_SCRATCH_PATH='/invalid/test-swift', FLUA_RELEASE_TEST_FAIL=failure)
        built_app = root / 'build/Flua.app'
        (built_app / 'Contents').mkdir(parents=True)
        built_info = built_app / 'Contents/Info.plist'
        original_built_info = (plistlib.dumps(dict(original_info, CFBundleIdentifier='example.other'))
                               if failure == 'destination' else originals[version_paths[0]])
        built_info.write_bytes(original_built_info)
        previous_app = built_app / 'previous-app.txt'
        previous_app.touch()
        if failure == 'success':
            build_environment = {key: value for key, value in environment.items() if key not in (
                'FLUA_APP_PATH', 'FLUA_CATALOG_PATH', 'FLUA_WALLPAPER_IDENTIFIER', 'FLUA_SWIFT_SCRATCH_PATH')}
            subprocess.run(['make', 'build'], cwd=root, env=build_environment, check=True)
            assert not previous_app.exists(), 'build retained files from the old app bundle'
            assert all((root / relative).read_bytes() == data for relative, data in originals.items())
            assert (archive.read_bytes(), feed.read_bytes()) == originals_assets

            previous_app.touch()
            cached_bundle = root / '.build/updates/products/Flua_Flua.bundle'
            (cached_bundle / 'obsolete-swiftpm.txt').touch()
            extension_name = 'FluaWallpaperExtension.appex'
            old_extension = root / 'build/wallpaper' / extension_name / 'Contents/Resources'
            old_extension.mkdir(parents=True)
            (old_extension / 'obsolete-shared-extension.txt').touch()
            extension_output = root / 'standalone'
            extension_resources = extension_output / extension_name / 'Contents/Resources'
            extension_resources.mkdir(parents=True)
            (extension_resources.parent / 'Info.plist').write_bytes(originals[version_paths[1]])
            obsolete_extension = extension_resources / 'obsolete-extension.txt'
            obsolete_extension.touch()
            extension_command = ['sh', 'Sources/WallpaperExtension/build-and-test.sh',
                                 str(extension_output), '--build-only']
            failed_extension = subprocess.run(extension_command, cwd=root, capture_output=True, text=True,
                                              env=dict(build_environment, FLUA_RELEASE_TEST_FAIL='extension-build'))
            assert failed_extension.returncode != 0, failed_extension.stdout + failed_extension.stderr
            assert obsolete_extension.exists()
            assert not (extension_resources / 'failed-build.txt').exists()
            assert not list(extension_output.glob('.flua-wallpaper.*'))
            subprocess.run(extension_command, cwd=root, env=build_environment, check=True)
            assert not obsolete_extension.exists(), 'build retained files from the old extension bundle'
            assert (extension_resources / 'SceneAssets/current.png').exists()

            failed_build = subprocess.run(['make', 'build'], cwd=root, capture_output=True, text=True,
                                          env=dict(build_environment, FLUA_RELEASE_TEST_FAIL='app-build'))
            assert failed_build.returncode != 0, failed_build.stdout + failed_build.stderr
            assert previous_app.exists()
            assert not (built_app / 'Contents/Resources/failed-build.txt').exists()
            assert not list(built_app.parent.glob('.flua-app.*'))

            unrelated_bundle = root / 'Other.app'
            (unrelated_bundle / 'Contents').mkdir(parents=True)
            unrelated_info = dict(original_info, CFBundleIdentifier='example.other')
            unrelated_plist = unrelated_bundle / 'Contents/Info.plist'
            unrelated_plist.write_bytes(plistlib.dumps(unrelated_info))
            symlink = root / 'Alias.app'
            symlink.symlink_to(built_app)
            unrelated_file = root / 'RegularFile.app'
            unrelated_file.touch()
            for target in (unrelated_bundle, symlink, unrelated_file):
                blocked_build = subprocess.run(['make', 'build'], cwd=root, capture_output=True, text=True,
                                               env=dict(build_environment, FLUA_APP_PATH=str(target)))
                assert blocked_build.returncode != 0, blocked_build.stdout + blocked_build.stderr
                assert 'not a matching Flua bundle' in blocked_build.stderr
            assert plistlib.loads(unrelated_plist.read_bytes()) == unrelated_info
            assert symlink.is_symlink() and previous_app.exists()
            assert unrelated_file.is_file()
            assert not list(root.glob('.flua-app.*'))
        result = subprocess.run(['make', 'release'], cwd=root, env=environment,
                                capture_output=True, text=True)
        assert (result.returncode == 0) == (failure == 'success'), result.stdout + result.stderr
        assert not list(archive.parent.glob('.release.*'))
        assert not list(built_app.parent.glob('.flua-release-build.*'))
        if failure != 'success':
            assert (archive.read_bytes(), feed.read_bytes()) == originals_assets
            assert all((root / relative).read_bytes() == data for relative, data in originals.items())
            assert (root / 'build-called').exists() == (failure not in ('mismatch', 'invalid'))
            assert previous_app.exists()
            if failure == 'destination':
                assert 'not a matching Flua bundle' in result.stderr
                assert built_info.read_bytes() == original_built_info
        else:
            major, minor, patch = original_info['CFBundleShortVersionString'].split('.')
            expected = (f'{major}.{minor}.{int(patch) + 1}', str(int(original_info['CFBundleVersion']) + 1))
            for relative in version_paths:
                info = plistlib.loads((root / relative).read_bytes())
                assert (info['CFBundleShortVersionString'], info['CFBundleVersion']) == expected
            with zipfile.ZipFile(archive) as packaged:
                entries = packaged.namelist()
                assert all(Path(path).name not in ('previous-app.txt', 'obsolete-swiftpm.txt',
                                                   'obsolete-shared-extension.txt', 'failed-build.txt')
                           for path in entries)
                assert 'Flua.app/Contents/Resources/Flua_Flua.bundle/current-resource.txt' in entries
                assert ('Flua.app/Contents/Extensions/FluaWallpaperExtension.appex/'
                        'Contents/Resources/SceneAssets/current.png') in entries
                app_info = plistlib.loads(packaged.read('Flua.app/Contents/Info.plist'))
                assert (app_info['CFBundleShortVersionString'], app_info['CFBundleVersion']) == expected, app_info
            assert not previous_app.exists()
            assert plistlib.loads((built_app / 'Contents/Info.plist').read_bytes()) == app_info
            assert b'sparkle:edSignature="signed"' in feed.read_bytes()
            assert feed.read_bytes() != originals_assets[1]
        print(f'PASS: release {failure}')
