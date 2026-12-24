import { test } from "node:test";
import assert from "node:assert/strict";
import { plan } from "../../../.github/pages-plan.mjs";

const push = { sha: "release", before: "base", tree: "site", repo: "owner/app" };
const web = ["apps/web/src/App.tsx"];
const merge = "a".repeat(40);

function fixture() {
  const repo = { full_name: push.repo };
  const green = { status: "completed", conclusion: "success" };
  const pr = { merged_at: "today", merge_commit_sha: push.sha, base: { ref: "main", sha: push.before },
    head: { sha: "candidate", repo } };
  const run = { ...green, id: 42, path: ".github/workflows/ci.yml", event: "pull_request",
    head_sha: pr.head.sha, head_repository: repo, head_commit: { tree_id: push.tree } };
  const step = { ...green, name: `Test merge ${merge}` };
  const job = { ...green, name: "Typecheck, test, and build", steps: [step] };
  const commit = { tree: { sha: push.tree }, parents: [pr.base, pr.head] };
  const previous = { ...green, path: ".github/workflows/pages.yml", head_sha: push.before };
  const responses = {
    "commits/release/pulls": [pr],
    "actions/runs?event=pull_request&head_sha=candidate&per_page=1": { workflow_runs: [run] },
    "actions/runs/42/jobs": { jobs: [job] },
    [`git/commits/${merge}`]: commit,
    "actions/runs?event=push&branch=main&head_sha=base&per_page=1": { workflow_runs: [previous] },
  };
  return { pr, run, job, step, commit, previous, get: path => responses[path] };
}

test("only a successful check of the exact rebased tree can replace the main check", () => {
  assert.deepEqual(plan(push, web, fixture().get), { check: false, publish: true });
  for (const change of [
    f => f.pr.merged_at = null, f => f.pr.merge_commit_sha = "other", f => f.pr.base.sha = "stale",
    f => f.run.head_repository = { full_name: "fork/app" }, f => f.run.path = "other.yml",
    f => f.run.event = "push", f => f.run.head_sha = "other", f => f.run.head_commit.tree_id = "other",
    f => f.run.conclusion = "failure", f => f.job.conclusion = "skipped", f => f.job.steps = [],
    f => f.step.conclusion = "skipped", f => f.commit.tree.sha = "different",
    f => f.commit.parents = [{ sha: push.before }, { sha: "other" }],
  ]) {
    const f = fixture();
    change(f);
    assert.equal(plan(push, web, f.get).check, true, String(change));
  }
});

test("an unrelated push skips publication only after a successful predecessor", () => {
  const files = ["ops/db-release.py", "AGENTS.md", "README.md", "integrations/chatgpt/README.md",
    "apps/web/src/oauth/README.md", "apps/web/tests/pages.test.mjs",
    "apps/backend/supabase/migrations/change.sql", "apps/backend/supabase/functions/recall-grade/index.ts"];
  const f = fixture();
  assert.deepEqual(plan(push, files, f.get), { check: false, publish: false });
  const direct = path => path.startsWith("commits/") ? [] : f.get(path);
  assert.deepEqual(plan(push, files, direct), { check: true, publish: false });
  for (const input of [...web, "package-lock.json", "unknown", "README.md.ts", "apps/backend/supabase/functions/_shared/public-config.json"]) {
    assert.deepEqual(plan(push, [...files, input], direct), { check: true, publish: true });
  }
  f.previous.conclusion = "cancelled";
  assert.equal(plan(push, files, f.get).publish, true);
});
