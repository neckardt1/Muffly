import { copyFile, mkdir, readFile, readdir, writeFile } from "node:fs/promises";
import { execFileSync } from "node:child_process";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";
import { loadPublicBuildConfig } from "../build-config.ts";
import { ownerDigest, sha256Hex } from "../src/oauth/flow.ts";

const webRoot = fileURLToPath(new URL("../", import.meta.url));
const require = createRequire(join(webRoot, "package.json"));
const vite = join(dirname(require.resolve("vite/package.json")), "bin", "vite.js");
const out = process.argv[2] ? resolve(process.env.INIT_CWD ?? process.cwd(), process.argv[2]) : resolve(webRoot, "../../_site");

// Validate before creating output, then refuse stale artifacts.
loadPublicBuildConfig();
const env = { ...process.env };
const prefix = env.MUFFLY_APP_ID_PREFIX;
if (prefix && !/^[A-Z0-9]{10}$/.test(prefix)) throw Error("Invalid Muffly App ID prefix.");
// Keep the existing synthetic pilot working during migration. Vite only receives its digest.
const legacyPilotId = env.RECALL_LEGACY_CANARY_USER_ID;
delete env.RECALL_LEGACY_CANARY_USER_ID;
if (!env.VITE_CANARY_USER_DIGEST && legacyPilotId) {
  env.VITE_CANARY_USER_DIGEST = await ownerDigest(legacyPilotId);
}
if (env.VITE_CANARY_USER_DIGEST && !sha256Hex.test(env.VITE_CANARY_USER_DIGEST)) {
  throw new Error("VITE_CANARY_USER_DIGEST must be a lowercase SHA-256 digest.");
}
await mkdir(out);
execFileSync(process.execPath, [vite, "build", "--emptyOutDir", "--outDir", out], { cwd: webRoot, stdio: "inherit", env });
await copyFile(join(webRoot, "404.html"), join(out, "404.html"));
// A direct universal link can enter here before any client-side router is running.
const entry = await readFile(join(out, "index.html"), "utf8");
for (const path of ["apps", "experience"]) {
  await mkdir(join(out, path));
  await writeFile(join(out, path, "index.html"), entry.replaceAll('"./', '"../'));
}
console.log("Built the apps SPA, GitHub Pages fallback, and OAuth consent page.");

// Claim only Muffly screens. Keep auth callbacks and fragment links in the browser.
if (prefix) {
  const paths = ["/", "/index.html", "/sites", "/sites/*", "/profile", "/profile/", "/settings/sharing", "/settings/sharing/"];
  for (const path of ["/apps", "/experience", "/tasks", "/recall", "/audiobooks", "/nounly", "/photos", "/photos/review", "/photos/activity", "/alarm"]) {
    paths.push(path, path + "/", path + "/index.html");
  }
  const details = [{
    appIDs: [prefix + ".com.neckardt.Muffly"],
    components: [
      { "#": "?*", exclude: true },
      { "?": { code: "?*" }, exclude: true },
      ...paths.map(path => ({ "/": path }))
    ]
  }];
  await mkdir(join(out, ".well-known"));
  await writeFile(join(out, ".well-known/apple-app-site-association"), JSON.stringify({ applinks: { details } }));
}

// Version the offline shell from Vite's hashed assets. No account responses enter this cache.
const assets = (await readdir(join(out, "assets"))).map(name => "assets/" + name);
const worker = await readFile(join(webRoot, "scripts/audiobooks-sw.js"), "utf8");
await writeFile(join(out, "audiobooks-sw.js"), worker.replace("__ASSETS__", JSON.stringify(assets)));
