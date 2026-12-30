// Only install inside the independently pinned disposable-VM fixture.
// Dynamic scheduler functions run as the synthetic UID with no real Matter.
import { existsSync, readFileSync, realpathSync, appendFileSync, lstatSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { setTimeout as wait } from "node:timers/promises";
import { execFileSync } from "node:child_process";
import { authority, verifyModules } from "./admin/authority.mjs";
import { runGuarded } from "./admin/guarded.mjs";

const root = realpathSync(process.argv[2]);
if (process.getuid() === 0 || process.getuid() !== process.getgid() ||
    !/^\/private\/var\/tmp\/muffly-system-integration-[a-f0-9]{32}$/.test(root))
  throw Error("synthetic worker only");
const admin = join(root, "admin"), dir = join(root, "data");
const receipt = JSON.parse(readFileSync(join(admin, "fixture-pins.json")));
const spec = { job: receipt.job, pin: receipt.entry };
const read = authority({owner:0, admin, job:join(root,"worker.plist"), entry:join(root,"worker.mjs"), spec, mode:"enabled"});
const grant = read();
// Root-selected exact direct interpreter, never Apple's developer-tool shim.
const cfgPath=join(root,"python.json"),cfgInfo=lstatSync(cfgPath);
if(!cfgInfo.isFile()||cfgInfo.uid!==0||cfgInfo.nlink!==1||(cfgInfo.mode&0o022)||cfgInfo.size>512)
  throw Error("unsealed fixture interpreter");
const {path:python} = JSON.parse(readFileSync(cfgPath));
const protectedPython="/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/bin/python3.9";
if(python!==protectedPython&&python!==join(root,"python/bin/python3.9"))throw Error("unknown fixture interpreter");
const selectedTarget=execFileSync(python,["-ISB",join(root,"selector.py"),root],{
  cwd:root,env:{PATH:"/usr/bin:/bin"},timeout:4000,maxBuffer:256,encoding:"utf8",
  stdio:["ignore","pipe","ignore"],
}).trim();
if(selectedTarget!==grant.target)throw Error("fixture trial selection mismatch");
const runtime = join(admin, "runtime"), selected = join(admin, selectedTarget);
verifyModules(selected, 0, grant.pin);
const { Fake } = await import(pathToFileURL(join(runtime,"fake.js")).href);
const { trusted } = await import(pathToFileURL(join(runtime,"authorize.js")).href);
const device = new Fake();
device.close = async () => {};
const move = device.move.bind(device);
device.move = async (id,target,signal,active) => {
  // This is only a synthetic trace, never a hardware operation.
  appendFileSync(join(dir,"moves.jsonl"),JSON.stringify({phase:grant.phase,pid:process.pid,kind:"requested"})+"\n",{mode:0o600});
  while (existsSync(join(dir,"stall")) && !signal.aborted) await wait(10);
  if (active() && !signal.aborted)
    appendFileSync(join(dir,"moves.jsonl"),JSON.stringify({phase:grant.phase,pid:process.pid,kind:"accepted"})+"\n",{mode:0o600});
  return move(id,target,signal,active);
};
await runGuarded({dir,handoff:dir,device,loopback:true,port:0,allowed:id=>trusted(dir).includes(id)},
  {read,selected,runtime});
