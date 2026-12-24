const assets = __ASSETS__;
const base = self.registration.scope;
const prefix = "books-shell:" + base;
const version = prefix + assets.join(",");
self.addEventListener("install", event => event.waitUntil((async () => {
  const cache = await caches.open(version);
  await cache.addAll(["index.html", ...assets].map(path => new Request(base + path, { cache: "reload" })));
  await self.skipWaiting();
})()));
self.addEventListener("activate", event => event.waitUntil((async () => {
  for (const key of await caches.keys()) if (key.startsWith(prefix) && key !== version) await caches.delete(key);
  await self.clients.claim();
})()));
self.addEventListener("fetch", event => {
  const request = event.request;
  if (request.method !== "GET" || !request.url.startsWith(base)) return;
  const path = request.url.slice(base.length).split("?")[0];
  if (assets.includes(path)) {
    event.respondWith(caches.open(version).then(async cache => await cache.match(request) || fetch(request)));
  } else if (request.mode === "navigate" && /^(audiobooks\/?|apps\/?|)(index\.html)?$/.test(path)) {
    event.respondWith(fetch(request).catch(async () => {
      const shell = await (await caches.open(version)).match(base + "index.html");
      return new Response((await shell.text()).replace("<head>", '<head><base href="' + base + '">'),
        { headers: { "Content-Type": "text/html;charset=utf-8" } });
    }));
  }
});
