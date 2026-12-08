// Permite instalar la app en el teléfono o la PC; no guarda copias: siempre usa la red
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('fetch', () => {});
