import { useEffect, useRef, useState } from "react";
import { AccountSignIn } from "../../shell/AccountSignIn";
import { useSiteSession } from "../../shell/session";
import { inMuffly } from "../../shell/muffly";
import { sharingClient } from "../sites/sharing";
import darkTheme from "./dark.css?inline";

// Only this reviewed package can execute, even if another private page replaces it.
// The ordinary Sites viewer remains scriptless.
const digest = "edcc9d00fb6d34bed73f207e818f0ae3af207052c6e86ce9206edecda42b4f71";

async function loadQuiz() {
  const client = sharingClient();
  await client.rpc("claim_site_invitations");
  const { data } = await client.from("site_pages").select("html")
    .eq("site_slug","nounly-practice-v3").eq("path","").maybeSingle().throwOnError();
  if (!data) return null;
  const hash = await crypto.subtle.digest("SHA-256",new TextEncoder().encode(data.html));
  const hex = Array.from(new Uint8Array(hash),byte=>byte.toString(16).padStart(2,"0")).join("");
  if (hex !== digest) throw Error("Unexpected quiz version");
  // The reviewed v3 page is light-only. Apply local styles inside its sandbox
  // after verification so appearance changes don't reload the quiz.
  return data.html.replace("</head>", () => `<style media="(prefers-color-scheme: dark)">${darkTheme}</style></head>`);
}

function Practice({owner}:{owner:string}) {
  const { isCurrent } = useSiteSession();
  const frame = useRef<HTMLIFrameElement>(null);
  const [html,setHtml] = useState<string|null>();
  const [failed,setFailed] = useState(false);
  const [attempt,retry] = useState(0);
  const key = "nounly:v3:"+owner;

  useEffect(()=>{
    let active = true;
    loadQuiz().then(page=>{
      if (active && isCurrent()) setHtml(page);
    }).catch(()=>{ if (active && isCurrent()) setFailed(true); });
    function save(event:MessageEvent) {
      const child = frame.current?.contentWindow;
      if (!child || event.source !== child || event.origin !== "null" || !isCurrent() ||
          typeof event.data?.nounly !== "string") return;
      try { localStorage.setItem(key,event.data.nounly); }
      catch { child.postMessage({storageFailed:true},"*"); }
    }
    window.addEventListener("message",save);
    return ()=>{ active=false; window.removeEventListener("message",save); };
  },[key,isCurrent,attempt]);

  if (!html) return <section className="launcher"><h1>Nounly</h1>
    {failed || html === null ? <>
      <p>{failed ? "Couldn’t open Nounly." : "This quiz hasn’t been shared with your account."}</p>
      <button onClick={()=>{ setFailed(false); setHtml(undefined); retry(n=>n+1); }}>Retry</button>
    </> : <p role="status">Loading quiz…</p>}
  </section>;

  return <iframe ref={frame} title="Nounly" sandbox="allow-scripts allow-downloads allow-forms"
    referrerPolicy="no-referrer" srcDoc={html}
    className={inMuffly ? "experience native" : "experience"}
    onLoad={()=>{
      if (!isCurrent()) return;
      const child = frame.current?.contentWindow;
      // Sandboxed srcdoc has an opaque origin. Only send this quiz's device-local progress.
      try { child?.postMessage({openNounly:true,native:inMuffly,progress:localStorage.getItem(key)},"*"); }
      catch {
        child?.postMessage({openNounly:true,native:inMuffly,progress:null},"*");
        child?.postMessage({storageFailed:true},"*");
      }
    }}/>;
}

export function Nounly() {
  const {user,status} = useSiteSession();
  if (status === "signed-in" && user) return <Practice key={user.id} owner={user.id}/>;
  return <section className="launcher"><h1>Nounly</h1>
    {status === "signed-out" ? <AccountSignIn/> :
      <p>{status === "loading" ? "Checking your session…" : "Account unavailable"}</p>}
  </section>;
}
