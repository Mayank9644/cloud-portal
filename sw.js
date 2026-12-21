/* Fincept Cloud Host Control — Service Worker */
const CACHE_NAME = "fincept-cloud-host-v10";
const SHELL_ASSETS = [
  "./",
  "./index.html",
  "./avatar-ops/",
  "./avatar-ops/index.html",
  "./nifty-analyzer/",
  "./nifty-analyzer/index.html",
  "./manifest.json",
  "./assets/icon.svg",
  "./assets/portal-common.js"
];

function networkWithTimeout(request, ms) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), ms);
  return fetch(request, { signal: ctrl.signal }).finally(() => clearTimeout(timer));
}

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME).then((cache) => cache.addAll(SHELL_ASSETS)).then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys().then((keys) =>
      Promise.all(keys.filter((key) => key !== CACHE_NAME).map((key) => caches.delete(key)))
    ).then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const reqUrl = new URL(event.request.url);
  if (reqUrl.protocol !== "http:" && reqUrl.protocol !== "https:") return;

  // Network-first for dynamic endpoints/APIs/tunnels.
  if (
    reqUrl.pathname.endsWith("endpoints.json") ||
    reqUrl.pathname.includes("/api/") ||
    reqUrl.search.includes("t=") ||
    reqUrl.hostname.includes("trycloudflare.com") ||
    event.request.method !== "GET"
  ) {
    event.respondWith(
      fetch(event.request).catch(async () => {
        const cached = await caches.match(event.request);
        if (cached) return cached;
        return new Response(
          JSON.stringify({ error: "offline", detail: "network request failed and no cache available" }),
          { status: 503, headers: { "Content-Type": "application/json" } }
        );
      })
    );
    return;
  }

  // Network-first (2.5s timeout -> cache fallback) for HTML shells and portal JS
  // so users immediately receive portal updates without stale-cache lock-in.
  const isDocOrLogic =
    event.request.mode === "navigate" ||
    reqUrl.pathname.endsWith("/") ||
    reqUrl.pathname.endsWith(".html") ||
    reqUrl.pathname.endsWith("/portal-common.js");

  if (isDocOrLogic) {
    event.respondWith(
      networkWithTimeout(event.request, 2500)
        .then((networkResponse) => {
          if (networkResponse && networkResponse.status === 200 && networkResponse.type === "basic") {
            const copy = networkResponse.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put(event.request, copy));
          }
          return networkResponse;
        })
        .catch(async () => (await caches.match(event.request)) || new Response("offline", { status: 503 }))
    );
    return;
  }

  // Stale-While-Revalidate for static icons/manifest
  event.respondWith(
    caches.match(event.request).then((cachedResponse) => {
      const fetchPromise = fetch(event.request)
        .then((networkResponse) => {
          if (networkResponse && networkResponse.status === 200 && networkResponse.type === "basic") {
            const responseClone = networkResponse.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put(event.request, responseClone));
          }
          return networkResponse;
        })
        .catch(() => cachedResponse || new Response("offline", { status: 503 }));

      return cachedResponse || fetchPromise;
    })
  );
});
