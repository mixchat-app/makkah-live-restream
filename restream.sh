#!/bin/sh
# makkah-live restream — YouTube live (Makkah) -> Telegram channel via RTMP
#
# POSIX sh, no bashisms, no systemd, no Docker: runs on any small Linux
# server (alwaysdata, serv00, ...) and on FreeBSD too.
#
# How it works:
#   1. yt-dlp resolves the YouTube live stream into direct HLS URLs
#      (one video URL + one audio URL, both H.264/AAC).
#   2. ffmpeg reads those URLs and pushes them to Telegram's RTMP
#      ingest with "-c copy" (NO re-encoding: almost no CPU/RAM).
#   3. A watchdog loop restarts ffmpeg whenever it exits, and
#      re-resolves a fresh YouTube URL every REFRESH_SECONDS, because
#      YouTube's HLS URLs expire after a few hours.
#
# Required environment variables (no secrets in this file):
#   RTMP_URL   Telegram server URL from "Stream with..." in the channel
#              (set it in the environment; never commit it here).
#   RTMP_KEY   Telegram stream key from the same place (changes every
#              time the live stream is recreated in Telegram).
#
# Optional environment variables:
#   YT_URL           YouTube live URL (default: Makkah live below)
#   YT_FORMAT        yt-dlp format (default: 231+234 = 480p + high audio;
#                    232+234 = 720p; 230+234 = 360p; 270+234 = 1080p)
#   YTDLP_OPTS       extra flags for yt-dlp, e.g. --js-runtimes deno:$HOME/bin/deno
#   REFRESH_SECONDS  re-resolve the YouTube URL after this many seconds
#                    (default: 14400 = 4 hours, before the URL expires)
#   RETRY_SECONDS    wait between restarts after a failure (default: 10)
#   FORCE_TRANSCODE  set to 1 to re-encode with libx264/aac instead of
#                    -c copy (only if Telegram rejects the source codecs)
#   OUTPUT_URL       if set, stream to this instead of RTMP_URL/RTMP_KEY
#                    (for local testing, e.g. /tmp/test.flv)
#   LOCKDIR          single-instance lock directory
#                    (default: <script dir>/restream.lock)
#   YTDLP / FFMPEG   command names (default: yt-dlp / ffmpeg)
#
# Run in the background (see README.md):
#   RTMP_URL='...' RTMP_KEY='...' nohup ./restream.sh >> restream.log 2>&1 &
#
# Stop: kill the script PID; it kills ffmpeg with it.

set -u

# Directory of this script (so .env and the lock work from any cwd).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Optional private settings file next to this script (RTMP_URL, RTMP_KEY,
# YT_URL, ...). Keep it chmod 600; never share it or commit it anywhere.
[ -f "$SCRIPT_DIR/.env" ] && . "$SCRIPT_DIR/.env"

YT_URL="${YT_URL:-https://www.youtube.com/live/WjoZBWrisco}"
YT_FORMAT="${YT_FORMAT:-231+234}"
YTDLP_OPTS="${YTDLP_OPTS:-}"
REFRESH_SECONDS="${REFRESH_SECONDS:-14400}"
RETRY_SECONDS="${RETRY_SECONDS:-10}"
FORCE_TRANSCODE="${FORCE_TRANSCODE:-0}"
OUTPUT_URL="${OUTPUT_URL:-}"
LOCKDIR="${LOCKDIR:-$SCRIPT_DIR/restream.lock}"
YTDLP="${YTDLP:-yt-dlp}"
FFMPEG="${FFMPEG:-ffmpeg}"
RTMP_URL="${RTMP_URL:-}"
RTMP_KEY="${RTMP_KEY:-}"

FFMPEG_PID=""
LOCKED=0

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

# --- single instance: atomic mkdir lock -------------------------------------
if mkdir "$LOCKDIR" 2>/dev/null; then
    LOCKED=1
else
    log "another copy is already running (lock: $LOCKDIR); exiting"
    exit 1
fi

cleanup() {
    if [ -n "$FFMPEG_PID" ] && kill -0 "$FFMPEG_PID" 2>/dev/null; then
        log "stopping ffmpeg (pid $FFMPEG_PID)"
        kill "$FFMPEG_PID" 2>/dev/null
        sleep 2
        kill -9 "$FFMPEG_PID" 2>/dev/null
    fi
    if [ "$LOCKED" -eq 1 ]; then
        rmdir "$LOCKDIR" 2>/dev/null
    fi
}

trap 'log "shutting down"; cleanup; exit 0' INT TERM
trap 'cleanup' EXIT

# --- checks -----------------------------------------------------------------
command -v "$FFMPEG" >/dev/null 2>&1 || { log "error: ffmpeg not found"; exit 1; }
command -v "$YTDLP" >/dev/null 2>&1 || { log "error: yt-dlp not found"; exit 1; }

if [ -z "$OUTPUT_URL" ]; then
    [ -n "$RTMP_URL" ] || { log "error: RTMP_URL is not set"; exit 1; }
    [ -n "$RTMP_KEY" ] || { log "error: RTMP_KEY is not set"; exit 1; }
    # strip a trailing slash so "$RTMP_URL/$RTMP_KEY" never has "//"
    RTMP_URL="${RTMP_URL%/}"
    DEST="$RTMP_URL/$RTMP_KEY"
else
    DEST="$OUTPUT_URL"
    log "test mode: streaming to $DEST instead of Telegram RTMP"
fi

log "makkah-live restream starting"
log "source: $YT_URL (format $YT_FORMAT)"
log "refresh every ${REFRESH_SECONDS}s, retry after ${RETRY_SECONDS}s"

# --- resolve the YouTube live stream into direct URLs -----------------------
# Prints the video URL on line 1 and the audio URL on line 2 (yt-dlp -g
# prints one URL per format part for combined formats like "231+234").
resolve_urls() {
    # shellcheck disable=SC2086 — YTDLP_OPTS is meant to word-split
    $YTDLP $YTDLP_OPTS --no-check-certificates --no-download -g \
        -f "$YT_FORMAT" "$YT_URL" 2>/tmp/ytdlp.err
}

# --- run ffmpeg once, restarting the URL after REFRESH_SECONDS --------------
# Returns when ffmpeg exits (its exit code) or when the refresh time is up.
run_once() {
    VIDEO_URL="$1"
    AUDIO_URL="$2"

    if [ "$FORCE_TRANSCODE" -eq 1 ]; then
        CODEC_ARGS="-c:v libx264 -preset veryfast -b:v 1500k -c:a aac -b:a 128k"
    else
        CODEC_ARGS="-c copy"
    fi

    if [ -n "$AUDIO_URL" ]; then
        # shellcheck disable=SC2086 — CODEC_ARGS is meant to word-split
        $FFMPEG -hide_banner -loglevel info \
            -reconnect 1 -reconnect_at_eof 1 -reconnect_streamed 1 \
            -reconnect_delay_max 10 -rw_timeout 15000000 \
            -i "$VIDEO_URL" -i "$AUDIO_URL" \
            -map 0:v:0 -map 1:a:0 $CODEC_ARGS \
            -f flv "$DEST" &
    else
        # single combined URL (audio+video in one stream)
        # shellcheck disable=SC2086 — CODEC_ARGS is meant to word-split
        $FFMPEG -hide_banner -loglevel info \
            -reconnect 1 -reconnect_at_eof 1 -reconnect_streamed 1 \
            -reconnect_delay_max 10 -rw_timeout 15000000 \
            -i "$VIDEO_URL" \
            -map 0:v:0 -map 0:a:0 $CODEC_ARGS \
            -f flv "$DEST" &
    fi
    FFMPEG_PID=$!

    # Wait up to REFRESH_SECONDS for ffmpeg to exit on its own.
    waited=0
    while [ "$waited" -lt "$REFRESH_SECONDS" ]; do
        if ! kill -0 "$FFMPEG_PID" 2>/dev/null; then
            wait "$FFMPEG_PID"
            rc=$?
            FFMPEG_PID=""
            log "ffmpeg exited (code $rc)"
            return "$rc"
        fi
        sleep 10
        waited=$((waited + 10))
    done

    # Refresh time is up: stop ffmpeg so the loop re-resolves a fresh URL.
    log "refresh time reached (${REFRESH_SECONDS}s); restarting with a fresh URL"
    kill "$FFMPEG_PID" 2>/dev/null
    sleep 2
    kill -9 "$FFMPEG_PID" 2>/dev/null
    wait "$FFMPEG_PID" 2>/dev/null
    FFMPEG_PID=""
    return 0
}

# --- watchdog loop -----------------------------------------------------------
while :; do
    URLS="$(resolve_urls)"
    rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$URLS" ]; then
        log "yt-dlp failed to resolve the stream (code $rc); retrying in ${RETRY_SECONDS}s"
        [ -s /tmp/ytdlp.err ] && log "yt-dlp error: $(tail -n 1 /tmp/ytdlp.err)"
        sleep "$RETRY_SECONDS"
        continue
    fi

    VIDEO_URL="$(printf '%s\n' "$URLS" | sed -n '1p')"
    AUDIO_URL="$(printf '%s\n' "$URLS" | sed -n '2p')"
    if [ -z "$VIDEO_URL" ]; then
        log "yt-dlp returned no URL; retrying in ${RETRY_SECONDS}s"
        sleep "$RETRY_SECONDS"
        continue
    fi

    log "stream resolved; starting ffmpeg"
    run_once "$VIDEO_URL" "$AUDIO_URL"
    log "ffmpeg stopped; restarting in ${RETRY_SECONDS}s"
    sleep "$RETRY_SECONDS"
done
