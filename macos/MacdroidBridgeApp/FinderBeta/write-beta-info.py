#!/usr/bin/env python3
import plistlib
from pathlib import Path
import sys

personal = '--personal' in sys.argv[2:]
mock = '--offline-mock' in sys.argv[2:]
metadata = '--metadata' in sys.argv[2:]
downloads = '--downloads' in sys.argv[2:]
delete_trial = '--delete-trial' in sys.argv[2:]
identifier = 'org.macdroidbridge.finder-beta'
backend = 'validation'
if personal:
    identifier = 'org.macdroidbridge.legal-review'
    backend = 'personal-usb'
    if mock:
        identifier += '.mock'
        backend = 'offline-mock'
    if metadata:
        identifier += '.metadata'
        backend = 'metadata-only'
    if '--beta4' in sys.argv[2:]:
        identifier += '.beta4finder'
        backend = 'downloads-only'
    if downloads:
        identifier += '.downloads'
        backend = 'downloads-only'

name = 'Mountora Downloads' if downloads else 'Mountora'
if delete_trial:
    if not personal or not downloads:
        raise SystemExit('Deletion trial requires the standalone downloads build')
    identifier = 'org.macdroidbridge.finder-deletion-preview'
    name = 'Mountora Finder Deletion Preview'
with open(sys.argv[1], 'xb') as stream:
    plistlib.dump(dict(CFBundleIdentifier=identifier,
                       CFBundleName=name, CFBundleDisplayName=name,
                       **({'CFBundleIconFile': 'Mountora.icns'} if (Path(sys.argv[1]).parent / 'Resources/Mountora.icns').is_file() else {}), NSHumanReadableCopyright='© 2026 Pramit M',
                       CFBundleExecutable='MacdroidBridgeBeta', CFBundlePackageType='APPL',
                       CFBundleVersion='19' if delete_trial else ('12' if '--beta4' in sys.argv[2:] else ('9' if personal else '7')),
                       CFBundleShortVersionString='0.2.9' if delete_trial or '--beta4' in sys.argv[2:] else ('0.2.6' if personal else '0.2.4'),
                       LSUIElement=True, **({"MountoraUpdateChannel": "beta"} if personal and not downloads else {}),
                       LSMinimumSystemVersion='26.0', USBBackendKind=backend), stream)
