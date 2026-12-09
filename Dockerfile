# ─── Build stage: compile web SPA ────────────────────────────────────────────
FROM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb AS web-builder
WORKDIR /app
COPY web/package.json ./web/
COPY package.json package-lock.json ./
RUN npm ci --workspace=web
COPY web/ ./web/
RUN npm run build --workspace=web

# ─── Build stage: compile TypeScript server ───────────────────────────────────
FROM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb AS server-builder
WORKDIR /app
COPY server/package.json ./server/
COPY package.json package-lock.json ./
RUN npm ci --workspace=server
COPY server/ ./server/
RUN npm run build --workspace=server

# ─── Dependency stage: the production-only tree the runtime ships ─────────────
# Separate from server-builder because that stage needs devDependencies to compile
# and the runtime must not carry them. They are not just dead weight: tsx and
# vitest pull in esbuild, whose 11 MB Go binary is what the image vulnerability
# scan trips over, and TypeScript adds another 27 MB nobody runs in production.
FROM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb AS prod-deps
WORKDIR /app
COPY server/package.json ./server/
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --workspace=server

# ─── Runtime stage ────────────────────────────────────────────────────────────
FROM node:26-alpine@sha256:454d0b047f8c94058fee4e5c4c05c6ff84eb61989321c334cbb6f343f295a9eb AS runtime

# The bw CLI version is pinned in docker/bw-cli/package.json instead of inline
# here: Dependabot's docker updater only rewrites FROM tags and never looks at ARG
# values, so the pin has to sit in a manifest its npm updater understands for a
# bump PR to be opened when @bitwarden/cli publishes a release. Left empty, the
# build resolves that pin; pass --build-arg BW_CLI_VERSION=x.y.z to override it.
ARG BW_CLI_VERSION=
ARG UID=1000

COPY docker/bw-cli/package.json /tmp/bw-cli-pin.json

# Install the Bitwarden CLI at the pinned version, then strip npm itself out of the
# runtime image: `bw` is a self-contained bundle invoked directly, npm is never
# called after this point, and npm vendors its own (frequently vulnerable) copies
# of tar/brace-expansion/sigstore/etc. that otherwise sit unused in the final image.
# Also apply pending Alpine package patches (e.g. libssl/libcrypto point fixes that
# lag the node:26-alpine base tag).
RUN BW_CLI_VERSION="${BW_CLI_VERSION:-$(node -p "require('/tmp/bw-cli-pin.json').dependencies['@bitwarden/cli'].replace(/^[^0-9]*/, '')")}" \
 && npm install -g @bitwarden/cli@${BW_CLI_VERSION} \
 && bw --version \
 && echo "Installed bw $(bw --version)" \
 # CVE-2026-44705: patch the CLI's own vendored tmp@0.0.33 (pulled in by inquirer's
 # external-editor, an interactive-only feature this app never triggers) up to a
 # fixed release without waiting on an upstream @bitwarden/cli release. npm can't
 # dedupe the bump in place because external-editor pins "tmp": "^0.0.33", so it
 # demotes the old vulnerable copy into external-editor's own node_modules instead
 # of removing it. external-editor only calls tmp.tmpNameSync(), whose signature is
 # unchanged in 0.2.x, so deleting that shadow copy is safe: Node's module
 # resolution then walks up to the patched version above it, leaving a single
 # fixed copy on disk instead of a second vulnerable one hiding behind it.
 #
 # CVE-2026-113872 / CVE-2026-118779..119190: @bitwarden/cli's own dependency
 # tree pins multer 2.3.0 and node-forge 1.4.0, both of which the image scan
 # reports as high. The CLI is the latest release and upstream has not bumped
 # them yet, so install the fixed releases over its tree the same way. Both are
 # hoisted at the top of the CLI's node_modules with no shadow copy below, and
 # the CLI's own package.json specs are only used at publish time, never at
 # runtime: `bw` loads the modules that are actually on disk.
 && npm install tmp@^0.2.6 multer@^2.5.0 node-forge@^1.4.1 --no-save --prefix /usr/local/lib/node_modules/@bitwarden/cli \
 && rm -rf /usr/local/lib/node_modules/@bitwarden/cli/node_modules/external-editor/node_modules/tmp \
 && npm uninstall -g npm corepack \
 && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack /root/.npm \
 && apk upgrade --no-cache \
 # Record the resolved pin so the app can assert it at boot. ENV can't take a value
 # computed inside a RUN, so entrypoint.sh reads this file and exports it as
 # BW_CLI_PINNED_VERSION unless that variable is already set in the environment.
 && printf '%s' "${BW_CLI_VERSION}" > /etc/bw-cli-version \
 && rm /tmp/bw-cli-pin.json

WORKDIR /app

# Copy compiled server + pre-built SPA (in dist/public)
COPY --from=server-builder /app/server/dist ./dist
# Read at runtime by version.ts to report the app version alongside the bw CLI version
COPY --from=server-builder /app/server/package.json ./package.json
# npm workspaces hoist all dependencies to the root node_modules, not server/node_modules.
# Taken from prod-deps, not server-builder: the latter's tree includes devDependencies.
COPY --from=prod-deps /app/node_modules ./node_modules
COPY --from=web-builder /app/server/dist/public ./dist/public

# Create runtime directories that will be mount-points in the pod
# The actual data lives on PVCs; we just create the mount points.
RUN mkdir -p /backups /data /config /run/bw-fifo /tmp \
 && chown -R ${UID}:${UID} /app /backups /data /config /run/bw-fifo /tmp

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

USER ${UID}

ENV PORT=3000 \
    CONFIG_PATH=/config/targets.json \
    DATA_DIR=/data \
    BW_FIFO_DIR=/run/bw-fifo \
    NODE_OPTIONS=--no-deprecation

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD wget -qO- http://localhost:3000/api/health || exit 1

ENTRYPOINT ["/entrypoint.sh"]
CMD ["node", "dist/index.js"]
