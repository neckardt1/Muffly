import { chapters } from "./chapters";
import { ChapterNav } from "./ChapterNav";
import { useEffect, useRef, useState } from "react";
import { useSearchParams } from "react-router";
import { AccountSignIn } from "../../shell/AccountSignIn";
import { useSiteSession } from "../../shell/session";
import { SiteSharing } from "../sites/SiteSharing";
import { pairs, persistSizes, network, bulkAllowed, localSizes, storageLabel, downloaded, segmentAudio, audio, download, historyFor, needsSync, offlineAccount, read, record, refresh, removeAudio, saveAudio, shelf, sync, upload,
  type Book, type Listen } from "./library";
import "./books.css";
import { Segments } from "./Segments";

export function clock(n: number) {
  const h = Math.floor(n / 3600);
  const pad = (v: number) => String(Math.floor(v) % 60).padStart(2, "0");
  return (h ? h + ":" : "") + pad(n / 60) + ":" + pad(n);
}

export function bookProgress(book:Book,position:number,speed:number,duration=0) {
  const total = book.edition ? book.edition.segments.reduce((n,s)=>n+s.seconds,0) : duration;
  const partial = !!book.edition && book.edition.status!=="complete";
  if (!total) return {text:partial?"Queued":clock(position)+" · Duration unknown",finished:false};
  const estimate = book.edition?.estimated_seconds;
  if (partial && estimate && estimate>Math.max(position,total)) {
    const minutes = Math.max(5,Math.round((estimate-position)*100/speed/300)*5);
    const duration = minutes>=60 ? Math.floor(minutes/60)+"h "+minutes%60+"m" : minutes+"m";
    return {text:"≈"+duration+" left in book at "+(speed/100).toFixed(2)+"× · "+
      clock(Math.ceil(Math.max(0,total-position)*100/speed))+" ready",finished:false};
  }
  if (position>=total) return {text:partial?"Caught up · More pending":"100% · Finished",finished:!partial};
  const start = partial ? clock(position)+" in" : Math.floor(position/total*100)+"%";
  return {text:start+" · "+clock(Math.ceil((total-position)*100/speed))+
    (partial?" ready":" left")+" at "+(speed/100).toFixed(2)+"×",finished:false};
}

function bookSpeed(user:string,slug:string) {
  const key = shelf(user);
  const choices = read<Record<string,number>>(key+":rates",{});
  const values = Object.values(choices);
  return choices[slug] ?? (values.length ? 5*Math.round(values.reduce((a,b)=>a+b,0)/values.length/5) : read<number>(key+":speed",100));
}

export type Transport = {active:boolean;toggle:()=>void};

function Player({user, book,auto,transport}: {user: string; book: Book; auto:boolean;transport:(state:Transport)=>void}) {
  const ref = useRef<HTMLAudioElement>(null);
  const speedKey = shelf(user) + ":rates";
  const [speed, setSpeed] = useState(() => bookSpeed(user,book.slug));
  const [log, setLog] = useState(() => historyFor(user,book.slug));
  const [url, setUrl] = useState("");
  const [attempt, setAttempt] = useState(0);
  const [progress, setProgress] = useState<number>();
  const [message, setMessage] = useState("");
  const [playing,setPlaying] = useState(false);
  const [legacyPreparing,setLegacyPreparing] = useState(false);
  const legacyMounted=useRef(false);
  const legacyRequest=useRef(0);
  const legacyWants=useRef(false);
  const legacyStarting=useRef(false);
  const [time,setTime] = useState(0);
  const [length,setLength] = useState(0);
  const [jump,setJump] = useState<{seconds:number}>();
  const last = useRef(0);
  const mine = log.find(item => item.listener === user)?.seconds ?? 0;
  const [initialResume,setInitialResume] = useState(mine);
  const [resumeReady,setResumeReady] = useState(!navigator.onLine);
  const lastSync=useRef(0);
  async function latestPosition() {
    // A slow network can't block Continue indefinitely. A late sync may update
    // the local history, but must not move the active player mid-listen.
    if (navigator.onLine && Date.now()-lastSync.current>2000) {
      let timeout:number|undefined;
      await Promise.race([
        sync(user,book.slug).then(()=>{lastSync.current=Date.now();},()=>{}),
        new Promise<void>(resolve=>{timeout=window.setTimeout(resolve,1200);})
      ]);
      clearTimeout(timeout);
    }
    const latest=historyFor(user,book.slug);
    setLog(latest);
    return latest.find(item=>item.listener===user)?.seconds??0;
  }
  useEffect(()=>{
    let current=true;
    void latestPosition().then(seconds=>{
      if (current) {setInitialResume(seconds);setResumeReady(true);}
    });
    return ()=>{current=false;};
  },[user,book.slug]);
  const others = log.filter((item,i) => item.listener !== user && log.findIndex(x => x.listener === item.listener) === i);

  function catchUp(position:number, seekTo:(seconds:number)=>void) {
    return others.filter(item => item.seconds > position).map(item =>
      <button className="moment" key={item.listener} onClick={()=>seekTo(item.seconds)}>
        Catch up to {item.label}<strong>{clock(item.seconds)}</strong>
      </button>);
  }

  function update() {
    setLog(historyFor(user,book.slug));
    if (navigator.onLine) void sync(user,book.slug).then(() => {
      lastSync.current=Date.now();
      setLog(historyFor(user,book.slug));
      setMessage(m => m === "Waiting to sync" ? "" : m);
    }, () => setMessage("Waiting to sync"));
  }
  const playingFrom = useRef(0);
  function save(el: HTMLAudioElement, flush=true, seekOnly=false) {
    if (!el.duration || !Number.isFinite(el.currentTime)) return;
    last.current = Date.now();
    try { record(user,book.slug,el.currentTime,!seekOnly && el.currentTime-playingFrom.current>=0.5); playingFrom.current=el.currentTime; if (flush) update(); }
    catch { setMessage("Storage full. Position couldn’t be saved."); }
  }
  useEffect(() => {
    let active = true, src = "";
    setUrl("");
    if (book.edition || !resumeReady) return;
    void audio(user,book).then(blob => {
      if (active && blob) setUrl(src = URL.createObjectURL(blob));
    }, () => setMessage("Device storage unavailable."));
    return () => { active = false; if (src) URL.revokeObjectURL(src); };
  }, [attempt,book.slug,user,resumeReady]);
  useEffect(() => {
    legacyMounted.current=true;
    const el = ref.current;
    const hide = () => { if (el && !el.paused) save(el); };
    const background = () => { if (document.hidden) hide(); };
    document.addEventListener("visibilitychange",background);
    window.addEventListener("pagehide",hide);
    window.addEventListener("focus",update);
    window.addEventListener("online",update);
    const interval = setInterval(() => { if (!document.hidden || needsSync(user,book.slug)) update(); },30000);
    return () => {
      document.removeEventListener("visibilitychange",background);
      window.removeEventListener("pagehide",hide);
      window.removeEventListener("focus",update);
      window.removeEventListener("online",update);
      clearInterval(interval);
      legacyMounted.current=false;
      ++legacyRequest.current;
      legacyWants.current=false;
      legacyStarting.current=false;
      if (el) {
        if (!el.paused) save(el);
        // Cancel the play promise even when the detached element is paused.
        el.pause();
      }
    };
  }, [user,book.slug]);
  useEffect(() => {
    const el = ref.current;
    if (el?.paused && length && Math.abs(mine-el.currentTime) > 0.5) el.currentTime = Math.min(mine,length);
  }, [mine,length]);

  async function get() {
    setProgress(0);
    setMessage("");
    try { await download(user,book,setProgress); setAttempt(n => n+1); }
    catch { setMessage("Download failed. Check your connection and free space."); }
    finally { setProgress(undefined); }
  }
  function seek(seconds: number) {
    const el = ref.current!;
    if (!el.duration) return;
    el.currentTime = Math.max(0,Math.min(seconds,el.duration));
    setTime(el.currentTime);
    save(el,true,true);
  }
  function rate(next: number) {
    if (ref.current) ref.current.playbackRate = next/100;
    setSpeed(next);
    localStorage.setItem(speedKey,JSON.stringify({...read(speedKey,{}),[book.slug]:next}));
  }
  function moment(item: Listen) {
    const label = item.listener === user ? "You" : item.label + (item.listener === book.owner_id ? " · Owner" : "");
    return <button className="moment" disabled={!url && !book.edition} key={item.listener+item.at_ms} onClick={() => book.edition ? setJump({seconds:item.seconds}) : seek(item.seconds)}>
      <span>{label}<small>{new Date(item.at_ms).toLocaleString()}</small></span>
      <strong>{clock(item.seconds)}</strong>
    </button>;
  }

  async function startLegacy(el: HTMLAudioElement, refresh: boolean) {
    const request=++legacyRequest.current;
    const current=()=>legacyMounted.current && ref.current===el && legacyRequest.current===request;
    if (!current()) return;
    legacyWants.current=true;
    legacyStarting.current=true;
    setLegacyPreparing(true);
    try {
      if (refresh) {
        const latest=await latestPosition();
        if (!current()) return;
        if (Math.abs(latest-el.currentTime)>0.5) el.currentTime=Math.min(el.duration,latest);
      }
      if (!current()) return;
      if (el.currentTime>=el.duration) el.currentTime=0;
      playingFrom.current=el.currentTime;
      await el.play();
      // Don't let an obsolete request start sound after its view was removed.
      // Don't pause a newer intentional play on the same element either.
      if (!current() && (!legacyMounted.current || ref.current!==el || !legacyWants.current)) el.pause();
    } catch {
      if (current()) setMessage("Tap Play to continue.");
    } finally {
      if (current()) {
        legacyStarting.current=false;
        if (el.paused) legacyWants.current=false;
        setLegacyPreparing(false);
      }
    }
  }
  function toggleLegacy() {
    const el=ref.current;
    if (!el || !length) return;
    if (legacyWants.current || legacyStarting.current || !el.paused) {
      ++legacyRequest.current;
      legacyWants.current=false;
      legacyStarting.current=false;
      setLegacyPreparing(false);
      el.pause();
    } else void startLegacy(el,true);
  }
  useEffect(()=>{
    if (!book.edition) transport({toggle:toggleLegacy,active:playing || legacyPreparing});
  });

  return <article>
    <h2>{book.title}</h2>
    {!resumeReady && <p role="status">Finding your latest place…</p>}
    {!book.edition && <audio ref={ref} src={url || undefined} preload="metadata"
      onLoadedMetadata={e => {
        const el = e.currentTarget;
        el.playbackRate = speed/100;
        setLength(el.duration);
        playingFrom.current = el.currentTime = Math.min(initialResume,el.duration);
        if (Number.isFinite(el.duration)) {
          try { localStorage.setItem(shelf(user)+":"+book.slug+":duration",JSON.stringify(el.duration)); } catch {}
        }
        if (auto) void startLegacy(el,false);
      }}
      onError={() => { if (url) setMessage("This browser couldn’t play the file."); }}
      onPlay={() => { legacyWants.current=true; setPlaying(true); last.current = Date.now(); }}
      onPause={e => {
        if (!legacyStarting.current) legacyWants.current=false;
        setPlaying(false); save(e.currentTarget);
      }}
      onEnded={()=>{legacyWants.current=false;}}
      onTimeUpdate={e => {
        const el = e.currentTarget;
        setTime(el.currentTime);
        if (!el.paused && Date.now()-last.current >= 10000) save(el,false);
      }}/>}
    {book.edition ? resumeReady && <Segments auto={auto} user={user} book={book} speed={speed} rate={rate} resume={mine} jump={jump} catchUp={catchUp}
       transport={transport} latestPosition={latestPosition}
      save={(time,played,flush=true) => {
        try { record(user,book.slug,time,played); if (flush) update(); }
        catch { setMessage("Storage full. Position couldn’t be saved."); }
      }}/> : url ? <>
      {length>0 && <small>{bookProgress(book,time,speed,length).text}</small>}
      {length>0 && <ChapterNav time={time} seek={seek} list={chapters([{title:book.title,seconds:length}])}>
      <div className="transport">
        <button aria-label="Back 15 seconds" onClick={() => seek(time-15)}>−15</button>
        <button className="primary" onClick={toggleLegacy}>{playing || legacyPreparing ? "Pause" : "Play"}</button>
        <button aria-label="Forward 30 seconds" onClick={() => seek(time+30)}>+30</button>
      </div>
      <div className="transport">
        <button aria-label="Slower" disabled={speed<=50} onClick={() => rate(speed-5)}>−</button>
        <strong>{(speed/100).toFixed(2)}×</strong>
        <button aria-label="Faster" disabled={speed>=300} onClick={() => rate(speed+5)}>+</button>
      </div>
      </ChapterNav>}
      <details><summary>Saved offline</summary>
        <button disabled={playing} onClick={() => void removeAudio(user,book).then(() => setAttempt(n=>n+1))}>Remove download</button>
      </details>
    </> : resumeReady && <button className="primary" disabled={progress !== undefined || !navigator.onLine} onClick={get}>
      {progress === undefined ? "Download to listen" : progress + "%"}</button>}
    {message && <p role="status">{message}</p>}
    {!book.edition && length>0 && catchUp(time,seek)}
    <details><summary>Listen log</summary>{log.length ? log.map(moment) : "No listens yet"}</details>
    {!book.household && book.owner_id === user && <SiteSharing slug={book.slug} title={book.title} />}
  </article>;
}

function Library({ user }: {user: string}) {
  const [params,setParams] = useSearchParams();
  const key = shelf(user);
  const manageOnly=params.get("manage")==="1";
  function select(slug?:string) { setParams(manageOnly?{manage:"1",...(slug?{book:slug}:{})}:slug?{book:slug}:{}); }
  const [books,setBooks] = useState(() => read<Book[]>(key,[]));
  const [progress,setProgress] = useState<number>();
  const [status,setStatus] = useState("");
  const {isCurrent} = useSiteSession();
  const sizes = useRef(new Map<string,number>());
  const [usage,setUsage] = useState<Record<string,number>>();
  useEffect(()=>{
    let active = true;
    const report = () => {
      const totals: Record<string,number> = {};
      for (const [path,size] of sizes.current) {
        const slug = path.split("/")[2];
        totals[slug] = (totals[slug] ?? 0) + size;
      }
      persistSizes(user,sizes.current);
      setUsage(totals);
    };
    const changes = new Map<string,number>();
    function saved(event:Event) {
      const item = (event as CustomEvent).detail;
      if (item.user!==user) return;
      const path = "/offline-audio/"+item.slug+(item.index<0 ? "" : "/"+item.index);
      changes.set(path,item.size);
      if (item.size) sizes.current.set(path,item.size);
      else for (const k of sizes.current.keys()) if (k===path || k.startsWith(path+"/")) sizes.current.delete(k);
      report();
    }
    window.addEventListener("audio-saved",saved);
    void localSizes(user,books,sizes.current).then(snapshot=>{
      if (!active) return;
      for (const [path,size] of changes) snapshot.set(path,size);
      sizes.current = snapshot;
      report();
    }).catch(()=>{ if (active) setUsage(undefined); });
    return ()=>{active=false;window.removeEventListener("audio-saved",saved);};
  },[user,books]);
  const [automatic,setAutomatic] = useState(()=>read(key+":auto",true));
  const [cellular,setCellular] = useState(()=>read(key+":cellular",false));
  const [connection,setConnection] = useState(network?.type);
  useEffect(()=>{
    const change = () => setConnection(network?.type);
    network?.addEventListener("change",change);
    return ()=>network?.removeEventListener("change",change);
  },[]);
  const [offline,setOffline] = useState("");
  const [verified,setVerified] = useState<Book[]>([]);
  useEffect(()=>{
    let active = true;
    let retry: number | undefined;
    let filling = false;
    async function fill() {
      if (manageOnly) return;
      const editions = verified.filter(b=>b.edition);
      const total = editions.reduce((sum,b)=>sum+b.edition!.segments.length,0);
      if (!total) return;
      let saved = 0;
      const missing: [Book,number][] = [];
      for (const b of editions) {
        const local = await downloaded(user,b);
        b.edition!.segments.forEach((_,i)=>{ if (local.has(i)) saved++; else missing.push([b,i]); });
      }
      const report = () => { if (active) setOffline(saved+" / "+total+" files offline"); };
      report();
      missing.sort((a,b)=>a[1]-b[1]);
      const allowed = () => active && bulkAllowed(user) && isCurrent() && navigator.onLine && !document.hidden;
      try {
        await pairs(missing,async ([b,i])=>{
          await segmentAudio(user,b,i,true,true,allowed);
          saved++;
          report();
        },allowed);
      } catch {
        if (allowed()) {
          setOffline(saved+" / "+total+" offline · Check storage or connection. Will retry.");
          retry = window.setTimeout(start,30000);
        }
      }
    }
    function start() {
      if (filling || document.hidden) return;
      clearTimeout(retry);
      filling = true;
      void fill().catch(()=>{if(active) setOffline("Offline storage unavailable.");}).finally(()=>{filling=false;});
    }
    start();
    document.addEventListener("visibilitychange",start);
    window.addEventListener("online",start);
    return ()=>{active=false;clearTimeout(retry);document.removeEventListener("visibilitychange",start);window.removeEventListener("online",start);};
  },[verified,automatic,cellular,connection,user,isCurrent,manageOnly]);
  const [session,setSession] = useState("");
  const [playing,setPlaying] = useState(false);
  const media = useRef<HTMLAudioElement|null>(null);
  const transport = useRef<Transport|null>(null);
  const [auto,setAuto] = useState("");
  const [,redraw] = useState(0);
  const selected = books.find(b => b.slug === params.get("book"));
  useEffect(()=>{
    if (!selected) setAuto("");
  },[selected]);
  useEffect(() => {
    let active = true;
    let lastHistory = 0;
    async function load() {
      if (!navigator.onLine) { setStatus("Offline"); return; }
      try {
        const list = await refresh(user);
        if (!active || !isCurrent()) return;
        const signature = JSON.stringify(list);
        const stable = (old:Book[])=>JSON.stringify(old)===signature ? old : list;
        setBooks(stable);
        setVerified(stable);
        setStatus("");
        const reload = !selected && Date.now()-lastHistory>120000;
        if (reload) lastHistory=Date.now();
        for (const book of list) if (book.slug !== selected?.slug && book.slug !== session &&
          (reload || needsSync(user,book.slug))) void sync(user,book.slug).then(()=>{
            if (active) redraw(n=>n+1);
          }).catch(()=>{});
      } catch { if (active) setStatus("Couldn’t refresh library."); }
    }
    void load();
    window.addEventListener("online",load);
    window.addEventListener("offline",load);
    window.addEventListener("focus",load);
    const interval = setInterval(() => { if (!document.hidden) void load(); }, 30000);
    return () => {
      active = false;
      clearInterval(interval);
      window.removeEventListener("online",load);
      window.removeEventListener("offline",load);
      window.removeEventListener("focus",load);
    };
  },[user,isCurrent,selected?.slug,session]);

  async function add(file: File) {
    setProgress(0);
    try {
      const book = await upload(user,file,setProgress);
      if (!isCurrent()) return;
      const list = await refresh(user).catch(()=>[...books,book]);
      if (!isCurrent()) return;
      localStorage.setItem(key,JSON.stringify(list));
      setBooks(list);
      if (!manageOnly) {
        try { await saveAudio(user,book,file); }
        catch { setStatus("Uploaded. Free space to save offline."); }
      }
      if (isCurrent()) select(book.slug);
    } catch { setStatus("Upload failed. Try an MP3 or M4A online."); }
    finally { setProgress(undefined); }
  }

  const current = books.find(b=>b.slug===session);
  const deck = manageOnly ? undefined : current ?? selected;
  function choose(book:Book,play:boolean) {
    if (current && book.slug!==session && !play && playing) {
      select(book.slug);
      return;
    }
    if (book.slug!==session) {
      media.current=null;
      transport.current=null;
      setPlaying(false);
      setSession("");
    }
    if (current && book.slug===session && play && !transport.current?.active) transport.current?.toggle();
    setAuto(play ? book.slug : "");
    select(book.slug);
  }
  const rows = selected ? [] : books.map(book=>{
    const mine = historyFor(user,book.slug).filter(e=>e.listener===user);
    const info = bookProgress(book,mine[0]?.seconds??0,bookSpeed(user,book.slug),read(key+":"+book.slug+":duration",0));
    const stamp = info.finished ? 0 : mine.find(e=>e.played!==false && e.seconds>0)?.at_ms??0;
    return {book,text:info.text,stamp};
  });
  const recent = rows.filter(r=>r.stamp).sort((a,b)=>b.stamp-a.stamp).slice(0,3);

  if (manageOnly) return <>
    {status && <p role="status">{status}</p>}
    {selected ? <>
      <button onClick={()=>select()}>‹ Library</button>
      <h2>{selected.title}</h2>
      <p>{selected.household?"Shared household library":selected.owner_id===user?"Your book":"Shared with you"}</p>
      {!selected.household && selected.owner_id===user && <SiteSharing slug={selected.slug} title={selected.title}/>}
    </> : <>
      <h1>Manage Audiobooks</h1>
      {books.map(book=><button key={book.slug} className="book" onClick={()=>select(book.slug)}>{book.title}</button>)}
      <label className="primary">{progress === undefined ? "＋ Add book" : "Uploading " + progress + "%"}
        <input className="visually-hidden" type="file" accept=".mp3,.m4a,.m4b" disabled={progress !== undefined || !navigator.onLine}
          onChange={e => { const file=e.target.files?.[0]; if(file) void add(file); e.target.value=""; }}/>
      </label>
    </>}
  </>;

  return <>
    {status && <p role="status">{status}</p>}
    {selected && <button onClick={() => select()}>‹ Library</button>}
    {current && selected?.slug!==session && transport.current && <div className="now-playing">
      <button onClick={()=>select(session)}>Now Playing · {current.title}</button>
      <button onClick={()=>transport.current?.toggle()}>{playing?"Pause":"Resume"}</button>
    </div>}
    {deck && <div key={deck.slug} hidden={selected?.slug!==deck.slug}
      onPlayCapture={e=>{media.current=e.target as HTMLAudioElement;setSession(deck.slug);setPlaying(true);}}
      onPauseCapture={e=>{if(e.target===media.current) setPlaying(false);}}>
      {usage && <small>{storageLabel(usage[deck.slug]??0)} on this device</small>}
      <Player auto={auto===deck.slug} user={user} book={deck} transport={state=>{
        transport.current=state;
        setPlaying(state.active);
        if(state.active) setSession(deck.slug);
      }}/>
    </div>}
    {selected && deck!==selected && <article>
      <h2>{selected.title}</h2>
      <small>{bookProgress(selected,historyFor(user,selected.slug).find(e=>e.listener===user)?.seconds??0,
        bookSpeed(user,selected.slug),read(key+":"+selected.slug+":duration",0)).text}</small>
      {usage && <small>{storageLabel(usage[selected.slug]??0)} on this device</small>}
      <button className="primary" onClick={()=>choose(selected,true)}>Play {selected.title}</button>
    </article>}
    {!selected && <>
      <h1>Audiobooks</h1>
      {usage && <strong>{storageLabel(books.reduce((n,b)=>n+(usage[b.slug]??0),0))} on this device</strong>}
      {recent.length>0 && <section>
        <h2>Continue Listening</h2>
        {recent.map(({book,text})=><button className="resume-book" key={book.slug} onClick={()=>{
          choose(book,true);
        }}>▶ {book.title}<small>{text}</small></button>)}
      </section>}
      {books.some(b=>b.edition) && <>
        <div><label><input type="checkbox" checked={automatic} onChange={e=>{
          setAutomatic(e.target.checked);
          localStorage.setItem(key+":auto",JSON.stringify(e.target.checked));
        }}/> Auto-save generated audio</label></div>
        <div><label><input type="checkbox" checked={cellular} onChange={e=>{
          setCellular(e.target.checked);
          localStorage.setItem(key+":cellular",JSON.stringify(e.target.checked));
        }}/> Allow cellular and unknown networks for library downloads</label></div>
        {automatic && !bulkAllowed(user) && <small>{!connection || connection==="unknown" ?
          "This browser can’t detect Wi-Fi. Auto-save paused." : "Waiting for Wi-Fi."} Playback buffers about 2 hours, including on cellular.</small>}
        <small>{offline} · While Audiobooks is open</small>
      </>}
      {rows.map(({book,text}) => <button key={book.slug} className="book" onClick={() => choose(book,false)}>
        <span>{book.title}<small>{text}</small></span>
        {usage && <small>{storageLabel(usage[book.slug]??0)} local</small>}</button>)}
      <label className="primary">{progress === undefined ? "＋ Add book" : "Uploading " + progress + "%"}
        <input className="visually-hidden" type="file" accept=".mp3,.m4a,.m4b" disabled={progress !== undefined || !navigator.onLine}
          onChange={e => { const file = e.target.files?.[0]; if (file) void add(file); e.target.value = ""; }} />
      </label>
    </>}
  </>;
}

export default function Audiobooks() {
  const session = useSiteSession();
  const [cachedUser, setCachedUser] = useState(offlineAccount);
  const user = session.user?.id ?? cachedUser;
  useEffect(() => {
    const check = () => setCachedUser(offlineAccount());
    window.addEventListener("storage", check);
    window.addEventListener("online", check);
    return () => {
      window.removeEventListener("storage", check);
      window.removeEventListener("online", check);
    };
  }, []);
  const [offlineError,setOfflineError] = useState(!navigator.serviceWorker);
  useEffect(() => {
    document.title = "Audiobooks";
    if (import.meta.env.PROD) {
      const base = new URL(/* @vite-ignore */ "..", import.meta.url);
      navigator.serviceWorker?.register(base + "audiobooks-sw.js").catch(() => setOfflineError(true));
    }
    return () => { document.title = "Apps"; };
  },[]);
  return <section className="books">
    {offlineError && <p role="alert">Offline launch unavailable.</p>}
    {user ? <Library key={user} user={user}/> :
      session.status === "signed-out" ? <AccountSignIn/> : <p>Checking account…</p>}
  </section>;
}
