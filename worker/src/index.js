/*
 * MewMew Farm Progress - Cloudflare Worker
 *
 * Read-only dashboard for the Minecraft farm. The local bridge tails
 * logs/latest.log and POSTs progress here; nothing ever talks back to the
 * game or the bot.
 *
 * Runs 24/7 on Cloudflare Workers (no idle spin-down), state in D1.
 */

import PAGE from '../../public/index.html';

const STALE_MS = 90 * 1000;
const MAX_BODY = 16 * 1024;
const RATE_WINDOW_MS = 5 * 60 * 1000;

const SECURITY_HEADERS = {
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'no-referrer',
  'x-frame-options': 'DENY',
};

const STATUSES = ['building', 'idle', 'paused', 'error', 'offline', 'waiting'];

function json(value, status = 200, extra = {}) {
  return new Response(JSON.stringify(value), {
    status,
    headers: {
      'content-type': 'application/json; charset=utf-8',
      'cache-control': 'no-store',
      ...SECURITY_HEADERS,
      ...extra,
    },
  });
}

function sendPage(body, status = 200) {
  return new Response(body, {
    status,
    headers: {
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      ...SECURITY_HEADERS,
      'content-security-policy':
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; connect-src 'self'; base-uri 'none'; form-action 'none'",
    },
  });
}

function unauthorized() {
  return new Response('Authentication required', {
    status: 401,
    headers: {
      'www-authenticate': 'Basic realm="MewMew Farm", charset="UTF-8"',
      'content-type': 'text/plain; charset=utf-8',
      'cache-control': 'no-store',
      ...SECURITY_HEADERS,
    },
  });
}

function sameString(a, b) {
  const left = String(a == null ? '' : a);
  const right = String(b == null ? '' : b);
  if (left.length !== right.length) return false;
  let diff = 0;
  for (let i = 0; i < left.length; i += 1) diff |= left.charCodeAt(i) ^ right.charCodeAt(i);
  return diff === 0;
}

function basicAuthorized(request, env) {
  const pass = String(env.DASH_PASS || '');
  if (!pass) return true;
  const header = request.headers.get('authorization') || '';
  if (!header.startsWith('Basic ')) return false;
  let decoded = '';
  try {
    decoded = atob(header.slice(6).trim());
  } catch {
    return false;
  }
  const at = decoded.indexOf(':');
  if (at < 0) return false;
  const user = String(env.DASH_USER || 'farm');
  return sameString(decoded.slice(0, at), user) && sameString(decoded.slice(at + 1), pass);
}

function bearerAuthorized(request, env) {
  const token = String(env.INGEST_TOKEN || '');
  if (!token) return false;
  const header = request.headers.get('authorization') || '';
  if (!header.startsWith('Bearer ')) return false;
  return sameString(header.slice(7).trim(), token);
}

function text(value, max = 120) {
  if (typeof value !== 'string') return '';
  return value
    .replace(/[\u0000-\u001f\u007f]+/g, ' ')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, max);
}

function count(value, max = 1e9) {
  const number = Number(value);
  if (!Number.isFinite(number)) return 0;
  return Math.max(0, Math.min(max, Math.trunc(number)));
}

function optionalCount(value, max = 1e9) {
  if (value === null || value === undefined || value === '') return null;
  const number = Number(value);
  if (!Number.isFinite(number)) return null;
  return Math.max(0, Math.min(max, Math.trunc(number)));
}

function timeValue(value) {
  const number = Number(value);
  if (!Number.isFinite(number) || number <= 0) return null;
  const now = Date.now();
  return Math.max(now - 24 * 60 * 60 * 1000, Math.min(now + 60 * 1000, Math.trunc(number)));
}

function sanitize(body) {
  const status = text(body.status, 16).toLowerCase();
  return {
    status: STATUSES.includes(status) ? status : 'waiting',
    gameRunning: body.gameRunning === true,
    layer: count(body.layer, 10000),
    layersTotal: count(body.layersTotal, 10000),
    placed: count(body.placed),
    misses: count(body.misses),
    rejects: count(body.rejects),
    remaining: optionalCount(body.remaining),
    hardCells: optionalCount(body.hardCells),
    lastEvent: text(body.lastEvent, 160) || 'Working...',
    eventAt: timeValue(body.eventAt) || Date.now(),
    startedAt: timeValue(body.startedAt),
  };
}

function emptyState(now) {
  return {
    ok: true,
    status: 'waiting',
    online: false,
    gameRunning: false,
    layer: 0,
    layersTotal: 0,
    placed: 0,
    ratePerMin: null,
    remaining: null,
    misses: 0,
    rejects: 0,
    hardCells: null,
    lastEvent: 'Waiting for the farm bridge...',
    eventAt: null,
    startedAt: null,
    updatedAt: null,
    ageSec: null,
    serverTime: now,
  };
}

async function readState(env) {
  const now = Date.now();
  const row = await env.DB.prepare(
    'SELECT body, updated_at, win_started_at, win_started_placed FROM progress WHERE id = 1'
  ).first();

  if (!row) return emptyState(now);

  let body;
  try {
    body = JSON.parse(row.body);
  } catch {
    body = {};
  }

  const updatedAt = Number(row.updated_at) || null;
  const ageMs = updatedAt === null ? null : Math.max(0, now - updatedAt);
  const online = Boolean(ageMs !== null && ageMs < STALE_MS && body.gameRunning === true);

  let rate = null;
  if (ageMs !== null && ageMs < RATE_WINDOW_MS && Number(row.win_started_at) > 0) {
    const minutes = (now - Number(row.win_started_at)) / 60000;
    if (minutes >= 0.08) {
      const delta = Number(body.placed || 0) - Number(row.win_started_placed || 0);
      rate = Math.max(0, delta / minutes);
    }
  }

  return {
    ok: true,
    status: STATUSES.includes(body.status) ? body.status : 'waiting',
    online,
    gameRunning: body.gameRunning === true,
    layer: count(body.layer, 10000),
    layersTotal: count(body.layersTotal, 10000),
    placed: count(body.placed),
    ratePerMin: rate,
    remaining: optionalCount(body.remaining),
    misses: count(body.misses),
    rejects: count(body.rejects),
    hardCells: optionalCount(body.hardCells),
    lastEvent: text(body.lastEvent, 160) || 'Working...',
    eventAt: optionalCount(body.eventAt, 1e13),
    startedAt: optionalCount(body.startedAt, 1e13),
    updatedAt,
    ageSec: ageMs === null ? null : Math.round(ageMs / 1000),
    serverTime: now,
  };
}

async function ingest(request, env) {
  if (!String(env.INGEST_TOKEN || '')) return json({ ok: false, error: 'ingest not configured' }, 503);
  if (!bearerAuthorized(request, env)) return json({ ok: false, error: 'unauthorized' }, 401);

  const declared = Number(request.headers.get('content-length') || 0);
  if (declared > MAX_BODY) return json({ ok: false, error: 'body too large' }, 413);

  let raw = '';
  try {
    raw = await request.text();
  } catch {
    return json({ ok: false, error: 'bad request' }, 400);
  }
  if (raw.length > MAX_BODY) return json({ ok: false, error: 'body too large' }, 413);
  if (!raw) return json({ ok: false, error: 'empty body' }, 400);

  let body;
  try {
    body = JSON.parse(raw);
  } catch {
    return json({ ok: false, error: 'invalid json' }, 400);
  }
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return json({ ok: false, error: 'invalid payload' }, 400);
  }

  const state = sanitize(body);
  const now = Date.now();

  const previous = await env.DB.prepare(
    'SELECT updated_at, win_started_at, win_started_placed FROM progress WHERE id = 1'
  ).first();

  let winStartedAt = now;
  let winStartedPlaced = state.placed;
  if (previous) {
    const gap = now - (Number(previous.updated_at) || 0);
    const restarted = state.placed < Number(previous.win_started_placed || 0);
    if (gap <= RATE_WINDOW_MS && !restarted) {
      winStartedAt = Number(previous.win_started_at) || now;
      winStartedPlaced = Number(previous.win_started_placed) || 0;
    }
  }

  await env.DB.prepare(
    `INSERT INTO progress (id, body, updated_at, win_started_at, win_started_placed)
     VALUES (1, ?1, ?2, ?3, ?4)
     ON CONFLICT(id) DO UPDATE SET
       body = excluded.body,
       updated_at = excluded.updated_at,
       win_started_at = excluded.win_started_at,
       win_started_placed = excluded.win_started_placed`
  )
    .bind(JSON.stringify(state), now, winStartedAt, winStartedPlaced)
    .run();

  return new Response(null, {
    status: 204,
    headers: { 'cache-control': 'no-store', ...SECURITY_HEADERS },
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const pathname = url.pathname;

    if (pathname === '/healthz') {
      return json({ ok: true, service: 'mewmew-farm-progress', ts: Date.now() });
    }

    if (pathname === '/api/progress') {
      if (request.method === 'GET') {
        if (!basicAuthorized(request, env)) return unauthorized();
        try {
          return json(await readState(env));
        } catch (err) {
          console.error('read failed', err && err.stack ? err.stack : String(err));
          return json({ ok: false, error: 'storage unavailable' }, 503);
        }
      }
      if (request.method === 'POST') {
        try {
          return await ingest(request, env);
        } catch (err) {
          console.error('ingest failed', err && err.stack ? err.stack : String(err));
          return json({ ok: false, error: 'storage unavailable' }, 503);
        }
      }
      return json({ ok: false, error: 'method not allowed' }, 405, { allow: 'GET, POST' });
    }

    if ((pathname === '/' || pathname === '/index.html') && request.method === 'GET') {
      if (!basicAuthorized(request, env)) return unauthorized();
      return sendPage(PAGE);
    }

    return json({ ok: false, error: 'not found' }, 404);
  },
};
