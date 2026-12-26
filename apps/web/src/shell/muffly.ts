// Only the iOS host installs this reply handler. It checks the calling frame,
// origin, Supabase project and signed-in owner before returning anything.
type Bridge = {
  postMessage(request: { action: string; project: string }): Promise<unknown>;
};
type Host = Window & { webkit?: { messageHandlers?: { muffly?: Bridge } } };
const bridge = typeof window !== "undefined" && window.top === window
  ? (window as Host).webkit?.messageHandlers?.muffly : undefined;

export const inMuffly = !!bridge;

export async function nativeUser(project: string) {
  const user = await bridge?.postMessage({ action: "identity", project });
  if (!user || typeof user !== "object" || !("id" in user) || typeof user.id !== "string") {
    throw Error("Muffly account unavailable");
  }
  return { id: user.id };
}

export async function nativeToken(project: string) {
  const token = await bridge?.postMessage({ action: "token", project });
  if (!token || typeof token !== "string") throw Error("Muffly session unavailable");
  return token;
}

export async function nativeExperience(project: string, action: "open" | "photoChoice", args: Record<string, string>) {
  if (!bridge) throw Error("Native action unavailable");
  return bridge.postMessage({ ...args, project, action });
}
