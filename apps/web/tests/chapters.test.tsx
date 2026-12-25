import { expect, test } from "vitest";
import { chapters } from "../src/apps/audiobooks/chapters";

test("group across files, retain the part announcement and split at narration joins",()=>{
  const files = ["Preface","Preface","Part One: Sea","Tides","Tides","Tides","Appendix A"]
    .map((title,i)=>({title,seconds:[117,133,4,900,900,900,230][i]}));
  const list = chapters(files);
  expect(list.map(c=>[c.title,c.start,c.end,c.section])).toEqual([
    ["Preface",0,250,0],["Tides",250,2054,1],["Tides",2054,2954,2],["Appendix A",2954,3184,0]
  ]);
  expect(list.map(c=>c.part)).toEqual(["","Part One: Sea","Part One: Sea",""]);
  expect(chapters(files.slice(0,4)).at(-1)?.end).toBe(1154);
  expect(chapters([])).toEqual([]);
});

test("long uploads and short headings preserve the timeline",()=>{
  const list=chapters([{title:"Demo",seconds:7200}]);
  expect(list.map(c=>c.start)).toEqual([0,2400,4800]);
  expect(list.at(-1)?.end).toBe(7200);
  const short=chapters([{title:"Sea",seconds:300},{title:"Coda",seconds:15}]);
  expect(short.map(c=>[c.title,c.end])).toEqual([["Sea · Coda",315]]);
});
