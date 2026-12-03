// Service worker — l'appli se rouvre même sans réseau (forêt, zone blanche).
// Les appels Supabase ne sont JAMAIS mis en cache : ils passent toujours par le réseau
// (la file d'envoi de l'appli gère elle-même les coupures).
const CACHE = 'orientation-v2';
const PRECACHE = ['./', './index.html', './manifest.json', './icon-192.png', './icon-512.png'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(PRECACHE)).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const req = e.request, url = new URL(req.url);
  if (req.method !== 'GET') return;
  if (url.hostname.endsWith('supabase.co')) return;           // données live : jamais en cache
  if (url.hostname.endsWith('tile.openstreetmap.org')) return; // tuiles de carte : pas de cache
  // Réseau d'abord (toujours la dernière version), cache en secours hors-ligne
  e.respondWith(
    fetch(req).then(res => {
      if (res && (res.ok || res.type === 'opaque')) { const copy = res.clone(); caches.open(CACHE).then(c => c.put(req, copy)); }
      return res;
    }).catch(() => caches.match(req).then(r => r || (req.mode === 'navigate' ? caches.match('./index.html') : undefined)))
  );
});
