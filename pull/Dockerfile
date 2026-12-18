# syntax=docker/dockerfile:1
#
# Image puller: server webhook (Rust) + pull.sh + restic.
# Build context: folder pull/ ini.
#
#   docker build -t backup-tool-puller pull/
#   docker build --build-arg WITH_RCLONE=1 -t backup-tool-puller pull/   # jika repo sumber via rclone
#
# Setup awal (interaktif, menulis config ke volume /data):
#   docker run -it --rm -v puller-data:/data --entrypoint /app/setup-pull.sh backup-tool-puller <nama-repo>
#   (ulangi per repo; daftar repo + token ditulis ke /data/repos.json)
# Jalankan server:
#   docker run -d --name puller -p 8787:8787 -v puller-data:/data \
#       -e PULLER_UI_TOKEN=<token> backup-tool-puller
#
# Catatan: repo lokal yang dibuat di setup harus berada di bawah /data (mis. /data/repo).
# Repo sumber SFTP butuh kunci SSH: mount ke /home/puller/.ssh (read-only).

# ---------- build ----------
FROM rust:1-alpine AS build
RUN apk add --no-cache musl-dev
WORKDIR /src

# Layer dependensi terpisah: hanya dibangun ulang jika Cargo.toml/Cargo.lock berubah
COPY server/Cargo.toml server/Cargo.lock ./
RUN mkdir src && echo 'fn main() {}' > src/main.rs \
    && cargo build --release --locked \
    && rm -rf src target/release/deps/backup_tool_puller* target/release/backup-tool-puller

COPY server/src ./src
# touch: pastikan cargo membangun ulang walau mtime COPY lebih tua dari stub
RUN touch src/main.rs && cargo build --release --locked

# ---------- runtime ----------
FROM alpine:3 AS runtime
ARG WITH_RCLONE=0

# bash: pull.sh | curl: notifikasi | jq: daftar repos.json | openssh-client: backend SFTP | tini: PID 1 (sinyal & zombie)
RUN apk add --no-cache restic bash curl jq openssh-client-default ca-certificates tini \
    && if [ "$WITH_RCLONE" = "1" ]; then apk add --no-cache rclone; fi \
    && adduser -D -u 10001 puller \
    && mkdir /data && chown puller:puller /data

COPY --from=build /src/target/release/backup-tool-puller /usr/local/bin/backup-tool-puller
COPY pull.sh notify-pull.sh setup-pull.sh /app/
RUN chmod 755 /app/pull.sh /app/notify-pull.sh /app/setup-pull.sh

ENV PULLER_LISTEN=0.0.0.0:8787 \
    PULLER_PULL_DIR=/app \
    PULL_DATA_DIR=/data \
    PULLER_REPOS=/data/repos.json \
    HOME=/home/puller

USER puller
VOLUME /data
EXPOSE 8787

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:8787/healthz || exit 1

# PULLER_UI_TOKEN diberikan saat `docker run` (tidak ada di image); tanpa itu UI hanya untuk localhost
ENTRYPOINT ["/sbin/tini", "--", "backup-tool-puller"]
