const sb = supabase.createClient(CONFIG.SUPABASE_URL, CONFIG.SUPABASE_ANON_KEY, window.SB_OPTS);   // SB_OPTS solo existe en el panel (modo sin conexión)
const $ = s => document.querySelector(s);
const usd = n => '$' + Number(n).toFixed(2);
const fmt = n => Number(n).toLocaleString('es-VE', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const bs = (n, rate) => 'Bs ' + fmt(n * rate);
// Cuántas unidades de una moneda (USD, Bs o USDT) equivalen a 1 USD, según la tasa de referencia de Ajustes
const rateOf = (cur, cfg) => String(cur).toLowerCase() === 'bs' ? Number(cfg.tasa_bs) || 1 : 1;   // USD y USDT se pagan 1 a 1
// Texto de un monto en dólares convertido a la moneda de un método de pago
const money = (v, cur) => { const c = String(cur).toLowerCase(); return c === 'usd' ? usd(v) : (c === 'bs' ? 'Bs' : String(cur).toUpperCase()) + ' ' + fmt(v); };
const payAmt = (n, cur, cfg) => money(n * rateOf(cur, cfg), cur);
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));

function toast(msg) {
  const t = $('#toast');
  t.textContent = msg;
  t.classList.add('show');
  setTimeout(() => t.classList.remove('show'), 3500);
}

// Tareas en segundo plano (actualizaciones automáticas): si se cae la conexión no muestran avisos y se reintentan solas
let silent = 0;
async function bg(fn) {
  silent++;
  try { return await fn(); } catch { /* se reintenta en la próxima actualización */ } finally { silent--; }
}

async function run(promise) {
  const { data, error } = await promise;
  if (error) { if (!silent) toast(error.message); throw error; }
  return data;
}

async function loadSettings() {
  const rows = await run(sb.from('settings').select('*'));
  return Object.fromEntries(rows.map(r => [r.key, r.value]));
}

const DAYS = ['Dom', 'Lun', 'Mar', 'Mié', 'Jue', 'Vie', 'Sáb'];
const DEFAULT_THEME = { bg: '#017127', accent: '#f0ff24', ink: '#0b570d' };

// Aplica los colores guardados en Ajustes. prefix: 'cat' (catálogo) o 'pan' (panel).
// El color de las letras se calcula para que siempre se lean bien (contraste mínimo 4.5)
const rgb = h => [1, 3, 5].map(i => parseInt(h.substr(i, 2), 16));
const blend = (a, b, t) => '#' + rgb(a).map((v, i) => Math.round(v * (1 - t) + rgb(b)[i] * t).toString(16).padStart(2, '0')).join('');
const lum = h => { const [r, g, b] = rgb(h).map(v => { v /= 255; return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; }); return 0.2126 * r + 0.7152 * g + 0.0722 * b; };
const contrast = (a, b) => { const [x, y] = [lum(a), lum(b)].sort((p, q) => q - p); return (x + 0.05) / (y + 0.05); };
const best = bg => contrast('#ffffff', bg) >= contrast('#111111', bg) ? '#ffffff' : '#111111';

function applyTheme(cfg, prefix) {
  const get = k => cfg[prefix + '_' + k] || DEFAULT_THEME[k];
  const text = best(get('bg'));
  const s = document.documentElement.style;
  s.setProperty('--bg', get('bg'));
  s.setProperty('--text', text);
  s.setProperty('--muted', blend(text, get('bg'), 0.25));
  s.setProperty('--accent', get('accent'));
  s.setProperty('--ink', get('ink'));
  s.setProperty('--accent-text', contrast(get('ink'), get('accent')) >= 4.5 ? get('ink') : best(get('accent')));
  s.setProperty('--ink-muted', blend(get('ink'), '#ffffff', 0.35));
}

// Casillas de días (0=Dom ... 6=Sáb). sel vacío o null = todos los días
const dayBoxes = (name, sel) => DAYS.map((d, i) =>
  `<label style="display:inline-flex;gap:4px;align-items:center;margin:0 8px 0 0"><input type="checkbox" name="${name}" value="${i}" style="width:auto" ${!sel || sel.includes(i) ? 'checked' : ''}>${d}</label>`).join('');
const readDays = name => {
  const d = [...document.querySelectorAll(`input[name="${name}"]:checked`)].map(i => +i.value);
  return d.length === 7 ? null : d;
};

// Reduce una foto a un máximo de px de lado y la devuelve como JPEG (para subirla más liviana)
async function resizeImage(file, max, quality) {
  const img = await createImageBitmap(file), k = Math.min(1, max / Math.max(img.width, img.height));
  const c = document.createElement('canvas'); c.width = Math.round(img.width * k); c.height = Math.round(img.height * k);
  c.getContext('2d').drawImage(img, 0, 0, c.width, c.height);
  return new Promise(r => c.toBlob(r, 'image/jpeg', quality));
}

// Recarga la app sola cuando se publica una versión nueva (lee version.json). canReload() decide si es buen momento
function autoUpdate(canReload) {
  const key = 'v:' + location.pathname;
  const check = () => bg(async () => {
    const r = await fetch('../version.json?t=' + Date.now(), { cache: 'no-store' });
    if (!r.ok) return;
    const { v } = await r.json(), seen = localStorage.getItem(key);
    if (!seen) return localStorage.setItem(key, v);
    if (v !== seen && canReload()) { localStorage.setItem(key, v); location.reload(); }
  });
  check(); setInterval(check, 5 * 60 * 1000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden) check(); });
}
