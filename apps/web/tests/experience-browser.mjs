import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { PGlite } from "@electric-sql/pglite";
import { chromium } from "playwright-core";
import { bootstrap, rpc } from "./paired-habit-browser.mjs";

// Install the site once. Publish and replace new interactions entirely through SQL.
// Only sign-in, transport, JPEG bytes and the native device are simulated.
export async function checkExperience(origin, remote) {
  const browser = await chromium.launch(process.env.CHROME_BIN
    ? { executablePath: process.env.CHROME_BIN } : { channel: "chrome" });
  const db = new PGlite();
  const [owner, other, batch, job] = Array.from({length: 4}, () => randomUUID());
  const key = "sb-" + new URL(remote).hostname.split(".")[0] + "-auth-token";
  const session = id => ({ access_token: "fixture-" + id, refresh_token: "fixture", token_type: "bearer",
    expires_at: Math.floor(Date.now()/1000) + 3600, user: {id, aud: "authenticated"} });
  const calls = [], external = [];
  let gate = Promise.withResolvers();
  let hold = false;
  const page = await browser.newPage({viewport: {width: 390, height: 844}, serviceWorkers: "block"});
  page.setDefaultTimeout(7500);
  const imageBytes = Buffer.from(await page.evaluate(() => {
    const canvas = document.createElement("canvas");
    canvas.width = 40; canvas.height = 30;
    return canvas.toDataURL("image/jpeg").split(",")[1];
  }),"base64");
  const base = origin + "/Muffly";
  const frame = page.frameLocator("iframe.experience");
  const sql = async (who, name, args) => (await rpc(db, who, name, args))[0][name];
  async function intercept(route) {
    const req = route.request(), url = new URL(req.url());
    if (url.origin === origin) return route.continue();
    if (url.origin !== remote) {external.push(url.href); return route.abort();}
    const headers = {"access-control-allow-origin": origin, "access-control-allow-methods": "GET,POST,OPTIONS",
      "access-control-allow-headers": req.headers()["access-control-request-headers"] ?? "*"};
    if (req.method() === "OPTIONS") return route.fulfill({status: 204, headers});
    const actor = [owner, other].find(id => req.headers().authorization === "Bearer " + session(id).access_token);
    assert.ok(actor);
    if (url.pathname.endsWith("/account_profiles")) return route.fulfill({headers, json: []});
    if (url.pathname.startsWith("/storage/")) {
      assert.ok(url.pathname.endsWith("/photos/" + actor + "/" + job + "/review-1.jpg"));
      return route.fulfill({headers, contentType: "image/jpeg", body: imageBytes});
    }
    const name = url.pathname.split("/").pop(), args = req.postDataJSON();
    calls.push({name, args, actor});
    assert.equal(args.p_owner ?? args.p_actor, actor);
    const data = await sql(actor, name, args);
    if (hold && name === "tasks_read") await gate.promise;
    return route.fulfill({headers, json: data ?? null});
  }
  // Exercise the SDK private-channel protocol without contacting a live project.
  async function realtime(target) {
    const send = new Map();
    await target.routeWebSocket("**/*", socket => {
      socket.onMessage(raw => {
        const [join, ref, topic, event, payload] = JSON.parse(raw);
        const id = topic.split(":")[2];
        if (event === "phx_join") {
          assert.ok([owner, other].includes(id));
          assert.equal(topic, "realtime:muffly:" + id);
          assert.equal(payload.config.private, true);
          assert.equal(payload.access_token, session(id).access_token);
          const changed = () => socket.send(JSON.stringify([join, null, topic, "broadcast",
            {type:"broadcast", event:"changed", payload:{}}]));
          const subscription = {changed, disconnect: () => socket.close({code: 1012})};
          send.set(id, subscription);
          socket.onClose(() => { if (send.get(id) === subscription) send.delete(id); });
        }
        if (event === "phx_leave") send.delete(id);
        socket.send(JSON.stringify([join, ref, topic, "phx_reply", {status:"ok",response:{}}]));
      });
    });
    return async (id) => {
      for (let i=0; i<100 && (!send.has(id) || send.size !== 1); i++) await target.waitForTimeout(20);
      assert.deepEqual([...send.keys()], [id]);
      return send.get(id);
    };
  }
  const activate = () => page.evaluate(() => window.dispatchEvent(new Event("focus")));
  const switchTo = (id) => page.evaluate(({key, session}) => {
    localStorage.setItem(key, JSON.stringify(session));
    const channel = new BroadcastChannel(key);
    channel.postMessage({event: "SIGNED_IN", session});
    channel.close();
  }, {key, session: session(id)});

  try {
    await bootstrap(db);
    await db.exec(`create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz);
      create schema storage; create table storage.objects(bucket_id text,name text)`);
    for (const id of [owner, other]) {
      await db.query("insert into auth.users(id) values ($1)", [id]);
      await db.query("insert into auth.sessions(id,user_id) values ($1,$1)", [id]);
    }
    await db.query(`insert into tasks_private.items(list_id,created_by,request_id,title)
       select id,owner_id,gen_random_uuid(),'Synthetic errand' from tasks_private.lists where owner_id=$1`, [owner]);
    await db.query(`insert into flashcards_private.cards(owner_id,id,kind,front,back,due_at)
      values($1,gen_random_uuid(),'fact','Question','Answer',now()-interval '1 day')`,[owner]);
    const joined = await realtime(page);
    await page.route("**/*", intercept);
    await page.addInitScript(({key, session}) => {
      if (window === window.top && !localStorage.getItem(key)) localStorage.setItem(key, JSON.stringify(session));
    }, {key, session: session(owner)});
    await page.goto(base + "/apps/");
    await page.getByRole("link", {name: "Tasks", exact:true}).waitFor();

    const {changed: publish} = await joined(owner);
    const html = `<h1>Design a bridge</h1><textarea></textarea>
      <button id="answer">Submit</button><button id="doTask">Waiting</button>
      <button id="study">Practice</button><output></output>
      <script>
      const output=document.querySelector("output"), text=document.querySelector("textarea");
      muffly("state").then(s=>{text.value=s.solution?.text||"";text.dataset.ready=true});
      window.addEventListener("mufflychange",async()=>{
        const {feedback}=await muffly("state");
        if(feedback) output.textContent=feedback;
      });
      answer.onclick=async()=>{
        const solution={text:text.value,steps:[1,3,5]};
        await muffly("save",{solution});
        const request=crypto.randomUUID();
        for(let i=0;i<2;i++) await muffly("outcome",{kind:"completed",detail:solution},request);
        output.textContent="Submitted";
      };
      muffly("tasks.read").then(({tasks:[task]})=>{
        doTask.textContent=task?.title??"Finished";
        doTask.onclick=async()=>{await muffly("tasks.complete",task);doTask.textContent="Done"};
      });
      study.onclick=async()=>{
        const round=await muffly("habits.start");
        output.textContent=(await muffly("habits.read")).rounds.find(r=>r.id===round)?"Started":"Missing";
      };
      </script>`;
    await db.query(`insert into muffly_private.apps(owner_id,id,title,home,html,capabilities,wake_on,badge,replaces)
      values($1,'bridges','Bridges',true,$2,'{tasks.read,tasks.complete,habits.start,habits.read,open}','{completed}',3,'tasks')`, [owner,html]);
    await db.query(`insert into muffly_private.notifications(owner_id,title,target,at)
      values ($1,'Try a question','bridges',now()),($1,'Tomorrow','bridges',now()+interval '1 day')`, [owner]);
    publish();
    await page.getByText("Bridges",{exact:true}).waitFor();
    assert.equal(await page.locator("main .app-tile").first().getAttribute("href"),"/Muffly/experience/?id=bridges");
    assert.equal(await page.locator("main .app-badge").textContent(), "3");
    assert.equal(await page.locator(".apps-toggle .app-badge").textContent(), "4");
    assert.equal(await page.getByText("Tomorrow").count(),0);
    await page.getByText("Other tools").waitFor();
    assert.equal(await page.getByRole("link",{name:"Tasks",exact:true}).getAttribute("href"),"/Muffly/tasks/");
    await page.getByText("Try a question").click();
    await frame.getByText("Synthetic errand").click();
    await frame.getByText("Done").waitFor();
    assert.equal((await sql(owner, "tasks_read",{p_actor:owner})).tasks.length,0);
    await frame.getByText("Practice").click();
    await frame.getByText("Started").waitFor();
    await frame.locator("textarea").fill("Use cables");
    await frame.getByText("Submit").click();
    await frame.getByText("Submitted").waitFor();
    assert.equal((await db.query("select count(*)::int n from muffly_private.work")).rows[0].n,1);
    assert.equal((await db.query("select count(*)::int n from muffly_private.notifications where read_at is not null")).rows[0].n,1);
    assert.equal((await page.reload()).status(),200);
    await frame.getByText("Finished").waitFor();
    assert.equal(await frame.locator("textarea[data-ready]").inputValue(), "Use cables");
    // Live feedback goes to the existing document and leaves unsaved working intact.
    const {changed, disconnect} = await joined(owner);
    await frame.locator("textarea").fill("New draft");
    const {id}=(await db.query("select id from muffly_private.work where owner_id=$1",[owner])).rows[0];
    const {note}=(await db.query("select muffly_private.read_outcome($1,$2) note",[owner,id])).rows[0];
    assert.equal(note.detail.text,"Use cables");
    const response=await db.query("select muffly_private.reply($1,$2,$3) applied",
      [owner,id,{feedback:"Check the load"}]);
    assert.equal(response.rows[0].applied,true);
    changed();
    await frame.getByText("Check the load").waitFor();
    assert.equal(await frame.locator("textarea").inputValue(), "New draft");
    // Drop the socket and make a same-revision change without sending an event.
    // The SDK rejoin must refresh the frame even if the tab never lost focus.
    await disconnect();
    await db.query(`update muffly_private.state set value=value||'{"feedback":"Check the span"}'
      where owner_id=$1 and app='bridges'`,[owner]);
    await frame.getByText("Check the span").waitFor();
    assert.notEqual((await joined(owner)).changed, changed);
    assert.equal(await frame.locator("textarea").inputValue(), "New draft");
    await page.context().setOffline(true);
    assert.equal(await page.frames()[1].evaluate(async()=> (await muffly("state")).feedback), "Check the span");
    await page.context().setOffline(false);
    assert.equal(await page.locator("iframe").getAttribute("sandbox"),"allow-scripts");
    const foreign = page.frames().find(f => f !== page.mainFrame());
    assert.equal(await foreign.evaluate(async () => {
      if (origin !== "null") return false;
      try { parent.localStorage; return false; } catch {}
      try { await fetch("https://blocked.invalid/"); return false; } catch {}
      try { await muffly("open",{path:"//blocked.invalid/"}); return false; } catch {}
      try { await muffly("photos.list"); return false; } catch {}
      try { top.location.href="https://blocked.invalid/"; return false; } catch {}
      return true;
    }),true);
    assert.equal(calls.some(c => c.name==="photo_reviews"),false);
    const home = page.getByRole("link",{name:"Home",exact:true});
    const appLink = page.getByRole("link",{name:"Bridges home"});
    const today = page.getByRole("heading",{name:"Today"});
    await home.click();
    await appLink.waitFor({state:"detached"});
    await frame.getByText("Design a bridge").waitFor();
    await frame.getByText("Finished").waitFor();
    await frame.locator("textarea[data-ready]").fill("Unsent design");
    const historyLength = await page.evaluate(() => history.length);
    const published = page.frames()[1];
    await db.query(`insert into tasks_private.items(list_id,created_by,request_id,title,deadline_date)
       select id,owner_id,gen_random_uuid(),'Check diagram',current_date-1 from tasks_private.lists where owner_id=$1`,[owner]);
    hold = true;
    const reading = page.waitForRequest(r => r.url().endsWith("/rpc/tasks_read") && r.method() === "POST");
    await published.evaluate(() => {
      window.pending=muffly("tasks.read").then(()=>"received data",error=>error.message);
    });
    await reading;
    await home.click();
    await today.waitFor();
    gate.resolve(); hold = false;
    assert.equal(await published.evaluate(()=>window.pending),"Screen inactive. Check current state.");
    assert.equal(await page.locator("iframe.experience").isVisible(),false);
    assert.equal(await published.evaluate(async () => {
      try { await muffly("outcome",{kind:"hidden"}); return false; } catch { return true; }
    }),true);
    // A retained, covered Home and the registry request alone are not a view.
    const ready = async () => (await db.query(`select muffly_private.home_ready($1,'bridges',
      (now() at time zone 'America/Los_Angeles')::date) id`,[owner])).rows[0].id;
    const unread = async id => (await db.query("select read_at is null as pending from muffly_private.notifications where id=$1",[id])).rows[0].pending;
    const first = await ready();
    (await joined(owner)).changed();
    await page.locator(".apps-toggle .app-badge").filter({hasText:/^4$/}).waitFor();
    assert.equal(await unread(first),true);
    const complete = page.getByRole("button",{name:"Complete Check diagram"});
    await complete.click();
    const undo = page.getByRole("button",{name:"Undo last change"});
    await undo.waitFor();
    await home.click();
    await page.locator("iframe.experience").waitFor();
    assert.equal(await frame.locator("textarea").inputValue(),"Unsent design");
    assert.equal(page.frames()[1],published);
    await page.locator(".apps-toggle .app-badge").filter({hasText:/^3$/}).waitFor();
    assert.equal(await unread(first),false);
    await page.getByRole("button",{name:"Apps",exact:true}).click();
    await page.getByText("Standard Home").click();
    await today.waitFor();
    await undo.click();
    await complete.click();
    await undo.waitFor();
    await home.click();
    await frame.getByText("Finished").waitFor();
    assert.equal(await frame.locator("textarea").inputValue(),"Unsent design");
    assert.equal(await page.evaluate(() => history.length),historyLength);
    await page.goBack();
    await page.waitForURL(base + "/experience/?id=bridges");
    await appLink.waitFor();
    // Exercise a blocked subframe navigation separately from top-level Back.
    await frame.getByText("Finished").waitFor();
    await page.frames()[1].evaluate(() => {location.href="https://blocked.invalid/self";});
    await home.click();
    await appLink.waitFor({state:"detached"});
    await frame.getByText("Finished").waitFor();

    // Hold an actual read across an account change. The same slug has different work.
    await db.query(`insert into muffly_private.apps(owner_id,id,title,home,html)
      values($1,'bridges','Other',true,'<p>Other workspace</p>')`,[other]);
    gate = Promise.withResolvers();
    hold = true;
    await Promise.all([
      page.waitForRequest(r => r.url().endsWith("/rpc/tasks_read") && r.method() === "POST"),
      frame.locator("button").first().evaluate(() => {
        void muffly("tasks.read").then(()=>muffly("outcome",{kind:"late"}));
      })
    ]);
    await home.click();
    await today.waitFor();
    await switchTo(other);
    await frame.getByText("Other workspace").waitFor();
    await joined(other);
    gate.resolve(); hold = false;
    assert.deepEqual(await page.frames()[1].evaluate(() => muffly("state")),{});
    await switchTo(owner);
    await frame.getByText("Design a bridge").waitFor();
    assert.equal(await frame.locator("textarea[data-ready]").inputValue(),"Use cables");
    assert.equal(calls.filter(c => c.name==="muffly_outcome").length,2);

    const review = `<button>Keep</button><output></output><script>
      (async()=>{
        const [photo]=await muffly("photos.list");
        const output=document.querySelector("output");
        if(photo.status==="available"){
          const image=await muffly("photos.image",{job:photo.job});
          if(!image.startsWith("data:image/jpeg;base64,")) return;
          const preview = new Image();
          preview.src = image;
          await preview.decode();
          if(preview.naturalWidth !== 40) return;
          document.body.append(preview);
        }
        document.querySelector("button").onclick=async()=>{
          output.textContent=(await muffly("photos.choose",{job:photo.job,choice:"keep"})).status;
        };
        output.textContent=photo.status;
      })()
    </script>`;
    await db.query("insert into photos.batches(owner_id,id,parts,phase,directed) values($1,$2,1,'ready',true)",[owner,batch]);
    await db.query(`insert into photos.jobs(owner_id,batch_id,id,frame,formats,stage,direction,edition,verdict)
      values($1,$2,$3,1,'{dng}','ready','{}',1,'{"decision":"review","score_tenths":85}')`,[owner,batch,job]);
    // Replacing the covered publication removes the old document immediately.
    await db.query(`insert into tasks_private.items(list_id,created_by,request_id,title,deadline_date)
       select id,owner_id,gen_random_uuid(),'Check revision',current_date-1 from tasks_private.lists where owner_id=$1`,[owner]);
    await home.click();
    await today.waitFor();
    const revisionTask = page.getByRole("button",{name:"Complete Check revision"});
    await revisionTask.click();
    await undo.waitFor();
    await db.query(`update muffly_private.apps set title='A new view',html=$2,photo_batch=$3,
        capabilities='{photos.list,photos.image,photos.choose,open,tasks.read}' where owner_id=$1`,[owner,review,batch]);
    (await joined(owner)).changed();
    await page.locator("iframe.experience").waitFor({state:"detached"});
    await today.waitFor();
    assert.equal(calls.some(c => c.name==="photo_reviews"),false);
    await undo.click();
    await revisionTask.waitFor();
    await home.click();
    await frame.getByText("available").waitFor();
    assert.equal(await page.locator("iframe").getAttribute("title"), "A new view");
    const invalid = await page.frames()[1].evaluate(async job => {
      try { await muffly("photos.choose",{job,choice:"keep"}); return false; } catch {return true;}
    },randomUUID());
    assert.equal(invalid,true);
    // Even a screen allowed to choose this photo cannot claim a PhotoKit receipt.
    assert.equal(await page.frames()[1].evaluate(async job => {
      try { await muffly("photo_action",{p_job:job,p_action:"saved"}); return false; } catch { return true; }
    },job), true);
    assert.equal(calls.some(c => c.name==="photo_action"),false);

    // The same HTML runs in the embedded host. Only the main page owns the
    // authenticated session and may route granted actions through the bridge.
    const embedded = await browser.newPage({viewport:{width:390,height:744}});
    const commands = [];
    const nativeJoined = await realtime(embedded);
    let denyScreen = true, delayRegistry = false;
    await embedded.route("**/*", async route => {
      const req = route.request();
      if (denyScreen && req.method()==="POST" && req.url().endsWith("/rpc/muffly_screen"))
        return route.fulfill({status:403,headers:{"access-control-allow-origin":origin},json:{message:"Inactive"}});
      if (delayRegistry && req.method()==="POST" && req.url().endsWith("/rpc/muffly_shell")) await gate.promise;
      return intercept(route);
    });
    await embedded.exposeFunction("host", args => {
      assert.equal(args.project,remote);
      if (args.action==="identity") return {id: owner};
      if (args.action==="token") return session(owner).access_token;
      commands.push(args);
      return args.action==="photoChoice" ? {status:"pending"} : {ok:true};
    });
    await embedded.addInitScript(() => {
      if (window===window.top) {
        window.webkit={messageHandlers:{muffly:{postMessage:window.host}}};
        window.mufflyCovered=true;
      }
    });
    await home.click();
    await today.waitFor();
    await db.query("update muffly_private.notifications set home_day=home_day-1 where id=$1",[first]);
    const second = await ready();
    await embedded.goto(origin + "/#pages:/experience/?id=bridges");
    const local = embedded.frameLocator("iframe.experience");
    await nativeJoined(owner);
    assert.equal(await embedded.locator("iframe.experience").count(),0);
    const resume = () => embedded.evaluate(()=>window.dispatchEvent(new Event("mufflyresume")));
    await resume();
    await embedded.getByRole("alert").waitFor();
    assert.equal(await unread(second),true);
    denyScreen = false;
    const seen = embedded.waitForResponse(r => r.url().endsWith("/rpc/muffly_read") && r.request().method()==="POST");
    await resume();
    await local.getByText("available").waitFor();
    await seen;
    assert.equal(await unread(second),false);
    await home.click();
    await frame.getByText("available").waitFor();
    const nativeFrame = embedded.frames()[1];
    // SwiftUI has sized the host already. A second dock-sized scroll range
    // here would move the whole frame (including its fixed toolbar) on swipe.
    const checkViewport = async () => {
      await embedded.waitForFunction(height => innerHeight===height &&
        document.querySelector("iframe.experience").clientHeight===height, embedded.viewportSize().height);
      assert.ok(await embedded.evaluate(() => {
        window.scrollTo(0,500);
        const frame=document.querySelector("iframe.experience").getBoundingClientRect();
        return scrollY===0 && frame.top===0 && Math.round(frame.bottom)===innerHeight;
      }));
    };
    await checkViewport();
    await nativeFrame.evaluate(() => {
      document.body.insertAdjacentHTML("beforeend",'<div style="height:3200px"></div><input id="note">');
      scrollTo(0,640);
    });
    gate = Promise.withResolvers();
    hold = true;
    const delayed = embedded.waitForRequest(r => r.url().endsWith("/rpc/tasks_read") && r.method() === "POST");
    await nativeFrame.evaluate(() => {
      window.pending=muffly("tasks.read").then(()=>"received data",error=>error.message);
    });
    await delayed;
    // Apps is a translucent sheet. Keep the draft painted but suspend the bridge.
    const showApps = () => embedded.evaluate(() =>
      window.dispatchEvent(new CustomEvent("mufflycover", {detail:"apps"})));
    await showApps();
    const publishedFrame = embedded.locator("iframe.experience");
    await embedded.locator("iframe.experience[inert]").waitFor();
    await checkViewport();
    assert.equal(await nativeFrame.evaluate(()=>scrollY),640);
    gate.resolve(); hold=false;
    assert.equal(await nativeFrame.evaluate(()=>window.pending),"Screen inactive. Check current state.");
    assert.equal(await nativeFrame.evaluate(()=>muffly("open",{path:"/"}).then(()=>true,()=>false)),false);
    // Losing foreground while Apps is open must still hide the document.
    await embedded.evaluate(()=>window.dispatchEvent(new Event("mufflycover")));
    await publishedFrame.waitFor({state:"hidden"});
    await showApps();
    await publishedFrame.waitFor();
    await local.locator("button").evaluate(button => {
      button.dataset.draft="retained";
      window.addEventListener("mufflychange",async()=>button.dataset.feedback=(await muffly("state")).feedback);
    });
    await db.query(`update muffly_private.state set value=value||'{"feedback":"Checked"}'
      where owner_id=$1 and app='bridges'`,[owner]);
    gate = Promise.withResolvers();
    delayRegistry = true;
    const resync = embedded.waitForRequest(r => r.url().endsWith("/rpc/muffly_shell") && r.method() === "POST");
    await resume();
    await resync;
    await embedded.locator("iframe.experience").waitFor();
    await local.locator('button[data-draft="retained"]').waitFor();
    assert.equal(await publishedFrame.evaluate(frame=>frame.inert),false);
    await checkViewport();
    assert.equal(await nativeFrame.evaluate(()=>scrollY),640);
    delayRegistry = false;
    gate.resolve();
    await local.locator('button[data-draft="retained"][data-feedback="Checked"]').waitFor();
    await local.locator("#note").fill("Unsaved");
    await embedded.setViewportSize({width:390,height:420});
    await checkViewport();
    assert.equal(await nativeFrame.evaluate(()=>document.activeElement.value),"Unsaved");
    await embedded.setViewportSize({width:390,height:744});
    await checkViewport();
    await local.getByText("Keep").click();
    await local.getByText("pending").waitFor();
    await embedded.frames()[1].evaluate(()=>muffly("open",{path:"/photos/review/"}));
    const revision=(await db.query("select revision from muffly_private.apps where owner_id=$1",[owner])).rows[0].revision;
    assert.deepEqual(commands, [
      {project:remote,action:"photoChoice",id:"bridges",revision,job,choice:"keep"},
      {project:remote,action:"open",id:"bridges",revision,path:"/photos/review/"}
    ]);
    assert.equal(await embedded.evaluate(()=>Object.keys(localStorage).length),0);
    await embedded.close();
    // A local Keep stays visible even if an unconfirmed Dismiss exists remotely.
    assert.equal(await sql(owner,"photo_choice",{p_owner:owner,p_job:job,p_batch:batch,p_choice:"dismiss"}),"pending");
    const queueKey = ["photo-choice",remote,owner,batch,job].join(":");
    await page.evaluate(key=>localStorage.setItem(key,"keep"),queueKey);
    assert.equal(await page.frames()[1].evaluate(async()=> (await muffly("photos.list"))[0].choice), "keep");
    await page.evaluate(key=>localStorage.removeItem(key),queueKey);
    await page.context().setOffline(true);
    await frame.getByText("Keep").click();
    await frame.getByText("pending").waitFor();
    assert.equal(await page.frames()[1].evaluate(async job => {
      try { await muffly("photos.choose",{job,choice:"dismiss"}); return false; } catch { return true; }
    },job),true);
    assert.equal(calls.some(c => c.name==="photo_choice"),false);
    // Offline Keep still syncs after its screen is removed.
    await db.query("delete from muffly_private.apps where owner_id=$1",[owner]);
    const sync = page.waitForResponse(r=> r.url().endsWith("/rpc/photo_choice") && r.request().method()==="POST");
    await page.context().setOffline(false);
    await sync;
    await today.waitFor();
    await home.click();
    await today.waitFor();
    assert.equal(await page.locator("iframe.experience").count(),0);
    const photos = () => sql(owner,"photo_reviews",{p_owner:owner,p_batch:batch});
    assert.equal((await photos())[0].status,"pending");
    assert.equal((await photos())[0].choice,"keep");
    await sql(owner,"photo_action",{p_job:job,p_action:"saved"});
    assert.equal((await photos())[0].status,"saved");
    await db.query("update muffly_private.notifications set at=now(),alert=true where owner_id=$1 and read_at is null",[owner]);
    await activate();
    await page.locator(".app-alert").getByText("Tomorrow").waitFor();
    await page.getByRole("button",{name:"Mark read: Tomorrow"}).click();
    await page.locator(".app-alert").waitFor({state:"detached"});
    await page.getByRole("link",{name:"All tasks"}).click();
    await page.getByRole("button",{name:"Add task"}).waitFor();
    await page.goto(base + "/experience/?id=bridges");
    await page.getByText("Screen unavailable").waitFor();

    // Early-sorted tools outside the primary tier must not move the familiar tiles.
    await page.getByRole("link",{name:"All apps"}).click();
    const primary = () => page.locator("main .app-tile-grid").first().locator("a")
      .evaluateAll(links => links.map(a => [a.pathname,a.offsetLeft,a.offsetTop]));
    await page.getByRole("link",{name:"Tasks",exact:true}).waitFor();
    const positions = await primary();
    await db.query(`insert into muffly_private.apps(owner_id,id,title,html,tier,position,badge)
      values($1,'sketch','Sketch','<p>Draw here</p>',null,1,2),
            ($1,'draft','Draft','<p>Private draft</p>','link',0,91)`,[owner]);
    (await joined(owner)).changed();
    await page.getByRole("heading",{name:"More",exact:true}).waitFor();
    assert.deepEqual(await primary(),positions);
    assert.equal(await page.locator("main .app-tile-grid").nth(1).getByText("Sketch").count(),1);
    assert.equal(await page.locator("main .app-tile").getByText("Draft").count(),0);
    assert.equal(await page.locator(".apps-toggle .app-badge").textContent(),"2");
    await page.goto(base + "/experience/?id=draft");
    await frame.getByText("Private draft").waitFor();
    await page.getByRole("button",{name:"Apps",exact:true}).click();
    const menu = page.getByRole("dialog",{name:"Apps"});
    await menu.getByRole("heading",{name:"More",exact:true}).waitFor();
    assert.equal(await menu.getByText("Draft").count(),0);
    await menu.getByText("Sketch").click();
    await frame.getByText("Draw here").waitFor();
    await page.goBack();
    await frame.getByText("Private draft").waitFor();
    await switchTo(other);
    await page.getByText("Screen unavailable").waitFor();
    assert.equal(await page.locator(".apps-toggle .app-badge").count(),0);
    await switchTo(owner);
    await frame.getByText("Private draft").waitFor();
    await page.getByRole("button",{name:"Apps",exact:true}).click();
    await menu.getByRole("link",{name:"All apps"}).click();
    await page.getByRole("heading",{name:"More",exact:true}).waitFor();
    assert.deepEqual(await primary(),positions);
    // A targeted notice still opens a link-only screen and counts only the notice.
    await db.query("update muffly_private.apps set tier='link' where owner_id=$1 and id='sketch'",[owner]);
    await db.query("insert into muffly_private.notifications(owner_id,title,target) values($1,'Continue writing','draft')",[owner]);
    (await joined(owner)).changed();
    await page.getByText("Continue writing").waitFor();
    assert.equal(await page.getByRole("heading",{name:"More",exact:true}).count(),0);
    assert.equal(await page.locator(".apps-toggle .app-badge").textContent(),"1");
    await page.getByText("Continue writing").click();
    await frame.getByText("Private draft").waitFor();
    assert.deepEqual(external,[]);
  } finally {
    gate.resolve();
    await browser.close();
    await db.close();
  }
}
