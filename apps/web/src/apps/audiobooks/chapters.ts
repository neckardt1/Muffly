// Absolute seconds stay on the original playback timeline. A heading may span
// many files, and a single long upload can contain multiple seek windows.
export type Chapter = { part: string; title: string; start: number; end: number; section: number };

export function chapters(files: readonly {title:string; seconds:number}[]): Chapter[] {
  const headings: Chapter[] = [];
  const joins: number[] = [];
  let part = "", end = 0;
  for (const file of files) {
    const title = file.title.trim().replace(/\s+/g," ");
    const start = end;
    joins.push(start);
    end += file.seconds;
    const last = headings.at(-1);
    if (last?.title === title) { last.end = end; continue; }
    if (/^part\s/i.test(title)) part = title;
    if (/^(appendix|epilogue|final note|afterword)\b/i.test(title)) part = "";
    // Keep the spoken part announcement at the start of its first chapter.
    if (last && last.title === part && last.end-last.start < 120) {
      last.title = title;
      last.end = end;
    } else headings.push({part, title, start, end, section:0});
  }
  const result: Chapter[] = [];
  for (const heading of headings) {
    let {start,end} = heading;
    const previous = result.at(-1);
    if (previous && end-start < 120 && previous.part === heading.part && end-previous.start <= 2700) {
      previous.title += " · " + heading.title;
      previous.end = end;
      continue;
    }
    let section = 0;
    while (end-start > 2700) {
      // Prefer a natural narration join. Reserve room for the last section.
      const limit = Math.min(start+2700,end-120);
      const split = joins.findLast(t=>t<=limit && t>=start+120) ??
        start+(end-start)/Math.ceil((end-start)/2700);
      result.push({...heading,start,end:split,section:++section});
      start = split;
    }
    result.push({...heading,start,section:section ? section+1 : 0});
  }
  return result;
}
