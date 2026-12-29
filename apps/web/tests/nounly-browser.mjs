// NOUNLY_PAGE optionally points to the private output of ops/prepare-nounly.py.
// Only synthetic accounts and progress. Never send test data to a real service.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { chromium } from "playwright-core";

export async function checkNounly(origin, remote) {
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  try {
    const page = await browser.newPage({ viewport:{width:390,height:844}, colorScheme:"light", serviceWorkers:"block" });
    page.setDefaultTimeout(5000);
    const auth = "sb-"+new URL(remote).hostname.split(".")[0]+"-auth-token";
    let rows = [];
    await page.route("**/*", async route=>{
      const request = route.request(), url = new URL(request.url());
      if (url.origin===origin) return route.continue();
      if (url.origin!==remote) return route.abort();
      const headers = {"access-control-allow-origin":origin,
        "access-control-allow-headers":request.headers()["access-control-request-headers"]??"*"};
      if (request.method()==="OPTIONS") return route.fulfill({status:204,headers});
      if (url.pathname.endsWith("/site_pages")) {
        assert.equal(url.searchParams.get("site_slug"),"eq.nounly-practice-v3");
        assert.equal(request.headers().authorization,"Bearer fixture");
        return route.fulfill({headers,json:rows});
      }
      return route.fulfill({headers,json:[]});
    });
    await page.goto(origin+"/apps/");
    await page.getByRole("link",{name:"Nounly",exact:true}).click();
    await page.getByLabel("Email",{exact:true}).waitFor();
    const login = async id=>{
      await page.evaluate(({auth,id})=>localStorage.setItem(auth,JSON.stringify({
        access_token:"fixture",refresh_token:"fixture",token_type:"bearer",
        expires_at:Math.floor(Date.now()/1000)+3600,user:{id,aud:"authenticated"}
      })),{auth,id});
      await page.reload();
    };
    await login("first");
    await page.getByText(/hasn’t been shared/).waitFor();
    rows = [{html:"<script>throw Error()</script>"}];
    await page.getByText("Retry").click();
    await page.getByText("Couldn’t open Nounly.").waitFor();
    assert.equal(await page.locator("iframe").count(),0);
    if (!process.env.NOUNLY_PAGE) return;
    rows = [{html:await readFile(process.env.NOUNLY_PAGE,"utf8")}];
    await page.getByText("Retry").click();
    const quiz = page.frameLocator('iframe[title="Nounly"]');
    const click = name=>quiz.locator('[data-action="'+name+'"]:visible').first().click();
    await quiz.getByLabel(/Question 1 of 160/).waitFor();
    const checkViewport = async () => {
      assert.ok(await page.evaluate(() => {
        window.scrollTo(0, 500);
        const frame = document.querySelector('iframe[title="Nounly"]').getBoundingClientRect();
        const dock = document.querySelector(".topbar");
        return scrollY === 0 && frame.top === 0 && frame.bottom === (dock?.getBoundingClientRect().top ?? innerHeight);
      }), "Only quiz content should scroll, with room for the web dock only when present");
    };
    await checkViewport();
    await click("toggle");
    await click("no");
    await quiz.locator(".examples").waitFor();
    await quiz.locator(".say").waitFor();
    await click("next");
    await click("skip");
    await quiz.getByLabel(/Question 3 of 160/).waitFor();
    await click("jump");
    await quiz.locator("#jumpIndex").fill("160");
    const cardColor = () => quiz.locator("#card").evaluate(card => getComputedStyle(card).backgroundColor);
    const light = await cardColor();
    await page.emulateMedia({colorScheme:"dark"});
    await page.waitForFunction(() => matchMedia("(prefers-color-scheme: dark)").matches);
    assert.notEqual(await cardColor(),light);
    assert.equal(await quiz.locator("#jumpIndex").inputValue(),"160");
    await quiz.locator("#jumpIndex").press("Enter");
    await quiz.getByLabel(/Question 160 of 160/).waitFor();
    await page.reload();
    await quiz.getByLabel(/Question 160 of 160/).waitFor();
    const download = page.waitForEvent("download");
    await click("export");
    const report = JSON.parse(await readFile(await (await download).path(),"utf8"));
    assert.equal(report.summary.answered,1);
    assert.equal(report.rankedMisses.length,1);
    await click("close");
    await click("progress");
    await click("mistakes");
    await quiz.locator("#practice").getByText("Missed questions").waitFor();
    await click("return");
    await click("saved");
    await click("bookmarked");
    await quiz.locator("#practice").getByText("Saved questions").waitFor();
    await login("second");
    await quiz.getByLabel(/Question 1 of 160/).waitFor();
    assert.equal(await quiz.locator("#savedCount").isVisible(),false);
    await page.addInitScript(()=>{
      if (window===window.top) window.webkit={messageHandlers:{muffly:{
        postMessage:async ({action})=>action==="identity"?{id:"first"}:"fixture"
      }}};
    });
    await page.goto(origin+"/#pages:/nounly/");
    await quiz.locator("#practice").getByText("Saved questions").waitFor();
    assert.equal(await page.locator(".topbar").count(),0);
    await checkViewport();
    await click("jump");
    await quiz.locator("#jumpIndex").fill("1");
    await page.setViewportSize({width:390,height:460});
    await checkViewport();
    assert.equal(await quiz.locator("#jumpIndex").inputValue(),"1");
    await page.setViewportSize({width:390,height:844});
    await checkViewport();
    await click("close");
    await click("progress");
    await quiz.locator('dialog [data-action="export"]').click();
    await quiz.locator("#rawReport").waitFor();
    assert.equal(JSON.parse(await quiz.locator("#rawReport").inputValue()).summary.answered,1);
  } finally { await browser.close(); }
}
