#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
app_output="${FLUA_APP_PATH:-$PWD/build/Flua.app}"
app_output="${app_output:a}"
if [[ "$app_output" != *.app ]]; then
    print -u2 "App build destination must end in .app: $app_output"
    exit 1
fi
swift_args=(-c release --triple arm64-apple-macosx27.0)
sparkle=$(./scripts/sparkle.sh)
swift_args+=(--scratch-path "${FLUA_SWIFT_SCRATCH_PATH:-.build/updates}" -Xswiftc -F -Xswiftc "$sparkle" \
    -Xlinker -F -Xlinker "$sparkle" \
    -Xlinker -rpath -Xlinker '@loader_path/../Frameworks')
swift build "${swift_args[@]}"
bin_dir=$(swift build "${swift_args[@]}" --show-bin-path)
mkdir -p "${app_output:h}"
stage=$(mktemp -d "${app_output:h}/.flua-app.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
app="$stage/${app_output:t}"
extension_build="$stage/wallpaper"
extension="$app/Contents/Extensions/FluaWallpaperExtension.appex"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Extensions" "$app/Contents/Helpers"
cp "$bin_dir/Flua" "$app/Contents/MacOS/Flua"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
cp -R "$bin_dir/Flua_Flua.bundle" "$app/Contents/Resources/"
framework="$app/Contents/Frameworks/Sparkle.framework"
mkdir -p "$app/Contents/Frameworks"
ditto "$sparkle/Sparkle.framework" "$framework"
cp "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
/usr/libexec/PlistBuddy -c 'Merge Resources/Updates.plist' "$app/Contents/Info.plist"
sh Sources/WallpaperExtension/build-and-test.sh "$extension_build" --build-only
xcrun clang -target arm64-apple-macosx27.0 -Wall -Wextra -Werror \
    Sources/WallpaperExtension/AgentGuard.c -o "$app/Contents/Helpers/FluaWallpaperGuard"
codesign --force --sign - "$app/Contents/Helpers/FluaWallpaperGuard"
ditto "$extension_build/FluaWallpaperExtension.appex" "$extension"
python3 - "$extension/Contents/Info.plist" "$extension_build/entitlements.plist" <<'PY'
import os
import plistlib
import sys
from pathlib import Path

info_path, entitlements_path = map(Path, sys.argv[1:])
with info_path.open('rb') as source:
    info = plistlib.load(source)
info.update(CFBundleIdentifier=os.environ.get('FLUA_WALLPAPER_IDENTIFIER', 'local.flua.desktop.wallpaper'),
            CFBundleName='Flua Wallpaper', CFBundleDisplayName='Flua',
            FLUALibraryOnly=True)
entitlements = {'com.apple.security.app-sandbox': True}
catalog = os.environ.get('FLUA_CATALOG_PATH')
if catalog:
    catalog = str(Path(catalog).resolve())
    info['FLUACatalogPath'] = catalog
    entitlements['com.apple.security.temporary-exception.files.absolute-path.read-only'] = [catalog]
else:
    # Apple's home-relative sandbox exceptions also require an initial slash.
    entitlements['com.apple.security.temporary-exception.files.home-relative-path.read-only'] = [
        '/Library/Application Support/Flua/catalog.json']
for key, paths in entitlements.items():
    if key.startswith('com.apple.security.temporary-exception.files.'):
        assert all(path.startswith('/') and not path.endswith('/') for path in paths)
with info_path.open('wb') as target:
    plistlib.dump(info, target)
with entitlements_path.open('wb') as target:
    plistlib.dump(entitlements, target)
PY
codesign --force --sign - --entitlements "$extension_build/entitlements.plist" "$extension"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
python3 scripts/publish-build-output.py "$app" "$app_output"
print "Built: $app_output"
