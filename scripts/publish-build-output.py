import ctypes
import errno
import os
from pathlib import Path
import plistlib
import sys
from xml.parsers.expat import ExpatError


# macOS can replace nonempty bundle directories with a single rename.
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004
rename = ctypes.CDLL(None, use_errno=True).renamex_np
rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
rename.restype = ctypes.c_int

def bundle_identity(bundle):
    metadata_path = bundle / 'Contents/Info.plist'
    if (bundle.is_symlink() or metadata_path.parent.is_symlink()
            or metadata_path.is_symlink() or not metadata_path.is_file()):
        return None
    try:
        metadata = plistlib.loads(metadata_path.read_bytes())
    except (OSError, plistlib.InvalidFileException, ExpatError, ValueError):
        return None
    if not isinstance(metadata, dict):
        return None
    identity = tuple(metadata.get(key) for key in
                     ('CFBundleIdentifier', 'CFBundleExecutable', 'CFBundlePackageType'))
    if all(isinstance(value, str) and value for value in identity):
        return identity
    return None


source, target = map(Path, sys.argv[1:])
paths = os.fsencode(source), os.fsencode(target)
if rename(*paths, RENAME_EXCL) == 0:
    sys.exit(0)
if ctypes.get_errno() == errno.EEXIST:
    existing = bundle_identity(target)
    if existing is None or existing != bundle_identity(source):
        sys.exit(f'Build destination is not a matching Flua bundle: {target}')
    if rename(*paths, RENAME_SWAP) == 0:
        sys.exit(0)
error = ctypes.get_errno()
raise OSError(error, os.strerror(error), target)
