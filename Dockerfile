# check=skip=SecretsUsedInArgOrEnv
# The names with TOKEN in them are settings, none holds the token.

ARG ELIXIR_IMAGE=hexpm/elixir:1.20.2-erlang-29.0.4-debian-trixie-20260713-slim
ARG RUNTIME_IMAGE=debian:trixie-20260713-slim

FROM ${ELIXIR_IMAGE} AS builder

ENV MIX_ENV=prod \
    LANG=C.UTF-8

# No compiler and no cargo on purpose: the native libraries of the dependencies
# are downloaded precompiled, and the build fails if one cannot be.
RUN apt-get update -y && \
    apt-get install -y --no-install-recommends ca-certificates && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /build

RUN mix local.hex --force && mix local.rebar --force

# Dependencies first, for layer caching
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod --check-locked
RUN mix deps.compile

COPY config config
COPY lib lib
RUN mix compile --warnings-as-errors && mix release

FROM ${RUNTIME_IMAGE} AS runtime

# The root filesystem may be read-only and the UID any, so the release writes
# only to /tmp, if at all. A crash dump would hold what was read from the
# harness files, so there is none.
ENV LANG=C.UTF-8 \
    HOME=/tmp \
    RELEASE_TMP=/tmp \
    RELEASE_DISTRIBUTION=none \
    ERL_CRASH_DUMP_BYTES=0 \
    TOKEN_FLOW_BIND=0.0.0.0 \
    TOKEN_FLOW_DATA_DIR=/data \
    TOKEN_FLOW_CLAUDE_DIR=/harness/claude \
    TOKEN_FLOW_CODEX_DIR=/harness/codex \
    TOKEN_FLOW_AGY_DIR=/harness/agy \
    TOKEN_FLOW_PI_DIR=/harness/pi

# TempoDB locks its folder with flock, from util-linux.
RUN apt-get update -y && \
    apt-get install -y --no-install-recommends \
      libstdc++6 \
      openssl \
      libncurses6 \
      libsctp1 \
      util-linux && \
    rm -rf /var/lib/apt/lists/* && \
    groupadd --gid 10001 token_flow && \
    useradd --uid 10001 --gid 10001 --no-create-home --home-dir /tmp --shell /usr/sbin/nologin token_flow && \
    install -d -o 10001 -g 10001 -m 0700 /data

WORKDIR /app

# Owned by root, and readable by whatever UID runs it.
COPY --from=builder /build/_build/prod/rel/token_flow ./
RUN chmod -R a+rX,go-w /app

ARG TOKEN_FLOW_VERSION=0.1.0
ARG TOKEN_FLOW_REVISION
LABEL org.opencontainers.image.source="https://github.com/c2bw/tokenflow" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${TOKEN_FLOW_VERSION}" \
      org.opencontainers.image.revision="${TOKEN_FLOW_REVISION}"

USER 10001:10001

VOLUME ["/data"]

EXPOSE 4100

STOPSIGNAL SIGTERM

# With bash alone, so that the image needs no HTTP client.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --start-interval=2s --retries=3 \
  CMD ["bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/${TOKEN_FLOW_PORT:-4100} && printf 'GET /health HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n' >&3 && grep -q '\"status\":\"ok\"' <&3"]

ENTRYPOINT ["/app/bin/token_flow"]
CMD ["start"]
