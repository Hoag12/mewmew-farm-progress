/*
 * MewMew Farm keepalive
 *
 * Cloudflare Cron Trigger that pokes the Render service every 10 minutes so
 * the free instance does not spin down (Render idles after 15 minutes).
 */

const TIMEOUT_MS = 10_000;

async function ping(env) {
  const raw = (env.TARGET_URL || '').trim();
  if (!raw) return { ok: false, error: 'TARGET_URL is not configured' };

  let target;
  try {
    target = new URL('/healthz', raw).toString();
  } catch {
    return { ok: false, error: 'TARGET_URL is invalid' };
  }

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const res = await fetch(target, {
      method: 'GET',
      headers: { 'user-agent': 'mewmew-farm-keepalive/1.0' },
      signal: controller.signal,
      cf: { cacheTtl: 0, cacheEverything: false },
    });
    return { ok: res.ok, status: res.status, target };
  } catch (err) {
    return { ok: false, error: String(err && err.message ? err.message : err), target };
  } finally {
    clearTimeout(timer);
  }
}

function manualAllowed(request, env) {
  const url = new URL(request.url);
  const expected = env.KEEPALIVE_KEY || '';
  if (!expected) return false;
  const supplied = url.searchParams.get('key') || request.headers.get('x-keepalive-key') || '';
  if (supplied.length !== expected.length) return false;
  let diff = 0;
  for (let i = 0; i < supplied.length; i++) {
    diff |= supplied.charCodeAt(i) ^ expected.charCodeAt(i);
  }
  return diff === 0;
}

export default {
  async scheduled(controller, env, ctx) {
    const result = await ping(env);
    console.log(JSON.stringify({ event: 'keepalive', ok: result.ok, status: result.status || null, error: result.error || null }));
  },

  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname === '/') {
      return new Response('MewMew farm keepalive worker is running.\n', {
        status: 200,
        headers: { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store' },
      });
    }

    if (url.pathname === '/ping') {
      if (!manualAllowed(request, env)) {
        return new Response('forbidden\n', { status: 403, headers: { 'cache-control': 'no-store' } });
      }
      const result = await ping(env);
      return new Response(JSON.stringify(result), {
        status: result.ok ? 200 : 502,
        headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' },
      });
    }

    return new Response('not found\n', { status: 404 });
  },
};
