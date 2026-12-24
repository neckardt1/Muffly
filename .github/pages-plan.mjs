import { execFileSync } from "node:child_process";

// The run's head_sha identifies the PR branch. Checkout tests GitHub's merge commit.
function tested({ sha, before, tree, repo }, get) {
  const [pr] = get(`commits/${sha}/pulls`);
  if (!pr?.merged_at || pr.merge_commit_sha !== sha || pr.base.ref !== "main" ||
      pr.base.sha !== before || pr.head.repo?.full_name !== repo) return false;

  const head = pr.head.sha;
  const [run] = get(`actions/runs?event=pull_request&head_sha=${head}&per_page=1`).workflow_runs;
  if (run?.path !== ".github/workflows/ci.yml" || run.event !== "pull_request" ||
      run.head_sha !== head || run.status !== "completed" || run.conclusion !== "success" ||
      run.head_repository?.full_name !== repo || run.head_commit?.tree_id !== tree) return false;

  const [job] = get(`actions/runs/${run.id}/jobs`).jobs;
  if (job?.name !== "Typecheck, test, and build" || job.conclusion !== "success") return false;
  const step = job.steps.find(s => s.name.startsWith("Test merge "));
  const checked = /^Test merge ([a-f0-9]{40})$/.exec(step?.name);
  if (!checked || step.conclusion !== "success") return false;
  const merge = get(`git/commits/${checked[1]}`);
  return merge.tree.sha === tree && merge.parents[0].sha === before && merge.parents[1].sha === head;
}

// Default to publishing. Shared config, build files, dependencies and unknown paths all count.
const unrelated = [
  /^(README|AGENTS)\.md$/,
  /^(\.agents|ops|tests|apps\/(web|backend)\/tests)\//,
  /^apps\/web\/src\/(apps\/habit-practice|oauth)\/README\.md$/,
  /^apps\/backend\/supabase\/(migrations|functions\/(neckardt-apps-mcp|recall-grade))\//,
];

export function plan(push, files, get) {
  const check = !tested(push, get);
  if (files.every(file => unrelated.some(pattern => pattern.test(file)))) {
    // A failed or superseded earlier build may still have web changes to ship.
    const [last] = get(`actions/runs?event=push&branch=main&head_sha=${push.before}&per_page=1`).workflow_runs;
    if (last?.path === ".github/workflows/pages.yml" && last.head_sha === push.before &&
        last.status === "completed" && last.conclusion === "success") {
      return { check, publish: false };
    }
  }
  return { check, publish: true };
}

if (import.meta.main) {
  const { GITHUB_EVENT_NAME, GITHUB_REPOSITORY: repo, GITHUB_SHA: sha, BEFORE: before } = process.env;
  const git = (...args) => execFileSync("git", args, { encoding: "utf8" });
  const get = path => JSON.parse(execFileSync("gh", ["api", `repos/${repo}/${path}`], { encoding: "utf8" }));
  let result = { check: true, publish: true };
  try {
    if (GITHUB_EVENT_NAME === "push" && git("rev-parse", "HEAD").trim() === sha &&
        git("rev-parse", "HEAD^").trim() === before) {
      const tree = git("rev-parse", "HEAD^{tree}").trim();
      const files = git("diff", "--name-only", "--no-renames", "-z", before, sha).split("\0").slice(0, -1);
      result = plan({ sha, before, tree, repo }, files, get);
    }
  } catch {
    console.error("Could not verify release metadata. Running full checks and publishing on success.");
  }
  console.log(`check=${result.check}\npublish=${result.publish}`);
}
