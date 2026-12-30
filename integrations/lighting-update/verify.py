"""Fixed, unprivileged verifier. Only a fully approved layer can reach the publisher."""

import json
import os
import pwd
from pathlib import Path
import re
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# Imports follow the fixed directory above because deployment uses isolated Python.
# ruff: noqa: E402
from release import MAX, REPO, REPO_ID, decode, digest, need, regular

FLOW = ".github/workflows/lighting-release.yml"
REF = "refs/heads/main"
URL = "https://github.com/" + REPO
API = "https://api.github.com/repos/" + REPO
# Owner-authorized service-UID trust policy. This is NOT independent human/App
# review per release. Exact tested green main may sign compatible service-UID
# code only once the owner approves this pinned workflow and final profile.
REVIEW_POLICY = "green-tested-main"
REVIEW_USERS = frozenset()
REVIEW_APP = None
REVIEW_NAME = "Lighting independent review"
GH_HASH = "c4e10bba44aa5b8cc93233174b03479b85c9bb312c415d9757bac1dfbc51ad70"


def download(url, limit):
    # All callers construct paths from constants and validated commits or integers.
    result = subprocess.run(
        [
            "/usr/bin/curl",
            "-q",
            "-fsSL",
            "--max-redirs",
            "3",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--max-time",
            "20",
            "--max-filesize",
            str(limit),
            url,
        ],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=True,
        timeout=25,
    )
    need(0 < len(result.stdout) <= limit, "download bounds")
    return result.stdout


def api(path):
    return json.loads(download(API + "/" + path, 2 * 1024 * 1024))


def certificate(c, layer):
    base = URL + "/" + FLOW + "@" + REF
    required = dict(
        issuer="https://token.actions.githubusercontent.com",
        runnerEnvironment="github-hosted",
        buildSignerURI=base,
        buildSignerDigest=layer["sha"],
        sourceRepositoryURI=URL,
        sourceRepositoryIdentifier=str(REPO_ID),
        sourceRepositoryRef=REF,
        sourceRepositoryDigest=layer["sha"],
        buildTrigger="push",
    )
    need(all(c.get(k) == v for k, v in required.items()), "unapproved signing identity")
    prefix = URL + "/actions/runs/" + str(layer["run"]) + "/attempts/"
    need(re.fullmatch(re.escape(prefix) + "[1-9][0-9]{0,5}", c["runInvocationURI"]), "wrong run")
    return int(c["runInvocationURI"].split("/")[-1])


def verify_signature(raw, proof, layer):
    gh = HERE / "gh"
    need(digest(regular(gh, 128 * 1024 * 1024)) == GH_HASH, "wrong verifier")
    with tempfile.TemporaryDirectory() as d:
        path = Path(d)
        (path / "lighting.json").write_bytes(raw)
        (path / "proof.json").write_bytes(proof)
        cmd = [
            gh,
            "attestation",
            "verify",
            "lighting.json",
            "--bundle",
            "proof.json",
            "--custom-trusted-root",
            HERE / "roots.jsonl",
            "--repo",
            REPO,
            "--cert-identity",
            URL + "/" + FLOW + "@" + REF,
            "--source-ref",
            REF,
            "--source-digest",
            layer["sha"],
            "--deny-self-hosted-runners",
            "--format",
            "json",
        ]
        result = subprocess.run(
            cmd,
            cwd=d,
            env={"PATH": "/usr/bin:/bin", "HOME": d},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=30,
            check=True,
        )
        (verdict,) = json.loads(result.stdout)
    return certificate(verdict["verificationResult"]["signature"]["certificate"], layer)


def evidence(layer, attempt, previous, get=api):
    sha = layer["sha"]
    run = get("actions/runs/" + str(layer["run"]))
    need(
        run["repository"]["id"] == run["head_repository"]["id"] == REPO_ID
        and run["path"] == FLOW
        and run["event"] == "push"
        and run["head_branch"] == "main"
        and run["head_sha"] == sha
        and run["run_number"] == layer["serial"]
        and run["run_attempt"] == attempt
        and run["status"] == "completed"
        and run["conclusion"] == "success",
        "unconfirmed release",
    )
    for before, after in ((previous, sha), (sha, "main")):
        comparison = get(f"compare/{before}...{after}?per_page=1")
        need(
            comparison["status"] in ("ahead", "identical")
            and comparison["merge_base_commit"]["sha"] == before,
            "nonlinear or removed main commit",
        )
    reviewed(sha, get)


def independent_review(pr, head, get):
    need(REVIEW_USERS or REVIEW_APP, "independent review authority not configured")
    approved = False
    if REVIEW_USERS:
        reviews = get(f"pulls/{pr['number']}/reviews?per_page=100")
        need(len(reviews) < 100, "ambiguous review pagination")
        last = {}
        for r in reviews:
            user = r["user"]["id"]
            if user in REVIEW_USERS and user != pr["user"]["id"] and r["state"] != "COMMENTED":
                last[user] = r
        need(
            not any(r["state"] == "CHANGES_REQUESTED" for r in last.values()), "outstanding changes requested"
        )
        approved = any(r["state"] == "APPROVED" and r["commit_id"] == head for r in last.values())
    if REVIEW_APP is not None:
        need(
            type(REVIEW_APP) is int and REVIEW_APP > 0 and REVIEW_APP != 15368,
            "dedicated review app required",
        )
        result = get(f"commits/{head}/check-runs?app_id={REVIEW_APP}&filter=all&per_page=100")
        checks = result["check_runs"]
        need(result["total_count"] == len(checks) and len(checks) < 100, "ambiguous check pagination")
        runs = [r for r in checks if r["name"] == REVIEW_NAME and r["app"]["id"] == REVIEW_APP]
        if runs:
            latest = max(runs, key=lambda r: r["id"])
            need(
                latest["head_sha"] == head
                and latest["status"] == "completed"
                and latest["conclusion"] == "success",
                "independent review check is not green",
            )
            approved = True
    need(approved, "no verifiable independent review on this exact head")


def reviewed(sha, get):
    (pr,) = [p for p in get("commits/" + sha + "/pulls") if p["merged_at"] and p["merge_commit_sha"] == sha]
    need(
        pr["base"]["ref"] == "main" and pr["head"]["repo"]["id"] == pr["base"]["repo"]["id"] == REPO_ID,
        "foreign pull request",
    )
    head = pr["head"]["sha"]
    need(re.fullmatch("[0-9a-f]{40}", head) and type(pr["number"]) is int, "invalid pull request")
    need(REVIEW_POLICY in ("green-tested-main", "independent-review"), "no release admission authority")
    if REVIEW_POLICY == "independent-review":
        independent_review(pr, head, get)
    commit = get("git/commits/" + sha)
    tree = commit["tree"]["sha"]
    need(get("git/commits/" + head)["tree"]["sha"] == tree, "reviewed tree changed")
    runs = get(f"actions/workflows/ci.yml/runs?event=pull_request&head_sha={head}&per_page=1")
    ci = runs["workflow_runs"][0]
    need(
        ci["path"] == ".github/workflows/ci.yml"
        and ci["head_repository"]["id"] == REPO_ID
        and ci["event"] == "pull_request"
        and ci["head_sha"] == head
        and ci["conclusion"] == "success"
        and ci["status"] == "completed"
        and type(ci["id"]) is int,
        "missing green PR",
    )
    jobs = get(f"actions/runs/{ci['id']}/jobs")["jobs"]
    steps = [
        s
        for j in jobs
        if j["name"] == "Typecheck, test, and build" and j["conclusion"] == "success"
        for s in j["steps"]
        if s["conclusion"] == "success" and re.fullmatch("Test merge [0-9a-f]{40}", s["name"])
    ]
    (step,) = steps
    merge = get("git/commits/" + step["name"].split()[-1])
    need(
        merge["tree"]["sha"] == tree
        and [p["sha"] for p in merge["parents"]] == [commit["parents"][0]["sha"], head],
        "wrong CI merge",
    )


def fetch(floor, previous):
    tags = [r["tag_name"] for r in api("releases?per_page=30") if not r["draft"]]
    numbers = [int(t[12:]) for t in tags if re.fullmatch("lighting-v3-[1-9][0-9]{0,14}", t)]
    serial = max(numbers, default=0)
    if serial <= floor:
        return b""
    url = URL + "/releases/download/lighting-v3-" + str(serial) + "/"
    raw = download(url + "lighting.json", MAX)
    layer = decode(raw)
    need(serial == layer["serial"], "tag mismatch")
    attempt = verify_signature(raw, download(url + "proof.json", 131072), layer)
    # Pinned recipes are administered offline, never taken from the release.
    for local, remote in (
        ("release.yml", FLOW),
        ("verify.py", "integrations/lighting-update/verify.py"),
        ("release.py", "integrations/lighting-update/release.py"),
        ("ci.yml", ".github/workflows/ci.yml"),
    ):
        src = "https://raw.githubusercontent.com/" + REPO + "/" + layer["sha"] + "/" + remote
        need(download(src, MAX) == regular(HERE / local, MAX), "trusted recipe changed")
    evidence(layer, attempt, previous)
    return raw


def kernel_group_ids():
    # On modern macOS Python os.getgroups uses the Darwin extended symbol,
    # which returns directory membership rather than the process group list.
    # Use the unversioned libSystem ABI, backed by XNU getgroups(2), read-only.
    # Effective GID is included as the first kernel group.
    import ctypes
    need(sys.platform == "darwin", "verifier requires Darwin kernel credentials")
    f = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True).getgroups
    f.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_uint32)]
    f.restype = ctypes.c_int
    result = (ctypes.c_uint32 * 64)()
    n = f(len(result), result)
    need(1 <= n <= len(result), "kernel group measurement failed")
    return set(result[:n])


def require_restricted_fetch_identity():
    # Root adapter supplies explicit user/group and extra_groups=[].
    # Fail closed if the real child retained any POSIX supplementary privilege.
    account = pwd.getpwnam("_mufflyupdate")
    uid = account.pw_uid
    need(400 <= uid < 500 and account.pw_gid == uid and account.pw_shell == "/usr/bin/false"
         and os.getuid() == os.geteuid() == os.getgid() == os.getegid() == uid
         and kernel_group_ids() == {uid}, "wrong verifier execution identity")


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["review"]:

            def github(path):
                return json.loads(subprocess.check_output(["gh", "api", f"repos/{REPO}/{path}"], timeout=30))

            reviewed(os.environ["GITHUB_SHA"], github)
        else:
            require_restricted_fetch_identity()
            sys.stdout.buffer.write(fetch(int(sys.argv[1]), sys.argv[2]))
    except Exception:
        sys.exit("No verified Lighting update")
