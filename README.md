# MewMew Farm Progress

A small, blocky, **read-only** dashboard for the MewMew observer farm, plus a
bridge that reads the Minecraft log and reports progress.

Live: `https://<worker-name>.<account>.workers.dev` (Basic auth; the exact URL is not published).

Nothing here ever writes to the game, sends input, or controls the bot. The
bridge only tails `logs/latest.log` with `FileShare.ReadWrite`.

## How it runs

```
Minecraft log  ->  farm-bridge.ps1  ->  POST /api/progress  ->  Cloudflare Worker  ->  D1
                                                                       |
                                                          GET /  +  GET /api/progress
                                                                       |
                                                                    browser
```

* **Cloudflare Worker** (`worker/`) serves the page and the API. Workers never
  spin down, so the dashboard is always up (unlike a free Render web service).
* **D1** (`mewmew-farm`) stores one row: the latest sanitized progress snapshot.
* **Bridge** (`bridge/farm-bridge.ps1`) runs on the PC that runs the game.

## Endpoints

| Route | Auth | Purpose |
| --- | --- | --- |
| `GET /` | Basic (`DASH_USER` / `DASH_PASS`) | the dashboard |
| `GET /api/progress` | Basic | latest progress JSON |
| `POST /api/progress` | `Authorization: Bearer <INGEST_TOKEN>` | bridge ingest |
| `GET /healthz` | none | uptime probe |

Payloads are sanitized server-side: statuses are whitelisted, counts clamped,
`lastEvent` is stripped of control characters and capped at 160 chars. No
coordinates or account names are accepted or exposed.

## Deploy (Cloudflare)

One time:

```powershell
cd worker
npx wrangler login                                   # or use an API token
npx wrangler d1 create mewmew-farm                    # copy database_id into wrangler.toml
npx wrangler d1 execute mewmew-farm --remote --file=schema.sql
npx wrangler secret put INGEST_TOKEN                  # random 64 hex chars
npx wrangler secret put DASH_PASS                     # dashboard password
npx wrangler deploy
```

`DASH_USER` lives in `worker/wrangler.toml` (default `farm`). Keep secrets out
of git; this repo ignores `.deploy/` and `.wrangler/`.

Re-deploy after a code change:

```powershell
cd worker
npx wrangler deploy
```

## Bridge (the PC with the game)

`bridge/config.json` (git-ignored):

```json
{
  "url": "https://<worker-name>.<account>.workers.dev",
  "token": "<INGEST_TOKEN>",
  "log": "auto",
  "pollSeconds": 5
}
```

* `"log": "auto"` picks the OneClient cluster whose log shows the newest
  `[MewMew Build]` / `[MewMew Printer]` activity, and hops to another cluster if
  that one starts building instead. Use an explicit path to pin one log.
* The bridge keeps a small state file in `%LOCALAPPDATA%\MewMewFarm`
  (`state.json`, `bridge.log`) so restarts continue from the log offset.

Run once (test): `powershell -File bridge\farm-bridge.ps1 -Once`
Install autostart: `powershell -File bridge\install-bridge.ps1 -Start`
Remove autostart: `powershell -File bridge\install-bridge.ps1 -Remove`

Autostart uses a hidden scheduled task when allowed, otherwise an `HKCU\...\Run`
entry that launches `start-bridge.vbs` -> `supervise-bridge.cmd` (restart loop).
The bridge holds a local mutex, so two copies are harmless.

## What the numbers mean

* **Blocks placed** – counted by the bridge since it started tailing the log.
* **Blocks / min** – placed blocks over the last 5 minutes.
* **Jobs left** – the last `cham: SELECT ... · N viec` scan from the mod.
* **Skipped** – unreachable spots reported by the mod.
* **Status** – `building` when the log shows activity, `idle` after 3 minutes
  without build lines or when Auto Build is off, `offline` when no game process
  is detected.

## Local development

```powershell
npm start                 # server.js on http://localhost:3000 (same API)
npm run bridge            # bridge against the local server
```

`server.js` keeps state in memory and is only for local testing; production is
the Worker + D1.

## Limits / uptime notes

Cloudflare free plan: 100k Worker requests/day, D1 free tier 5M reads and
100k writes/day. The dashboard polls every 5 s (~17k page requests/day if left
open) and the bridge posts on change plus every 45 s, so usage stays far below
the limits. Workers have no idle sleep, so the service is up 24/7; if the PC
running the game is off, the dashboard stays reachable and reports the data as
stale (`ageSec` grows, dot turns off after 90 s).
