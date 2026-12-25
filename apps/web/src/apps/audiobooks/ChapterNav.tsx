import { useState } from "react";
import { type Chapter } from "./chapters";
import { clock } from "./Audiobooks";

export function ChapterNav({list,time,seek,saved}:{
  list:Chapter[]; time:number; seek:(seconds:number)=>void; saved?:(chapter:Chapter)=>boolean
}) {
  const [drag,setDrag] = useState<{index:number;seconds:number}>();
  const index = drag?.index ?? Math.max(0,list.findLastIndex(c=>c.start<=time));
  const current = list[index];
  if (!current) return null;
  const {start,end,part,title,section} = current;
  const length = end-start;
  const elapsed = drag?.seconds ?? Math.min(length, Math.max(0,time-start));
  function commit(seconds:number) {
    setDrag(undefined);
    seek(start+Math.min(seconds,Math.max(0,length-0.05)));
  }
  const label = (c:Chapter) => c.section ? "Section "+c.section : c.title;
  return <>
    {part && part!==title && <small>{part}</small>}
    <h3>{title}{section ? " · "+label(current) : ""}</h3>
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
      <details onToggle={e=>{
        const menu=e.currentTarget;
        if (menu.open) menu.querySelector('[aria-current]')?.scrollIntoView({block:"nearest"});
      }}><summary>Chapters</summary>
        <div className="chapter-list">
          {list.map((c,i)=><div key={c.start}>
            {c.part && c.part!==c.title && list[i-1]?.part!==c.part && <h3>{c.part}</h3>}
            {c.section===1 && <strong>{c.title}</strong>}
            <button className="moment" aria-current={index===i ? "true":undefined} onClick={e=>{
              e.currentTarget.closest("details")!.open=false;
              seek(c.start);
            }}>
              {label(c)} <small>{clock(c.end-c.start)}{saved?.(c)?" ✓":""}</small>
            </button>
          </div>)}
        </div>
      </details>
      <button disabled={index===list.length-1} onClick={()=>seek(list[index+1].start)}>Next ›</button>
    </div>
  </>;
}
