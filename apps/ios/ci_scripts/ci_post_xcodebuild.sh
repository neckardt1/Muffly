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
    subprocess.run(['codesign', '--verify', '--strict', str(app)], check=True)
    signed = plistlib.loads(subprocess.check_output(['codesign', '--display', '--entitlements', '-', '--xml', str(app)]))
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if (signed.get('aps-environment') != 'production'
            or signed.get('com.apple.developer.homekit') is not True
            or 'applinks:apps.neckardt.com' not in signed.get('com.apple.developer.associated-domains', [])
            or info.get('MufflyPushEntitlements') != 'Muffly.entitlements'):
        raise SystemExit('Muffly TestFlight push, HomeKit or Universal Links configuration is missing.')
    if signed.get('com.apple.developer.carplay-audio') is not True:
        raise SystemExit('CarPlay Audio is missing from the TestFlight signature.')

    # The App Store export is re-signed. A development profile cannot prove distribution eligibility.
    profile = app / 'embedded.mobileprovision'
    if not profile.is_file():
        raise SystemExit('Missing embedded distribution profile in the exported IPA.')
    provision = plistlib.loads(subprocess.check_output(['security', 'cms', '-D', '-i', str(profile)]))
    granted = provision['Entitlements']
    bundle = 'com.neckardt.Muffly'
    app_id = signed.get('application-identifier')
    if (info.get('CFBundleIdentifier') != bundle
            or app_id not in [prefix + '.' + bundle for prefix in provision['ApplicationIdentifierPrefix']]
            or granted.get('application-identifier') != app_id
            or signed.get('com.apple.developer.team-identifier') not in provision['TeamIdentifier']
            or 'ProvisionedDevices' in provision or provision.get('ProvisionsAllDevices')
            or signed.get('get-task-allow') or granted.get('get-task-allow')):
        raise SystemExit('Expected a matching Muffly App Store distribution profile.')
    if granted.get('com.apple.developer.carplay-audio') is not True:
        raise SystemExit('CarPlay Audio is missing from the distribution profile.')
    if (granted.get('aps-environment') != 'production'
            or granted.get('com.apple.developer.homekit') is not True
            or not granted.get('com.apple.developer.associated-domains')):
        raise SystemExit('Distribution profile lacks push, HomeKit or Associated Domains.')

    roles = info['UIApplicationSceneManifest']['UISceneConfigurations']
    scenes = roles.get('CPTemplateApplicationSceneSessionRoleApplication', [])
    if (len(scenes) != 1 or scenes[0].get('UISceneClassName') != 'CPTemplateApplicationScene'
            or scenes[0].get('UISceneDelegateClassName') != 'Muffly.CarPlayScene'
            or scenes[0].get('UISceneConfigurationName') != 'Audiobooks'):
        raise SystemExit('Expected the Audiobooks CarPlay scene in the signed export.')
    print('Verified CarPlay Audio, production APNs, HomeKit and Universal Links in the signed Muffly export.')
PY
