// Service Worker von Familio (Web-App fürs iPhone).
// App-Dateien: erst Netz (max. 6 s), sonst gespeicherte Fassung → startet auch
// ohne Empfang. Schriften von Google werden dauerhaft gespeichert. Der
// Abgleich mit Supabase läuft immer übers Netz.
const APP = 'familio-app-v1';

self.addEventListener('install', (e) => {
  self.skipWaiting();
  e.waitUntil(caches.open(APP).then((c) => Promise.all(
    ['./', 'index.html', 'manifest.json', 'flutter_bootstrap.js', 'main.dart.js',
     'canvaskit/canvaskit.js', 'canvaskit/canvaskit.wasm', 'icons/Icon-192.png',
     'assets/FontManifest.json', 'assets/AssetManifest.bin.json',
     'assets/fonts/MaterialIcons-Regular.otf']
      .map((u) => fetch(u, { cache: 'reload' })
        .then((r) => (r.ok ? c.put(u, r) : null)).catch(() => {})))));
});

self.addEventListener('activate', (e) => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) {
      if (k !== APP) await caches.delete(k);
    }
    await self.clients.claim();
  })());
});

function zeitlimit(ms) {
  return new Promise((_, nein) => setTimeout(() => nein(new Error('Zeitlimit')), ms));
}

async function erstNetz(req) {
  const cache = await caches.open(APP);
  // Immer beim Server nachfragen (no-cache = mit ETag prüfen), damit neue
  // Versionen sofort ankommen. Dauert es zu lange, gibt es die gespeicherte
  // Fassung – die Abfrage läuft weiter und aktualisiert den Speicher.
  const netz = fetch(req, { cache: 'no-cache' }).then((res) => {
    if (res && res.ok) cache.put(req, res.clone());
    return res;
  });
  netz.catch(() => {});
  try {
    return await Promise.race([netz, zeitlimit(6000)]);
  } catch (_) {
    const alt = await cache.match(req, { ignoreSearch: true });
    if (alt) return alt;
    if (req.mode === 'navigate') {
      const start = await cache.match('index.html') || await cache.match('./');
      if (start) return start;
    }
    return Response.error();
  }
}

async function erstSpeicher(req) {
  const cache = await caches.open(APP);
  const alt = await cache.match(req);
  if (alt) return alt;
  const res = await fetch(req);
  if (res.ok) await cache.put(req, res.clone());
  return res;
}

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin === self.location.origin) {
    e.respondWith(erstNetz(req));
  } else if (url.hostname.endsWith('gstatic.com') || url.hostname.endsWith('googleapis.com')) {
    e.respondWith(erstSpeicher(req));
  }
});
