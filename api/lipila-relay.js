// Relay for Urunji Deli's Lipila calls. Lipila refuses collection requests
// sent from Supabase's servers (401), but accepts them from Vercel (as Urunji
// Finance does). The Supabase "lipila" edge function keeps all the logic and
// sends only the Lipila call through here.
// Env (Vercel → urunji-deli → Settings → Environment Variables):
//   LIPILA_API_KEY      the Urunji Deli wallet key (from dashboard.lipila.io)
//   LIPILA_RELAY_SECRET shared with the Supabase edge function secret of the same name
//   LIPILA_BASE_URL     optional, defaults to the live host
const crypto = require('crypto');

const HOST = (process.env.LIPILA_BASE_URL || 'https://blz.lipila.io').replace(/\/+$/, '');
// Only these two Lipila calls can pass through.
const ALLOWED = new Set(['POST /api/v1/collections/mobile-money', 'GET /api/v1/collections/check-status']);

function sameSecret(a, b) {
  const x = Buffer.from(String(a)), y = Buffer.from(String(b));
  return x.length === y.length && x.length > 0 && crypto.timingSafeEqual(x, y);
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return res.status(405).json({ error: 'POST only' });
  const secret = process.env.LIPILA_RELAY_SECRET || '';
  if (!secret || !sameSecret(req.headers['x-relay-secret'] || '', secret)) return res.status(403).json({ error: 'Not allowed' });
  const key = (process.env.LIPILA_API_KEY || '').trim();
  if (!key) return res.status(500).json({ error: 'LIPILA_API_KEY is not set on Vercel' });

  let b = req.body || {};
  if (typeof b === 'string') { try { b = JSON.parse(b); } catch { b = {}; } }
  const method = b.method === 'GET' ? 'GET' : 'POST';
  const path = String(b.path || '');
  if (!ALLOWED.has(method + ' ' + path.split('?')[0])) return res.status(400).json({ error: 'Path not allowed' });

  const headers = { accept: 'application/json', 'x-api-key': key };
  if (b.body) headers['Content-Type'] = 'application/json';
  if (b.callbackUrl) headers.callbackUrl = String(b.callbackUrl);
  try {
    const r = await fetch(HOST + path, {
      method, headers,
      body: b.body ? JSON.stringify(b.body) : undefined,
      signal: AbortSignal.timeout(25000),
    });
    const text = await r.text();
    return res.status(200).json({ status: r.status, text: text.slice(0, 4000) });
  } catch (e) {
    return res.status(200).json({ status: 0, text: JSON.stringify({ message: 'Relay could not reach Lipila: ' + String(e.message || e).slice(0, 200) }) });
  }
};
