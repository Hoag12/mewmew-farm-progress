'use strict';

/*
 * MewMew Farm Progress
 * A tiny, dependency-free Render web service.
 *
 * Read-only dashboard for the Minecraft farm. The local bridge reads
 * logs/latest.log and POSTs progress here; nothing ever talks back to the
 * game or the bot.
 */

const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const PORT = Number(process.env.PORT || 3000);
const INGEST_TOKEN = process.env.INGEST_TOKEN || '';
const DASH_USER = process.env.DASH_USER || 'farm';
const DASH_PASS = process.env.DASH_PASS || '';

const MAX_BODY = 16 * 1024;
const STALE_MS = 90 * 1000;
const RATE_WINDOW_MS = 5 * 60 * 1000;

const INDEX_PATH = path.join(__dirname, 'public', 'index.html');
let indexHtml = '';
try {
  indexHtml = fs.readFileSync(INDEX_PATH, 'utf8');
} catch (err) {
  console.error('Unable to read public/index.html:', err.message);
}

const state = {
  status: 'waiting',
  gameRunning: false,
  layer: 0,
  layersTotal: 0,
  placed: 0,
  misses: 0,
  rejects: 0,
  remaining: null,
  hardCells: null,
  lastEvent: 'Waiting for the farm bridge...',
  eventAt: null,
  startedAt: null,
  updatedAt: null,
};

/** @type {{t:number, placed:number}[]} */
let samples = [];

function safeEqual(a, b) {
  const left = Buffer.from(String(a), 'utf8');
  const right = Buffer.from(String(b), 'utf8');
  return left.length === right.length && crypto.timingSafeEqual(left, right);
}

function basicAuthorized(req) {
  if (!DASH_PASS) return true;
  const header = req.headers.authorization || '';
  if (!header.startsWith('Basic ')) return false;
  let decoded = '';
  try {
    decoded = Buffer.from(header.slice(6), 'base64').toString('utf8');
  } catch {
    return false;
  }
  const at = decoded.indexOf(':');
  if (at < 0) return false;
  return safeEqual(decoded.slice(0, at), DASH_USER) && safeEqual(decoded.slice(at + 1), DASH_PASS);
}

function bearerAuthorized(req) {
  if (!INGEST_TOKEN) return false;
  const header = req.headers.authorization || '';
  if (!header.startsWith('Bearer ')) return false;
  return safeEqual(header.slice(7).trim(), INGEST_TOKEN);
}

function send(res, status, body, headers = {}) {
  const data = typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'X-Frame-Options': 'DENY',
    ...headers,
  });
  res.end(data);
}

function sendHtml(res, status, body) {
  res.writeHead(status, {
    'Content-Type': 'text/html; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    'Referrer-Policy': 'no-referrer',
    'X-Frame-Options': 'DENY',
    'Content-Security-Policy':
      "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; connect-src 'self'; base-uri 'none'; form-action 'none'",
  });
  res.end(body);
}

function requireAuth(req, res) {
  if (basicAuthorized(req)) return true;
  res.writeHead(401, {
    'WWW-Authenticate': 'Basic realm="MewMew Farm", charset="UTF-8"',
    'Content-Type': 'text/plain; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end('Authentication required');
  return false;
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let total = 0;
    const chunks = [];
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > MAX_BODY) {
        reject(Object.assign(new Error('body too large'), { code: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

function text(value, max = 120) {
  if (typeof value !== 'string') return '';
  // Strip control characters, collapse whitespace, cap length.
  return value.replace(/[\u0000-\u001f\u007f]+/g, ' ').replace(/\s+/g, ' ').trim().slice(0, max);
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

function ratePerMinute() {
  if (samples.length < 2) return null;
  const first = samples[0];
  const last = samples[samples.length - 1];
  const minutes = (last.t - first.t) / 60000;
  if (minutes < 0.08) return null;
  return Math.max(0, (last.placed - first.placed) / minutes);
}

function publicState() {
  const now = Date.now();
  const ageMs = state.updatedAt ? Math.max(0, now - state.updatedAt) : null;
  const online = Boolean(ageMs !== null && ageMs < STALE_MS && state.gameRunning);
  return {
    ok: true,
    status: state.status,
    online,
    gameRunning: state.gameRunning,
    layer: state.layer,
    layersTotal: state.layersTotal,
    placed: state.placed,
    ratePerMin: ratePerMinute(),
    remaining: state.remaining,
    misses: state.misses,
    rejects: state.rejects,
    hardCells: state.hardCells,
    lastEvent: state.lastEvent,
    eventAt: state.eventAt,
    startedAt: state.startedAt,
    updatedAt: state.updatedAt,
    ageSec: ageMs === null ? null : Math.round(ageMs / 1000),
    serverTime: now,
  };
}

function ingest(body) {
  const status = text(body.status, 16).toLowerCase();
  state.status = ['building', 'idle', 'paused', 'error', 'offline', 'waiting'].includes(status)
    ? status
    : 'waiting';
  state.gameRunning = body.gameRunning === true;
  state.layer = count(body.layer, 10000);
  state.layersTotal = count(body.layersTotal, 10000);
  state.placed = count(body.placed);
  state.misses = count(body.misses);
  state.rejects = count(body.rejects);
  state.remaining = optionalCount(body.remaining);
  state.hardCells = optionalCount(body.hardCells);
  state.lastEvent = text(body.lastEvent, 160) || 'Working...';
  state.eventAt = timeValue(body.eventAt) || Date.now();
  state.startedAt = timeValue(body.startedAt);
  state.updatedAt = Date.now();

  const now = Date.now();
  const last = samples[samples.length - 1];
  if (!last || state.placed < last.placed) samples = [];
  samples.push({ t: now, placed: state.placed });
  const cutoff = now - RATE_WINDOW_MS;
  while (samples.length > 2 && samples[0].t < cutoff) samples.shift();
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url || '/', 'http://localhost');

  if (url.pathname === '/healthz') {
    return send(res, 200, { ok: true, uptime: Math.round(process.uptime()) });
  }

  if (url.pathname === '/api/progress' && req.method === 'GET') {
    if (!requireAuth(req, res)) return;
    return send(res, 200, publicState());
  }

  if (url.pathname === '/api/progress' && req.method === 'POST') {
    if (!INGEST_TOKEN) return send(res, 503, { ok: false, error: 'ingest not configured' });
    if (!bearerAuthorized(req)) return send(res, 401, { ok: false, error: 'unauthorized' });
    try {
      const raw = await readBody(req);
      if (!raw) return send(res, 400, { ok: false, error: 'empty body' });
      let body;
      try {
        body = JSON.parse(raw);
      } catch {
        return send(res, 400, { ok: false, error: 'invalid json' });
      }
      if (!body || typeof body !== 'object' || Array.isArray(body)) {
        return send(res, 400, { ok: false, error: 'invalid payload' });
      }
      ingest(body);
      return send(res, 204, '');
    } catch (err) {
      const status = err && err.code === 413 ? 413 : 400;
      return send(res, status, { ok: false, error: status === 413 ? 'body too large' : 'bad request' });
    }
  }

  if ((url.pathname === '/' || url.pathname === '/index.html') && req.method === 'GET') {
    if (!requireAuth(req, res)) return;
    if (!indexHtml) return sendHtml(res, 500, '<h1>Dashboard unavailable</h1>');
    return sendHtml(res, 200, indexHtml);
  }

  return send(res, 404, { ok: false, error: 'not found' });
});

server.requestTimeout = 15 * 1000;
server.headersTimeout = 10 * 1000;

server.listen(PORT, '0.0.0.0', () => {
  console.log(`MewMew farm dashboard listening on ${PORT}`);
  console.log(`Dashboard auth: ${DASH_PASS ? 'on' : 'off'} | Ingest: ${INGEST_TOKEN ? 'on' : 'off'}`);
});

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    console.log(`Received ${signal}, shutting down`);
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 5000).unref();
  });
}
