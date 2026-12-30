#!/usr/bin/env python3
"""Local Muffly release pilot. No upload or Apple account access."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time
import zipfile

BUNDLE = "com.neckardt.Muffly"
REMOTE = "git@github.com:neckardt1/Muffly.git"
STATE = Path.home() / "Library/Application Support/MufflyInternal"
VERIFIED = ("Verified CarPlay Audio, production APNs, HomeKit and Universal Links "
            "in the signed Muffly export.")
ENV = {k: os.environ[k] for k in ("HOME", "TMPDIR", "USER", "LANG") if k in os.environ}
ENV["GIT_NO_REPLACE_OBJECTS"] = "1"
ENV["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def capture(*args, env=ENV):
    return subprocess.check_output(args, env=env, stderr=subprocess.DEVNULL)


class Superseded(ValueError):
    pass


def check_main(sha):
    require(re.fullmatch("[0-9a-f]{40}", sha), "Use a full lowercase merge SHA")
    ref = "refs/heads/main"
    remote = capture("git", "ls-remote", "--exit-code", REMOTE, ref,
                     env=dict(ENV, GIT_SSH_COMMAND="ssh -o BatchMode=yes"))
    if remote.decode().strip() != sha + "\t" + ref:
        raise Superseded("Main moved. The newer change must be submitted by its author.")
    require(capture("git", "rev-parse", "--verify", sha + "^{commit}").decode().strip() == sha,
            "Fetch the merged commit first")


def version(value):
    require(re.fullmatch(r"[1-9][0-9]{0,3}(?:\.(?:0|[1-9][0-9]?)){0,2}", value),
            "Expected a canonical numeric iOS build version")
    parts = tuple(map(int, value.split(".")))
    return parts + (0,) * (3 - len(parts))


@contextlib.contextmanager
def reserve(root, latest):
    # Keep Cloud's next integer available. Never recycle an attempted number.
    with (root / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield allocate(root, latest)


def allocate(root, latest):
    """Caller holds this app's lock through the entire submission."""
    ledger = root / "last-build"
    floor = version(latest)
    prior = version(ledger.read_text().strip()) if ledger.exists() else floor
    major, minor, patch = max(prior, floor)
    require(major == floor[0], "Reconcile the build ledger with Apple")
    require(patch < 99, "Patch range exhausted. Request a manual Cloud integer advance.")
    number = f"{major}.{minor}.{patch + 1}"
    temporary = root / "pending"
    with temporary.open("w") as out:
        out.write(number + "\n")
        out.flush()
        os.fsync(out.fileno())
    temporary.replace(ledger)
    return number


def options(a):
    return dict(method="app-store-connect", destination="export",
                testFlightInternalTestingOnly=True, manageAppVersionAndBuildNumber=False,
                signingStyle="manual", teamID=a.team, signingCertificate=a.certificate,
                provisioningProfiles={BUNDLE: a.profile.lower()})


def archive_command(source, run, number, a):
    command = ["xcodebuild", "-project", source / "Muffly.xcodeproj", "-scheme", "Muffly",
               "-configuration", "Release", "-destination", "generic/platform=iOS",
               "-derivedDataPath", run / "DerivedData", "-archivePath", run / "Muffly.xcarchive",
               "archive", "CURRENT_PROJECT_VERSION=" + number]
    if a.export:
        return command + ["CODE_SIGN_STYLE=Manual", "DEVELOPMENT_TEAM=" + a.team,
                          "CODE_SIGN_IDENTITY=" + a.certificate, "PROVISIONING_PROFILE=" + a.profile.lower(),
                          "PROVISIONING_PROFILE_SPECIFIER=" + a.profile_name]
    return command + ["CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY="]


def verify_final(source, folder, number, a):
    packages = list(folder.glob("*.ipa"))
    require(len(packages) == 1 and packages[0].is_file(), "Expected exactly one exported IPA")
    ipa = packages[0]
    hook = source / "ci_scripts/ci_post_xcodebuild.sh"
    result = capture("/bin/sh", hook, env=dict(
        ENV, CI_XCODEBUILD_ACTION="archive", CI_XCODEBUILD_EXIT_CODE="0",
        CI_WORKFLOW="Internal TestFlight Build", CI_APP_STORE_SIGNED_APP_PATH=str(ipa)))
    require(VERIFIED in result.decode().splitlines(), "Signed IPA verification skipped or changed")
    with zipfile.ZipFile(ipa) as package, tempfile.TemporaryDirectory() as tmp:
        app = "Payload/Muffly.app/"
        info = plistlib.loads(package.read(app + "Info.plist"))
        require(info["CFBundleVersion"] == number and info["CFBundleIdentifier"] == BUNDLE,
                "Wrong exported build or bundle")
        profile = package.extract(app + "embedded.mobileprovision", tmp)
        provision = plistlib.loads(capture("security", "cms", "-D", "-i", profile))
        require(provision["UUID"].upper() == a.profile and provision["TeamIdentifier"] == [a.team],
                "Wrong profile or team")
        binary = package.extract(app + "Muffly", tmp)
        prefix = str(Path(tmp) / "leaf")
        capture("codesign", "--display", "--extract-certificates=" + prefix, binary)
        leaf = Path(prefix + "0").read_bytes()
        require(hashlib.sha1(leaf).hexdigest().upper() == a.certificate
                and leaf in provision["DeveloperCertificates"], "Unexpected signing identity")
    return dict(ipa=ipa.name, sha256=hashlib.sha256(ipa.read_bytes()).hexdigest(),
                marketingVersion=info["CFBundleShortVersionString"], audience="unverified")


def execute(a, *, lab=None, assigned=None, evidence=None):
    check_main(a.sha)
    if not (a.benchmark or a.export):
        print("Dry run. Current main confirmed. No build, signing, reservation or upload.")
        return
    if lab is None:
        lab = json.loads(capture("tests/lab", "info"))
    require(Path(lab["tree"]).resolve() == Path.cwd(), "Enter the lab from the worktree root")
    work = Path(lab["build"])
    work.mkdir(parents=True, exist_ok=True)
    run = Path(tempfile.mkdtemp(dir=work, prefix="release-"))
    print(run, flush=True)
    started = time.monotonic()

    @contextlib.contextmanager
    def timed(name, **fields):
        start = time.monotonic()
        ok = False
        try:
            yield fields
            ok = True
        except subprocess.CalledProcessError as e:
            fields["exit"] = e.returncode
            raise
        finally:
            end = time.monotonic()
            line = json.dumps(dict(sha=a.sha, stage=name, ok=ok, seconds=round(end-start, 6),
                                   elapsed=round(end-started, 6), **fields))
            print(line, flush=True)
            with ((evidence or run) / "events.jsonl").open("a") as log:
                print(line, file=log)

    with timed("snapshot"):
        # Only committed files. Ignore checkout edits, generated files and local configuration.
        snapshot = run / "source.tar"
        subprocess.run(["git", "archive", "-o", snapshot, a.sha, "apps/ios"], check=True, env=ENV)
        subprocess.run(["tar", "-xf", snapshot, "-C", run], check=True, env=ENV)
        snapshot.unlink()
        source = run / "apps/ios"

    if a.export and assigned is None:
        STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
        reservation = reserve(STATE, a.latest)
    else:
        reservation = contextlib.nullcontext(assigned or "1")
    with reservation as number:
        with timed("archive", signed=a.export, build=number) as entry:
            capture(*archive_command(source, run, number, a))
            entry["exit"] = 0
            app = run / "Muffly.xcarchive/Products/Applications/Muffly.app"
            info = plistlib.loads((app / "Info.plist").read_bytes())
            require(info["CFBundleVersion"] == number and info["CFBundleIdentifier"] == BUNDLE,
                    "Archive mismatch")
            if not a.export:
                require(not (app / "_CodeSignature").exists(), "Unexpected signed archive")
        if a.export:
            folder = run / "export"
            with timed("export"):
                plist = run / "ExportOptions.plist"
                plist.write_bytes(plistlib.dumps(options(a)))
                capture("xcodebuild", "-exportArchive", "-archivePath", run / "Muffly.xcarchive",
                        "-exportOptionsPlist", plist, "-exportPath", folder)
            with timed("verify") as receipt:
                receipt.update(verify_final(source, folder, number, a))
        with timed("recheck-main"):
            check_main(a.sha)
    if assigned is not None:
        return folder, receipt
    print("Local only. No upload. Apple processing and tester access unverified.")


def verify_receipt(args):
    """Check a saved ASC build response independently of local signing."""
    parser = argparse.ArgumentParser(prog="internal_beta.py verify-receipt", allow_abbrev=False)
    parser.add_argument("response", type=Path)
    parser.add_argument("marketing_version")
    parser.add_argument("build")
    parser.add_argument("group_id", nargs="+")
    expected = parser.parse_args(args)
    doc = json.loads(expected.response.read_bytes())
    data = doc["data"]
    attrs = data["attributes"]
    require(data["type"] == "builds" and attrs["version"] == expected.build
            and attrs["buildAudienceType"] == "INTERNAL_ONLY"
            and attrs["processingState"] == "VALID" and attrs["expired"] is False,
            "Wrong build, audience or processing state")
    included = {(item["type"], item["id"]): item["attributes"] for item in doc["included"]}
    relationships = data["relationships"]

    def related(name, kind):
        link = relationships[name]["data"]
        require(link["type"] == kind, "Unexpected relationship type")
        return included[kind, link["id"]]

    release = related("preReleaseVersion", "preReleaseVersions")
    require(related("app", "apps")["bundleId"] == BUNDLE and release["platform"] == "IOS"
            and release["version"] == expected.marketing_version, "Wrong app or release")
    require(related("buildBetaDetail", "buildBetaDetails")["internalBuildState"] == "IN_BETA_TESTING",
            "Internal testing is not active")
    groups = relationships["betaGroups"]
    require(not groups.get("links", {}).get("next")
            and {g["id"] for g in groups["data"]} == set(expected.group_id)
            and all(g["type"] == "betaGroups" and included["betaGroups", g["id"]]["isInternalGroup"]
                    is True for g in groups["data"]), "Unexpected or incomplete group membership")
    print("Saved Apple response matches the expected internal build and groups.")


def parse(args):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("sha")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--benchmark", action="store_true", help="unsigned device archive")
    mode.add_argument("--export", action="store_true", help="local signed export, never upload")
    parser.add_argument("--team")
    parser.add_argument("--profile", help="installed distribution profile UUID")
    parser.add_argument("--profile-name", help="exact installed distribution profile name")
    parser.add_argument("--certificate", help="signing certificate SHA-1 fingerprint")
    parser.add_argument("--latest", help="verified highest App Store Connect build")
    parser.add_argument("--exclusive", action="store_true", help="confirmed no competing releases")
    a = parser.parse_args(args)
    if a.export:
        require(a.exclusive and a.latest and a.team and a.certificate and a.profile and a.profile_name,
                "Signed export needs all signing identifiers, latest build and exclusive window")
        version(a.latest)
        a.profile, a.certificate = a.profile.upper(), a.certificate.upper()
        require(re.fullmatch(r"[A-Za-z0-9 _.-]{1,128}", a.profile_name)
                and re.fullmatch("[A-Z0-9]{10}", a.team)
                and re.fullmatch("[A-F0-9]{40}", a.certificate)
                and re.fullmatch("[A-F0-9]{8}(-[A-F0-9]{4}){3}-[A-F0-9]{12}", a.profile),
                "Invalid signing identifiers")
    else:
        require(not any((a.exclusive, a.latest, a.team, a.certificate, a.profile, a.profile_name)),
                "Signing flags only apply to --export")
    return a


if __name__ == "__main__":
    os.umask(0o077)
    try:
        if sys.argv[1:2] == ["verify-receipt"]:
            verify_receipt(sys.argv[2:])
        else:
            execute(parse(sys.argv[1:]))
    except subprocess.CalledProcessError as e:
        sys.exit(f"{e.cmd[0]} failed ({e.returncode}). Stopped before delivery.")
    except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile) as e:
        sys.exit(str(e))
