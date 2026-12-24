FROM crystallang/crystal:1.22.0-alpine AS builder

# The Crystal Alpine image includes GCC, Make and Git. Lexbor builds in C mode.
RUN apk add --no-cache cmake

WORKDIR /build
COPY shard.yml shard.lock ./
ARG TARGETARCH
RUN --mount=type=cache,id=deadfinder-${TARGETARCH},target=/root/.cache,sharing=locked \
    shards install --production && \
    find lib -type d \( -name .git -o -name CMakeFiles \) -prune -exec rm -rf {} +

COPY src/ ./src/
RUN --network=none --mount=type=cache,id=deadfinder-${TARGETARCH},target=/root/.cache,sharing=locked \
    crystal build src/cli_main.cr -o /build/deadfinder --release --static --no-debug && \
    strip --strip-unneeded /build/deadfinder

FROM scratch AS binary
COPY --from=builder /build/deadfinder /deadfinder

FROM alpine:3.24 AS runtime

LABEL org.opencontainers.image.title="DeadFinder"
LABEL org.opencontainers.image.description="Find dead links (broken links)."
LABEL org.opencontainers.image.authors="HAHWUL <hahwul@gmail.com>"
LABEL org.opencontainers.image.source="https://github.com/hahwul/deadfinder"
LABEL org.opencontainers.image.documentation="https://github.com/hahwul/deadfinder"
LABEL org.opencontainers.image.licenses="MIT"

LABEL "com.github.actions.name"="DeadFinder"
LABEL "com.github.actions.description"="Find dead (broken) links in files, URLs, or sitemaps"
LABEL "com.github.actions.icon"="link"
LABEL "com.github.actions.color"="red"

ENV LC_ALL=C.UTF-8

# Alpine includes ca-certificates-bundle. Fail the build if the base changes.
RUN --network=none test -s /etc/ssl/certs/ca-certificates.crt
COPY --from=binary /deadfinder /usr/local/bin/deadfinder
CMD ["deadfinder"]
