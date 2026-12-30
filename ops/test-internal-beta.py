#!/usr/bin/env python3
"""Offline tests. No Apple credentials, real signing, or network."""
from pathlib import Path
import hashlib
import json
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import internal_beta as beta

SHA = "a" * 40
FLAGS = [SHA, "--export", "--exclusive", "--latest", "45", "--team", "A000000000",
         "--certificate", hashlib.sha1(b"fake").hexdigest(),
         "--profile", "ABCD1111-2222-3333-4444-555555555555",
         "--profile-name", "Mini Distribution - Example"]


class Pilot(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.args = beta.parse(FLAGS)

    def test_dry_run_only_checks_main(self):
        with patch.object(beta, "check_main") as main, patch.object(beta, "capture") as run:
            beta.execute(beta.parse([SHA]))
            main.assert_called_once_with(SHA)
            run.assert_not_called()

    def test_rejects_stale_or_partial_sha(self):
        with patch.object(beta, "capture", return_value=b"bad\trefs/heads/main\n"):
            for sha in [SHA, SHA[:10], "main"]:
                with self.assertRaises(ValueError):
                    beta.check_main(sha)

    def test_signing_requires_explicit_parameters(self):
        for args in [[SHA, "--export"], [SHA, "--benchmark", "--exclusive"],
                     [f for f in FLAGS if f != "--exclusive"]]:
            with self.assertRaises(ValueError):
                beta.parse(args)

    def test_no_signing_or_upload_by_default(self):
        cmd = beta.archive_command(self.root, self.root, "1", beta.parse([SHA, "--benchmark"]))
        self.assertIn("CODE_SIGNING_ALLOWED=NO", cmd)
        self.assertIn("CODE_SIGNING_REQUIRED=NO", cmd)
        self.assertNotIn("-allowProvisioningUpdates", cmd)
        export = beta.options(self.args)
        self.assertEqual(export["destination"], "export")
        self.assertIs(export["testFlightInternalTestingOnly"], True)
        self.assertIs(export["manageAppVersionAndBuildNumber"], False)
        self.assertEqual(export["provisioningProfiles"], {beta.BUNDLE: self.args.profile.lower()})

    def test_xcode_profile_selection(self):
        cmd = beta.archive_command(self.root, self.root, "45.0.1", self.args)
        self.assertIn("PROVISIONING_PROFILE=abcd1111-2222-3333-4444-555555555555", cmd)
        self.assertIn("PROVISIONING_PROFILE_SPECIFIER=Mini Distribution - Example", cmd)
        self.assertNotIn("-allowProvisioningUpdates", cmd)
        with self.assertRaises(ValueError):
            beta.parse(FLAGS[:-2])

    def test_reservation_excludes_concurrent_and_keeps_cloud_integer(self):
        with beta.reserve(self.root, "45") as n:
            self.assertEqual(n, "45.0.1")
            with self.assertRaises(BlockingIOError), beta.reserve(self.root, "45"):
                self.fail()
        with beta.reserve(self.root, "45") as n:
            self.assertEqual(n, "45.0.2")
        with beta.reserve(self.root, "46") as n:
            self.assertEqual(n, "46.0.1")
        for bad in ["45", "46.0.99", "46.foo", "046", "46.0.100"]:
            with self.assertRaises(ValueError), beta.reserve(self.root, bad):
                self.fail()

    def test_offline_apple_response(self):
        attrs = dict(version="45.0.1", buildAudienceType="INTERNAL_ONLY",
                     processingState="VALID", expired=False)
        links = {}
        doc = dict(data=dict(type="builds", attributes=attrs, relationships=links), included=[])
        for name, kind, properties in [
            ("app", "apps", dict(bundleId=beta.BUNDLE)),
            ("preReleaseVersion", "preReleaseVersions", dict(platform="IOS", version="1.0")),
            ("buildBetaDetail", "buildBetaDetails", dict(internalBuildState="IN_BETA_TESTING")),
            ("betaGroups", "betaGroups", dict(isInternalGroup=True)),
        ]:
            link = dict(type=kind, id=name)
            links[name] = dict(data=[link] if name == "betaGroups" else link)
            doc["included"].append(dict(**link, attributes=properties))
        file = self.root / "apple.json"
        args = [str(file), "1.0", "45.0.1", "betaGroups"]
        file.write_text(json.dumps(doc))
        beta.verify_receipt(args)
        with self.assertRaises(ValueError):
            beta.verify_receipt(args + ["unexpected"])
        for obj, key, bad in [(attrs, "buildAudienceType", "APP_STORE_ELIGIBLE"),
                              (attrs, "version", "45"), (attrs, "processingState", "PROCESSING"),
                              (doc["included"][0]["attributes"], "bundleId", "other"),
                              (doc["included"][2]["attributes"], "internalBuildState", "PROCESSING"),
                              (doc["included"][3]["attributes"], "isInternalGroup", False)]:
            good = obj[key]
            obj[key] = bad
            file.write_text(json.dumps(doc))
            with self.assertRaises(ValueError):
                beta.verify_receipt(args)
            obj[key] = good

    def test_skip_is_failure(self):
        (self.root / "test.ipa").touch()
        hook = self.root / "ci_scripts/ci_post_xcodebuild.sh"
        hook.parent.mkdir()
        hook.write_text("exit 0\n")
        with self.assertRaisesRegex(ValueError, "skipped"):
            beta.verify_final(self.root, self.root, "1", self.args)

    def test_cloud_hook_rejects_unsigned(self):
        with zipfile.ZipFile(self.root / "test.ipa", "w") as ipa:
            ipa.writestr("Payload/Muffly.app/Muffly", b"unsigned")
        with self.assertRaises(subprocess.CalledProcessError):
            beta.verify_final(Path("apps/ios"), self.root, "1", self.args)

    def test_metadata_checks_after_hook(self):
        with zipfile.ZipFile(self.root / "test.ipa", "w") as ipa:
            info = dict(CFBundleVersion="45.0.1", CFBundleIdentifier=beta.BUNDLE,
                        CFBundleShortVersionString="1.0")
            ipa.writestr("Payload/Muffly.app/Info.plist", plistlib.dumps(info))
            ipa.writestr("Payload/Muffly.app/Muffly", b"binary")
            ipa.writestr("Payload/Muffly.app/embedded.mobileprovision", b"stub")

        def fake(*args, **kwargs):
            if args[0] == "/bin/sh":
                self.assertEqual(kwargs["env"]["CI_XCODEBUILD_ACTION"], "archive")
                return beta.VERIFIED.encode()
            if args[0] == "security":
                return plistlib.dumps(dict(UUID=self.args.profile, TeamIdentifier=[self.args.team],
                                           DeveloperCertificates=[b"fake"]))
            self.assertEqual(args[0], "codesign")
            self.assertEqual(len(args), 4)
            self.assertTrue(args[2].startswith("--extract-certificates="))
            Path(args[2].split("=", 1)[1] + "0").write_bytes(b"fake")

        with patch.object(beta, "capture", side_effect=fake):
            result = beta.verify_final(self.root, self.root, "45.0.1", self.args)
            self.assertEqual(result["audience"], "unverified")
            with self.assertRaisesRegex(ValueError, "build"):
                beta.verify_final(self.root, self.root, "45.0.2", self.args)
            self.args.certificate = "B" * 40
            with self.assertRaisesRegex(ValueError, "identity"):
                beta.verify_final(self.root, self.root, "45.0.1", self.args)


if __name__ == "__main__":
    unittest.main()
