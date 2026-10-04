# eversync-server als Container (linux/arm64 für den Pi, linux/amd64).
# Bauen aus dem Wurzelverzeichnis des Repos (die Pakete liegen daneben):
#   docker build -f server/Dockerfile -t eversync-server .

FROM dart:stable AS build
WORKDIR /src
# Erst nur die pubspecs: Abhängigkeiten bleiben im Cache, solange sie sich
# nicht ändern.
COPY packages/eversync/pubspec.yaml packages/eversync/
COPY packages/eversync_sqlite/pubspec.yaml packages/eversync_sqlite/
COPY packages/eversync_device/pubspec.yaml packages/eversync_device/
COPY server/pubspec.yaml server/
RUN cd server && dart pub get
COPY packages packages
COPY server server
RUN cd server && dart pub get --offline \
    && mkdir -p /out \
    && dart compile exe bin/eversync_server.dart -o /out/eversync-server

FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --uid 10001 --home-dir /data --no-create-home eversync \
    && mkdir /data && chown eversync /data
COPY --from=build /out/eversync-server /usr/local/bin/eversync-server
USER eversync
ENV EVERSYNC_DATA=/data
VOLUME /data
# 8443: Sync (Geräte), 8444: Weboberfläche
EXPOSE 8443 8444
ENTRYPOINT ["eversync-server"]
