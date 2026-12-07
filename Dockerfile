# REA on basewarden.
#
# The runtime and the MCP server are built from this checkout. NODE_BASE is a
# build arg so that `basewarden build` and the compose build basewarden writes
# produce the same image: basewarden passes basewarden-node-22:basewarden,
# while a plain `docker build` falls back to the upstream Node image of the
# same line.

ARG NODE_BASE=node:22-trixie-slim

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

FROM ${NODE_BASE} AS runtime

ARG OS_PATCH_WEEK=unknown

# The weekly OS refresh. basewarden's base is rebuilt weekly, but the app
# image installs its own packages on top, so it upgrades them itself and keys
# the layer on the patch week.
RUN echo "OS_PATCH_WEEK=${OS_PATCH_WEEK}" \
  && apt-get update \
  && apt-get -y upgrade \
  && apt-get install -y --no-install-recommends python3 \
  && rm -rf /var/lib/apt/lists/*

LABEL org.opencontainers.image.title="rea-agents" \
  org.opencontainers.image.description="REA: reverse engineer anything from the CLI and MCP" \
  org.opencontainers.image.source="https://github.com/poslogica/rea" \
  org.opencontainers.image.licenses="MIT" \
  io.basewarden.app.os-patch-week="${OS_PATCH_WEEK}"

ENV NODE_ENV=production

WORKDIR /app

# The packed package is exactly what `npm publish` would ship (dist, skills,
# bridge helpers and the launcher), so the image does not carry tests, docs,
# the website or development sources.
COPY --from=build /tmp/rea-agents-*.tgz /tmp/rea-agents.tgz
RUN tar -xzf /tmp/rea-agents.tgz --strip-components=1 -C /app \
  && rm /tmp/rea-agents.tgz

COPY --from=build /runtime/node_modules /app/node_modules

# npm and corepack are not needed to serve MCP, and their bundled dependencies
# are not REA's. Frida is an optional dynamic-analysis binding: its prebuilt
# binary embeds an older Go toolchain, and static analysis does not need it.
RUN rm -rf /app/node_modules/frida /app/node_modules/.bin/frida* \
  /usr/local/lib/node_modules/npm \
  /usr/local/lib/node_modules/corepack \
  /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack \
  /usr/local/bin/corepack-* \
  && rm -rf /root/.npm /tmp/*

USER node

EXPOSE 8765

ENTRYPOINT ["node", "scripts/rea.mjs"]
CMD ["mcp", "--http", "--host", "0.0.0.0", "--port", "8765", "--allowed-hosts", "127.0.0.1,localhost,rea"]
