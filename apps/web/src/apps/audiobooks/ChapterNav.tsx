import { type ReactNode, useEffect, useRef, useState } from "react";
import { type Chapter } from "./chapters";
import { clock } from "./Audiobooks";

export function ChapterNav({list,time,seek,saved,children}:{
  children:ReactNode; list:Chapter[]; time:number; seek:(seconds:number)=>void; saved?:(chapter:Chapter)=>boolean
}) {
  const [drag,setDrag] = useState<{index:number;seconds:number}>();
  const index = drag?.index ?? Math.max(0,list.findLastIndex(c=>c.start<=time));
  const current = list[index];
  const contents = useRef<HTMLElement>(null);
  useEffect(()=>{
    const box = contents.current;
    const row = box?.querySelector<HTMLElement>("[aria-current]");
    if (box && row) box.scrollTop = row.offsetTop - box.clientHeight / 3;
  },[index]);
  if (!current) return null;
  const {start,end,part,title} = current;
  const length = end-start;
  const elapsed = drag?.seconds ?? Math.min(length, Math.max(0,time-start));
  function commit(seconds:number) {
    setDrag(undefined);
    seek(start+Math.min(seconds,Math.max(0,length-0.05)));
  }
  const group = (c?:Chapter) => c?.title.includes(" › ") ? c.title.split(" › ")[0] : "";
  const label = (c:Chapter) => (c.title.split(" › ")[1] || c.title) + (c.section ? " · "+clock(c.start) : "");
  return <>
    {part && part!==title && <small>{part}</small>}
    <h3>{title}{current.section ? " · "+clock(start) : ""}</h3>
    <input type="range" aria-label="Chapter position" min="0" max={length} step="0.1"
      value={elapsed}
      onPointerDown={e=>{
        e.currentTarget.setPointerCapture(e.pointerId);
        setDrag({index,seconds:elapsed});
      }}
      onPointerCancel={()=>setDrag(undefined)}
      onPointerUp={e=>commit(e.currentTarget.valueAsNumber)}
      onChange={e=>drag ? setDrag({index,seconds:e.target.valueAsNumber}) : commit(e.target.valueAsNumber)}/>
    <div className="times"><span>{clock(elapsed)}</span><span>{clock(length)}</span></div>
    <div className="chapter-nav">
      <button disabled={!index} onClick={()=>seek(list[index-1].start)}>‹ Previous</button>
      <span>{index+1} / {list.length}</span>
      <button disabled={index===list.length-1} onClick={()=>seek(list[index+1].start)}>Next ›</button>
    </div>
    {children}
    <h3>Chapters</h3>
    <nav className="chapter-list" ref={contents} aria-label="Chapters">
      {list.map((c,i)=><div key={c.start}>
        {c.part && c.part!==c.title && list[i-1]?.part!==c.part && <h4>{c.part}</h4>}
        {group(c) && group(list[i-1])!==group(c) && <strong>{group(c)}</strong>}
        <button className="moment" aria-current={index===i ? "true":undefined} onClick={()=>seek(c.start)}>
          {label(c)} <small>{clock(c.end-c.start)}{saved?.(c)?" ✓":""}</small>
        </button>
      </div>)}
    </nav>
  </>;
}
