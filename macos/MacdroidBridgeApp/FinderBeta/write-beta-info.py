#!/usr/bin/env python3
from hashlib import sha256
import plistlib
from pathlib import Path
import sys

personal = '--personal' in sys.argv[2:]
mock = '--offline-mock' in sys.argv[2:]
metadata = '--metadata' in sys.argv[2:]
downloads = '--downloads' in sys.argv[2:]
delete_trial = '--delete-trial' in sys.argv[2:]
mtp_trial = '--mtp-upload-trial' in sys.argv[2:]
file_preview = '--file-management-preview' in sys.argv[2:]
adb_create_only = '--adb-create-only' in sys.argv[2:]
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
        raise SystemExit('The upload preview requires the standalone downloads build')
    identifier = 'org.macdroidbridge.finder-publication-preview'
    name = 'Mountora Finder Publication Preview'
if mtp_trial:
    if not delete_trial:
        raise SystemExit('MTP upload preview requires the private trial build')
    identifier = 'org.macdroidbridge.private-file-management-preview.build31'
    name = 'Mountora Private File Management Preview 31'
if file_preview:
    if not delete_trial or mtp_trial:
        raise SystemExit('File Management Preview requires ADB-only experiments')
    identifier = 'org.macdroidbridge.finder-file-management-preview'
    name = 'Mountora File Management Preview'
adb_upload_info = {}
if adb_create_only:
    if not personal or not downloads or delete_trial or file_preview or mtp_trial or mock or metadata:
        raise SystemExit('Create-only ADB uploads require the standalone downloads build')
    identifier = 'org.macdroidbridge.mountora'
    name = 'Mountora'
    helper = Path(sys.argv[1]).parent / 'Resources/mountora-exclusive-upload-probe'
    adb_upload_info['MountoraADBUploadAgentSHA256'] = sha256(helper.read_bytes()).hexdigest()
edit_copy_info = {}
if personal and (mock or (downloads and not delete_trial and not adb_create_only)):
    # The WebDAV server binds only IPv4 loopback. Finder volumes use a
    # session-specific display name under the reserved localhost domain.
    edit_copy_info = {'CFBundleURLTypes': [{
        'CFBundleURLName': identifier + '.edit-a-copy',
        'CFBundleURLSchemes': ['mountora-edit-copy'],
        'CFBundleTypeRole': 'Viewer',
    }], 'NSAppTransportSecurity': {'NSExceptionDomains': {
        'localhost': {'NSIncludesSubdomains': True, 'NSExceptionAllowsInsecureHTTPLoads': True},
        '127.0.0.1': {'NSExceptionAllowsInsecureHTTPLoads': True},
    }}}

with open(sys.argv[1], 'xb') as stream:
    plistlib.dump(dict(CFBundleIdentifier=identifier,
                       CFBundleName=name, CFBundleDisplayName=name,
                       **({'CFBundleIconFile': 'Mountora.icns'} if (Path(sys.argv[1]).parent / 'Resources/Mountora.icns').is_file() else {}), NSHumanReadableCopyright='© 2026 Pramit M',
                       CFBundleExecutable='MacdroidBridgeBeta', CFBundlePackageType='APPL',
                       CFBundleVersion='51' if adb_create_only else '34' if file_preview else '31' if mtp_trial else '21' if delete_trial else ('12' if '--beta4' in sys.argv[2:] else ('9' if personal else '7')),
                       CFBundleShortVersionString='0.2.10' if adb_create_only else '0.2.9' if delete_trial or '--beta4' in sys.argv[2:] else ('0.2.6' if personal else '0.2.4'),
                       **({'MountoraADBUploadAgentSHA256':
                           '6402566fb14af6ef8d63bae8dc27322a8627a02e2e89e9c6ff53b11cd9659659'
                           if file_preview else
                           '4c4145ebe2c832f5f587571b9bb519d2b128a607921425318ffbd9c290382c17'}
                          if mtp_trial or file_preview else {}),
                       LSUIElement=True, **({"MountoraUpdateChannel": "beta"} if personal and not downloads else {}),
                       LSMinimumSystemVersion='26.0', USBBackendKind=backend, **adb_upload_info, **edit_copy_info), stream)
