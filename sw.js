// Guarda la app (panel) en el dispositivo para poder abrirla sin internet.
// Siempre intenta primero la red (así las actualizaciones llegan solas) y usa la copia si no responde en 4 s.
// Los datos de Supabase NO pasan por aquí: los maneja shared/offline.js.
const APP = 'altoque-app-v1', IMG = 'altoque-img-v1', LIB = 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.109.0';
const FILES = ['panel/', 'panel/manifest.webmanifest', 'shared/config.js', 'shared/offline.js', 'shared/common.js', 'shared/themes.js', 'shared/theme.css',
  'shared/logo.png', 'shared/icon-192.png', 'shared/icon-512.png', LIB];

self.addEventListener('install', e => {
  self.skipWaiting();
  e.waitUntil(caches.open(APP).then(c => Promise.allSettled(FILES.map(f => c.add(f)))));
});
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));

const networkFirst = async (req, name) => {
  const c = await caches.open(name);
  try {
    const res = await Promise.race([fetch(req), new Promise((_, no) => setTimeout(no, 4000))]);
    if (res.ok || res.type === 'opaque') c.put(req, res.clone());
    return res;
  } catch { return (await c.match(req, { ignoreSearch: req.mode === 'navigate' })) || Response.error(); }
};
const cacheThenUpdate = async (req, name) => {
  const c = await caches.open(name), hit = await c.match(req);
  const net = fetch(req).then(res => { if (res.ok || res.type === 'opaque') c.put(req, res.clone()); return res; }).catch(() => hit || Response.error());
  return hit || net;
};

self.addEventListener('fetch', e => {
  const r = e.request, u = new URL(r.url);
  if (r.method !== 'GET' || u.pathname.endsWith('/version.json')) return;
  if (u.hostname.endsWith('.supabase.co')) { if (r.destination === 'image') e.respondWith(cacheThenUpdate(r, IMG)); return; }   // fotos del menú; los datos no
  if (r.destination === 'image' && u.origin !== location.origin) return e.respondWith(cacheThenUpdate(r, IMG));
  if (u.origin === location.origin || r.url.startsWith(LIB)) e.respondWith(networkFirst(r, APP));
});
