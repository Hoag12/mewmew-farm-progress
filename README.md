# MewMew Farm Progress

A tiny, read-only progress board for the MewMew observer farm.

- **Render** hosts a dependency-free Node service: a blocky dashboard plus two JSON endpoints.
- **Cloudflare Workers** pings the Render service every 10 minutes so the free instance stays awake.
- **Local bridge** tails `logs/latest.log` and POSTs progress. It never writes to the game folder, sends chat, or touches the bot.

```
Minecraft log ──(read-only tail)──> bridge/farm-bridge.ps1 ──POST──> Render
                                                                    │
                                            browser <──GET── dashboard
                                                                    ▲
                                          Cloudflare cron ──GET── /healthz
```

## Endpoints

| Method | Path | Auth | Purpose |
| --- | --- | --- | --- |
| GET | `/` | Basic (if `DASH_PASS` is set) | Dashboard |
| GET | `/api/progress` | Basic (if `DASH_PASS` is set) | Progress JSON |
| POST | `/api/progress` | `Authorization: Bearer $INGEST_TOKEN` | Bridge ingest |
| GET | `/healthz` | none | Render health check / keepalive target |

## Render

The blueprint is `render.yaml`.

1. Push this folder to a GitHub repository.
2. In Render: **New → Blueprint**, pick the repo, and set:
   - `INGEST_TOKEN`: a long random string (the bridge uses the same value).
   - `DASH_PASS`: the dashboard password (`DASH_USER` defaults to `farm`).
3. Or deploy with the Render API:

```bash
curl -X POST https://api.render.com/v1/services \
  -H "Authorization: Bearer $RENDER_API_KEY" \
  -H "Content-Type: application/json" \
  -d @render-service.json
```

Free plan notes: the service sleeps after 15 minutes without traffic; the Worker cron below keeps it warm.

## Cloudflare Worker

`worker/` contains a 10-minute cron trigger.

```bash
cd worker
npx wrangler deploy
npx wrangler secret put KEEPALIVE_KEY   # optional manual /ping protection
```

Set `TARGET_URL` in `worker/wrangler.toml` to the Render URL.

## Local bridge

1. Copy `bridge/config.example.json` to `bridge/config.json` and fill in:
   - `url`: the Render URL (no trailing slash needed).
   - `token`: the same `INGEST_TOKEN`.
   - `log`: path to the cluster's `logs/latest.log`.
2. Run once to test:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bridge\farm-bridge.ps1 -Once
```

3. Install it to start hidden at sign-in:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\bridge\install-bridge.ps1 -Start
```

Remove it with `install-bridge.ps1 -Remove`.

The bridge only opens `latest.log` with `FileShare.ReadWrite`, keeps a byte offset in `%LOCALAPPDATA%\MewMewFarm\state.json`, and posts counters. It does not inject into Minecraft.

## Local development

```powershell
$env:INGEST_TOKEN = "test-token"
$env:DASH_PASS = ""
node server.js
```

Then:

```powershell
curl http://localhost:3000/healthz
curl -X POST http://localhost:3000/api/progress `
  -H "Authorization: Bearer test-token" `
  -H "Content-Type: application/json" `
  -d '{"status":"building","gameRunning":true,"layer":2,"layersTotal":29,"placed":123,"lastEvent":"Placing observer"}'
curl http://localhost:3000/api/progress
```
