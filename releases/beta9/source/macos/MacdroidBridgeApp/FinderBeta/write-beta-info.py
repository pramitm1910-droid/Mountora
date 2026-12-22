#!/usr/bin/env python3
import plistlib
import re
from pathlib import Path
import sys

personal = '--personal' in sys.argv[2:]
mock = '--offline-mock' in sys.argv[2:]
metadata = '--metadata' in sys.argv[2:]
downloads = '--downloads' in sys.argv[2:]
delete_trial = '--delete-trial' in sys.argv[2:]
mtp_trial = '--mtp-upload-trial' in sys.argv[2:]
file_preview = '--file-management-preview' in sys.argv[2:]
rename_pin = next((arg.partition('=')[2] for arg in sys.argv[2:] if arg.startswith('--rename-agent-sha256=')), None)
large_pin = next((arg.partition('=')[2] for arg in sys.argv[2:] if arg.startswith('--large-agent-sha256=')), None)
mkdir_pin = next((arg.partition('=')[2] for arg in sys.argv[2:] if arg.startswith('--mkdir-agent-sha256=')), None)
tree_pin = next((arg.partition('=')[2] for arg in sys.argv[2:] if arg.startswith('--tree-agent-sha256=')), None)
copy_tree_pin = next((arg.partition('=')[2] for arg in sys.argv[2:]
                      if arg.startswith('--copy-tree-agent-sha256=')), None)
if copy_tree_pin and (not rename_pin or not large_pin or tree_pin or not re.fullmatch(r'[a-f0-9]{64}', copy_tree_pin)):
    raise SystemExit('Recursive Android copy requires pinned file operations and a separate tree helper')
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
if rename_pin is not None:
    if not file_preview or not re.fullmatch(r'[a-f0-9]{64}', rename_pin):
        raise SystemExit('Private rename preview requires a pinned rename helper')
    identifier = 'org.macdroidbridge.finder-file-management-preview.beta8'
    name = 'Mountora Beta 8 File Management Preview'
if large_pin is not None:
    if not (file_preview or tree_pin) or not re.fullmatch(r'[a-f0-9]{64}', large_pin):
        raise SystemExit('Private large upload preview requires a pinned helper')
    identifier = 'org.macdroidbridge.private-large-upload-preview'
    name = 'Mountora Private Large Upload Preview'
    if rename_pin:
        identifier = 'org.macdroidbridge.private-file-operations'
        name = 'Mountora Private File Operations'
if mkdir_pin is not None:
    if not personal or not downloads or delete_trial or not re.fullmatch(r'[a-f0-9]{64}', mkdir_pin):
        raise SystemExit('Private directory creation preview requires a pinned helper and downloads baseline')
    identifier = 'org.macdroidbridge.private-folder-creation-preview.build38'
    name = 'Mountora Private Folder Creation Preview'
if tree_pin is not None:
    if not personal or not downloads or delete_trial or not re.fullmatch(r'[a-f0-9]{64}', tree_pin):
        raise SystemExit('Private folder copy preview requires a pinned helper and downloads baseline')
    identifier = 'org.macdroidbridge.private-folder-copy-preview.build41'
    name = 'Mountora Private Folder Copy Preview'
combined_preview = tree_pin is not None and large_pin is not None
if combined_preview:
    if file_preview or mtp_trial or mkdir_pin:
        raise SystemExit('Combined Advanced preview cannot include other write modes')
    identifier = 'org.macdroidbridge.private-advanced-adb-preview.build44'
    name = 'Mountora Private Advanced ADB Preview'
with open(sys.argv[1], 'xb') as stream:
    plistlib.dump(dict(CFBundleIdentifier=identifier,
                       CFBundleName=name, CFBundleDisplayName=name,
                       **({'CFBundleIconFile': 'Mountora.icns'} if (Path(sys.argv[1]).parent / 'Resources/Mountora.icns').is_file() else {}), NSHumanReadableCopyright='© 2026 Pramit M',
                       CFBundleExecutable='MacdroidBridgeBeta', CFBundlePackageType='APPL',
                       CFBundleVersion='1' if large_pin and rename_pin else '44' if combined_preview else '41' if tree_pin else '38' if mkdir_pin else '36' if large_pin else '35' if rename_pin else '33' if file_preview else '31' if mtp_trial else '21' if delete_trial else ('12' if '--beta4' in sys.argv[2:] else ('9' if personal else '7')),
                       CFBundleShortVersionString='0.2.9' if tree_pin or mkdir_pin or delete_trial or '--beta4' in sys.argv[2:] else ('0.2.6' if personal else '0.2.4'),
                       **({'MountoraADBUploadAgentSHA256':
                           large_pin or '6402566fb14af6ef8d63bae8dc27322a8627a02e2e89e9c6ff53b11cd9659659'
                           if file_preview or combined_preview else
                           '4c4145ebe2c832f5f587571b9bb519d2b128a607921425318ffbd9c290382c17'}
                          if mtp_trial or file_preview or combined_preview else {}),
                       **({'MountoraADBRenameAgentSHA256': rename_pin} if rename_pin else {}),
                       **({'MountoraADBMkdirAgentSHA256': mkdir_pin} if mkdir_pin else {}),
                       **({'MountoraADBTreeAgentSHA256': tree_pin or copy_tree_pin} if tree_pin or copy_tree_pin else {}),
                       LSUIElement=True, **({"MountoraUpdateChannel": "beta"} if personal and not downloads else {}),
                       LSMinimumSystemVersion='26.0', USBBackendKind=backend), stream)
