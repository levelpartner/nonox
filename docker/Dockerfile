# ── Stage 1: Base ──
FROM node:22-alpine@sha256:c610fcdfb1d5b4740dd70c284ed3cb16bb857e0f7166196e36a5501df7a3aa32 AS base
# `apk upgrade` patches OS packages (e.g. libssl3/libcrypto3) that have fixes
# published after the pinned base digest was built, so the Trivy image scan in
# CI doesn't fail on fixable Alpine CVEs. The digest stays pinned for a
# reproducible starting point; only security patches float on top.
RUN apk upgrade --no-cache && apk add --no-cache libc6-compat

# ── Stage 2: Dependencies ──
FROM base AS deps
WORKDIR /app
# The private repo builds from its lockfile; the public tree has none and
# installs the exact versions pinned in package.json. Without a lockfile the
# npm 10 that ships with Node 22 crashes resolving vitest's optional peers
# ("Cannot read properties of null (reading 'edgesOut')"); npm 11 does not.
COPY package.json package-lock.json* .npmrc ./
RUN if [ -f package-lock.json ]; then npm ci; else npm install -g npm@11.18.0 && npm install --no-fund --no-audit; fi

# ── Stage 3: Builder ──
FROM base AS builder
WORKDIR /app

ARG EXTENSIONS_PRESET=default
# Commit the image is built from (docker-publish.yml passes github.sha).
# next.config.ts inlines it as NEXT_PUBLIC_BUILD_ID; /api/version and
# /api/health report it. Empty for a local build, which turns those off.
ARG NONOX_BUILD_SHA=
ENV NONOX_BUILD_SHA=${NONOX_BUILD_SHA}

COPY --from=deps /app/node_modules ./node_modules
COPY . .

# Apply extension preset (must happen before build: prebuild hook
# runs setup:extensions which reads extensions.config.json)
COPY docker/extensions.${EXTENSIONS_PRESET}.json ./extensions.config.json

# Build with placeholder sentinel values for NEXT_PUBLIC_* vars.
# These get replaced at runtime by docker-entrypoint.sh so the image
# is generic and reusable across deployments.
ENV NEXT_PUBLIC_SUPABASE_URL=__NEXT_PUBLIC_SUPABASE_URL__
ENV NEXT_PUBLIC_SUPABASE_ANON_KEY=__NEXT_PUBLIC_SUPABASE_ANON_KEY__
ENV NEXT_PUBLIC_APP_URL=__NEXT_PUBLIC_APP_URL__
ENV NEXT_PUBLIC_SELF_HOSTED=__NEXT_PUBLIC_SELF_HOSTED__
ENV NEXT_PUBLIC_REQUIRE_MFA=__NEXT_PUBLIC_REQUIRE_MFA__
ENV NEXT_PUBLIC_SESSION_IDLE_TIMEOUT_MS=__NEXT_PUBLIC_SESSION_IDLE_TIMEOUT_MS__
ENV NEXT_PUBLIC_SESSION_ABSOLUTE_TIMEOUT_MS=__NEXT_PUBLIC_SESSION_ABSOLUTE_TIMEOUT_MS__
ENV NEXT_PUBLIC_SESSION_WARNING_MS=__NEXT_PUBLIC_SESSION_WARNING_MS__
ENV NEXT_PUBLIC_SESSION_TIMEOUT_FORCE_ALL=__NEXT_PUBLIC_SESSION_TIMEOUT_FORCE_ALL__
# Optional Supabase Auth bot protection. The site key is public; the matching
# secret belongs in GoTrue/Supabase Auth and must never be baked into this image.
ENV NEXT_PUBLIC_TURNSTILE_SITE_KEY=__NEXT_PUBLIC_TURNSTILE_SITE_KEY__
# Keep the branding placeholder intact through prebuild's inject script so
# docker-entrypoint.sh can substitute the runtime value into public/sw.js.
ENV NEXT_PUBLIC_BRANDING_APP_NAME=__NEXT_PUBLIC_BRANDING_APP_NAME__
ENV NEXT_PUBLIC_BRANDING_TEXT_NAME=__NEXT_PUBLIC_BRANDING_TEXT_NAME__

ENV NEXT_TELEMETRY_DISABLED=1

# The image build compiles and does not type-check. `next build` would run a
# type check of the whole production project after compiling, and that check
# no longer fits in an 8 GiB heap: the build died there with "Ineffective
# mark-compacts near heap limit". CI type-checks every change before it reaches
# main (`npm run check:types`), so the check here repeated that work on a tree
# that had already passed it. A local build needs less memory without it.
ENV SKIP_BUILD_TYPECHECK=1

# Compiling still wants more heap than Node gives itself by default (V8 caps
# its default old-space at about 4 GB on 64-bit, whatever the machine has).
# Same ceiling as CI's build job. Only the builder stage sets it: the runner
# is a separate FROM and its runtime heap stays whatever the deployment
# chooses.
ENV NODE_OPTIONS=--max-old-space-size=8192

RUN npm run build

# ── Stage 4: Runner ──
FROM node:22-alpine@sha256:c610fcdfb1d5b4740dd70c284ed3cb16bb857e0f7166196e36a5501df7a3aa32 AS runner
WORKDIR /app

# Patch OS packages (libssl3/libcrypto3, …) with fixes published after the
# pinned base digest, so CI's Trivy scan doesn't flag fixable Alpine CVEs.
# docker-publish.yml excludes this stage from the layer cache
# (no-cache-filters: runner); otherwise this RUN replays from cache and the
# upgrade silently stops happening.
# No su-exec or curl needed: the entrypoint runs unprivileged as nextjs and the
# healthcheck uses BusyBox wget. The runtime runs `node server.js` and never
# invokes npm, so we delete the base image's bundled npm CLI: its vendored deps
# (picomatch, tar, brace-expansion, ip-address) are the packages Trivy flags on
# this image: removing npm clears them at the source and shrinks the attack
# surface.
RUN apk upgrade --no-cache && \
    rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx

# poppler-utils (pdftoppm, ~4 MB plus shared libs) renders PDF pages to images
# for AI backends that cannot read PDF bytes natively: a self-host pointing
# AI_BASE_URL at an OpenAI-compatible endpoint (e.g. a Swedish inference
# provider) rasterizes the first pages of a receipt/invoice before extraction
# (lib/ai/rasterize-pdf.ts, AI_PDF_MODE). Hosted calls Claude through the Anthropic API,
# which reads PDFs natively and never calls it. Deliberately the only system
# package beyond the base image. Temp files go to /tmp.
RUN apk add --no-cache poppler-utils

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
# Server code reads the commit at run time too (see the builder stage).
ARG NONOX_BUILD_SHA=
ENV NONOX_BUILD_SHA=${NONOX_BUILD_SHA}

RUN addgroup --system --gid 1001 nodejs && \
    adduser --system --uid 1001 -G nodejs nextjs

# The entrypoint runs UNPRIVILEGED as nextjs: it empties the nextjs-owned
# /app/.next and /app/public, copies the templates from /opt/nonox-template/
# into them, substitutes the NEXT_PUBLIC_* placeholders, then drops the write
# bits. It never needs to chown or setuid.
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone/server.js ./server.js
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone/node_modules ./node_modules
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone/package.json ./package.json
# The booking-template packs (packs/*.yaml) are read off disk at runtime,
# relative to the working directory (lib/packs/load.ts), by the nightly
# booking-template sync and the MCP booking-packs resource. The lines above
# copy only the standalone server, so the catalogue ships on its own.
COPY --from=builder --chown=nextjs:nodejs /app/packs ./packs
# The support assistant's page texts are written by the build (package.json
# prebuild, scripts/generate-support-page-texts.ts) and read off disk at
# runtime, relative to the working directory
# (src/lib/agent/support/page-texts.ts). Same reason as the packs above.
COPY --from=builder --chown=nextjs:nodejs /app/src/lib/agent/support/_generated ./src/lib/agent/support/_generated

# Baked-in templates for runtime population of the writable mounts.
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone/.next /opt/nonox-template/.next
COPY --from=builder --chown=nextjs:nodejs /app/.next/static /opt/nonox-template/.next/static
COPY --from=builder --chown=nextjs:nodejs /app/public /opt/nonox-template/public

# Pre-create the targets (empty in the image layer; the entrypoint fills them
# at startup), owned by nextjs so the unprivileged entrypoint can write them.
# /app/.next is 750: readable by nodejs group members only. The entrypoint
# re-applies 750 at every start.
RUN mkdir -p /app/.next/cache /app/public && \
    chown nextjs:nodejs /app /app/.next /app/.next/cache /app/public && \
    chmod 750 /app/.next

COPY --chmod=755 --chown=nextjs:nodejs docker/docker-entrypoint.sh ./docker-entrypoint.sh

USER nextjs

EXPOSE 3000
ENV PORT=3000
ENV HOSTNAME=0.0.0.0

ENTRYPOINT ["./docker-entrypoint.sh"]
CMD ["node", "server.js"]
