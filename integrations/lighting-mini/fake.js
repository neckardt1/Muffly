// In-memory state only. No device, cloud, or controller imports.
export class Fake {
  mode = "fixture";
  controlEnabled = true;
  lights = new Map();
  snapshot(id) {
    return (
      this.lights.get(id) ?? {
        on: true,
        level: 180,
        temperature: true,
        mired: 330,
        minMired: 153,
        maxMired: 500,
      }
    );
  }
  async read(id) {
    return this.snapshot(id);
  }
  async move(id, target, signal, active) {
    signal.throwIfAborted();
    if (!active()) throw Error("Expired");
    this.lights.set(id, { ...this.snapshot(id), ...target, on: target.level > 0 });
    return this.snapshot(id);
  }
}
