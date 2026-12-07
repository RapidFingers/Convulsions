# syntax=docker/dockerfile:1
#
# LinkBox в контейнере: двухстадийная сборка.
# Контекст сборки — корень репозитория Convulsions:
#
#   docker build -f projects/linkbox/Dockerfile -t linkbox .
#   docker run --rm -p 8080:8080 -v linkbox-data:/data linkbox
#   curl http://localhost:8080/healthz
#
# ВНИМАНИЕ: в среде, где готовился проект, Docker отсутствовал, поэтому
# образ не собирался; при первой реальной сборке возможна правка версии Nim
# или URL tarball (см. ARG NIM_VERSION).

FROM debian:bookworm-slim AS build

ARG NIM_VERSION=2.2.0

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL "https://nim-lang.org/download/nim-${NIM_VERSION}-linux_x64.tar.xz" \
        -o /tmp/nim.tar.xz \
    && tar -xJf /tmp/nim.tar.xz -C /opt \
    && ln -s "/opt/nim-${NIM_VERSION}/bin/nim" /usr/local/bin/nim \
    && rm -f /tmp/nim.tar.xz

WORKDIR /src
COPY . .

# Компилятор cvn собирается из исходников, затем им собирается сервис.
RUN nim c -d:release --path:src -o:bin/cvn src/cvn.nim \
    && bin/cvn build projects/linkbox/linkbox.conv \
           -o projects/linkbox/build/linkbox

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=build /src/projects/linkbox/build/linkbox /app/linkbox
COPY projects/linkbox/static /app/static

RUN mkdir -p /data
VOLUME ["/data"]
EXPOSE 8080

HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
    CMD curl -fsS http://127.0.0.1:8080/healthz || exit 1

ENTRYPOINT ["/app/linkbox", "serve", "--port", "8080", "--data", "/data"]
