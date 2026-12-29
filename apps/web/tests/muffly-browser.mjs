import assert from "node:assert/strict";
import { chromium } from "playwright-core";

// Exercise the built modules with WebKit's promise-based message interface.
// No browser sign-in, stored session, or real backend.
export async function checkMuffly(origin, remote) {
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  const owner = "55555555-5555-4555-8555-555555555555";
  const book = "audio-" + owner;
  const legacy = "audio-legacy-fixture";
  let delayLegacySync = false;
  const fetched = [];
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
      Object.defineProperty(navigator,"connection",{value:Object.assign(new EventTarget(),{type:"unknown"})});
      window.webkit = { messageHandlers: { muffly: { postMessage: window.host } } };
    });
    const rows = {
      account_profiles: { display_name: "Fixture", picture: null, dot_url: null },
      tasks_read: { lists: [{ id: "private-list", kind: "private" }], tasks: [], focus: [], focusDay: "2026-01-01" },
      recall_study_home: { overall: { fresh: 0, learning: 0, longer: 0 }, categories: [], rounds: [],
        recalls: 0, actions: 0, today_recalls: 0, today_actions: 0, guided_finished_at: null, next_review_at: null },
      audiobook_library: [{ slug: book, household:true, owner_id: owner, title: "Synthetic book", parts: 1, mime: "audio/mp4" }],
      audiobook_editions: { [book]: { status: "ready", segments:
        ["Preface","Preface","Part One: Sea","Tides"].map((title,i) =>
          ({ title, seconds: [90,90,4,200][i], paths: [String(i)] })) } },
      sites: [{ slug: "demo", title: "My site", owner_id: owner }],
    };
    const firstTasks = Promise.withResolvers();
    await page.route("**/*", async route => {
      const request = route.request(), url = new URL(request.url());
      if (url.origin === origin) return route.continue();
      assert.equal(url.origin, remote);
      if (url.pathname.startsWith("/storage/v1/object/")) {
        const headers = {"access-control-allow-origin":origin,"access-control-allow-headers":request.headers()["access-control-request-headers"]??"*"};
        if (request.method()==="OPTIONS") return route.fulfill({status:204,headers});
        fetched.push(url.pathname.split("/").at(-1));
        if (url.pathname.endsWith("silent0")) {
          const wave=Buffer.alloc(720044,128);
          for (const [i,str] of [[0,"RIFF"],[8,"WAVEfmt "],[36,"data"]]) wave.write(str,i);
          for (const [i,v] of [[4,720036],[16,16],[24,8000],[28,8000],[40,720000]]) wave.writeUInt32LE(v,i);
          for (const [i,v] of [[20,1],[22,1],[32,1],[34,8]]) wave.writeUInt16LE(v,i);
          return route.fulfill({headers,body:wave});
        }
        return route.fulfill({headers,body:Buffer.alloc(1000)});
      }
      assert.ok(url.pathname.startsWith("/rest/v1/"));
      assert.ok(!url.href.includes(token));
      const headers = { "access-control-allow-origin": origin, "access-control-allow-headers": request.headers()["access-control-request-headers"] ?? "*" };
      if (request.method() === "OPTIONS") return route.fulfill({ status: 204, headers });
      const name = url.pathname.split("/").at(-1);
      seen.push([name, request.headers().authorization]);
      if (name === "account_profiles" && request.method() === "POST") {
        const saved = request.postDataJSON();
        assert.deepEqual(Object.keys(saved).sort(), ["dot_url", "user_id"]);
        assert.equal(saved.user_id, owner);
        rows.account_profiles.dot_url = saved.dot_url;
      }
      if (name === "audiobook_trial") {
        const data = request.postDataJSON();
        const edition = rows.audiobook_editions[book];
        const start = edition.trial.status==="available";
        assert.deepEqual(data,{p_user:owner,p_slug:book,p_first:4,p_action:start?"start":"stop"});
        edition.trial.status=start?"active":"stopped";
        edition.trial.can_manage=start;
        return route.fulfill({status:204,headers});
      }
      if (name === "audiobook_sync") {
        if (request.postDataJSON().p_slug === legacy && delayLegacySync) {
          await new Promise(resolve=>setTimeout(resolve,1000));
        }
        if (request.postDataJSON().p_slug !== book) return route.fulfill({json:[],headers});
        const {p_entries,p_user} = request.postDataJSON();
        assert.equal(p_user,owner);
        rows.audiobook_sync ??= [{listener:"peer",label:"Alex",seconds:35,at_ms:2000},
          {listener:"peer",label:"Alex",seconds:80,at_ms:1000}];
        for (const entry of p_entries) rows.audiobook_sync.unshift({...entry,listener:owner,label:"You"});
        return route.fulfill({json:rows.audiobook_sync,headers});
      }
      if (name === "tasks_read") await firstTasks.promise;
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
    await page.getByText("Loading tasks…").waitFor();
    const tabs = page.getByRole("navigation", { name: "Task views" });
    const addTask = page.getByRole("button", { name: "Add task", exact: true });
    const loadingTabs = await tabs.boundingBox();
    assert.ok(await addTask.isDisabled());
    firstTasks.resolve();
    await page.getByText("No unscheduled tasks in your Private list.").waitFor();
    assert.ok(await addTask.isEnabled());
    assert.equal(await page.locator(".topbar").count(), 0);
    const dock = await page.locator(".tasks-heading-actions").boundingBox();
    assert.equal(dock.y + dock.height, page.viewportSize().height, "Tasks meets the native dock without a second web navigation inset");
    assert.deepEqual(await tabs.boundingBox(), loadingTabs, "Task tabs stay put when Add becomes available");
    assert.ok(seen.some(([name, auth]) => name === "tasks_read" && auth === "Bearer first"));
    token = "second";
    const refreshed = page.waitForResponse(response => response.url().endsWith("/tasks_read") && response.request().method() === "POST");
    await page.getByRole("button", { name: "Refresh", exact: true }).click();
    await refreshed;
    assert.ok(seen.some(([name, auth]) => name === "tasks_read" && auth === "Bearer second"));

    await open("/tasks/?edit=new");
    const dialog = page.getByRole("dialog", { name: "New task" });
    await dialog.getByLabel("Title").fill("A new task");
    const date = await dialog.getByLabel("Planned date").boundingBox();
    const time = await dialog.getByLabel("Planned time").boundingBox();
    assert.ok(date.x + date.width < time.x && time.x + time.width <= page.viewportSize().width);
    await dialog.getByRole("button", { name: "Add task" }).click();
    await dialog.waitFor({ state: "hidden" });
    assert.equal(created.p_actor, owner);
    assert.equal(created.p_fields.title, "A new task");
    await open("/recall/");
    await page.getByRole("heading", { name: "Study library" }).waitFor();
    // Reuse previously cached silent audio. No Storage requests should be necessary.
    await page.evaluate(async ({ remote, owner, book }) => {
      const cache = await caches.open("books:" + remote + ":" + owner);
      for (const [i,seconds] of [90,90,4,200].entries()) {
        const bytes = new Uint8Array(44 + seconds*8000).fill(128);
        const view = new DataView(bytes.buffer);
        for (const [offset,text] of [[0,"RIFF"],[8,"WAVEfmt "],[36,"data"]])
          bytes.set(new TextEncoder().encode(text),offset);
        for (const [offset,n] of [[4,bytes.length-8],[16,16],[24,8000],[28,8000],[40,bytes.length-44]])
          view.setUint32(offset,n,true);
        for (const [offset,n] of [[20,1],[22,1],[32,1],[34,8]]) view.setUint16(offset,n,true);
        await cache.put("/offline-audio/"+book+"/"+i,new Response(bytes,{headers:{"Content-Type":"audio/wav"}}));
      }
    }, {remote,owner,book});
    await open("/audiobooks/?book=" + book);
    await page.getByRole("heading", { name: "Synthetic book" }).waitFor();
    const slider = page.getByRole("slider",{name:"Chapter position"});
    await page.getByRole("button",{name:"Play",exact:true}).and(page.locator(":enabled")).waitFor();
    assert.equal(await slider.getAttribute("max"),"180");
    const catchUp = page.getByRole("button",{name:/Catch up to Alex/});
    await catchUp.click();
    await page.waitForFunction(()=>Number(document.querySelector('.books input[type="range"]').value)===35);
    await catchUp.waitFor({state:"hidden"});
    await page.getByText("Listen log").click();
    await page.locator(".moment").filter({hasText:"You"}).first().waitFor();
    await page.getByText("Listen log").click();
    await page.context().setOffline(true);
    await slider.click({position:{x:240,y:22}});
    await page.waitForFunction(()=>Number(document.querySelector('.books input[type="range"]')?.value)>90 &&
      document.querySelector(".books audio[src]")?.currentTime > 10);
    await page.getByRole("button",{name:"Next ›"}).click();
    await page.getByRole("heading",{name:"Tides"}).waitFor();
    assert.equal(await slider.getAttribute("max"),"204");
    assert.equal(await page.locator(".chapter-list").count(),0);
    await page.getByRole("button",{name:/Contents/}).click();
    await page.getByRole("navigation",{name:"Chapters"}).waitFor();
    await page.getByRole("searchbox").fill("preface");
    assert.equal(await page.locator(".chapter-list button").count(),1);
    await page.getByRole("button",{name:"Current",exact:true}).click();
    await page.locator(".chapter-list [aria-current]").waitFor();
    assert.equal(await page.locator(".chapter-list button").count(),2);
    await page.locator(".chapter-list button").first().click();
    await page.getByRole("heading",{name:"Preface"}).waitFor();
    await page.context().setOffline(false);
    assert.deepEqual(fetched,[]);
    const extra = "audio-test";
    rows.audiobook_library.push({slug:extra,owner_id:owner,title:"Second edition",parts:1,mime:"audio/mpeg"});
    const growing = rows.audiobook_editions[extra] = {status:"ready",segments:[0,1,2].map(i=>({
      title:"Ocean › Waves",seconds:3600,paths:["extra"+i]
    }))};
    await open("/audiobooks/");
    await page.getByText(/can’t detect Wi-Fi/).waitFor();
    await page.getByText(/4 \/ 7 files offline/).waitFor();
    assert.deepEqual(fetched,[]);
    const network = type=>page.evaluate(t=>{
      navigator.connection.type=t;
      navigator.connection.dispatchEvent(new Event("change"));
    },type);
    await network("cellular");
    await page.getByText(/Waiting for Wi-Fi/).waitFor();
    await page.getByRole("button",{name:/Second edition/}).click();
    await page.getByText("Download now").click();
    assert.deepEqual(fetched,[]);
    await page.getByRole("button",{name:"Next 2 hours"}).click();
    await page.getByText("Saved offline",{exact:true}).waitFor();
    assert.deepEqual([...fetched].sort(),["extra0","extra1"]);
    await page.getByRole("button",{name:/‹ Library/}).click();
    await network("wifi");
    await page.getByText(/7 \/ 7 files offline/).waitFor();
    await page.getByText("3.1 MB on this device").waitFor();
    await page.getByText(/3 KB local/).waitFor();
    await network("cellular");
    growing.segments.push({title:"Ocean › Depth",seconds:180,paths:["extra3"]});
    await page.evaluate(()=>window.dispatchEvent(new Event("focus")));
    await page.getByText(/7 \/ 8 files offline/).waitFor();
    await page.getByLabel(/Allow cellular/).check();
    await page.getByText(/8 \/ 8 files offline/).waitFor();
    await page.getByText(/4 KB local/).waitFor();
    assert.deepEqual([...fetched].sort(),["extra0","extra1","extra2","extra3"]);
    await page.reload();
    await page.getByLabel(/Allow cellular/).and(page.locator(":checked")).waitFor();
    // The active edition gets a rolling two-hour window on cellular, including
    // the segment crossing the boundary. An idle edition stays untouched.
    await page.getByLabel(/Allow cellular/).uncheck();
    await network("cellular");
    const slug = "audio-mobile";
    rows.audiobook_library.push({slug,owner_id:owner,title:"Cellular edition",parts:1,mime:"audio/mpeg"});
    rows.audiobook_editions[slug]={status:"complete",segments:[90,3600,3600,3600].map((seconds,i)=>({
      title:"Section "+i,seconds,paths:["silent"+i]
    }))};
    growing.segments.push({title:"Final",seconds:180,paths:["idle"]});
    await page.evaluate(()=>window.dispatchEvent(new Event("focus")));
    await page.getByRole("button",{name:/Cellular edition/}).click();
    const play = page.getByRole("button",{name:"Play",exact:true});
    await play.waitFor();
    assert.equal(fetched.length,4);
    await play.click();
    await page.waitForFunction(()=>document.querySelector(".books audio[src]")?.currentTime > 0.4);
    await page.getByRole("button",{name:"Pause",exact:true}).click();
    assert.deepEqual(fetched.slice(4).sort(),["silent0","silent1","silent2"]);
    await page.getByText("Download now").click();
    await page.getByRole("button",{name:"Full book"}).click();
    await page.getByText("Saved offline",{exact:true}).waitFor();
    assert.deepEqual(fetched.slice(4).sort(),["silent0","silent1","silent2","silent3"]);
    await page.getByRole("button",{name:/‹ Library/}).click();
    rows.audiobook_sync = [{listener:"peer",label:"Alex",seconds:75,at_ms:6000},
      {listener:owner,label:"You",seconds:24,at_ms:5000}];
    await page.evaluate(({remote,owner})=>localStorage.setItem("books:"+remote+":"+owner+":speed","150"),{remote,owner});
    await page.reload();
    const recent = page.locator(".resume-book").filter({hasText:"Synthetic book"});
    await recent.getByText(/00:24 in · 04:00 ready at 1.50×/).waitFor();
    await page.getByText(/0% · 2:01:00 left at 1.50×/).waitFor();
    await recent.click();
    await page.waitForFunction(()=>{
      const el=document.querySelector(".books audio[src]");
      return el && !el.paused && el.currentTime>=24 && el.currentTime<35 && el.playbackRate===1.5;
    });
    await page.getByRole("button",{name:/Catch up to Alex/}).waitFor();
    const requestsBefore = fetched.length;
    await page.getByRole("button",{name:"Faster"}).click();
    await page.evaluate(()=>{document.querySelector(".books audio[src]").currentTime=87;});
    await page.getByRole("button",{name:/‹ Library/}).click();
    const bar = page.locator(".now-playing");
    await bar.getByText(/Now Playing/).waitFor();
    await page.waitForFunction(()=>{
      const el=document.querySelector(".books audio[src]");
      return el && !el.paused && el.currentTime>0.15 && el.currentTime<5;
    });
    await page.evaluate(()=>{window.sameMedia=document.querySelector(".books audio[src]");});
    await bar.getByText(/Now Playing/).click();
    assert.ok(await page.evaluate(()=>window.sameMedia===document.querySelector(".books audio[src]") && !window.sameMedia.paused));
    assert.equal(fetched.length,requestsBefore);
    await page.getByRole("button",{name:/‹ Library/}).click();
    await bar.getByText("Pause").click();
    await bar.getByText("Resume").click();
    await page.waitForFunction(()=>!window.sameMedia.paused);
    await page.locator(".book").filter({hasText:"Cellular edition"}).click();
    assert.ok(await page.evaluate(()=>!window.sameMedia.paused));
    await page.getByRole("button",{name:"Play Cellular edition"}).click();
    await page.getByRole("button",{name:"Pause",exact:true}).waitFor();
    assert.ok(await page.evaluate(()=>window.sameMedia.paused));
    await page.getByRole("button",{name:"Slower"}).click();
    await page.getByRole("button",{name:/‹ Library/}).click();
    await page.locator(".book").filter({hasText:"Synthetic book"}).getByText(/1.55×/).waitFor();
    await page.locator(".book").filter({hasText:"Cellular edition"}).getByText(/1.50×/).waitFor();
    await page.locator(".book").filter({hasText:"Second edition"}).getByText(/1.55×/).waitFor();
    const sample = rows.audiobook_editions[book];
    sample.estimated_seconds=9300;
    sample.trial={status:"available",first:4,count:6,total_cents:144,extra_cents:48,can_manage:true};
    await open("/audiobooks/?book="+book);
    await page.getByText(/≈1h 40m left in book at 1.55×/).waitFor();
    await page.getByText(/Blind voice trial · available/).click();
    await page.getByText(/1.44 total.*0.48 extra/).waitFor();
    await page.getByRole("button",{name:"Start paid trial"}).click();
    await page.getByText(/Blind voice trial · active/).waitFor();
    await page.getByRole("button",{name:"Stop future trial sections"}).click();
    await page.getByText(/Blind voice trial · stopped/).waitFor();
    sample.trial={...sample.trial,status:"complete",can_manage:false,first:0};
    for (const segment of sample.segments) segment.model="elevenlabs/eleven-v4";
    await page.evaluate(()=>window.dispatchEvent(new Event("focus")));
    await page.getByText(/Blind voice trial · complete/).waitFor();
    assert.equal(await page.getByText(/elevenlabs/).count(),0);
    await page.getByText("Reveal current section’s model").click();
    await page.getByText("elevenlabs/eleven-v4").waitFor();

    // Start with a stale on-device position and a newer server bookmark near
    // the progressive frontier. Continue must not play the stale beginning.
    await open("/sites/");
    const end=sample.segments.reduce((n,p)=>n+p.seconds,0);
    rows.audiobook_sync=[{listener:owner,label:"You",seconds:end-0.8,at_ms:Date.now()}];
    await page.evaluate(({remote,owner,book})=>{
      const key="books:"+remote+":"+owner+":"+book;
      for (const k of Object.keys(localStorage)) if(k.startsWith(key+":queued:")) localStorage.removeItem(k);
      localStorage.setItem(key,JSON.stringify([{listener:owner,label:"You",seconds:5,at_ms:1,played:true}]));
    },{remote,owner,book});
    await open("/audiobooks/?book="+book);
    await page.getByRole("button",{name:"Play",exact:true}).click();
    await page.getByText("Waiting for more narration · Will continue when ready",{exact:true}).waitFor();
    assert.ok(rows.audiobook_sync.some(e=>e.seconds>=end-0.1));
    assert.ok(!rows.audiobook_sync.some(e=>e.seconds===0));

    async function appendCached(title) {
      const i=sample.segments.length;
      sample.segments.push({title,seconds:180,paths:["frontier"+i]});
      await page.evaluate(async ({remote,owner,book,i})=>{
        const wave=new Uint8Array(44+180*8000).fill(128), view=new DataView(wave.buffer);
        const write=(offset,str)=>wave.set([...str].map(c=>c.charCodeAt(0)),offset);
        for (const [offset,str] of [[0,"RIFF"],[8,"WAVEfmt "],[36,"data"]]) write(offset,str);
        for (const [offset,n] of [[4,wave.length-8],[16,16],[24,8000],[28,8000],[40,wave.length-44]]) view.setUint32(offset,n,true);
        for (const [offset,n] of [[20,1],[22,1],[32,1],[34,8]]) view.setUint16(offset,n,true);
        const cache=await caches.open("books:"+remote+":"+owner);
        await cache.put("/offline-audio/"+book+"/"+i,new Response(wave,{headers:{"Content-Type":"audio/wav"}}));
      },{remote,owner,book,i});
      await page.evaluate(()=>window.dispatchEvent(new Event("focus")));
    }
    await appendCached("Afterword");
    await page.getByRole("heading",{name:"Afterword",exact:true}).waitFor();
    await page.waitForFunction(()=>{
      const el=document.querySelector(".books audio[src]");
      return el && !el.paused && el.currentTime<5;
    });
    await page.evaluate(()=>{const el=document.querySelector(".books audio[src]");el.currentTime=179.8;});
    await page.getByText("Waiting for more narration · Will continue when ready",{exact:true}).waitFor();
    await page.getByRole("button",{name:"Pause waiting",exact:true}).click();
    await appendCached("Epilogue");
    await page.getByRole("heading",{name:"Epilogue",exact:true}).waitFor();
    assert.ok(await page.locator(".books audio").evaluate(el=>el.paused));
    await page.getByRole("button",{name:"Play",exact:true}).click();
    await page.waitForFunction(()=>{
      const el=document.querySelector(".books audio[src]");
      return el && !el.paused && el.currentTime<5;
    });
    await page.getByRole("button",{name:"Pause",exact:true}).click();

    // An ungenerated/unavailable target is not a new position. Leave the TOC
    // open so the listener can select an actually cached section.
    sample.segments.push({title:"Appendix Missing",seconds:180,paths:["unavailable"]});
    await page.evaluate(()=>window.dispatchEvent(new Event("focus")));
    await page.getByRole("button",{name:/Contents/}).click();
    await page.getByRole("button",{name:/Appendix Missing/}).waitFor();
    await page.context().setOffline(true);
    await page.getByRole("button",{name:/Appendix Missing/}).click();
    await page.getByText("This section isn’t saved offline. Your place is unchanged.",{exact:true}).waitFor();
    await page.getByRole("heading",{name:"Contents"}).waitFor();
    const max=await page.evaluate(({remote,owner,book})=>{
      const key="books:"+remote+":"+owner+":"+book;
      return Math.max(...Object.keys(localStorage).filter(k=>k.startsWith(key+":queued:"))
        .map(k=>JSON.parse(localStorage.getItem(k)).seconds),0);
    },{remote,owner,book});
    assert.ok(max<end+360);
    await page.context().setOffline(false);

    // The native shell's management-only web view must never mount a second
    // playback engine or trigger automatic audio downloads.
    const storageBefore=fetched.length;
    await open("/audiobooks/?manage=1");
    await page.getByRole("heading",{name:"Manage Audiobooks"}).waitFor();
    assert.equal(await page.locator("audio").count(),0);
    await page.getByRole("button",{name:"Synthetic book",exact:true}).click();
    await page.getByRole("heading",{name:"Synthetic book",exact:true}).waitFor();
    assert.ok(page.url().includes("manage=1"));
    assert.equal(await page.locator("audio").count(),0);
    assert.equal(fetched.length,storageBefore);

    // Legacy single-file Play also waits for a fresh bookmark. Pause and
    // switching books must invalidate that async request, not start a hidden
    // player when the RPC finally resolves.
    rows.audiobook_library.push({slug:legacy,household:true,owner_id:owner,title:"Legacy fixture",parts:1,mime:"audio/mpeg"});
    await page.evaluate(async ({remote,owner,legacy})=>{
      const wave=new Uint8Array(44+180*8000).fill(128),view=new DataView(wave.buffer);
      const write=(offset,str)=>wave.set([...str].map(c=>c.charCodeAt(0)),offset);
      for(const [offset,str] of [[0,"RIFF"],[8,"WAVEfmt "],[36,"data"]]) write(offset,str);
      for(const [offset,n] of [[4,wave.length-8],[16,16],[24,8000],[28,8000],[40,wave.length-44]]) view.setUint32(offset,n,true);
      for(const [offset,n] of [[20,1],[22,1],[32,1],[34,8]]) view.setUint16(offset,n,true);
      const cache=await caches.open("books:"+remote+":"+owner);
      await cache.put("/offline-audio/"+legacy,new Response(wave,{headers:{"Content-Type":"audio/wav"}}));
    },{remote,owner,legacy});
    await open("/audiobooks/?book="+legacy);
    await page.getByRole("button",{name:"Play",exact:true}).waitFor();
    await page.evaluate(()=>{
      window.legacyAudio=document.querySelector(".books audio[src]");
      window.legacyStarts=0;
      window.legacyAudio.addEventListener("play",()=>window.legacyStarts++);
    });
    await page.waitForTimeout(2100); // Expire the just-refreshed bookmark.
    delayLegacySync=true;
    const legacyRead=()=>page.waitForRequest(r=>r.url().endsWith("/audiobook_sync") &&
      r.method()==="POST" && r.postDataJSON().p_slug===legacy);
    let pending=legacyRead();
    await page.getByRole("button",{name:"Play",exact:true}).click();
    await pending;
    await page.getByRole("button",{name:"Pause",exact:true}).click();
    await page.waitForTimeout(1300);
    assert.ok(await page.evaluate(()=>window.legacyAudio.paused && window.legacyStarts===0));
    await page.waitForTimeout(2100);
    pending=legacyRead();
    await page.getByRole("button",{name:"Play",exact:true}).click();
    await pending;
    await page.getByRole("button",{name:/‹ Library/}).click();
    await page.locator(".book").filter({hasText:"Synthetic book"}).click();
    await page.getByRole("button",{name:"Play Synthetic book"}).click();
    await page.waitForTimeout(1300);
    assert.ok(await page.evaluate(()=>!window.legacyAudio.isConnected && window.legacyAudio.paused && window.legacyStarts===0));
    delayLegacySync=false;
    const longTitle = "Coastal hikes and a packing list for the weekend";
    rows.sites.push({ slug: "hikes", title: longTitle, owner_id: owner },
      { slug: "garden", title: "Garden", owner_id: "viewer" });
    await open("/sites/");
    const mySite = page.getByRole("link", { name: "My site" });
    await mySite.waitFor();
    const share = page.getByRole("button", { name: "Share My site" });
    const button = await share.boundingBox();
    const title = await mySite.boundingBox();
    assert.ok(title.height >= 44 && button.height >= 44 && title.x + title.width < button.x);
    const longShare = await page.getByRole("button", { name: "Share " + longTitle }).boundingBox();
    assert.equal(longShare.x, button.x);
    assert.ok(longShare.y > button.y + button.height);
    await page.getByText("Shared with you", { exact: true }).waitFor();
    assert.equal(await page.getByRole("button", { name: "Share Garden" }).count(), 0);
    await share.click();
    await page.getByLabel("Recipient’s login email").fill("friend@example.test");
    await share.click();
    // A tap on the row padding should open the site without hitting Share.
    await mySite.click({ position: { x: title.width - 12, y: title.height - 8 } });
    const frame = page.frameLocator("iframe");
    await frame.getByText("Private HTML").waitFor();
    assert.equal(await page.locator("iframe").getAttribute("sandbox"), "");
    assert.equal(await frame.locator("body").getAttribute("id"), null);
    rows.sites = [{ slug: book, title: "Synthetic book", owner_id: owner }];
    await page.getByRole("link", { name: "All sites" }).click();
    await page.getByText("Your sites and sites shared with you will appear here.").waitFor();
    await open("/profile");
    await page.locator('input[autocomplete="nickname"]').waitFor();
    assert.equal(await page.getByLabel("Account name").inputValue(), "Fixture");
    const dot = page.getByLabel("Private Dot link");
    const save = page.getByRole("button", { name: "Save profile" });
    await dot.fill("https://chatgpt.com.invalid/dots?id=other");
    await save.click();
    await page.getByText("Paste your full", { exact: false }).waitFor();
    assert.equal(rows.account_profiles.dot_url, null);
    const destination = "https://chatgpt.com/dots?id=fixture~private";
    await dot.fill(destination);
    await save.click();
    await page.getByText("Profile saved.").waitFor();
    await page.reload();
    assert.equal(await dot.inputValue(), destination);
    await dot.fill("");
    await save.click();
    await page.getByText("Profile saved.").waitFor();
    assert.equal(rows.account_profiles.dot_url, null);
    assert.equal(await page.getByText("Sign out").count(), 0);
    assert.ok(!await page.evaluate(() => JSON.stringify(localStorage).includes("auth-token")));
    assert.ok(seen.every(([, auth]) => ["Bearer first", "Bearer second"].includes(auth)));
  } finally {
    await browser.close();
  }
}
