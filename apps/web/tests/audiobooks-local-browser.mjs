// Run with a disposable local Supabase stack, CHROME_BIN and its local publishable key as argv[2].
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";
import { servePages } from "./serve-pages.mjs";

const local = "http://127.0.0.1:54321";
const fake = "https://bookslocalfixtureabc.supabase.co";
const key = process.argv[2];
assert.match(key,/^sb_publishable_/);
const tmp = await mkdtemp(join(tmpdir(),"books-browser-"));
const site = join(tmp,"site");
const run = randomUUID();
const password = randomUUID();
const email = n => run + n + "@example.com";
let files, origin, browser;
const button = (page,name) => page.getByRole("button",{name, exact:true});
const seek = page => button(page,"Forward 30 seconds").click();
const value = page => page.locator("audio").evaluate(el => el.currentTime);
const synced = page => page.waitForResponse(r => r.url().endsWith("/audiobook_sync") && r.ok() &&
  r.request().method() === "POST" && r.request().postDataJSON().p_entries.length > 0);

async function signIn(page,n) {
  await page.getByRole("link",{name:/^Account/}).click();
  await page.getByLabel("Email",{exact:true}).fill(email(n));
  await page.getByLabel("Password",{exact:true}).fill(password);
  const reply = page.waitForResponse(r=>r.url().includes("/auth/v1/token?grant_type=password"));
  await button(page,"Sign in").click();
  const session = await (await reply).json();
  assert.ok(session.user?.id);
  await page.getByText("Signed in",{exact:true}).waitFor();
  await button(page,"Apps").click();
  await page.getByRole("link",{name:"Audiobooks",exact:true}).click();
  await page.getByRole("heading",{name:"Audiobooks"}).waitFor();
  return session;
}

async function phone(n) {
  const context = await browser.newContext({ viewport:{width:375,height:667}, isMobile:true,hasTouch:true });
  const page = await context.newPage();
  page.setDefaultTimeout(15000);
  page.on("pageerror",e=>console.error(e.message));
  await page.route("**/*",async route=>{
    const url = new URL(route.request().url());
    if (url.origin === origin) return route.continue();
    if (url.origin !== fake || !await page.evaluate(()=>navigator.onLine).catch(()=>false)) return route.abort();
    const response = await route.fetch({url:local+url.pathname+url.search,maxRedirects:0});
    if (!response.ok()) console.error(url.pathname,response.status(),(await response.text()).slice(0,160));
    await route.fulfill({response});
  });
  await page.goto(origin);
  return {page,session:await signIn(page,n)};
}

try {
  for (const n of [1,2,3]) {
    const response = await fetch(local+"/auth/v1/signup",{method:"POST",headers:{apikey:key,"content-type":"application/json"},
      body:JSON.stringify({email:email(n),password})});
    assert.ok((await response.json()).access_token,"Use local auto-confirmed test accounts");
  }
  execFileSync(process.execPath,[fileURLToPath(new URL("../scripts/build-pages.mjs",import.meta.url)),site],
    {env:{...process.env,NECKARDT_APPS_SUPABASE_URL:fake,NECKARDT_APPS_SUPABASE_PUBLISHABLE_KEY:key}});
  const file = join(tmp,"Silence.mp3");
  execFileSync("ffmpeg",["-loglevel","error","-f","lavfi","-i","anullsrc","-t","180","-b:a","256k",file]);
  ({files,origin}=await servePages(site));
  browser = await chromium.launch({executablePath:process.env.CHROME_BIN});
  const {page:a,session:owner} = await phone(1);
  const {page:b} = await phone(2);
  const {page:c,session:third} = await phone(3);
  await a.locator('input[type=file]').setInputFiles(file);
  await button(a,"Play").waitFor();
  const slug = new URL(a.url()).searchParams.get("book");
  const headers = {apikey:key,authorization:"Bearer "+third.access_token,"content-type":"application/json"};
  const path = local + "/storage/v1/object/authenticated/audiobooks/" + owner.user.id + "/" + slug + "/0";
  const denied = async () => {
    assert.ok([400,403,404].includes((await fetch(path,{headers})).status));
    assert.equal((await fetch(local+"/rest/v1/rpc/audiobook_sync",{method:"POST",headers,
      body:JSON.stringify({p_user:third.user.id,p_slug:slug,p_entries:[]})})).status,403);
  };
  await denied();
  await Promise.all([synced(a),seek(a)]);
  await button(a,"Faster").click();
  await button(a,"Share Silence").click();
  await a.getByPlaceholder("name@example.com").fill(email(2));
  await button(a,"Share").click();
  await a.getByText("Viewer access granted.").waitFor();
  await denied();
  await b.reload();
  await b.locator(".book").click();
  await button(b,"Download to listen").click();
  await button(b,"Play").waitFor();
  await b.locator("article > .moment").getByText("00:30").waitFor();
  assert.equal(await value(b),0);
  await Promise.all([synced(b),b.locator("article > .moment").click()]);
  await Promise.all([synced(b),seek(b)]);
  await b.evaluate(async()=>{await navigator.serviceWorker.ready;});
  await b.context().setOffline(true);
  // Simulate a long trip where the normal session refresh cannot reach Auth.
  await b.evaluate(() => {
    const key = Object.keys(localStorage).find(k => k.endsWith("-auth-token"));
    const session = JSON.parse(localStorage.getItem(key));
    session.expires_at = 1;
    localStorage.setItem(key,JSON.stringify(session));
  });
  await b.reload();
  await b.getByText("Offline",{exact:true}).waitFor();
  await button(b,"Play").click();
  await b.waitForFunction(()=>document.querySelector("audio")?.currentTime>60.2);
  await button(b,"Pause").click();
  await seek(b);
  await b.reload();
  await b.waitForFunction(()=>document.querySelector("audio")?.currentTime>90);
  console.log("Private multipart upload, sharing, third-account denial, independent progress, offline playback and reload passed.");
  await Promise.all([synced(b),b.context().setOffline(false)]);
  await a.reload();
  await a.getByText("1.05×").waitFor();
  await a.locator("article > .moment").getByText(/01:3[0-4]/).waitFor();
  assert.equal(Math.round(await value(a)),30);
  await b.context().setOffline(true);
  await seek(b);
  await c.getByRole("link",{name:/^Account/}).click();
  await button(c,"Sign out").click();
  await c.getByLabel("Password",{exact:true}).waitFor();
  await signIn(c,2);
  await c.locator(".book").click();
  await button(c,"Download to listen").click();
  await c.waitForFunction(()=>document.querySelector("audio")?.currentTime>90);
  await Promise.all([synced(c),button(c,"Back 15 seconds").click()]);
  await Promise.all([synced(b),b.context().setOffline(false)]);
  await b.waitForFunction(()=>Math.floor(document.querySelector("audio")?.currentTime)>=75 && document.querySelector("audio").currentTime<80);
  await a.getByRole("link",{name:/^Account/}).click();
  await a.getByRole("link",{name:"Sharing"}).click();
  a.once("dialog",dialog=>dialog.accept());
  await a.getByRole("button",{name:/Remove access to Silence/}).click();
  await a.getByText("Viewer access removed.").waitFor();
  await b.reload();
  await b.getByRole("heading",{name:"Audiobooks"}).waitFor();
  assert.equal(await b.locator(".book").count(),0);
  console.log("Reconnect, speed, account switch, stale device, revocation passed.");
} finally {
  await browser?.close();
  files?.close();
  await rm(tmp,{recursive:true,force:true});
}
