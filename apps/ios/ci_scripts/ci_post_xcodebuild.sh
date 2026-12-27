#!/bin/sh
set -eu

# Export re-signs the app. Inspect the final TestFlight signature.
[ "${CI_XCODEBUILD_ACTION:-}" = archive ] || exit 0
[ "${CI_XCODEBUILD_EXIT_CODE:-0}" = 0 ] || exit 0
[ "${CI_WORKFLOW:-}" = "Internal TestFlight Build" ] || [ -n "${CI_APP_STORE_SIGNED_APP_PATH:-}" ] || exit 0

python3 - <<'PY'
import os, plistlib, subprocess, tempfile
from pathlib import Path

path = os.environ.get('CI_APP_STORE_SIGNED_APP_PATH')
if not path:
    raise SystemExit('Xcode Cloud did not supply a signed TestFlight export.')
export = Path(path)
packages = list(export.glob('*.ipa')) if export.is_dir() else [export]
if len(packages) != 1 or not packages[0].is_file():
    raise SystemExit('Expected one signed IPA in the TestFlight export.')
ipa = packages[0]
with tempfile.TemporaryDirectory() as folder:
    subprocess.run(['ditto', '-x', '-k', str(ipa), folder], check=True)
    app = Path(folder, 'Payload', 'Muffly.app')
    signed = plistlib.loads(subprocess.check_output(['codesign', '--display', '--entitlements', '-', '--xml', str(app)]))
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if (signed.get('aps-environment') != 'production'
            or signed.get('com.apple.developer.homekit') is not True
            or 'applinks:apps.neckardt.com' not in signed.get('com.apple.developer.associated-domains', [])
            or info.get('MufflyPushEntitlements') != 'Muffly.entitlements'):
        raise SystemExit('Muffly TestFlight push, HomeKit or Universal Links configuration is missing.')
    group = 'group.com.neckardt.Muffly'
    plugin = app / 'PlugIns' / 'MufflyInbox.appex'
    ext = plistlib.loads((plugin / 'Info.plist').read_bytes())
    entitlements = plistlib.loads(subprocess.check_output(['codesign', '--display', '--entitlements', '-', '--xml', str(plugin)]))
    if (info.get('MufflyInboxGroup') != group
            or any(group not in s.get('com.apple.security.application-groups', []) for s in (signed, entitlements))
            or ext.get('CFBundleIdentifier') != 'com.neckardt.Muffly.Inbox'
            or ext.get('NSExtension', {}).get('NSExtensionPointIdentifier') != 'com.apple.share-services'
            or any(ext.get(k) != info[k] for k in ('CFBundleShortVersionString', 'CFBundleVersion'))):
        raise SystemExit('Muffly Inbox signing, version or Share configuration does not match its host.')
    print('Verified the embedded Muffly Share extension and its App Group.')
    print('Verified production APNs, HomeKit and Universal Links in the signed Muffly export.')
PY
