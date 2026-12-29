// Modo sin conexión del panel (se carga antes de common.js).
//  - Lo que se lee se guarda en el dispositivo y se usa si se cae el internet.
//  - Sin internet SOLO se guardan en cola los pedidos nuevos y los cambios de estado; se envían solos al volver.
//    Todo lo demás (menú, inventario, ajustes, borrar...) se bloquea para no dañar la información.
//  - Este dispositivo nunca sube su copia: la base de datos manda siempre. Un dispositivo nuevo o vacío no puede borrar nada.
(() => {
  const L = localStorage, BASE = CONFIG.SUPABASE_URL + '/rest/v1/', Q = 'off:q', CACHE = 'altoque-data';
  const real = window.fetch.bind(window);
  const uuid = () => crypto.randomUUID ? crypto.randomUUID() : ([1e7] + -1e3 + -4e3 + -8e3 + -1e11).replace(/[018]/g, c => (c ^ crypto.getRandomValues(new Uint8Array(1))[0] & 15 >> c / 4).toString(16));
  const OFF = window.OFF = { up: false, uid: null, sb: null };
  const subs = [], emit = () => subs.forEach(f => f());
  OFF.on = f => subs.push(f);

  // ---- Identidad del dispositivo (se envía en cada petición para el registro interno)
  const ua = navigator.userAgent;
  const auto = (window.Capacitor?.isNativePlatform?.() ? 'APK ' : '') + (/Android/.test(ua) ? 'Android' : /iPhone|iPad/.test(ua) ? 'iPhone' : /Windows/.test(ua) ? 'Windows' : /Mac/.test(ua) ? 'Mac' : 'PC')
    + ' ' + (/Edg\//.test(ua) ? 'Edge' : /Firefox/.test(ua) ? 'Firefox' : /Chrome/.test(ua) ? 'Chrome' : 'Safari');
  if (!L.getItem('dev:id')) L.setItem('dev:id', uuid());
  const clean = s => s.normalize('NFD').replace(/[^\x20-\x7e]/g, '').trim().slice(0, 40);
  OFF.deviceId = L.getItem('dev:id');
  OFF.name = () => clean(L.getItem('dev:name') || auto) || auto;
  OFF.setName = v => v.trim() ? L.setItem('dev:name', v.trim()) : L.removeItem('dev:name');

  // ---- Estado de la conexión con la base de datos
  const mark = u => { if (u !== OFF.up) { OFF.up = u; emit(); if (u) OFF.flush(); } };
  const tryFetch = (url, init, ms) => {
    const c = new AbortController(), t = setTimeout(() => c.abort(), ms);
    return real(url, { ...init, signal: c.signal }).finally(() => clearTimeout(t));
  };
  OFF.ping = async () => {
    try { const r = await tryFetch(BASE + 'settings?select=key&limit=1', { headers: { apikey: CONFIG.SUPABASE_ANON_KEY } }, 6000); mark(r.status < 500); return r.status < 500; }
    catch { mark(false); return false; }
  };
  setInterval(OFF.ping, 15000);
  addEventListener('online', OFF.ping); addEventListener('offline', () => mark(false));
  OFF.ping();

  // ---- Cola de pedidos y cambios de estado
  const rd = () => { try { return JSON.parse(L.getItem(Q) || '[]'); } catch { return []; } };
  const wr = q => { L.setItem(Q, JSON.stringify(q)); emit(); };
  const mine = () => rd().filter(x => x.uid === OFF.uid);
  OFF.pending = () => mine().length;
  OFF.isLocal = id => String(id).startsWith('local-');
  OFF.nextNum = () => { L.setItem('off:n', (+L.getItem('off:n') || 0) + 1); return 'L' + L.getItem('off:n'); };
  OFF.setOrder = (id, snap) => { const q = rd(), i = q.find(x => x.k === id.slice(6)); if (i) { i.snap = snap; wr(q); } };
  OFF.drop = id => wr(rd().filter(x => x.k !== id.slice(6)));
  OFF.markPrinted = id => L.setItem('off:pr', JSON.stringify([...JSON.parse(L.getItem('off:pr') || '[]'), id.slice(6)].slice(-60)));
  OFF.wasPrinted = key => !!key && JSON.parse(L.getItem('off:pr') || '[]').includes(key);
  // Pedidos todavía sin enviar + cambios de estado en espera, aplicados sobre lo que viene de la base de datos
  OFF.merge = rows => {
    const q = mine();
    rows.forEach(r => q.filter(x => x.kind === 'patch' && x.id === r.id).forEach(x => Object.assign(r, x.patch)));
    return rows.concat(q.filter(x => x.kind === 'order' && x.snap).map(x => ({ ...x.snap, id: 'local-' + x.k, local: true, err: x.err })))
      .filter(r => r.status !== 'cancelado');
  };
  let flushing = false;
  OFF.flush = async () => {
    if (flushing || !OFF.sb || !OFF.uid) return 0;
    flushing = true; let sent = 0;
    try {
      for (const it of mine()) {
        const { error } = it.kind === 'order' ? await OFF.sb.rpc('create_order', it.args) : await OFF.sb.from('orders').update(it.patch).eq('id', it.id);
        if (error && (!error.code || error.code === 'OFFLINE')) break;           // se cayó el internet otra vez: se sigue después
        const q = rd(), j = q.findIndex(x => x.k === it.k);
        if (j >= 0) { if (!error) { q.splice(j, 1); sent++; } else if (it.kind === 'order') q[j].err = error.message; else { q.splice(j, 1); OFF.failed?.(error.message); } }
        wr(q);
      }
    } finally { flushing = false; }
    if (sent) OFF.sent?.(sent);
    return sent;
  };

  // ---- Sesión guardada (para abrir el panel sin internet aunque la sesión haya vencido)
  OFF.storedUser = () => {
    try { const k = Object.keys(L).find(x => /^sb-.*-auth-token$/.test(x)); return k ? JSON.parse(L.getItem(k)).user || null : null; } catch { return null; }
  };
  OFF.clear = () => { try { caches.delete(CACHE); } catch { } };

  // ---- Intermediario de todas las peticiones a la base de datos
  const fail = msg => new Response(JSON.stringify({ code: 'OFFLINE', message: msg }), { status: 503, headers: { 'content-type': 'application/json' } });
  const NOACT = 'Sin conexión: esta acción necesita internet. No se guardó nada.';
  const cacheable = (m, p) => m === 'GET' && (/^(staff|settings|payment_methods|categories|products|product_options|delivery_zones|business_hours)\?/.test(p)
    || (p.startsWith('orders?select=*&created_at=gte.') && p.includes('status=neq.cancelado'))) || (m === 'POST' && (p === 'rpc/store_state' || p === 'rpc/product_capacity'));
  const keyOf = u => new Request(u.replace(/\d{4}-\d\d-\d\dT[\w.%]+/g, 'T'));
  const PATCH_OK = ['status', 'paid', 'paid_at'];

  // Manda la petición con el código del dispositivo; si el servidor no aceptara ese encabezado, sigue sin él (sin registro, pero sin caerse)
  const send = async (url, init, ms) => {
    const f = L.getItem('dev:hdr');
    if (f === 'off') return tryFetch(url, init, ms);
    const h = new Headers(init.headers); h.set('x-device-id', OFF.deviceId); h.set('x-device-name', OFF.name());
    try { const r = await tryFetch(url, { ...init, headers: h }, ms); L.setItem('dev:hdr', 'ok'); L.removeItem('dev:bad'); return r; }
    catch (e) {
      if (f === 'ok') throw e;
      const r = await tryFetch(url, init, ms);                                   // si esta también falla, es que no hay internet
      const n = (+L.getItem('dev:bad') || 0) + 1; L.setItem('dev:bad', n); if (n >= 2) L.setItem('dev:hdr', 'off');
      return r;
    }
  };

  OFF.fetch = async (input, init = {}) => {
    if (typeof input !== 'string' || !input.startsWith(BASE)) return real(input, init);   // login, fotos, etc. pasan directo
    const m = (init.method || 'GET').toUpperCase(), p = input.slice(BASE.length);
    const isOrder = m === 'POST' && p.startsWith('rpc/create_order'), isPatch = m === 'PATCH' && /^orders\?id=eq\./.test(p);
    let body = init.body, args;
    if (isOrder) { args = JSON.parse(body); args.p_key ||= uuid(); args.p_at ||= new Date().toISOString(); body = JSON.stringify(args); }
    const ck = window.caches && cacheable(m, p) ? keyOf(input) : null, ms = m === 'GET' || p.startsWith('rpc/') ? 12000 : 20000;
    let r;
    try { r = await send(input, { ...init, body }, ms); }
    catch (e) {
      if (flushing) throw e;
      mark(false);
      if (isOrder && OFF.uid) { const q = rd(); q.push({ k: args.p_key, kind: 'order', args, uid: OFF.uid, at: args.p_at }); wr(q); return new Response(JSON.stringify('local-' + args.p_key), { status: 200, headers: { 'content-type': 'application/json' } }); }
      if (isPatch) {
        const id = /id=eq\.([\w-]+)/.exec(p)?.[1], patch = JSON.parse(body || '{}');
        if (!id || OFF.isLocal(id) || !OFF.uid || Object.keys(patch).some(k => !PATCH_OK.includes(k))) return fail(NOACT);
        const q = rd(); q.push({ k: uuid(), kind: 'patch', id, patch, uid: OFF.uid, at: new Date().toISOString() }); wr(q);
        return new Response(null, { status: 204 });
      }
      if (ck) return (await (await caches.open(CACHE)).match(ck)) || fail('Sin conexión y este dispositivo aún no tiene datos guardados. Conéctalo a internet una vez.');
      return fail(m === 'GET' ? 'Sin conexión: no se pueden consultar estos datos.' : NOACT);
    }
    mark(r.status < 500);
    if (isOrder && (r.status === 404 || r.status === 400) && /PGRST202/.test(await r.clone().text())) {   // base sin actualizar: funciona como antes
      delete args.p_key; delete args.p_at; return send(input, { ...init, body: JSON.stringify(args) }, ms);
    }
    if (r.ok && ck) { const copy = r.clone(); caches.open(CACHE).then(c => c.put(ck, copy)).catch(() => { }); }
    return r;
  };
  window.SB_OPTS = { global: { fetch: OFF.fetch } };
})();
