import assert from "node:assert/strict";
import { chromium } from "playwright-core";

// Exercise the built modules with WebKit's promise-based message interface.
// No browser sign-in, stored session, or real backend.
export async function checkMuffly(origin, remote) {
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  const owner = "55555555-5555-4555-8555-555555555555";
  const book = "audio-" + owner;
  let token = "first";
  const seen = [];
  let created;
  try {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 }, serviceWorkers: "block" });
    page.setDefaultTimeout(6000);
    await page.exposeFunction("host", ({ project, action }) => {
      assert.equal(project, remote);
      if (action === "identity") return { id: owner };
      assert.equal(action, "token");
      return token;
    });
    await page.addInitScript(() => {
      window.webkit = { messageHandlers: { muffly: { postMessage: window.host } } };
    });
    const rows = {
      account_profiles: { display_name: "Fixture", picture: null },
      tasks_read: { lists: [{ id: "private-list", kind: "private" }], tasks: [], focus: [], focusDay: "2026-01-01" },
      recall_study_home: { overall: { fresh: 0, learning: 0, longer: 0 }, categories: [], rounds: [],
        recalls: 0, actions: 0, today_recalls: 0, today_actions: 0, guided_finished_at: null, next_review_at: null },
      audiobook_library: [{ slug: book, owner_id: owner, title: "Synthetic book", parts: 1, mime: "audio/mp4" }],
      audiobook_editions: {},
      sites: [{ slug: "demo", title: "My site", owner_id: owner }],
    };
    await page.route("**/*", async route => {
      const request = route.request(), url = new URL(request.url());
      if (url.origin === origin) return route.continue();
      assert.equal(url.origin, remote);
      assert.ok(url.pathname.startsWith("/rest/v1/"));
      assert.ok(!url.href.includes(token));
      const headers = { "access-control-allow-origin": origin, "access-control-allow-headers": request.headers()["access-control-request-headers"] ?? "*" };
      if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers });
      const name = url.pathname.split("/").at(-1);
      seen.push([name, request.headers().authorization]);
      if (name === "tasks_create") {
        created = request.postDataJSON();
        return route.fulfill({ json: "event", headers });
      }
      if (name === "site_pages" && url.searchParams.has("path")) {
        return route.fulfill({ json: { title: "Demo", html: '<p>Private HTML</p><script>document.body.id="ran"</script>' }, headers });
      }
      await route.fulfill({ json: rows[name] ?? [], headers });
    });

    const open = path => page.goto(origin + "/#pages:" + path);
    await open("/tasks/?view=inbox");
    await page.getByRole("heading", { name: "Inbox" }).waitFor();
    await page.getByRole("button", { name: "Add task" }).waitFor();
    assert.equal(await page.locator(".topbar").count(), 0);
    assert.ok(seen.some(([name, auth]) => name === "tasks_read" && auth === "Bearer first"));
    token = "second";
    const refreshed = page.waitForResponse(response => response.url().endsWith("/tasks_read") && response.request().method() === "POST");
    await page.getByRole("button", { name: "Refresh", exact: true }).click();
    await refreshed;
    assert.ok(seen.some(([name, auth]) => name === "tasks_read" && auth === "Bearer second"));

    await open("/tasks/?edit=new");
    const dialog = page.getByRole("dialog", { name: "New task" });
    await dialog.getByLabel("Title").fill("A new task");
    await dialog.getByRole("button", { name: "Add task" }).click();
    await dialog.waitFor({ state: "hidden" });
    assert.equal(created.p_actor, owner);
    assert.equal(created.p_fields.title, "A new task");
    await open("/recall/");
    await page.getByRole("heading", { name: "Study library" }).waitFor();
    await open("/audiobooks/?book=" + book);
    await page.getByRole("heading", { name: "Synthetic book" }).waitFor();
    await open("/sites/");
    await page.getByRole("link", { name: "My site" }).click();
    const frame = page.frameLocator("iframe");
    await frame.getByText("Private HTML").waitFor();
    assert.equal(await page.locator("iframe").getAttribute("sandbox"), "");
    assert.equal(await frame.locator("body").getAttribute("id"), null);
    await open("/profile");
    await page.locator('input[autocomplete="nickname"]').waitFor();
    assert.equal(await page.getByLabel("Account name").inputValue(), "Fixture");
    assert.equal(await page.getByText("Sign out").count(), 0);
    assert.ok(!await page.evaluate(() => JSON.stringify(localStorage).includes("auth-token")));
    assert.ok(seen.every(([, auth]) => ["Bearer first", "Bearer second"].includes(auth)));
  } finally {
    await browser.close();
  }
}
