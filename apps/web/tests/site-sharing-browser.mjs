import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { PGlite } from "@electric-sql/pglite";
import { chromium } from "playwright-core";
import { bootstrap } from "./paired-habit-browser.mjs";

// The built app uses its real password form, SDK and RPCs. This local transport
// supplies Auth identities and executes each data request with its SQL role.
export async function checkSiteSharing(origin, remote) {
  const db = new PGlite();
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  const base = origin + "/NeckardtApps";
  const users = new Map(), sessions = new Map(), writes = [];
  const password = "local-fixture-password";
  const functions = {
    claim_site_invitations: [], site_sharing_overview: [], muffly_shell: ["p_owner"],
    share_site_by_email: ["p_slug", "p_email", "p_known_viewer", "p_name"],
    revoke_site_viewer: ["p_slug", "p_viewer"],
    cancel_site_invitation: ["p_invitation"], revoke_site_recipient: ["p_viewer"],
  };

  async function account(email, confirmed = true) {
    const id = randomUUID();
    users.set(email, id);
    // GoTrue admin.createUser inserts the email identity before confirming the login.
    await db.query("insert into auth.users(id,email,raw_user_meta_data) values ($1,$2,$3)", [id, email, { email_verified: true }]);
    await db.query("insert into auth.identities values ($1,'email',$2,$3,now())", [id, email, { email_verified: false }]);
    if (confirmed) await db.query("update auth.users set email_confirmed_at=now() where id=$1", [id]);
    return id;
  }

  async function routeRequest(route) {
    const request = route.request(), url = new URL(request.url());
    if (url.origin === origin) return route.continue();
    if (url.origin !== remote) return route.abort();
    const headers = { "access-control-allow-origin": origin,
      "access-control-allow-headers": request.headers()["access-control-request-headers"] ?? "*" };
    if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers });
    if (url.pathname === "/auth/v1/token") {
      const { email, password: entered } = request.postDataJSON(), id = users.get(email);
      const confirmed = id && (await db.query("select email_confirmed_at from auth.users where id=$1", [id])).rows[0].email_confirmed_at;
      if (!confirmed || password !== entered) return route.fulfill({ status: 400, headers, json: { error: "Invalid login" } });
      const token = randomUUID(), session = randomUUID();
      sessions.set(token, { id, session });
      await db.query("insert into auth.sessions(id,user_id) values ($1,$2)", [session, id]);
      return route.fulfill({ headers, json: { access_token: token, refresh_token: randomUUID(), token_type: "bearer",
        expires_in: 3600, user: { id, email, aud: "authenticated" } } });
    }
    const actor = sessions.get(request.headers().authorization?.replace(/^Bearer /, ""));
    assert.ok(actor, url.pathname);
    try {
      const json = await db.transaction(async tx => {
        await tx.exec("set local role authenticated");
        await tx.query("select set_config('request.jwt.claim.sub',$1,true), set_config('request.jwt.claims',$2,true)",
          [actor.id, JSON.stringify({ sub: actor.id, session_id: actor.session, role: "authenticated", aud: "authenticated", is_anonymous: false })]);
        if (url.pathname === "/rest/v1/sites") return (await tx.query("select slug,title,owner_id from public.sites")).rows;
        if (url.pathname === "/rest/v1/site_pages") {
          const slug = url.searchParams.get("site_slug").slice(3);
          return url.searchParams.has("path")
            ? (await tx.query("select title,html from public.site_pages where site_slug=$1 and path=$2",
              [slug, url.searchParams.get("path").slice(3)])).rows
            : (await tx.query("select path,title from public.site_pages where site_slug=$1", [slug])).rows;
        }
        if (url.pathname === "/rest/v1/account_profiles" || url.pathname === "/rest/v1/site_links") return [];
        const name = url.pathname.split("/").pop(), columns = functions[name];
        assert.ok(columns && url.pathname === "/rest/v1/rpc/" + name, url.pathname);
        const args = request.postDataJSON();
        if (name === "share_site_by_email") writes.push(args);
        const sql = name === "site_sharing_overview" ? "select to_jsonb(public.site_sharing_overview()) as result"
          : "select public." + name + "(" + columns.map((_, i) => "$" + (i + 1)).join(",") + ") as result";
        const { rows } = await tx.query(sql, columns.map(key => args[key] ?? null));
        return rows[0].result;
      });
      return route.fulfill({ json: json ?? null, headers });
    } catch (error) {
      if (!error.code) throw error;
      return route.fulfill({ status: error.code === "42501" ? 403 : 400, json: { code: error.code, message: error.message }, headers });
    }
  }

  async function pageAt(path) {
    const page = await browser.newPage();
    await page.routeWebSocket("**/*", socket => socket.close());
    await page.route("**/*", routeRequest);
    await page.goto(base + path);
    return page;
  }
  async function signIn(page, email) {
    await page.getByLabel("Email", { exact: true }).fill(email);
    await page.getByLabel("Password").fill(password);
    await page.getByRole("button", { name: "Sign in", exact: true }).click();
  }
  async function panel(page, title) {
    await page.goto(base + "/sites");
    await page.getByRole("button", { name: "Share " + title }).click();
    return page.getByRole("region", { name: "Sharing for " + title });
  }
  async function share(form, email, expected) {
    await form.getByLabel("Recipient’s login email").fill(email);
    await form.getByRole("button", { name: "Share", exact: true }).click();
    await form.getByRole("status").filter({ hasText: expected }).waitFor();
    await form.getByRole("button", { name: "Share", exact: true, disabled: false })
      .waitFor({ state: "hidden" }); // Empty field after completion disables Share.
  }
  async function settings(page) {
    await page.getByRole("link", { name: "Account", exact: true }).click();
    await page.getByRole("link", { name: "Sharing", exact: true }).click();
    await page.getByRole("heading", { name: "Sharing", exact: true }).waitFor();
  }
  async function confirm(page, button, accept = true) {
    page.once("dialog", dialog => accept ? dialog.accept() : dialog.dismiss());
    await button.click();
  }
  const unavailable = page => page.getByRole("heading", { name: "Page unavailable" }).waitFor();

  try {
    await bootstrap(db);
    await db.exec(`alter table auth.users add email text, add email_confirmed_at timestamptz, add deleted_at timestamptz,
      add raw_user_meta_data jsonb, add email_change text;
      create table auth.identities(user_id uuid, provider text, email text, identity_data jsonb, updated_at timestamptz);
      create table auth.sessions(id uuid primary key, user_id uuid, oauth_client_id uuid, not_after timestamptz);`);
    const owner = await account("owner@example.test"), other = await account("other@example.test");
    const known = "garden-reader@example.test", newcomer = "future@example.test", canceled = "canceled@example.test";
    const viewer = await account(known);
    await db.query("insert into public.account_profiles(user_id,display_name) values ($1,'Private profile name')", [viewer]);
    for (const [slug, title, id] of [["garden","Garden",owner],["atlas","Atlas",owner],["works","Works",owner],["notes","Notes",other]]) {
      await db.query("insert into public.sites values ($1,$2,$3)", [slug,title,id]);
      await db.query("insert into public.site_pages values ($1,'',$2,$3)", [slug,title,`<p>Inside ${title}</p>`]);
    }
    await db.exec("insert into public.site_pages values ('atlas','maps','Maps','<p>Inside maps</p>')");
    const own = await pageAt("/sites"), second = await pageAt("/sites"), reader = await pageAt("/sites/garden");
    await signIn(own, "owner@example.test");
    await signIn(second, "other@example.test");
    await signIn(reader, known);
    await unavailable(reader);

    let form = await panel(own, "Garden");
    const field = form.getByLabel("Recipient’s login email");
    await field.fill(known);
    assert.equal(await form.getByRole("list", { name: "Known recipients" }).count(), 0);
    assert.equal(writes.length, 0);
    await share(form, known, "Viewer access granted.");
    assert.deepEqual(writes, [{ p_slug: "garden", p_email: known }]);
    await field.fill("garden-reader");
    await form.getByRole("list", { name: "Known recipients" }).getByRole("button", { name: known, exact: true }).waitFor();
    await share(form, `Garden guest <${known.toUpperCase()}>`, "Viewer access granted.");
    await reader.reload();
    await reader.frameLocator("iframe").getByText("Inside Garden").waitFor();
    await reader.goto(base + "/sites");
    await reader.getByRole("link", { name: "Garden", exact: true }).waitFor();
    assert.equal(await reader.getByRole("button", { name: "Share Garden" }).count(), 0);
    assert.equal(await reader.getByRole("link", { name: "Atlas", exact: true }).count(), 0);

    form = await panel(own, "Atlas");
    await form.getByLabel("Recipient’s login email").fill("garden guest");
    await form.getByRole("list", { name: "Known recipients" }).getByRole("button", { name: "Garden guest " + known }).click();
    assert.equal(writes.length, 2);
    await form.getByRole("button", { name: "Share", exact: true }).click();
    await form.getByText("Viewer access granted.").waitFor();
    assert.equal(writes[2].p_known_viewer, viewer);
    const otherForm = await panel(second, "Notes");
    await otherForm.getByLabel("Recipient’s login email").fill("garden-reader");
    assert.equal(await otherForm.getByRole("list", { name: "Known recipients" }).count(), 0);
    await share(otherForm, known, "Viewer access granted.");

    await share(form, newcomer, "Share saved as pending.");
    await share(form, newcomer.toUpperCase(), "Share saved as pending.");
    await share(form, canceled, "Share saved as pending.");
    const future = await pageAt("/sites/atlas/maps");
    await signIn(future, newcomer);
    await future.getByRole("alert").filter({ hasText: "Sign-in failed" }).waitFor();
    await future.getByText(/Ask the beta administrator/).waitFor();
    const futureId = await account(newcomer, false);
    await signIn(future, newcomer);
    await future.getByRole("alert").filter({ hasText: "Sign-in failed" }).waitFor();
    await share(form, newcomer, "Share saved as pending.");
    await second.goto(base + "/sites/atlas/maps");
    await unavailable(second);
    await settings(own);
    let person = own.getByRole("region", { name: "Garden guest" });
    await person.waitFor();
    assert.equal(await person.count(), 1);
    await person.getByRole("link", { name: "Garden" }).waitFor();
    await person.getByRole("link", { name: "Atlas" }).waitFor();
    assert.equal(await own.getByText("Private profile name").count(), 0);
    await own.getByRole("region", { name: newcomer }).getByText(/Pending/).waitFor();
    await confirm(own, own.getByRole("button", { name: "Cancel invitation to Atlas for " + canceled }));
    await own.getByText("Invitation canceled.").waitFor();
    await account(canceled);
    const noInvite = await pageAt("/sites/atlas/maps");
    await signIn(noInvite, canceled);
    await unavailable(noInvite);

    await db.query("update auth.users set email_confirmed_at=now() where id=$1", [futureId]);
    await share(await panel(own, "Atlas"), newcomer, "Share saved as pending.");
    assert.equal((await db.query("select count(*)::int as n from public.site_viewers where site_slug='atlas' and viewer_id=$1", [futureId])).rows[0].n, 0);
    // The same verified person can have a current grant and an earlier pending site.
    const works = await panel(own, "Works");
    await share(works, newcomer, "Viewer access granted.");
    await settings(own);
    const mixed = own.getByRole("region", { name: newcomer });
    await mixed.waitFor();
    assert.equal(await mixed.count(), 1);
    await mixed.getByRole("link", { name: "Works" }).waitFor();
    await mixed.getByRole("link", { name: "Atlas" }).waitFor();
    await mixed.getByText(/Pending/).waitFor();
    const verified = await pageAt("/sites/atlas/maps");
    await signIn(verified, newcomer);
    await verified.frameLocator("iframe").getByText("Inside maps").waitFor();
    assert.equal(new URL(verified.url()).pathname, "/NeckardtApps/sites/atlas/maps");
    await verified.goto(base + "/sites/garden");
    await unavailable(verified);
    await own.reload();
    await own.getByRole("region", { name: newcomer }).getByText(/Atlas · Viewer/).waitFor();

    person = own.getByRole("region", { name: "Garden guest" });
    const removeGarden = person.getByRole("button", { name: "Remove access to Garden for Garden guest" });
    await confirm(own, removeGarden, false);
    await person.getByRole("link", { name: "Garden" }).waitFor();
    await confirm(own, removeGarden);
    await own.getByText("Viewer access removed.").waitFor();
    await reader.goto(base + "/sites/garden");
    await unavailable(reader);
    await reader.goto(base + "/sites/atlas/maps");
    await reader.frameLocator("iframe").getByText("Inside maps").waitFor();
    const regrant = await panel(own, "Garden");
    await share(regrant, known, "Viewer access granted.");
    await settings(own);
    await confirm(own, person.getByRole("button", { name: "Remove all access" }));
    await own.getByText("Access to all your shared sites and books removed.").waitFor();
    await reader.reload();
    await unavailable(reader);
    await reader.goto(base + "/sites/garden");
    await unavailable(reader);
    await reader.goto(base + "/sites/notes");
    await reader.frameLocator("iframe").getByText("Inside Notes").waitFor();
    const legacyEmail = "legacy@example.test", legacyForm = await panel(own, "Garden");
    await share(legacyForm, legacyEmail, "Share saved as pending.");
    const legacyId = await account(legacyEmail);
    await db.query("insert into public.site_viewers values ('garden',$1)", [legacyId]);
    await settings(own);
    const legacy = own.getByRole("region", { name: legacyEmail });
    await confirm(own, legacy.getByRole("button", { name: "Remove access to Garden for " + legacyEmail }));
    await own.getByText("Viewer access removed.").waitFor();
    const former = await pageAt("/sites/garden");
    await signIn(former, legacyEmail);
    await unavailable(former);

    // An older Settings tab can confirm bulk revocation after another tab
    // removed the last active site. Its remaining pending site must stay revoked.
    const delayed = "delayed@example.test";
    await share(await panel(own, "Garden"), delayed, "Share saved as pending.");
    const delayedId = await account(delayed);
    await db.query("insert into public.site_viewers values ('works',$1)", [delayedId]);
    await settings(own);
    const oldGroup = own.getByRole("region", { name: delayed });
    await oldGroup.getByRole("link", { name: "Works" }).waitFor();
    const sameOwner = await pageAt("/profile");
    await signIn(sameOwner, "owner@example.test");
    await sameOwner.getByRole("link", { name: "Sharing", exact: true }).click();
    await confirm(sameOwner, sameOwner.getByRole("button", { name: "Remove access to Works for " + delayed }));
    await sameOwner.getByText("Viewer access removed.").waitFor();
    await confirm(own, oldGroup.getByRole("button", { name: "Remove all access" }));
    await own.getByText("Access to all your shared sites and books removed.").waitFor();
    const delayedReader = await pageAt("/sites/garden");
    await signIn(delayedReader, delayed);
    await unavailable(delayedReader);

    const changed = "changed@example.test", oldLogin = "previous@example.test", previous = await account(oldLogin);
    await db.query("update auth.users set email_change=$1 where id=$2", [changed, previous]);
    await share(await panel(own, "Works"), changed, "Share saved as pending.");
    const changedReader = await pageAt("/sites/works");
    await signIn(changedReader, oldLogin);
    await unavailable(changedReader);
    const remembered = await panel(own, "Works");
    await remembered.getByLabel("Recipient’s login email").fill("garden");
    await remembered.getByRole("list", { name: "Known recipients" }).getByText(known).click();
    // An old suggestion must never authorize a different account that acquired its address.
    await db.query("update auth.users set email='moved@example.test' where id=$1", [viewer]);
    await account(known);
    await remembered.getByRole("button", { name: "Share", exact: true }).click();
    await remembered.getByRole("alert").waitFor();
    assert.deepEqual((await db.query("select viewer_id from public.site_viewers where site_slug='works'")).rows, [{ viewer_id: futureId }]);
  } finally { await browser.close(); await db.close(); }
}
