# makkah-live restream — Railway worker
#
# Debian slim + ffmpeg + yt-dlp. No web server, no port: this is a
# long-running worker that pushes a YouTube live stream to a Telegram
# channel over RTMP. Railway sets $PORT, but this service never listens
# on any port, so the variable is simply ignored.

FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ffmpeg \
        ca-certificates \
        curl \
                python3 \
    && rm -rf /var/lib/apt/lists/*

# yt-dlp (needs python3, installed above).
RUN curl -L https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp \
        -o /usr/local/bin/yt-dlp \
    && chmod +x /usr/local/bin/yt-dlp

WORKDIR /app

COPY restream.sh /app/restream.sh
RUN chmod +x /app/restream.sh

# restream.sh is the service: it resolves the YouTube live URL with
# yt-dlp, pushes it to Telegram RTMP with ffmpeg (-c copy, no
# re-encoding), and restarts itself forever (watchdog loop).
# It reads RTMP_URL and RTMP_KEY from the environment — set them in
# the Railway dashboard (Variables), never in this repo.
CMD ["./restream.sh"]

