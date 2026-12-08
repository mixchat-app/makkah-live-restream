#!/bin/bash
# makkah-live restream — YouTube live (Makkah) -> Telegram channel via RTMP
#
# Runs on any small Linux server (Railway, alwaysdata, serv00, ...).
# Needs bash (for $BASHPID + $!), ffmpeg and yt-dlp. No web server, no
# port: this is a long-running worker that pushes a live stream to a
# Telegram channel over RTMP. Railway sets $PORT, but this service
# never listens on any port.
#
# How it works (v3 — stdout pipe + real stall watchdog):
#   YouTube mode (default): yt-dlp downloads the YouTube live stream
#   itself, using the Android player client, which offers COMBINED
#   formats (video + audio in one stream: 93 = 360p, 94 = 480p,
#   95 = 720p, 96 = 1080p), and writes MPEG-TS progressively to STDOUT.
#   ffmpeg reads it from pipe:0 and pushes it to Telegram's RTMP ingest
#   with "-c copy" (NO re-encoding: almost no CPU/RAM).
#   yt-dlp's PID is captured via a pidfile (a subshell writes $BASHPID
#   then execs yt-dlp), so the watchdog can kill the producer directly.
#   A coproc was tried first and abandoned: bash marks coproc fds
#   close-on-exec (ffmpeg -i pipe:N fails with EBADF) and redirecting a
#   coproc fd to ffmpeg's stdin also failed with EBADF in this
#   environment despite the fd being open — the plain pipeline + pidfile
#   avoids coproc fds entirely.
#   No named FIFO: a FIFO has only a ~64 KiB kernel buffer and freezes
#   if the reader stalls, plus open/close races and a stale file to
#   clean up. A stdout pipe has the same buffer but no races, no file,
#   and the producer dies on SIGPIPE the moment the consumer goes away.
#   DIRECT mode (DIRECT_HLS_URL set): ffmpeg reads an HLS playlist
#   directly, no yt-dlp at all — e.g. the Saudi Quran channel's own HLS
#   feed. This skips YouTube entirely (no player client, no SABR /
#   PO-token fragility, no googlevideo URL expiry, no hard-coded
#   YouTube video ID that can change when the broadcast restarts).
#   A watchdog loop restarts the pipeline whenever ffmpeg exits, after
#   REFRESH_SECONDS, AND — the v2 bug — when ffmpeg is still alive but
#   its own -progress frame counter has not advanced for STALL_SECONDS:
#   an exit-only watchdog never fires on a frozen-but-alive process
#   (v2 on Railway sat silent for 4+ minutes with no progress, no
#   egress and no error). ffmpeg's stderr progress is NOT used for this:
#   when stderr is redirected to a file it is block-buffered, so only
#   a couple of samples land per minute; -progress writes parseable
#   key=value blocks to a file every 0.5 s instead.
#   Startup is NOT a stall: while no frame has arrived yet (frame=-1)
#   the watchdog only fires a STARTUP TIMEOUT after
#   STARTUP_TIMEOUT_SECONDS. A stall is declared only once frames have
#   started flowing and then freeze. (An earlier v3 fired a spurious
#   STALL 11 s into a cycle that was merely slow to start.)
#
# Why not ffmpeg reading the YouTube HLS URL directly (v1): on Railway
# ffmpeg's own HLS demuxer got stuck on the first HLS input (End of
# file at the same position, reconnecting 4-5x/second, never reaching
# any media segment, the second input, or the RTMP output) while memory
# climbed to ~980 MB. The smoking gun turned out to be ffmpeg's
# -reconnect_at_eof flag (v1 used it): it makes the HLS demuxer loop
# forever re-reading the playlist, because a playlist is a finite file
# and its EOF is normal — the flag treats it as a disconnect. The exact
# loop reproduces locally on a different CDN with the flag on, and
# disappears with it off (see DIRECT mode below). Letting yt-dlp own
# the HLS download avoids ffmpeg's HLS demuxer entirely for the
# YouTube source, so the flag cannot hurt there either.
# NOTE: this corrects the earlier "YouTube blocks segments on the
# server IP" theory — no 403 / SABR / PO-token error was ever observed
# locally (all three tests below ran clean), and the EOF loop is fully
# explained by the flag. The v2 Railway stall (silence AFTER the RTMP
# output opened) is a separate, still-open question: either yt-dlp
# stalling on segments on Railway's IP, or ffmpeg blocked in the RTMP
# connect — the RTMP leg cannot be tested from here (no stream key),
# so it must be proven live on Railway.
# The Android client is required in YouTube mode: the default (TV)
# clients only offer separate video-only / audio-only formats, which
# cannot be streamed progressively (yt-dlp can only merge them after a
# download finishes, which never happens for a live stream).
# NOTE on the JS runtime: yt-dlp documents a JS runtime (Deno/Node)
# for full YouTube support, but format 94 resolves and downloads fine
# WITHOUT one for this stream/client (tested locally, 2026-12-08). If
# YouTube later starts requiring JS challenges, add a JS runtime to the
# Dockerfile and pass --js-runtimes via YTDLP_OPTS — no script change.
#
# Why there is NO wait() and NO /proc sweep any more (root cause,
# proven locally 2026-12-08):
#   An earlier v3 killed ffmpeg, then called wait on its PID, then
#   swept /proc for a stray yt-dlp. That deadlocked: in bash, wait on
#   a member of a pipeline job waits for the WHOLE job, so wait on the
#   (already dead) ffmpeg blocked forever while yt-dlp was still alive
#   — and the sweep after it never ran. Reproduced in isolation: wait
#   on a dead pipeline member hung 20 s+ while the first member was
#   stopped; the script only resumed when the producer was killed
#   from outside. The freeze test that found it: SIGSTOP on yt-dlp,
#   watchdog fired STALL correctly, then the script sat in do_wait for
#   3 minutes until the stopped producer was killed externally.
#   Fix: yt-dlp's PID is captured via a pidfile (a subshell writes
#   $BASHPID then execs yt-dlp), the producer is killed FIRST by PID,
#   ffmpeg second, and nothing ever calls wait on a pipeline member.
#   The old /proc sweep is gone too: it matched any cmdline containing
#   "yt-dlp" + the URL, which can hit the wrong process — it once
#   SIGTERM'd the very shell that ran it, whose command line contained
#   the URL as text. The only sweep left kills orphaned ffmpeg children
#   of this script (PPID == $$, comm exactly "ffmpeg", never zombies)
#   — e.g. yt-dlp's internal ffmpeg, which is re-parented to us (the
#   container's PID 1) when yt-dlp dies.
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
#   DIRECT_HLS_URL   if set, DIRECT mode: ffmpeg reads this HLS playlist
#                    directly, yt-dlp is not used at all. Example:
#                    https://cdn-globecast.akamaized.net/live/eds/saudi_quran/hls_roku/index.m3u8
#                    (Saudi Quran channel HLS, H.264+AAC, 480x360 max,
#                    25 fps — verified live 2026-12-08; lower resolution
#                    than YouTube 480p and from a third-party listing,
#                    so verify the picture after switching.)
#   REFRESH_SECONDS  restart the pipeline after this many seconds
#                    (default: 14400 = 4 hours)
#   RETRY_SECONDS    wait between restarts after a failure (default: 10)
#   STALL_SECONDS    restart if ffmpeg's frame counter has not advanced
#                    for this many seconds (default: 60)
#   STARTUP_GRACE_SECONDS
#                    do not declare a stall until the pipeline has been
#                    up this long (default: 30)
#   STARTUP_TIMEOUT_SECONDS
#                    restart if no frame has arrived at all after this
#                    many seconds (default: 90) — covers a yt-dlp that
#                    never resolves or never delivers. The first frame
#                    took ~16 s locally.
#   FORCE_TRANSCODE  set to 1 to re-encode with libx264/aac instead of
#                    -c copy (only if Telegram rejects the source codecs)
#   OUTPUT_URL       if set, stream to this instead of RTMP_URL/RTMP_KEY
#                    (for local testing, e.g. /tmp/test.flv)
#   LOCKDIR          single-instance lock directory
#                    (default: <script dir>/restream.lock)
#   PROGRESS_FILE    where ffmpeg writes -progress blocks
#                    (default: <script dir>/ffmpeg.progress; grows ~7 MB
#                    per 4 h cycle, truncated on every restart)
#   YTDLP_LOG        where yt-dlp writes its log
#                    (default: <script dir>/ytdlp.log)
#   YTDLP_PIDFILE    where the yt-dlp subshell writes its PID before
#                    exec (default: <script dir>/ytdlp.pid)
#   YTDLP / FFMPEG   command names (default: yt-dlp / ffmpeg)
#
# Run in the background (see README.md):
#   RTMP_URL='...' RTMP_KEY='...' nohup ./restream.sh >> restream.log 2>&1 &
#
# Stop: kill the script PID; it kills yt-dlp and ffmpeg with it.

set -u

# Directory of this script (so .env, the lock and the logs work from any cwd).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Optional private settings file next to this script (RTMP_URL, RTMP_KEY,
# YT_URL, ...). Keep it chmod 600; never share it or commit it anywhere.
[ -f "$SCRIPT_DIR/.env" ] && . "$SCRIPT_DIR/.env"

YT_URL="${YT_URL:-https://www.youtube.com/live/WjoZBWrisco}"
YT_FORMAT="${YT_FORMAT:-94}"
YTDLP_OPTS="${YTDLP_OPTS:-}"
DIRECT_HLS_URL="${DIRECT_HLS_URL:-}"
REFRESH_SECONDS="${REFRESH_SECONDS:-14400}"
RETRY_SECONDS="${RETRY_SECONDS:-10}"
STALL_SECONDS="${STALL_SECONDS:-60}"
STARTUP_GRACE_SECONDS="${STARTUP_GRACE_SECONDS:-30}"
STARTUP_TIMEOUT_SECONDS="${STARTUP_TIMEOUT_SECONDS:-90}"
FORCE_TRANSCODE="${FORCE_TRANSCODE:-0}"
OUTPUT_URL="${OUTPUT_URL:-}"
LOCKDIR="${LOCKDIR:-$SCRIPT_DIR/restream.lock}"
PROGRESS_FILE="${PROGRESS_FILE:-$SCRIPT_DIR/ffmpeg.progress}"
YTDLP_LOG="${YTDLP_LOG:-$SCRIPT_DIR/ytdlp.log}"
YTDLP_PIDFILE="${YTDLP_PIDFILE:-$SCRIPT_DIR/ytdlp.pid}"
YTDLP="${YTDLP:-yt-dlp}"
FFMPEG="${FFMPEG:-ffmpeg}"
RTMP_URL="${RTMP_URL:-}"
RTMP_KEY="${RTMP_KEY:-}"

FFMPEG_PID=""
YTDLP_PID=""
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

# kill_pid PID [GRACE] — TERM, then KILL after GRACE seconds of polling
# kill -0. Bounded and non-blocking. NEVER calls wait: in bash, wait on
# a member of a pipeline job waits for the WHOLE job, so waiting on
# ffmpeg while yt-dlp is still alive (frozen/stopped) deadlocks forever
# (proven 2026-12-08 — see header). A zombie child is harmless here:
# bash reaps dead children via SIGCHLD; kill -0 on a zombie just makes
# us sleep out the grace period (max 5 s) before the no-op KILL.
kill_pid() {
    pid=$1
    grace=${2:-5}
    [ -n "$pid" ] || return 0
    kill -0 "$pid" 2>/dev/null || return 0
    kill "$pid" 2>/dev/null
    i=0
    while [ "$i" -lt "$grace" ] && kill -0 "$pid" 2>/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null
    fi
    return 0
}

# Kill any ffmpeg that is a direct child of this script other than the
# external ffmpeg (already killed above) — e.g. yt-dlp's internal ffmpeg,
# orphaned and re-parented to us (the container's PID 1) when yt-dlp
# dies. Only direct children (PPID == $$) with comm exactly "ffmpeg",
# never zombies (already dead). No cmdline pattern matching: the old
# sweep matched any cmdline containing "yt-dlp" + the URL and once
# killed the very shell that ran it. Reads /proc/PID/stat only (a tiny
# file; unlike cmdline reads it cannot block on a stopped process —
# verified: reading a stopped process's cmdline is instant, the hang
# was the wait, not the read — but stat is still the cheaper check).
kill_orphan_ffmpeg() {
    for d in /proc/[0-9]*; do
        [ -r "$d/stat" ] || continue
        stat=$(cat "$d/stat" 2>/dev/null) || continue
        comm=${stat#*(}
        comm=${comm%%)*}
        [ "$comm" = "ffmpeg" ] || continue
        rest=${stat##*) }          # "S 1234 5678 ..." (state ppid ...)
        state=${rest%% *}
        [ "$state" = "Z" ] && continue
        tmp=${rest#* }
        ppid=${tmp%% *}
        [ "$ppid" = "$$" ] || continue
        pid=${d#/proc/}
        [ "$pid" = "$$" ] && continue
        kill -9 "$pid" 2>/dev/null && log "killed orphaned ffmpeg pid $pid"
    done
}

# Kill the producer FIRST, then ffmpeg. Order matters: killing ffmpeg
# first leaves yt-dlp writing to a broken pipe (SIGPIPE), which is fine
# while it is running — but a frozen/stopped producer never processes
# SIGPIPE, so it must be killed explicitly by PID. The pidfile gives us
# that PID; there is no /proc sweep for yt-dlp any more.
kill_pipeline() {
    if [ -n "$YTDLP_PID" ]; then
        kill_pid "$YTDLP_PID" 3
        YTDLP_PID=""
    fi
    if [ -n "$FFMPEG_PID" ]; then
        kill_pid "$FFMPEG_PID" 5
        FFMPEG_PID=""
    fi
    kill_orphan_ffmpeg
}

cleanup() {
    kill_pipeline
    if [ "$LOCKED" -eq 1 ]; then
        rmdir "$LOCKDIR" 2>/dev/null
    fi
}

trap 'log "shutting down"; cleanup; exit 0' INT TERM
trap 'cleanup' EXIT

# --- checks -----------------------------------------------------------------
command -v "$FFMPEG" >/dev/null 2>&1 || { log "error: ffmpeg not found"; exit 1; }

if [ -z "$DIRECT_HLS_URL" ]; then
    MODE="youtube"
    command -v "$YTDLP" >/dev/null 2>&1 || { log "error: yt-dlp not found"; exit 1; }
    case "$YT_FORMAT" in
        *+*)
            log "error: YT_FORMAT must be a single combined format (e.g. 94), not '$YT_FORMAT' — yt-dlp cannot merge separate streams for a live stream"
            exit 1
            ;;
    esac
else
    MODE="direct"
fi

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

# Last frame number ffmpeg reported in its -progress file (-1 = none yet).
# Reads only the last 8 KiB (the file grows ~7 MB per 4 h cycle). A torn
# read mid-write can only return a SMALLER number, never a bigger one,
# so the caller only accepts values that do not go backwards.
current_frame() {
    [ -f "$PROGRESS_FILE" ] || { echo -1; return; }
    f=$(tail -c 8192 "$PROGRESS_FILE" 2>/dev/null | grep -o 'frame=[0-9]*' | tail -n 1 | cut -d= -f2)
    if [ -z "$f" ]; then echo -1; else echo "$f"; fi
}

log "makkah-live restream starting (v3)"
if [ "$MODE" = "direct" ]; then
    log "mode: DIRECT HLS ($DIRECT_HLS_URL)"
else
    log "mode: YOUTUBE (source: $YT_URL, format $YT_FORMAT, android client)"
fi
log "refresh every ${REFRESH_SECONDS}s, retry after ${RETRY_SECONDS}s, stall limit ${STALL_SECONDS}s (grace ${STARTUP_GRACE_SECONDS}s, startup timeout ${STARTUP_TIMEOUT_SECONDS}s)"

# --- run the pipeline once ---------------------------------------------------
# Returns when ffmpeg exits, when the frame counter freezes for
# STALL_SECONDS, when no frame arrives within STARTUP_TIMEOUT_SECONDS,
# or when REFRESH_SECONDS is up.
run_once() {
    if [ "$FORCE_TRANSCODE" -eq 1 ]; then
        CODEC_ARGS="-c:v libx264 -preset veryfast -b:v 1500k -c:a aac -b:a 128k"
    else
        CODEC_ARGS="-c copy"
    fi

    : > "$PROGRESS_FILE"
    : > "$YTDLP_LOG"

    if [ "$MODE" = "direct" ]; then
        log "stage: DIRECT — ffmpeg reads HLS directly, no yt-dlp"
        # No -map here on purpose: the playlist carries several variants
        # (320x240 + 480x360); ffmpeg's default stream selection picks
        # the best video + audio. "-map 0:v:0" would pin the FIRST
        # (lowest) variant instead.
        # NO -reconnect* flags here on purpose: -reconnect_at_eof makes
        # ffmpeg's HLS demuxer loop forever re-reading the playlist —
        # the playlist is a finite file, its EOF is NORMAL, but the flag
        # treats it as a disconnect and reconnects in 0 s, so the
        # demuxer never finishes parsing ("Will reconnect at 379 in 0
        # second(s), error=End of file", 4-5x/second). This exact loop
        # is what killed v1 on Railway and it reproduces locally on the
        # Globecast feed with the flags on, and disappears with them off.
        # A stalled read is caught instead by -rw_timeout (ffmpeg exits)
        # and by the frame-freeze watchdog below (ffmpeg restarts).
        # shellcheck disable=SC2086 — CODEC_ARGS is meant to word-split
        $FFMPEG -nostdin -y -hide_banner -loglevel info \
            -rw_timeout 15000000 -i "$DIRECT_HLS_URL" \
            $CODEC_ARGS -progress "$PROGRESS_FILE" -f flv "$DEST" &
        FFMPEG_PID=$!
        log "stage: ffmpeg started (pid $FFMPEG_PID) — direct HLS -> $DEST"
    else
        log "stage: YOUTUBE — yt-dlp starting (format $YT_FORMAT)"
        # yt-dlp runs as the first element of a plain pipeline (the data
        # path proven in tests A/B2/C). Its PID is captured via a pidfile:
        # a subshell writes its own PID ($BASHPID) then execs yt-dlp, so
        # the pidfile holds yt-dlp's exact PID and the watchdog can kill
        # it directly. This replaces the coproc approach: bash marks
        # coproc fds close-on-exec (pipe:N fails with EBADF) and
        # redirecting a coproc fd to ffmpeg's stdin also failed with
        # EBADF in this environment despite the fd being open — the plain
        # pipeline avoids coproc fds entirely. $! alone only yields the
        # LAST command's PID (ffmpeg), and wait-ing on ffmpeg then
        # deadlocks while a frozen producer is alive (proven 2026-12-08
        # — see header), hence the pidfile.
        # --socket-timeout / --retries / --fragment-retries: a stalled
        # fragment must fail loudly instead of hanging the pipe forever.
        # --concurrent-fragments 1: live HLS is sequential by nature.
        : > "$YTDLP_PIDFILE"
        # shellcheck disable=SC2086 — YTDLP_OPTS/CODEC_ARGS word-split
        ( echo "$BASHPID" > "$YTDLP_PIDFILE"
          exec $YTDLP --extractor-args youtube:player_client=android $YTDLP_OPTS \
            --no-check-certificates --socket-timeout 30 --retries infinite \
            --fragment-retries infinite --concurrent-fragments 1 \
            -f "$YT_FORMAT" -o - "$YT_URL" 2>"$YTDLP_LOG" ) \
        | $FFMPEG -nostdin -y -hide_banner -loglevel info \
            -rw_timeout 60000000 -i pipe:0 \
            -map 0:v:0 -map 0:a:0? $CODEC_ARGS \
            -progress "$PROGRESS_FILE" -f flv "$DEST" &
        FFMPEG_PID=$!
        # Read yt-dlp's PID from the pidfile (written at subshell start,
        # before exec). Poll briefly; the write happens immediately.
        YTDLP_PID=""
        i=0
        while [ "$i" -lt 10 ] && [ -z "$YTDLP_PID" ]; do
            [ -s "$YTDLP_PIDFILE" ] && YTDLP_PID=$(cat "$YTDLP_PIDFILE" 2>/dev/null)
            [ -z "$YTDLP_PID" ] && sleep 0.5
            i=$((i + 1))
        done
        if [ -z "$YTDLP_PID" ]; then
            log "stage: WARNING — could not read yt-dlp PID from $YTDLP_PIDFILE; producer kill will rely on SIGPIPE only"
        fi
        log "stage: pipeline started (yt-dlp pid $YTDLP_PID, ffmpeg pid $FFMPEG_PID) — yt-dlp -o - | ffmpeg -i pipe:0 -> $DEST"
    fi

    start_ts=$(date +%s)
    last_frame=-1
    last_change_ts=$start_ts
    first_frame_seen=0
    waited=0
    while [ "$waited" -lt "$REFRESH_SECONDS" ]; do
        sleep 5
        waited=$((waited + 5))

        # --- exit check: did ffmpeg die? ---
        # No wait() here on purpose (see kill_pid): wait on a pipeline
        # member blocks until the whole job is done, which deadlocks if
        # yt-dlp is still alive. The exit code is not available without
        # wait; "ffmpeg exited" is enough — the pipeline restarts anyway.
        if ! kill -0 "$FFMPEG_PID" 2>/dev/null; then
            log "stage: ffmpeg exited"
            if [ "$MODE" = "youtube" ] && [ -s "$YTDLP_LOG" ]; then
                # yt-dlp's own lines only (no giant googlevideo URLs).
                ytlog=$(grep -a -E '^\[(youtube|download|info|ERROR|WARNING)' "$YTDLP_LOG" | tail -n 3 | tr '\n' '|')
                [ -n "$ytlog" ] && log "stage: yt-dlp last lines: $ytlog"
            fi
            kill_pipeline
            return 1
        fi

        # --- progress / stall check: is ffmpeg alive but frozen? ---
        cur=$(current_frame)
        now=$(date +%s)
        uptime=$((now - start_ts))
        if [ "$cur" -lt 0 ]; then
            # No frame yet — still starting up (yt-dlp resolves the URL
            # and fills the pipe first; first frame took ~16 s locally).
            # Do NOT call this a stall: a frozen counter needs a counter.
            # Only a startup that never produces a frame restarts, after
            # STARTUP_TIMEOUT_SECONDS.
            if [ "$uptime" -gt "$STARTUP_TIMEOUT_SECONDS" ]; then
                log "stage: STARTUP TIMEOUT — no frame after ${uptime}s (limit ${STARTUP_TIMEOUT_SECONDS}s); restarting pipeline"
                kill_pipeline
                return 1
            fi
            continue
        fi
        if [ "$cur" -gt "$last_frame" ]; then
            last_frame=$cur
            last_change_ts=$now
            if [ "$first_frame_seen" -eq 0 ]; then
                first_frame_seen=1
                log "stage: FLOWING — first frame out (frame=$cur)"
            fi
        else
            frozen_for=$((now - last_change_ts))
            if [ "$frozen_for" -gt "$STALL_SECONDS" ] && [ "$uptime" -gt "$STARTUP_GRACE_SECONDS" ]; then
                log "stage: STALL — frame counter frozen at $last_frame for ${frozen_for}s (limit ${STALL_SECONDS}s); restarting pipeline"
                kill_pipeline
                return 1
            fi
        fi
    done

    log "refresh time reached (${REFRESH_SECONDS}s); restarting pipeline"
    kill_pipeline
    return 0
}

# --- watchdog loop -----------------------------------------------------------
while :; do
    run_once
    log "pipeline stopped; restarting in ${RETRY_SECONDS}s"
    sleep "$RETRY_SECONDS"
done
