import { act } from "react";
import { createRoot } from "react-dom/client";
import { MemoryRouter } from "react-router";
import { expect, test, vi } from "vitest";
import { Home } from "../src/shell/Home";
import type { DailyPlan } from "../src/shell/daily-home";

const fixture=vi.hoisted(()=>({ plan:undefined as DailyPlan|undefined, stale:false, feedback:vi.fn(),complete:vi.fn(),skip:vi.fn() }));
vi.mock("../src/shell/session",()=>({useSiteSession:()=>({status:"signed-in",user:{id:"fixture-owner"}})}));
vi.mock("../src/shell/daily-home",async importOriginal=>{
  const actual=await importOriginal<typeof import("../src/shell/daily-home")>();
  return {...actual,useDailyHome:()=>({...fixture,failed:false,busy:false,canUndo:false,retry:vi.fn()})};
});

test("the user can open a prepared selection, skip/dismiss it, and still see independent deadlines; quiet and offline aren't empty by accident", async () => {
  const div=document.createElement("div");
  document.body.append(div);
  const root=createRoot(div);
  const day="2026-12-25";
  const base:DailyPlan={day,state:"prepared",updated_at:"2026-12-25T10:00:00Z",
    actions:[{id:"a",kind:"practice",target:"11111111-1111-4111-8111-111111111111",title:"Improv warmup",context:"Names and curiosity",status:"ready",total:5,answered:1},
      {id:"b",kind:"task",target:"task-id",title:"Résumé bullet",context:null,status:"ready",version:3},
      {id:"c",kind:"site",target:"finished",title:"Done item",context:null,status:"done"}],
    urgent_tasks:[{id:"due-id",title:"Real deadline",deadline_date:day,version:1}],
    fallback_tasks:[{id:"old",title:"Not chosen",deadline_date:null,version:1}],practice:{status:"resume",round_id:null}};
  fixture.plan=base;
  const render=()=>act(async()=>root.render(<MemoryRouter><Home/></MemoryRouter>));
  try {
    await render();
    expect(div.textContent).toContain("Improv warmup");
    expect(div.textContent).toContain("Names and curiosity");
    expect(div.textContent).toContain("Real deadline");
    expect(div.textContent).not.toContain("Done item");
    expect(div.textContent).not.toContain("Not chosen");
    expect(div.querySelector('a[href="/recall/?set=11111111-1111-4111-8111-111111111111"]')).not.toBeNull();
    const complete=div.querySelector('[aria-label="Complete Résumé bullet"]') as HTMLButtonElement;
    await act(async()=>complete.click());
    expect(fixture.complete).toHaveBeenCalledWith({id:"task-id",version:3});
    expect(div.textContent).not.toContain("Pick tasks");
    fixture.stale=true;
    await render();
    expect(div.textContent).toContain("Last known plan");
    expect((div.querySelector('[aria-label="Complete Résumé bullet"]') as HTMLButtonElement).disabled).toBe(true);
    fixture.plan={...base,state:"quiet",actions:[]};
    fixture.stale=false;
    await render();
    expect(div.textContent).toContain("A quiet day");
    expect(div.textContent).toContain("Real deadline");
    fixture.plan={...base,state:"unprepared",actions:[],practice:{status:"skipped",round_id:null}};
    await render();
    expect(div.textContent).toContain("No plan prepared yet");
    expect(div.textContent).toContain("Not chosen");
    expect(div.textContent).not.toContain("Skip today");
    expect(div.querySelector('a[href="/recall/"]')).not.toBeNull();
  } finally { await act(async()=>root.unmount());div.remove(); }
});
