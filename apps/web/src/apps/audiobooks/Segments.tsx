import { useEffect, useRef, useState } from "react";
import { downloaded, segmentAudio, type Book } from "./library";
import { clock } from "./Audiobooks";

const status = { queued:"Preparing more", ready:"2h buffer ready", complete:"Complete",
  credits:"Generation paused · add OpenRouter credit", paused:"Generation paused" };

type Props = { user:string; book:Book; resume:number; speed:number; rate:(n:number)=>void;
  save:(position:number,played:boolean)=>void; jump?:{seconds:number} };

export function Segments({ user, book, resume, speed, rate, save, jump }:Props) {
  const edition = book.edition!;
  const parts = edition.segments;
  let total = 0;
  const starts = parts.map(part => { const start = total; total += part.seconds; return start; });
  const locate = (time:number) => Math.max(0,starts.findLastIndex(start => start <= time));
  const [target,setTarget] = useState({index:locate(resume),time:resume,play:false});
  const [position,setPosition] = useState(resume);
  const [cached,setCached] = useState(new Set<number>());
  const [loading,setLoading] = useState(false);
  const [playing,setPlaying] = useState(false);
  const [available,setAvailable] = useState(false);
  const [error,setError] = useState("");
  const audio = useRef<HTMLAudioElement>(null);
  const index = target.index;
  const part = parts[index];
  const offset = starts[index] ?? 0;
  const last = useRef(0);
  const playingFrom = useRef(0);
  const switching = useRef(false);
  const latest = useRef({speed,save});
  latest.current = {speed,save};

  function checkpoint(el:HTMLAudioElement) {
    if (!el.duration || el.seeking) return;
    const time = offset + (el.ended ? part.seconds : Math.min(el.currentTime,part.seconds));
    latest.current.save(time,el.currentTime-playingFrom.current >= 0.5);
    last.current = Date.now();
    playingFrom.current = el.currentTime;
  }

  function seek(time:number, play=playing, log=true) {
    const next = Math.min(total,Math.max(0,time));
    const i = locate(next);
    if (!navigator.onLine && !cached.has(i)) { setError("Download this part online first."); return; }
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
    setError("");
    setPlaying(false);
    const hide = () => { if (!el.paused) checkpoint(el); };
    window.addEventListener("pagehide",hide);
    void segmentAudio(user,book,index).then(async blob => {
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
    }).catch(()=>{ if (active) setError("Part unavailable. Check connection or storage."); });
    return () => {
      active = false;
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
  useEffect(() => {
    if (!available || !playing || !parts[index+1] || !navigator.onLine) return;
    void segmentAudio(user,book,index+1).then(()=>downloaded(user,book)).then(setCached).catch(()=>{});
  },[available,playing,index,parts.length]);

  async function offline() {
    setLoading(true);
    try {
      for (let i=index;i<parts.length && starts[i]<position+7200;i++) {
        await segmentAudio(user,book,i);
        setCached(current => new Set(current).add(i));
      }
    } catch { setError("Download interrupted. Tap again to resume."); }
    finally { setLoading(false); }
  }

  return <>
    <small>{clock(total)} ready · {status[edition.status]}</small>
    {part && <>
      <h3>{part.title} · {index+1}/{parts.length}</h3>
      <audio ref={audio} key={index}
        onPlay={()=>{setPlaying(true);last.current=Date.now();}}
        onPause={e=>{setPlaying(false);if (!e.currentTarget.ended) checkpoint(e.currentTarget);}}
        onTimeUpdate={e=>{
          const el=e.currentTarget;
          if (!el.duration) return;
          setPosition(offset+el.currentTime);
          if (!el.paused && Date.now()-last.current>10000) checkpoint(el);
        }}
        onEnded={e=>{
          checkpoint(e.currentTarget);
          if (parts[index+1]) seek(starts[index+1],true,false);
          else setPlaying(false);
        }}/>
      <input type="range" aria-label="Position" min="0" max={total} value={position} step="1"
        onChange={e=>seek(Number(e.target.value))}/>
      <div className="times"><span>{clock(position)}</span><span>{clock(total)}</span></div>
      <div className="transport">
        <button aria-label="Back 15 seconds" onClick={()=>seek(position-15)}>−15</button>
        <button className="primary" disabled={!available} onClick={()=>playing ? audio.current!.pause() :
          void audio.current!.play().catch(()=>setError("Unable to play."))}>{playing?"Pause":"Play"}</button>
        <button aria-label="Forward 30 seconds" onClick={()=>seek(position+30)}>+30</button>
      </div>
      <div className="transport">
        <button aria-label="Slower" disabled={speed<=50} onClick={()=>rate(speed-5)}>−</button>
        <strong>{(speed/100).toFixed(2)}×</strong>
        <button aria-label="Faster" disabled={speed>=300} onClick={()=>rate(speed+5)}>+</button>
      </div>
      <button disabled={loading || !navigator.onLine} onClick={offline}>{loading?"Saving…":"Save up to 2h offline"}</button>
      <details><summary>Parts · {cached.size} saved</summary>
        {parts.map((p,i)=><button key={i} className="book" onClick={()=>seek(starts[i])}>
          {i+1}. {p.title} <small>{clock(p.seconds)}{cached.has(i)?" ✓":""}</small>
        </button>)}
      </details>
    </>}
    {error && <button onClick={()=>setTarget({...target,time:position})}>{error} Retry</button>}
  </>;
}
