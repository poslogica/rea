# REA on basewarden.
#
# The runtime and the MCP server are built from this checkout. NODE_BASE is a
# build arg so that `basewarden build` and the compose build basewarden writes
# produce the same image: basewarden passes basewarden-node-22:basewarden,
# while a plain `docker build` falls back to the upstream Node image of the
# same line.

ARG NODE_BASE=node:22-trixie-slim
# Ghidra 12.3 + JDK 25 + the native decompilers, built from source by
# basewarden. REA's Ghidra provider is a local engine, not an MCP client.
ARG GHIDRA_BASE=basewarden-ghidra:basewarden

FROM ${NODE_BASE} AS build

# git applies the release-please patch in the prepare script, which npm pack
# runs; it is a build-only dependency.
RUN apt-get update \
  && apt-get install -y --no-install-recommends git \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# The install must not run git hooks or apply the release-please patch, which
# only the release tooling needs; source is copied after the dependency layer
# to keep it cached.
ENV HUSKY=0 CI=1

COPY package.json package-lock.json .npmrc ./
# `prepare` runs during npm ci; without source it only needs this file to
# exit cleanly (HUSKY=0 stops the hook install below).
COPY scripts/prepare.mjs ./scripts/prepare.mjs
RUN npm ci --no-audit --no-fund

COPY . .
RUN npm run build:direct \
  && npm pack --ignore-scripts --pack-destination /tmp

# Production dependencies for the runtime image, installed once here. The
# runtime stage gets only node_modules, never npm itself: npm's bundled CLI
# dependencies are not part of REA and would otherwise be scanned as if they
# were.
RUN mkdir -p /runtime/scripts \
  && cp package.json package-lock.json .npmrc /runtime/ \
  && cp scripts/prepare.mjs /runtime/scripts/ \
  && cd /runtime \
  && npm ci --omit=dev --no-audit --no-fund

FROM ${GHIDRA_BASE} AS runtime

# The image's user is ghidra; the copy/cleanup steps below write root-owned
# paths, so run them as root and drop back at the end.
USER root

# REA's native providers launch their engine as a child process and inspect its
# ownership with ps before doing so. The ghidra base is Debian slim with no
# procps, so without it open_binary(provider_id: "ghidra") fails with "spawn ps
# ENOENT" and the provider never becomes usable.
RUN apt-get update \
  && apt-get install -y --no-install-recommends procps \
  && rm -rf /var/lib/apt/lists/*

ARG OS_PATCH_WEEK=unknown

LABEL org.opencontainers.image.title="rea-agents" \
  org.opencontainers.image.description="REA: reverse engineer anything from the CLI and MCP" \
  org.opencontainers.image.source="https://github.com/poslogica/rea" \
  org.opencontainers.image.licenses="MIT" \
  io.basewarden.app.os-patch-week="${OS_PATCH_WEEK}"

# Ghidra and the JDK come from the base, upgraded by it weekly. Node is the
# official binary built in the build stage: it needs only the system libc, and
# the base has JDK 25, Ghidra 12.3 at /ghidra and the python3 REA's Python
# bridges need.
ENV NODE_ENV=production \
    HOME=/home/ghidra \
    GHIDRA_INSTALL_DIR=/ghidra \
    JAVA_HOME=/opt/java/openjdk \
    JAVA_HOME_OVERRIDE=/opt/java/openjdk \
    SHARED_DATA_DIR=/app/data \
    PATH=/opt/java/openjdk/bin:/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin

WORKDIR /app

COPY --from=build /usr/local/bin/node /usr/local/bin/node
RUN ln -sf /usr/local/bin/node /usr/local/bin/nodejs

# The packed package is exactly what `npm publish` would ship (dist, skills,
# bridge helpers and the launcher), so the image does not carry tests, docs,
# the website or development sources.
COPY --from=build /tmp/rea-agents-*.tgz /tmp/rea-agents.tgz
RUN tar -xzf /tmp/rea-agents.tgz --strip-components=1 -C /app \
  && rm /tmp/rea-agents.tgz

COPY --from=build /runtime/node_modules /app/node_modules

# Frida is an optional dynamic-analysis binding: its prebuilt binary embeds an
# older Go toolchain, and static analysis does not need it. npm is not copied
# into this stage at all.
RUN rm -rf /app/node_modules/frida /app/node_modules/.bin/frida* /tmp/*

USER ghidra

EXPOSE 8765

ENTRYPOINT ["node", "scripts/rea.mjs"]
CMD ["mcp", "--http", "--host", "0.0.0.0", "--port", "8765", "--allowed-hosts", "127.0.0.1,localhost,rea"]
