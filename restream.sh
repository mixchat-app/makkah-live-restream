#!/bin/sh
# makkah-live restream — YouTube live (Makkah) -> Telegram channel via RTMP
#
# POSIX sh, no bashisms, no systemd, no Docker: runs on any small Linux
# server (Railway, alwaysdata, serv00, ...) and on FreeBSD too.
#
# How it works (v2 — yt-dlp owns the download, ffmpeg only remuxes):
#   1. yt-dlp downloads the YouTube live stream itself, using the
#      Android player client, which offers COMBINED formats (video +
#      audio in one stream: 93 = 360p, 94 = 480p, 95 = 720p, 96 = 1080p).
#      yt-dlp handles the YouTube HLS manifest and segments and writes
#      MPEG-TS progressively to a FIFO.
#   2. ffmpeg reads the FIFO (plain MPEG-TS — NO HLS demuxer involved)
#      and pushes it to Telegram's RTMP ingest with "-c copy" (NO
#      re-encoding: almost no CPU/RAM).
#   3. A watchdog loop restarts the pipeline whenever either side
#      exits, and restarts it after REFRESH_SECONDS as a safety valve
#      against silent stalls and stale sessions.
#
# Why not the old way: the old script resolved two separate HLS URLs
# (video 231 + audio 234, TV client) and let ffmpeg fetch them with its
# own HLS demuxer. On Railway, ffmpeg got stuck on the first HLS input
# (End of file at the same position, reconnecting 4-5x/second, never
# reaching any media segment, the second input, or the RTMP output),
# while memory climbed to ~980 MB and nothing was sent out. Letting
# yt-dlp own the HLS download avoids ffmpeg's HLS demuxer entirely.
# The Android client is required: the default (TV) clients only offer
# separate video-only / audio-only formats, which cannot be streamed
# progressively (yt-dlp can only merge them after a download finishes,
# which never happens for a live stream).
#
# Required environment variables (no secrets in this file):
#   RTMP_URL   Telegram server URL from "Stream with..." in the channel
#              (set it in the environment; never commit it here).
#   RTMP_KEY   Telegram stream key from the same place (changes every
#              time the live stream is recreated in Telegram).
#
# Optional environment variables:
#   YT_URL           YouTube live URL (default: Makkah live below)
#   YT_FORMAT        yt-dlp format (default: 94 = 480p combined;
#                    93 = 360p, 95 = 720p, 96 = 1080p. MUST be a single
#                    combined format — no "+" (see above).
#   YTDLP_OPTS       extra flags for yt-dlp, e.g. --cookies cookies.txt
#   REFRESH_SECONDS  restart the pipeline after this many seconds
#                    (default: 14400 = 4 hours)
#   RETRY_SECONDS    wait between restarts after a failure (default: 10)
#   FORCE_TRANSCODE  set to 1 to re-encode with libx264/aac instead of
#                    -c copy (only if Telegram rejects the source codecs)
#   OUTPUT_URL       if set, stream to this instead of RTMP_URL/RTMP_KEY
#                    (for local testing, e.g. /tmp/test.flv)
#   LOCKDIR          single-instance lock directory
#                    (default: <script dir>/restream.lock)
#   FIFO             path of the pipe between yt-dlp and ffmpeg
#                    (default: <script dir>/stream.fifo)
#   YTDLP / FFMPEG   command names (default: yt-dlp / ffmpeg)
#
# Run in the background (see README.md):
#   RTMP_URL='...' RTMP_KEY='...' nohup ./restream.sh >> restream.log 2>&1 &
#
# Stop: kill the script PID; it kills yt-dlp and ffmpeg with it.

set -u

# Directory of this script (so .env, the lock and the fifo work from any cwd).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Optional private settings file next to this script (RTMP_URL, RTMP_KEY,
# YT_URL, ...). Keep it chmod 600; never share it or commit it anywhere.
[ -f "$SCRIPT_DIR/.env" ] && . "$SCRIPT_DIR/.env"

YT_URL="${YT_URL:-https://www.youtube.com/live/WjoZBWrisco}"
YT_FORMAT="${YT_FORMAT:-94}"
YTDLP_OPTS="${YTDLP_OPTS:-}"
REFRESH_SECONDS="${REFRESH_SECONDS:-14400}"
RETRY_SECONDS="${RETRY_SECONDS:-10}"
FORCE_TRANSCODE="${FORCE_TRANSCODE:-0}"
OUTPUT_URL="${OUTPUT_URL:-}"
LOCKDIR="${LOCKDIR:-$SCRIPT_DIR/restream.lock}"
FIFO="${FIFO:-$SCRIPT_DIR/stream.fifo}"
YTDLP="${YTDLP:-yt-dlp}"
FFMPEG="${FFMPEG:-ffmpeg}"
RTMP_URL="${RTMP_URL:-}"
RTMP_KEY="${RTMP_KEY:-}"

YTDLP_PID=""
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

# Stop both sides of the pipeline: producer first so ffmpeg can finish
# cleanly on EOF, then ffmpeg if it is still alive, then force-kill.
kill_both() {
    if [ -n "$YTDLP_PID" ] && kill -0 "$YTDLP_PID" 2>/dev/null; then
        kill "$YTDLP_PID" 2>/dev/null
        sleep 2
    fi
    if [ -n "$FFMPEG_PID" ] && kill -0 "$FFMPEG_PID" 2>/dev/null; then
        kill "$FFMPEG_PID" 2>/dev/null
        sleep 2
    fi
    if [ -n "$YTDLP_PID" ] && kill -0 "$YTDLP_PID" 2>/dev/null; then
        kill -9 "$YTDLP_PID" 2>/dev/null
    fi
    if [ -n "$FFMPEG_PID" ] && kill -0 "$FFMPEG_PID" 2>/dev/null; then
        kill -9 "$FFMPEG_PID" 2>/dev/null
    fi
    [ -n "$YTDLP_PID" ] && wait "$YTDLP_PID" 2>/dev/null
    [ -n "$FFMPEG_PID" ] && wait "$FFMPEG_PID" 2>/dev/null
    YTDLP_PID=""
    FFMPEG_PID=""
}

cleanup() {
    kill_both
    rm -f "$FIFO"
    if [ "$LOCKED" -eq 1 ]; then
        rmdir "$LOCKDIR" 2>/dev/null
    fi
}

trap 'log "shutting down"; cleanup; exit 0' INT TERM
trap 'cleanup' EXIT

# --- checks -----------------------------------------------------------------
command -v "$FFMPEG" >/dev/null 2>&1 || { log "error: ffmpeg not found"; exit 1; }
command -v "$YTDLP" >/dev/null 2>&1 || { log "error: yt-dlp not found"; exit 1; }

case "$YT_FORMAT" in
    *+*)
        log "error: YT_FORMAT must be a single combined format (e.g. 94), not '$YT_FORMAT' — yt-dlp cannot merge separate streams for a live stream"
        exit 1
        ;;
esac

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

# --- FIFO: yt-dlp writes TS here, ffmpeg reads it ---------------------------
rm -f "$FIFO"
mkfifo "$FIFO" || { log "error: cannot create fifo $FIFO"; exit 1; }

log "makkah-live restream starting"
log "source: $YT_URL (format $YT_FORMAT, android client)"
log "refresh every ${REFRESH_SECONDS}s, retry after ${RETRY_SECONDS}s"

# --- run the pipeline once ---------------------------------------------------
# Returns when either side exits, or when REFRESH_SECONDS is up.
run_once() {
    if [ "$FORCE_TRANSCODE" -eq 1 ]; then
        CODEC_ARGS="-c:v libx264 -preset veryfast -b:v 1500k -c:a aac -b:a 128k"
    else
        CODEC_ARGS="-c copy"
    fi

    log "starting pipeline (yt-dlp -> fifo -> ffmpeg)"
    # --no-part: write straight to the FIFO (yt-dlp must not use a .part
    # file here). --extractor-args comes before $YTDLP_OPTS so user flags
    # can override the player client if ever needed.
    # shellcheck disable=SC2086 — YTDLP_OPTS is meant to word-split
    $YTDLP --extractor-args youtube:player_client=android $YTDLP_OPTS \
        --no-check-certificates --no-part -f "$YT_FORMAT" -o "$FIFO" \
        "$YT_URL" 2>/tmp/ytdlp.err &
    YTDLP_PID=$!

    # -nostdin: ffmpeg must not read commands from stdin (it is a daemon).
    # -rw_timeout 60s: a stalled FIFO read aborts ffmpeg so the watchdog
    # restarts the pipeline instead of hanging silently forever.
    # shellcheck disable=SC2086 — CODEC_ARGS is meant to word-split
    $FFMPEG -nostdin -y -hide_banner -loglevel info \
        -rw_timeout 60000000 -i "$FIFO" \
        -map 0:v:0 -map 0:a:0 $CODEC_ARGS \
        -f flv "$DEST" &
    FFMPEG_PID=$!

    waited=0
    while [ "$waited" -lt "$REFRESH_SECONDS" ]; do
        if ! kill -0 "$YTDLP_PID" 2>/dev/null; then
            wait "$YTDLP_PID"; yrc=$?
            log "yt-dlp exited (code $yrc)"
            [ -s /tmp/ytdlp.err ] && log "yt-dlp error: $(tail -n 1 /tmp/ytdlp.err)"
            kill_both
            return "$yrc"
        fi
        if ! kill -0 "$FFMPEG_PID" 2>/dev/null; then
            wait "$FFMPEG_PID"; frc=$?
            log "ffmpeg exited (code $frc)"
            kill_both
            return "$frc"
        fi
        sleep 10
        waited=$((waited + 10))
    done

    log "refresh time reached (${REFRESH_SECONDS}s); restarting pipeline"
    kill_both
    return 0
}

# --- watchdog loop -----------------------------------------------------------
while :; do
    run_once
    log "pipeline stopped; restarting in ${RETRY_SECONDS}s"
    sleep "$RETRY_SECONDS"
done
