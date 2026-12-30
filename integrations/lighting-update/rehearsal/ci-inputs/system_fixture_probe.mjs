// Synthetic UID-only probe. No real paths or Matter. Identity probe dials loopback only.
import { createRequire } from "node:module";
import { createHash } from "node:crypto";
import { constants, openSync, fstatSync, readFileSync, closeSync, realpathSync } from "node:fs";
import { join } from "node:path";
import { idle } from "./admin/checkpoint.mjs";
const root=realpathSync(process.argv[2]),op=process.argv[3],arg=process.argv[4];
if(process.getuid()===0||process.getuid()!==process.getgid()||
  !/^\/private\/var\/tmp\/muffly-system-integration-[a-f0-9]{32}$/.test(root))throw Error("synthetic probe only");
const dir=join(root,"data"),runtime=join(root,"admin","runtime");
function load(name){
  const fd=openSync(join(dir,name),constants.O_RDONLY|constants.O_NOFOLLOW|constants.O_NONBLOCK);
  try{const s=fstatSync(fd);if(!s.isFile()||s.uid!==process.getuid()||s.nlink!==1||(s.mode&0o077)||s.size>65536)throw Error("bad fixture state");
    return JSON.parse(readFileSync(fd,"utf8"))}finally{closeSync(fd)}
}
if(op==="ack"&&arg===undefined){
  const a=load("loader-status.json");
  process.stdout.write(JSON.stringify(Object.fromEntries(["abi","epoch","nonce","phase","target","pin","mode","pid","quiet"].map(k=>[k,a[k]]))));
}else if(op==="idle"&&arg===undefined){
  process.stdout.write(await idle(dir,runtime)?"yes":"no");
}else if(op==="identity"&&/^[1-9][0-9]*$/.test(arg)){
  const { Endpoint, EndpointAddr, EndpointTicket, RelayMode, SecretKey }=createRequire(join(runtime,"package.json"))("@number0/iroh");
  const ep=load("endpoint.json"),key=SecretKey.fromBytes(Buffer.from(load("identity.json"),"hex"));
  const addr=EndpointTicket.fromString(ep.ticket).endpointAddr(),pin=key.public().toString();
  if(ep.pid!==Number(arg)||ep.endpointId!==pin||addr.id().toString()!==pin||addr.relayUrl())throw Error("wrong identity");
  const direct=addr.directAddresses();
  if(!direct.length||!direct.every(x=>/^(127\.0\.0\.1|\[::1\]):[1-9][0-9]*$/.test(x)))throw Error("non-loopback fixture address");
  const b=Endpoint.builder();b.applyMinimal();b.relayMode(RelayMode.disabled());b.bindAddr("127.0.0.1:0");
  const client=await b.bind();
  try{const conn=await client.connect(new EndpointAddr(addr.id(),null,direct),Buffer.from("muffin-lighting/1"));
    if(conn.remoteId().toString()!==pin)throw Error("wrong peer");}
  finally{await client.close()}
  process.stdout.write(createHash("sha256").update(pin).digest("hex"));
}else process.exit(2);
