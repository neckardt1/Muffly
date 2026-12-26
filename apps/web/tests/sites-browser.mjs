import assert from "node:assert/strict";
import { chromium } from "playwright-core";
import { checkSuiteNavigation, checkTaskActions, phones } from "./mobile-layout.mjs";

export async function checkSiteAndTaskRoutes(origin, remote) {
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  try {
    const page = await browser.newPage({ hasTouch: true });
    await page.addInitScript(key => {
      if (window !== window.top) return;
      localStorage.setItem(key, JSON.stringify({ access_token: "fixture", refresh_token: "fixture", token_type: "bearer",
        expires_at: Math.floor(Date.now() / 1000) + 3600, user: { id: "fixture-owner", aud: "authenticated" } }));
    }, "sb-" + new URL(remote).hostname.split(".")[0] + "-auth-token");
    const external = [];
    const destination = "https://chatgpt.com/dots?id=synthetic~profile";
    await page.context().route("https://chatgpt.com/**", route => {
      assert.equal(route.request().url(), destination);
      assert.equal(route.request().headers().referer, undefined);
      return route.fulfill({ body: "Synthetic return link", contentType: "text/plain" });
    });
    await page.route("**/*", async route => {
      const request = route.request(), url = new URL(request.url());
      if (url.origin === origin) return route.continue();
      if (url.origin !== remote) { external.push(url.href); return route.abort(); }
      const headers = { "access-control-allow-origin": origin, "access-control-allow-headers": request.headers()["access-control-request-headers"] ?? "*" };
      if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers });
      assert.equal(request.headers().authorization, "Bearer fixture");
      if (url.pathname.endsWith("/account_profiles")) {
        return route.fulfill({ json: [{display_name: "", picture: null, dot_url: destination}], headers });
      }
      const path = url.searchParams.get("path");
      const html = '<p>Private content</p><img src="https://fixture.invalid/image"><script>document.body.dataset.executed="yes"</script>';
      const rows = (url.pathname.endsWith("site_links") || url.pathname.endsWith("/sites")) ? [] : path === "eq.trips/packing"
        ? [{ title: "Packing", html }] : [{ path: "", title: "Home" }, { path: "trips/packing", title: "Packing" }];
      await route.fulfill({ json: rows, headers });
    });
    const href = origin + "/NeckardtApps/sites/family/trips/packing";
    await page.goto(href);
    const frame = page.frameLocator("iframe");
    await frame.getByText("Private content").waitFor();
    assert.equal(await page.locator("iframe").getAttribute("sandbox"), "");
    assert.equal(await frame.locator("body").getAttribute("data-executed"), null);
    assert.deepEqual(external, []);
    assert.equal(await page.getByRole("navigation", { name: "Site navigation" }).getByRole("link", { name: "Home", exact: true }).getAttribute("href"), "/NeckardtApps/sites/family");
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkSuiteNavigation(page, "Sites");
      await page.evaluate(() => window.scrollTo(0, document.body.scrollHeight));
      await checkSuiteNavigation(page, "Sites");
    }
    await page.getByRole("button", { name: "Apps", exact: true }).tap();
    const popup = page.waitForEvent("popup");
    await page.getByRole("link", { name: "Dot ↗" }).tap();
    const dot = await popup;
    await dot.getByText("Synthetic return link").waitFor();
    assert.equal(await dot.evaluate(() => window.opener), null);
    await dot.close();
    await frame.getByText("Private content").waitFor();
    await page.getByRole("link", { name: "Sites home" }).click();
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkSuiteNavigation(page, "Sites");
    }
    await page.goBack();
    await frame.getByText("Private content").waitFor();
    await page.setViewportSize({ width: 1280, height: 800 });
    await page.getByRole("link", { name: "Sites home" }).click();
    assert.equal(new URL(page.url()).pathname, "/NeckardtApps/sites");
    await page.goBack();
    await frame.getByText("Private content").waitFor();
    // Follow the shared switcher from a nested site into the signed-in Tasks UI.
    await page.route("**/rest/v1/rpc/tasks_read", route => route.fulfill({ json: {
      lists: [{ id: "private-list", kind: "private" }, { id: "shared-list", kind: "household" }],
      tasks: [], focus: [], focusDay: "2026-01-01",
    } }));
    await page.setViewportSize(phones[0]);
    await page.getByRole("button", { name: "Apps", exact: true }).tap();
    await page.getByRole("dialog", { name: "Apps" }).getByRole("link", { name: "Tasks" }).tap();
    await page.getByRole("button", { name: "Add task" }).waitFor();
    await checkTaskActions(page);
    await checkTaskRefresh(page, remote);
    for (const size of phones) {
      await page.setViewportSize(size);
      await checkSuiteNavigation(page);
    }
  } finally { await browser.close(); }
}

async function checkTaskRefresh(page, remote) {
  const tasks = ["One", "Two", "Three"].map(title => ({ title, id: title, listId: "private-list", version: 1,
    plannedDate: "2020-01-01", plannedTime: null, deadlineDate: null, deadlineTime: null,
    showAfterDate: null, showAfterTime: null, showAfterAt: null }));
  const slow = Promise.withResolvers(), first = Promise.withResolvers(), second = Promise.withResolvers();
  let reads = 0, denied = false;
  const changes = [];
  await page.route("**/rest/v1/rpc/tasks_*", async route => {
    const request = route.request(), name = new URL(request.url()).pathname.split("/").at(-1);
    if (request.method() !== "POST") return route.fallback();
    const fail = code => route.fulfill({ status: 400, json: { code, message: "Fixture" } });
    if (name === "tasks_change") {
      const { p_task, p_action, p_version } = request.postDataJSON();
      changes.push([p_task, p_action, p_version]);
      if (p_task === "One") {
        await first.promise;
        return route.fulfill({ json: "first-event" });
      }
      await second.promise;
      return fail("PT409");
    }
    if (name === "tasks_undo") {
      assert.equal(request.postDataJSON().p_event, "first-event");
      return route.fulfill({ status: 204 });
    }
    if (name !== "tasks_read") return route.fallback();
    const read = ++reads;
    if (read === 2) await slow.promise;
    if (read === 3) return fail("offline");
    if (denied) return fail("42501");
    return route.fulfill({ json: { lists: [{ id: "private-list", kind: "private" }], tasks, focus: [], focusDay: "2026-01-01" } });
  });
  const refresh = page.getByRole("button", { name: "Refresh", exact: true });
  const box = title => page.getByRole("checkbox", { name: "Complete " + title });
  const read = request => request.url().endsWith("/tasks_read") && request.method() === "POST";
  await refresh.click();
  await box("One").waitFor();
  const started = page.waitForRequest(read);
  await refresh.click();
  await started;
  await box("One").click();
  await box("One").waitFor({ state: "hidden" });
  // The desktop menu extends beyond its row. Moving to an option must keep it clickable.
  const mobile = page.viewportSize();
  await page.setViewportSize({ width: 1280, height: 800 });
  const row = page.getByRole("listitem", { name: "Two" });
  await row.hover();
  await row.getByRole("button", { name: "More actions" }).click();
  await page.getByRole("menuitem", { name: "Complete task" }).click();
  await box("Two").waitFor({ state: "hidden" });
  await page.setViewportSize(mobile);
  assert.ok(await box("Three").isEnabled());
  first.resolve();
  const undo = page.getByRole("button", { name: "Undo" });
  await undo.waitFor();
  assert.equal(reads, 2, "An overlapping write is still pending");
  second.resolve();
  await page.getByText(/Couldn’t refresh Tasks/).waitFor();
  const stale = page.waitForResponse(response => read(response.request()));
  slow.resolve();
  await (await stale).finished();
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  assert.deepEqual(changes, [["One", "completed", 1], ["Two", "completed", 1]]);
  assert.equal(reads, 3, "Both writes share one refresh");
  assert.equal(await box("One").count(), 0, "An older refresh cannot restore a successful completion");
  assert.ok(await box("Two").isEnabled(), "Only the failed change rolled back");
  await undo.click();
  await box("One").waitFor();
  assert.equal(await page.getByText(/Couldn’t refresh Tasks/).count(), 0);

  const day = new Intl.DateTimeFormat("sv-SE", { timeZone: "America/Los_Angeles" }).format(new Date());
  await page.route("**/rest/v1/rpc/daily_home", route => {
    if (route.request().method() !== "POST") return route.fallback();
    assert.equal(route.request().postDataJSON().p_owner, "fixture-owner");
    reads++;
    if (denied) return route.fulfill({ status: 403, json: { code: "42501", message: "Fixture" } });
    return route.fulfill({ json: {
      day, state: "prepared", updated_at: null, practice: {status: "empty", round_id: null},
      actions: [{ id:"pick", kind:"task", target:"One", title:"One", status:"ready", version:1 }],
      urgent_tasks: [], fallback_tasks: []
    } });
  });
  await page.getByRole("link", { name: "Home", exact: true }).tap();
  await page.getByRole("heading", { name: "Today", exact:true }).waitFor();
  const pick = page.getByRole("button", { name: "Complete One", exact:true });
  await pick.waitFor();
  const before = reads;
  denied = true;
  await page.evaluate(() => {
    window.dispatchEvent(new Event("focus"));
    document.dispatchEvent(new Event("visibilitychange"));
  });
  await page.getByText(/Couldn’t load today’s plan/).waitFor();
  assert.equal(reads, before + 1);
  assert.equal(await pick.count(), 0, "Access denial clears private rows");
  assert.equal(await page.evaluate(url => localStorage.getItem("daily.home." + url + ".fixture-owner"),remote),null);
}
