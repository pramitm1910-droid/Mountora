"""Package the Finder-only Automator Quick Action for this app's bundle ID."""
from pathlib import Path
import plistlib
import shlex
import sys


workflow = Path(sys.argv[1])
info = plistlib.loads(Path(sys.argv[2]).read_bytes())
identifier = info['CFBundleIdentifier']
contents = workflow / 'Contents'
resources = contents / 'Resources'
resources.mkdir(parents=True)
name = 'Edit a Copy'

service = {
    'NSMenuItem': {'default': name},
    'NSMessage': 'runWorkflowAsService',
    'NSRequiredContext': {'NSApplicationIdentifier': 'com.apple.finder'},
    'NSSendFileTypes': ['public.item'],
}
(contents / 'Info.plist').write_bytes(plistlib.dumps({
    'CFBundleDevelopmentRegion': 'en',
    'CFBundleIdentifier': identifier + '.edit-a-copy',
    'CFBundleName': name,
    'CFBundleShortVersionString': '1.0',
    'NSServices': [service],
}))

action_path = '/System/Library/Automator/Run Shell Script.action'
action_info = plistlib.loads(Path(action_path, 'Contents/Info.plist').read_bytes())
parameters = {**action_info['AMDefaultParameters'], 'inputMethod': 1}
# Pass a selection to Mountora without asking Launch Services to handle its file type.
parameters['COMMAND_STRING'] = r'''if [ "$#" -ne 1 ]; then
    /usr/bin/printf '%s\n' 'Select one file on the active Mountora volume.' >&2
    exit 1
fi
selection=$(/usr/bin/printf '%s' "$1" | /usr/bin/base64 | /usr/bin/tr -d '\r\n')
target="mountora-edit-copy://selection#$selection"
if [ -n "$mountora_app" ] && [ -d "$mountora_app" ]; then
    exec /usr/bin/open -a "$mountora_app" -- "$target"
fi
''' + f'exec /usr/bin/open -b {shlex.quote(identifier)} -- "$target"\n'
action = {
    'ActionBundlePath': action_path,
    'ActionName': 'Run Shell Script',
    'ActionParameters': parameters,
    'AMAccepts': action_info['AMAccepts'],
    'AMActionVersion': action_info['CFBundleVersion'],
    'AMParameterProperties': {},
    'AMProvides': action_info['AMProvides'],
    'Application': ['Automator'],
    'arguments': {},
    'BundleIdentifier': action_info['CFBundleIdentifier'],
    'CanShowWhenRun': True,
    'Category': [action_info['AMCategory']],
    'CFBundleVersion': action_info['CFBundleVersion'],
    'Class Name': action_info['NSPrincipalClass'],
    'InputUUID': 'B283726E-CF28-4424-854C-E9D558849B85',
    'OutputUUID': 'F81CDD0A-E0AA-4E6A-9D45-20914619D6D1',
    'UnlocalizedApplications': ['Automator'],
    'UUID': '9B73749C-A219-412F-8525-83A8A37FB257',
}
(resources / 'document.wflow').write_bytes(plistlib.dumps({
    'AMApplicationBuild': '523',
    'AMApplicationVersion': '2.10',
    'AMDocumentVersion': '2',
    'actions': [{'action': action, 'isViewVisible': True}],
    'connectors': {},
    'workflowMetaData': {
        'serviceApplicationBundleID': 'com.apple.finder',
        'serviceApplicationPath': '/System/Library/CoreServices/Finder.app',
        'serviceInputTypeIdentifier': 'com.apple.Automator.fileSystemObject',
        'serviceOutputTypeIdentifier': 'com.apple.Automator.nothing',
        'serviceProcessesInput': False,
        'workflowTypeIdentifier': 'com.apple.Automator.servicesMenu',
    },
}))
