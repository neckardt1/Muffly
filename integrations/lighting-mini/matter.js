import { Environment, Logger, LogLevel, ServerNode } from "@matter/main";
import { Read, Invoke, InvokeResult } from "@matter/protocol";
import { LevelControl } from "@matter/main/clusters/level-control";
import { ColorControl } from "@matter/main/clusters/color-control";
import { join } from "node:path";
import { lstatSync } from "node:fs";
import { readPrivate } from "./files.js";
import { rooms, clamp } from "./schedule.js";

const fields = {
  "6/0": "on",
  "8/0": "level",
  "8/2": "min",
  "8/3": "max",
  "768/7": "mired",
  "768/16395": "minMired",
  "768/16396": "maxMired",
  "768/65532": "features",
  "768/65529": "commands",
};
const attributes = Object.keys(fields).map((key) => {
  const [clusterId, attributeId] = key.split("/").map(Number);
  return { endpointId: 1, clusterId, attributeId };
});

function validInt(x, a, b) {
  return Number.isInteger(x) && x >= a && x <= b;
}
export function normalize(a) {
  if (typeof a.on !== "boolean" || !validInt(a.level, 0, 254)) throw Error("Missing dimmer state");
  const min = validInt(a.min, 1, 253) ? a.min : 1;
  const max = validInt(a.max, min + 1, 254) ? a.max : 254;
  const temperature = Boolean(
    (a.features?.colorTemperature || (typeof a.features === "number" && a.features & 16)) &&
      a.commands?.includes(10) &&
      validInt(a.minMired, 1, 1000) &&
      validInt(a.maxMired, a.minMired, 1000),
  );
  const mired = temperature && validInt(a.mired, a.minMired, a.maxMired) ? a.mired : undefined;
  return {
    on: a.on,
    level: a.level,
    min,
    max,
    temperature,
    minMired: a.minMired,
    maxMired: a.maxMired,
    mired,
  };
}

export function transitions(base, target) {
  if (!validInt(target.transition, 1, 50) || !validInt(target.level, 0, 254))
    throw Error("Transition out of range");
  const options = { transitionTime: target.transition, optionsMask: {}, optionsOverride: {} };
  const level = target.level === 0 ? 0 : clamp(target.level, base.min + 1, base.max);
  const commands = [
    { endpoint: 1, cluster: LevelControl, command: "moveToLevelWithOnOff", fields: { level, ...options } },
  ];
  if (target.mired !== undefined && base.temperature && level !== 0) {
    if (!validInt(target.mired, base.minMired, base.maxMired)) throw Error("Temperature out of range");
    commands.push({
      endpoint: 1,
      cluster: ColorControl,
      command: "moveToColorTemperature",
      fields: { colorTemperatureMireds: target.mired, ...options },
    });
  }
  return commands.map((c) => ({
    ...Invoke({ commands: [c] }),
    batchDuration: false,
    requireExistingSession: true,
  }));
}

function within(task, signal) {
  signal.throwIfAborted();
  return new Promise((resolve, reject) => {
    const abort = () => reject(signal.reason);
    signal.addEventListener("abort", abort, { once: true });
    task.then(resolve, reject).finally(() => signal.removeEventListener("abort", abort));
  });
}

export function hardware(root, armed = false) {
  const storage = join(root, "storage");
  const mapping = JSON.parse(readPrivate(join(root, "rooms.json")));
  const ids = new Map(rooms.map(({ id }) => [id, mapping?.[id]?.peer]));
  if ([...ids.values()].some((peer) => !peer) || new Set(ids.values()).size !== rooms.length)
    throw Error("Expected four distinct controller peers");
  for (const dir of [storage, join(storage, "mini-lamp")]) {
    const st = lstatSync(dir);
    if (!st.isDirectory() || st.uid !== process.getuid() || st.mode & 0o077)
      throw Error("Private fabric directory required");
  }
  Logger.level = LogLevel.FATAL;
  Logger.logPayloads = false;
  Logger.log = () => {};
  Environment.default.vars.set("path.root", storage);
  Environment.default.vars.set("storage.path", storage);
  let controller;
  const pending = new Map(),
    limits = new Map();
  async function connect(id, signal) {
    if (!ids.has(id)) throw Error("Unknown room");
    controller ??= ServerNode.create(ServerNode.RootEndpointWithoutGroupcast, { id: "mini-lamp" }).catch(
      (error) => {
        controller = undefined;
        throw error;
      },
    );
    const node = (await within(controller, signal)).peers.get(ids.get(id));
    if (!node) throw Error("Missing saved peer");
    if (!pending.has(id))
      pending.set(
        id,
        node.start().finally(() => pending.delete(id)),
      );
    await within(pending.get(id), signal);
    return node;
  }
  return {
    mode: "matter",
    controlEnabled: armed,
    async read(id, signal) {
      const abort = AbortSignal.any([signal, AbortSignal.timeout(15000)]);
      const node = await connect(id, abort);
      const values = {};
      const req = { ...Read({ attributes }), includeKnownVersions: true, abort };
      for await (const chunk of node.interaction.read(req)) {
        for await (const entry of chunk) {
          if (entry.kind !== "attr-value") continue;
          const label = fields[entry.path.clusterId + "/" + entry.path.attributeId];
          if (label === "commands") (values.commands ??= []).push(...[].concat(entry.value ?? []));
          else if (label) values[label] = entry.value;
        }
      }
      const base = normalize(values);
      limits.set(id, base);
      return base;
    },
    async move(id, target, signal, active) {
      if (!armed) throw Error("Hardware locked");
      // Refresh capabilities after process restart. Never assume color support.
      if (!limits.has(id)) await this.read(id, signal);
      const abort = AbortSignal.any([signal, AbortSignal.timeout(3000)]);
      const peer = await connect(id, abort);
      const requests = transitions(limits.get(id), target);
      for (const request of requests) {
        abort.throwIfAborted();
        if (!active()) throw Error("Transition no longer active");
        await InvokeResult.responseOfSingleCommand(peer.interaction.invoke({ ...request, abort }));
      }
    },
    async close() {
      if (controller) await (await controller).close();
    },
  };
}
