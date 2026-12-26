import { sharingClient } from "../sites/sharing";
import { chapters } from "./chapters";
import { ChapterNav } from "./ChapterNav";
import { useEffect, useRef, useState } from "react";
import { pairs, bulkAllowed, downloaded, segmentAudio, type Book } from "./library";
import { clock, bookProgress } from "./Audiobooks";

const status = { queued:"Preparing more", ready:"2h buffer ready", complete:"Complete",
  credits:"Generation paused · add OpenRouter credit", paused:"Generation paused" };

type Props = { auto:boolean; user:string; book:Book; resume:number; speed:number; rate:(n:number)=>void;
  catchUp:(position:number, seek:(time:number)=>void)=>React.ReactNode;
  save:(position:number,played:boolean,flush?:boolean)=>void; jump?:{seconds:number} };

export function Segments({ auto,user, book, resume, speed, rate, save, jump, catchUp }:Props) {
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
  const [target,setTarget] = useState({index:locate(resume),time:resume,play:auto});
  const [position,setPosition] = useState(resume);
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
    if (!el.duration || el.seeking) return;
    const time = offset + (el.ended ? part.seconds : Math.min(el.currentTime,part.seconds));
    latest.current.save(time,el.currentTime-playingFrom.current >= 0.5,flush);
    last.current = Date.now();
    playingFrom.current = el.currentTime;
  }

  function seek(time:number, play=playing, log=true) {
    const next = Math.min(total,Math.max(0,time));
    const i = locate(next);
    if (!navigator.onLine && !cached.has(i)) { setError("Download this section online first."); return; }
    const el = audio.current!;
    if (i === index && el.duration) {
      el.currentTime = next-offset;
      playingFrom.current = el.currentTime;
    } else {
      switching.current = true;
      setTarget({index:i,time:next,play});
    }
    setPosition(next);
    if (log) save(next,false);
  }

  useEffect(() => {
    if (jump && part) seek(jump.seconds);
  },[jump]);
  useEffect(() => {
    if (part && audio.current?.paused && Math.abs(resume-position)>0.5) seek(resume,false,false);
  },[resume]);
  useEffect(() => {
    const el = audio.current!;
    if (el) el.playbackRate = speed/100;
  },[speed]);

  useEffect(() => {
    if (!part) return;
    const el = audio.current!;
    let active = true, url = "";
    switching.current = false;
    setAvailable(false);
    setWaiting(false);
    setError("");
    setPlaying(false);
    // Other chapters may still be available when the resume file is missing.
    if (!navigator.onLine) void downloaded(user,book).then(setCached).catch(()=>{});
    const hide = () => { if (!el.paused) checkpoint(el); };
    const background = () => { if (document.hidden) hide(); };
    document.addEventListener("visibilitychange",background);
    window.addEventListener("pagehide",hide);
    void (async()=>{
      if (!target.play && !bulkAllowed(user)) {
        const local = await downloaded(user,book);
        if (!active) return;
        setCached(local);
        if (!local.has(index)) { setWaiting(true); return; }
      }
      const blob = await segmentAudio(user,book,index,!target.play && bulkAllowed(user));
      if (!active) return;
      url = URL.createObjectURL(blob);
      el.src = url;
      el.onloadedmetadata = () => {
        el.playbackRate = latest.current.speed/100;
        playingFrom.current = el.currentTime = Math.max(0,Math.min(el.duration,target.time-offset));
        setAvailable(true);
        if (target.play) void el.play().catch(()=>setError("Tap Play to continue."));
      };
      setCached(await downloaded(user,book));
    })().catch(()=>{ if (active) {setWaiting(true);setError("Part unavailable. Check connection or storage.");} });
    return () => {
      active = false;
      document.removeEventListener("visibilitychange",background);
      window.removeEventListener("pagehide",hide);
      el.onloadedmetadata = null;
      if (!switching.current && !el.paused && !el.ended) checkpoint(el);
      el.pause();
      el.removeAttribute("src");
      if (url) URL.revokeObjectURL(url);
    };
  },[target,!!part]);

  useEffect(() => {
    const retry = () => { if (!available && part) setTarget(t => ({...t})); };
    window.addEventListener("online",retry);
    return () => window.removeEventListener("online",retry);
  },[available,part]);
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
      if (item.user===user && item.slug===book.slug) setCached(old=>new Set(old).add(item.index));
    };
    window.addEventListener("audio-saved",saved);
    return ()=>window.removeEventListener("audio-saved",saved);
  },[book.slug,user]);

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

  return <>
    <small>{bookProgress(book,position,speed).text}</small>
    <small>{clock(total)} ready · {status[edition.status]}</small>
    {part && <>
      <audio ref={audio} key={index}
        onPlay={()=>{setPlaying(true);last.current=Date.now();}}
        onPause={e=>{setPlaying(false);if (!switching.current && !e.currentTarget.ended) checkpoint(e.currentTarget);}}
        onTimeUpdate={e=>{
          const el=e.currentTarget;
          if (!el.duration) return;
          setPosition(offset+Math.min(el.currentTime,part.seconds));
          if (!el.paused && Date.now()-last.current>10000) checkpoint(el,false);
        }}
        onEnded={e=>{
          checkpoint(e.currentTarget);
          if (parts[index+1]) seek(starts[index+1],true,false);
          else setPlaying(false);
        }}/>
      <ChapterNav time={position} seek={seek} list={list}
        saved={c=>starts.every((t,i)=>t>=c.end || t+parts[i].seconds<=c.start || cached.has(i))}>
      <div className="transport">
        <button aria-label="Back 15 seconds" onClick={()=>seek(position-15)}>−15</button>
        <button className="primary" disabled={!available && !waiting} onClick={()=>waiting ? setTarget({...target,time:position,play:true}) : playing ? audio.current!.pause() :
          void audio.current!.play().catch(()=>setError("Unable to play."))}>{playing?"Pause":"Play"}</button>
        <button aria-label="Forward 30 seconds" onClick={()=>seek(position+30)}>+30</button>
      </div>
      <div className="transport">
        <button aria-label="Slower" disabled={speed<=50} onClick={()=>rate(speed-5)}>−</button>
        <strong>{(speed/100).toFixed(2)}×</strong>
        <button aria-label="Faster" disabled={speed>=300} onClick={()=>rate(speed+5)}>+</button>
      </div>
      {catchUp(position,seek)}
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
    {error && <button onClick={()=>setTarget({...target,time:position})}>{error} Retry</button>}
  </>;
}
