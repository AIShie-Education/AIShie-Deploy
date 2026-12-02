# syntax=docker/dockerfile:1

FROM node:22-bookworm-slim AS node-runtime

FROM postgres:18

ARG TARGETARCH
ARG S6_OVERLAY_VERSION=3.2.0.2
ARG CORE_VERSION=unknown
ARG RUNTIME_VERSION=unknown
ARG FRONTEND_VERSION=unknown

LABEL org.opencontainers.image.title="aishie-tenant" \
      org.opencontainers.image.description="AIshie single-tenant All-in-One container (PostgreSQL 18, Core, Agent Runtime + Node runner, Frontend, Nginx, s6-overlay)" \
      io.aishie.core.version="${CORE_VERSION}" \
      io.aishie.runtime.version="${RUNTIME_VERSION}" \
      io.aishie.frontend.version="${FRONTEND_VERSION}"

RUN apt-get update -q \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      gettext-base \
      libstdc++6 \
      nginx \
      openssl \
      xz-utils \
 && rm -rf /var/lib/apt/lists/* \
 && rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf

RUN case "${TARGETARCH}" in \
      amd64) s6_arch="x86_64" ;; \
      arm64) s6_arch="aarch64" ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
 && tmp=$(mktemp -d) \
 && trap 'rm -rf "$tmp"' EXIT \
 && for part in noarch "${s6_arch}"; do \
      file="s6-overlay-${part}.tar.xz"; \
      curl -fsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/${file}" -o "${tmp}/${file}"; \
      curl -fsSL "https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}/${file}.sha256" -o "${tmp}/${file}.sha256"; \
      (cd "${tmp}" && sha256sum -c "${file}.sha256"); \
      tar -C / -Jxpf "${tmp}/${file}"; \
    done \
 && ln -sf /command/s6-svc /usr/local/bin/s6-svc \
 && ln -sf /command/s6-setuidgid /usr/local/bin/s6-setuidgid

RUN if ! getent group 65532 >/dev/null 2>&1; then \
      groupadd --system --gid 65532 aishie; \
    fi \
 && if ! getent passwd 65532 >/dev/null 2>&1; then \
      useradd --system --uid 65532 --gid 65532 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin aishie; \
    fi \
 && mkdir -p /opt/aishie/runner /etc/aishie/s6 /usr/share/nginx/html /run/aishie /data/blobs /config /secrets/kek /secrets/core \
 && chown 65532:65532 /data /data/blobs \
 && chown root:65532 /config /secrets /secrets/kek /secrets/core \
 && chmod 0750 /data/blobs /config /secrets /secrets/kek /secrets/core

COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node

COPY --chmod=0755 artifacts/linux/${TARGETARCH}/aishie-core /usr/local/bin/aishie-core
COPY --chmod=0755 artifacts/linux/${TARGETARCH}/aishie-agent-runtime /usr/local/bin/aishie-agent-runtime
RUN ln -sf /usr/local/bin/aishie-agent-runtime /usr/local/bin/aishie-runtime

COPY artifacts/aishie-agent-runtime-runner.tar.gz /tmp/runner.tar.gz
RUN tar -xzf /tmp/runner.tar.gz -C /opt/aishie/runner \
 && rm -f /tmp/runner.tar.gz \
 && chmod -R a+rX /opt/aishie/runner

COPY artifacts/frontend-dist.tar.gz /tmp/frontend-dist.tar.gz
RUN rm -rf /usr/share/nginx/html/* \
 && tar -xzf /tmp/frontend-dist.tar.gz -C /usr/share/nginx/html \
 && rm -f /tmp/frontend-dist.tar.gz \
 && chmod -R a+rX /usr/share/nginx/html

COPY --chmod=0755 postgres/initdb/10-aishie.sh /docker-entrypoint-initdb.d/10-aishie.sh
COPY --chmod=0644 docker/nginx/nginx.conf.template /etc/nginx/nginx.conf.template
COPY --chmod=0755 docker/bin/aishie-ctl /usr/local/bin/aishie-ctl
COPY --chmod=0755 docker/bin/aishie-healthcheck /usr/local/bin/aishie-healthcheck
COPY --chmod=0755 docker/s6/ /etc/aishie/s6/
COPY docker/s6-rc.d/ /etc/s6-overlay/s6-rc.d/

RUN chmod 0755 \
      /etc/s6-overlay/s6-rc.d/postgres/run \
      /etc/s6-overlay/s6-rc.d/postgres/finish \
      /etc/s6-overlay/s6-rc.d/core/run \
      /etc/s6-overlay/s6-rc.d/core/finish \
      /etc/s6-overlay/s6-rc.d/runtime/run \
      /etc/s6-overlay/s6-rc.d/runtime/finish \
      /etc/s6-overlay/s6-rc.d/nginx/run \
      /etc/s6-overlay/s6-rc.d/nginx/finish \
 && node --version \
 && node -e 'const fs=require("fs"),want=process.arch==="arm64"?183:process.arch==="x64"?62:0;if(!want)process.exit(1);for(const p of["/usr/local/bin/node","/usr/local/bin/aishie-core","/usr/local/bin/aishie-agent-runtime","/command/s6-svc"]){const b=fs.readFileSync(fs.realpathSync(p));if(b.subarray(0,4).toString("hex")!=="7f454c46"||b.readUInt16LE(18)!==want){console.error("ELF arch mismatch:",p,b.readUInt16LE(18),"expected",want);process.exit(1);}}' \
 && aishie-core version \
 && aishie-agent-runtime version \
 && /usr/local/bin/aishie-ctl version \
 && test -f /opt/aishie/runner/dist/index.js \
 && test -f /usr/share/nginx/html/index.html \
 && test -f /usr/share/nginx/html/version.json

ENV PATH="/command:/usr/lib/postgresql/18/bin:${PATH}" \
    S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0 \
    S6_SERVICES_GRACETIME=55000 \
    S6_KILL_GRACETIME=5000 \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    RUNNER_BIN=/usr/local/bin/node \
    RUNNER_ENTRY=/opt/aishie/runner/dist/index.js

EXPOSE 80

HEALTHCHECK --interval=5s --timeout=5s --start-period=60s --retries=24 \
  CMD ["/usr/local/bin/aishie-healthcheck"]

STOPSIGNAL SIGTERM
ENTRYPOINT ["/init"]
CMD []
