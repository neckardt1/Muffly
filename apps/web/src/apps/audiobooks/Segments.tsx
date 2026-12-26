import { sharingClient } from "../sites/sharing";
import { chapters } from "./chapters";
import { ChapterNav } from "./ChapterNav";
import { useEffect, useRef, useState } from "react";
import { pairs, bulkAllowed, downloaded, segmentAudio, type Book } from "./library";
import { clock, bookProgress, type Transport } from "./Audiobooks";

const status = { queued:"Preparing more", ready:"Narration available", complete:"Complete",
  credits:"Generation paused · add OpenRouter credit", paused:"Generation paused" };

type Props = { auto:boolean; user:string; book:Book; resume:number; speed:number; rate:(n:number)=>void;
  catchUp:(position:number, seek:(time:number)=>void)=>React.ReactNode;
  transport:(state:Transport)=>void; latestPosition:()=>Promise<number>;
  save:(position:number,played:boolean,flush?:boolean)=>void; jump?:{seconds:number} };

export function Segments({ auto,user, book, resume, speed, rate, save, jump, catchUp, transport, latestPosition }:Props) {
  const edition = book.edition!;
  const trial = edition.trial;
  const [busy,setBusy] = useState(false);
  const [failed,setFailed] = useState(false);
  const [revealed,reveal] = useState<number>();
  async function manage() {
    if (!trial?.can_manage || busy) return;
    setBusy(true);
    try {
      await sharingClient().rpc("audiobook_trial",{p_user:user,p_slug:book.slug,p_first:trial.first,
        p_action:trial.status==="available"?"start":"stop"}).throwOnError();
      setFailed(false);
    } catch { setFailed(true); }
    finally { setBusy(false); window.dispatchEvent(new Event("focus")); }
  }
  const parts = edition.segments;
  let total = 0;
  const starts = parts.map(part => { const start = total; total += part.seconds; return start; });
  const locate = (time:number) => Math.max(0,starts.findLastIndex(start => start <= time));
  const partial = edition.status!=="complete";
  const [target,setTarget] = useState<{index:number;time:number;play:boolean;log?:boolean;blob?:Blob}>(
    {index:locate(resume),time:resume,play:auto && !(partial && resume>=total)});
  const [position,setPosition] = useState(resume);
  const [frontier,setFrontier] = useState(auto && partial && resume>=total);
  const [moving,setMoving] = useState(false);
  const moveId = useRef(0);
  const [undo,setUndo] = useState<number>();
  const [resolving,setResolving] = useState(false);
  const [cached,setCached] = useState(new Set<number>());

  const [playing,setPlaying] = useState(false);
  const [saving,setSaving] = useState(false);
  const [notice,setNotice] = useState("");
  const mounted = useRef(false);
  useEffect(()=>{mounted.current=true;return ()=>{mounted.current=false;};},[]);
  const [waiting,setWaiting] = useState(false);
  const [available,setAvailable] = useState(false);
  const [error,setError] = useState("");
  const audio = useRef<HTMLAudioElement>(null);
  const index = target.index;
  const part = parts[index];
  useEffect(()=>reveal(undefined),[index]);
  const offset = starts[index] ?? 0;
  const last = useRef(0);
  const playingFrom = useRef(0);
  const switching = useRef(false);
  const latest = useRef({speed,save});
  latest.current = {speed,save};

  function checkpoint(el:HTMLAudioElement,flush=true) {
    if (!el.duration || el.seeking || !part) return;
    const time = offset + (el.ended ? part.seconds : Math.min(el.currentTime,part.seconds));
    latest.current.save(time,el.currentTime-playingFrom.current >= 0.5,flush);
    last.current = Date.now();
    playingFrom.current = el.currentTime;
  }

  async function seek(time:number, play=playing || frontier, log=true, remember=false) {
    if (!parts.length) return false;
    const next = Math.min(total,Math.max(0,time));
    const i = locate(next);
    const id = ++moveId.current;
    setMoving(false);
    const el = audio.current!;
    const previous = position;
    setError("");
    if (!navigator.onLine && !cached.has(i)) {
      setError("This section isn’t saved offline. Your place is unchanged.");
      return false;
    }
    if (next >= total) {
      // The end of a generated prefix is a waiting point, never an instruction
      // to restart. Seeking there cannot advance the renderer's heard target.
      switching.current = true;
      el.pause();
      setPosition(next);
      setPlaying(false);
      setFrontier(play && partial);
      if (log) save(next,false);
      setUndo(remember?previous:undefined);
      setTarget({index:i,time:next,play:false});
      return true;
    }
    if (i === index && available && el.duration) {
      el.currentTime = Math.min(el.duration, next-offset);
      playingFrom.current = el.currentTime;
      setPosition(next);
      setFrontier(false);
      if (log) save(next,false);
      setUndo(remember?previous:undefined);
      if (play && el.paused) void el.play().catch(()=>setError("Tap Play to continue."));
      return true;
    }
    // Fetch the intended file BEFORE changing the active position or media.
    // A missing/slow/offline destination can't erase the last playable place.
    setMoving(true);
    try {
      const blob = await segmentAudio(user,book,i);
      if (!mounted.current || id!==moveId.current) return false;
      if (!el.paused && !el.ended) checkpoint(el);
      switching.current = true;
      setFrontier(false);
      setUndo(remember?previous:undefined);
      setTarget({index:i,time:next,play,log,blob});
      return true;
    } catch {
      if (mounted.current && id===moveId.current) setError("Section unavailable. Your place is unchanged.");
      return false;
    } finally { if (mounted.current && id===moveId.current) setMoving(false); }
  }

  useEffect(() => {
    if (jump && part) void seek(jump.seconds);
  },[jump]);
  useEffect(() => {
    if (part && available && !playing && !moving && !resolving && !frontier &&
        audio.current?.paused && Math.abs(resume-position)>0.5) void seek(resume,false,false);
  },[resume]);
  useEffect(() => {
    if (!frontier) return;
    if (position < total) {
      setFrontier(false);
      setTarget({index:locate(position),time:position,play:true});
    } else if (!partial) setFrontier(false);
  },[frontier,total,partial]);
  useEffect(() => {
    const el = audio.current!;
    if (el) el.playbackRate = speed/100;
  },[speed]);

  useEffect(() => {
    if (!part) return;
    const el = audio.current!;
    let active = true, url = "";
    switching.current = true;
    setAvailable(false);
    setWaiting(false);
    setPlaying(false);
    // Other chapters may still be available when the resume file is missing.
    if (!navigator.onLine) void downloaded(user,book).then(setCached).catch(()=>{});
    const hide = () => { if (!el.paused) checkpoint(el); };
    const background = () => { if (document.hidden) hide(); };
    document.addEventListener("visibilitychange",background);
    window.addEventListener("pagehide",hide);
    void (async()=>{
      if (target.time>=total && total>0) return;
      if (!target.blob && !target.play && !bulkAllowed(user)) {
        const local = await downloaded(user,book);
        if (!active) return;
        setCached(local);
        if (!local.has(index)) { setWaiting(true); return; }
      }
      const blob = target.blob ?? await segmentAudio(user,book,index,!target.play && bulkAllowed(user));
      if (!active) return;
      url = URL.createObjectURL(blob);
      el.onloadedmetadata = () => {
        el.playbackRate = latest.current.speed/100;
        playingFrom.current = el.currentTime = Math.max(0,Math.min(el.duration,target.time-offset));
        const reached = offset + playingFrom.current;
        setPosition(reached);
        switching.current=false;
        setAvailable(true);
        setWaiting(false);
        setError("");
        if (target.log) latest.current.save(reached,false);
        if (target.play) void el.play().catch(()=>setError("Tap Play to continue."));
      };
      el.onerror = () => {
        if (active) {setAvailable(false);setWaiting(true);setError("Audio couldn’t be decoded. Your place is unchanged.");}
      };
      el.src = url;
      setCached(await downloaded(user,book));
    })().catch(()=>{ if (active) {setWaiting(true);setError("Part unavailable. Check connection or storage.");} });
    return () => {
      active = false;
      document.removeEventListener("visibilitychange",background);
      window.removeEventListener("pagehide",hide);
      el.onloadedmetadata = null;
      el.onerror = null;
      if (!switching.current && !el.paused && !el.ended) checkpoint(el);
      el.pause();
      el.removeAttribute("src");
      if (url) URL.revokeObjectURL(url);
    };
  },[target,!!part]);

  useEffect(() => {
    const retry = () => {
      if (!available && part && position<total) setTarget({index:locate(position),time:position,play:target.play && !frontier});
    };
    window.addEventListener("online",retry);
    return () => window.removeEventListener("online",retry);
  },[available,part,position,total,target.play,frontier]);
  // Only existing segments in this playing edition; this never requests narration.
  const minute = Math.floor(position/60);
  useEffect(() => {
    if (!available || !playing || !navigator.onLine) return;
    let active = true;
    const allowed = () => active && navigator.onLine && !!audio.current && !audio.current.paused;
    const upcoming = starts.flatMap((start,i)=>i>index && start<position+7200 && !cached.has(i) ? [i] : []);
    void pairs(upcoming,async i=>{
      await segmentAudio(user,book,i,true,false,allowed);
    },allowed).catch(()=>{ /* Retry next minute or on demand. */ });
    return ()=>{active=false;};
  },[available,playing,index,parts.length,minute]);

  useEffect(()=>{
    const saved = (event:Event) => {
      const item = (event as CustomEvent).detail;
      if (item.user===user && item.slug===book.slug) {
        setCached(old=>{
          if (item.index<0 && !item.size) return new Set<number>();
          const next=new Set(old);
          if (item.size) next.add(item.index); else next.delete(item.index);
          return next;
        });
      }
    };
    window.addEventListener("audio-saved",saved);
    return ()=>window.removeEventListener("audio-saved",saved);
  },[book.slug,user]);

  async function toggle() {
    if (frontier) { setFrontier(false); return; }
    if (moving || resolving || (!available && !waiting && target.play && part)) {
      ++moveId.current;
      setMoving(false);
      setResolving(false);
      audio.current?.pause();
      if (!available) setTarget({index:locate(position),time:position,play:false});
      return;
    }
    if (playing) {
      audio.current!.pause();
      return;
    }
    if (partial && position>=total) {
      setError("");
      setFrontier(true);
      window.dispatchEvent(new Event("focus"));
      return;
    }
    if (!partial && total>0 && position>=total) {
      await seek(0,true);
      return;
    }
    if (waiting) {
      setTarget({index:locate(position),time:position,play:true});
      return;
    }
    // Current-device bookmark stays authoritative once an explicit seek has
    // landed. A fresh server bookmark is useful before resuming a paused device.
    if (navigator.onLine && available) {
      const id=++moveId.current;
      setResolving(true);
      const latest=await latestPosition();
      if (!mounted.current || id!==moveId.current) return;
      setResolving(false);
      if (Math.abs(latest-position)>0.5) { await seek(latest,true,false); return; }
    }
    if (index!==locate(position) || audio.current?.ended) { await seek(position,true,false); return; }
    if (available) void audio.current!.play().catch(()=>setError("Tap Play to continue."));
    else setTarget({...target,time:position,play:true});
  }

  const active = playing || frontier || moving || resolving || (!available && !waiting && target.play && !!part);
  useEffect(()=>{transport({toggle,active});});
  const list = chapters(parts);
  const current = list.findLast(c=>c.start<=position) ?? list[0];
  async function downloadRange(from:number,to:number) {
    setSaving(true);
    setNotice("");
    try {
      const files = starts.flatMap((start,i)=>i>=locate(from) && start<to ? [i] : []);
      await pairs(files,async i=>{await segmentAudio(user,book,i,true,false,()=>mounted.current);},()=>mounted.current);
      setCached(await downloaded(user,book));
      setNotice("Saved offline");
    } catch { setNotice("Interrupted. Check storage or connection and retry."); }
    finally { setSaving(false); }
  }

  let offline=0;
  for (let i=locate(position); i<parts.length && cached.has(i); i++) {
    offline=Math.max(0,starts[i]+parts[i].seconds-position);
  }
  return <>
    <small>{bookProgress(book,position,speed).text}</small>
    <small>{clock(offline*100/speed)} offline ahead · {clock(Math.max(0,total-position)*100/speed)} generated ahead</small>
    <small>{status[edition.status]}</small>
    {frontier && <p role="status">Waiting for more narration · Will continue when ready</p>}
    {!part && partial && <button className="primary" onClick={toggle}>{frontier?"Pause waiting":"Continue when ready"}</button>}
    <audio ref={audio}
      onPlay={()=>{setPlaying(true);last.current=Date.now();}}
      onPause={e=>{setPlaying(false);if (part && !switching.current && !e.currentTarget.ended) checkpoint(e.currentTarget);}}
      onTimeUpdate={e=>{
        const el=e.currentTarget;
        if (!part || !el.duration || !available || switching.current) return;
        setPosition(offset+Math.min(el.currentTime,part.seconds));
        if (!el.paused && Date.now()-last.current>10000) checkpoint(el,false);
      }}
      onEnded={e=>{
        if (!part || switching.current) return;
        checkpoint(e.currentTarget);
        setPosition(offset+part.seconds);
        if (moving) { setPlaying(false); return; }
        if (parts[index+1]) {
          void seek(starts[index+1],true,false);
        }
        else {
          setPlaying(false);
          setPosition(total);
          setFrontier(partial);
        }
      }}/>
    {part && <>
      <ChapterNav time={position} seek={seek} list={list}
        saved={c=>starts.every((t,i)=>t>=c.end || t+parts[i].seconds<=c.start || cached.has(i))}>
      <div className="transport">
        <button aria-label="Back 15 seconds" onClick={()=>seek(position-15)}>−15</button>
        <button className="primary" onClick={()=>void toggle()}>
          {frontier?"Pause waiting":active?"Pause":!partial && position>=total?"Replay":"Play"}
        </button>
        <button aria-label="Forward 30 seconds" onClick={()=>seek(position+30)}>+30</button>
      </div>
      <div className="transport">
        <button aria-label="Slower" disabled={speed<=50} onClick={()=>rate(speed-5)}>−</button>
        <strong>{(speed/100).toFixed(2)}×</strong>
        <button aria-label="Faster" disabled={speed>=300} onClick={()=>rate(speed+5)}>+</button>
      </div>
      {catchUp(position,time=>void seek(time,playing || frontier,true,true))}
      {undo!==undefined && <button onClick={()=>void seek(undo)}>Undo catch-up</button>}
      <details>
        <summary>{saving?"Downloading…":"Download now"}</summary>
        <small>Uses your current connection. Only saves existing audio.</small>
        <div className="save-range">
          <button disabled={saving} onClick={()=>downloadRange(current.start,current.end)}>Current section</button>
          <button disabled={saving} onClick={()=>downloadRange(position,position+7200)}>Next 2 hours</button>
          <button disabled={saving} onClick={()=>downloadRange(0,total)}>{edition.status==="complete"?"Full book":"All available"}</button>
        </div>
        <small role="status">{notice}</small>
      </details>
      </ChapterNav>
      <small>{cached.size} of {parts.length} files offline</small>
    </>}
    {trial && <details>
      <summary>Blind voice trial · {trial.status}</summary>
      {trial.status==="available" ? <p>Next six sections in random order. Three Full, three Turbo. Up to 4,000 characters each.
        Up to ${(trial.total_cents/100).toFixed(2)} total · ${(trial.extra_cents/100).toFixed(2)} extra vs Turbo.</p>
        : <p>Starts at section {trial.first+1} · {trial.count} sections</p>}
      {trial.can_manage && <>
        {trial.status==="active" && <small>Stopping keeps audio already committed.</small>}
        <button disabled={busy} onClick={manage}>{trial.status==="available"?"Start paid trial":"Stop future trial sections"}</button>
      </>}
      {failed && <small>Couldn’t confirm the change. Refresh before retrying.</small>}
      {part?.model && (revealed===index ? <p>{part.model}</p> :
        <button onClick={()=>reveal(index)}>Reveal current section’s model</button>)}
    </details>}
    {error && <p role="status">{error}</p>}
    {error && waiting && <button onClick={()=>setTarget({index:locate(position),time:position,play:false})}>Retry</button>}
  </>;
}
