# makkah-live — YouTube live (Makkah) → Telegram channel, 24/7

Restream of the Makkah live stream from YouTube to a Telegram channel,
running as a worker service on Railway (Dockerfile build).

## How it works

`restream.sh` (POSIX `sh`):

1. `yt-dlp` resolves the YouTube live stream into direct HLS URLs
   (video H.264 + audio AAC, default format `231+234` = 480p).
2. `ffmpeg` pushes them to Telegram's RTMP ingest with `-c copy`
   (no re-encoding: almost no CPU/RAM, fits a small free server).
3. A watchdog loop restarts `ffmpeg` whenever it exits, and re-resolves
   a fresh YouTube URL every 4 hours (YouTube's HLS URLs expire).

## Configuration — environment variables (Railway dashboard → Variables)

| Variable | Required | Notes |
|---|---|---|
| `RTMP_URL` | yes | Telegram server URL from "Stream with..." in the channel |
| `RTMP_KEY` | yes | Telegram stream key from the same place — **changes every time the live stream is recreated in Telegram**, so update it in the dashboard when it changes |
| `YT_URL` | no | Default: the Makkah live stream on YouTube |
| `YT_FORMAT` | no | Default `231+234` (480p); `232+234` = 720p |
| `REFRESH_SECONDS` | no | Default `14400` (4h) |
| `RETRY_SECONDS` | no | Default `10` |
| `FORCE_TRANSCODE` | no | Set to `1` only if Telegram rejects the source codecs |

**Never put `RTMP_URL` or `RTMP_KEY` in this repo, in any file, or in
git history.** They live only in Railway's Variables (and in the
channel owner's Telegram app, where they were created).

## Deploy on Railway

1. Create a service from this repo in the Railway project
   (Railway auto-detects the `Dockerfile`).
2. Set `RTMP_URL` and `RTMP_KEY` in the service's Variables.
3. Deploy. The service is a worker: it needs no port and no domain.
4. Watch the deploy logs: `stream resolved; starting ffmpeg` means it
   is pushing. If it prints `error: RTMP_URL is not set`, the variables
   are missing.

## Files

- `restream.sh` — the restreamer + watchdog (the whole service).
- `Dockerfile` — Debian slim + ffmpeg + yt-dlp, runs `restream.sh`.
- `check.sh` is intentionally **not** in this repo: it is a cron
  watchdog for hosts that forbid persistent services; Railway runs
  this container as a persistent service, so it is not needed.
