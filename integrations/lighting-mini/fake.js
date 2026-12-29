// In-memory state only. No device, cloud, or controller imports.
export class Fake {
  mode = "fixture";
  controlEnabled = true;
  lights = new Map();
  async read(id) {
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
  async move(id, target, signal, active) {
    if (signal.aborted || !active()) return;
    this.lights.set(id, { ...(await this.read(id)), ...target, on: target.level > 0 });
  }
}
