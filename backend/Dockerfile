# =============================================================================
# HostelGuard API — Multi-stage production Dockerfile
# =============================================================================
# Targets:
#   production (default) — runtime image for api + escalation-worker +
#                          leave-worker. Dev dependencies are pruned.
#   migrate              — prisma CLI image used by the Container Apps Job
#                          (`npx prisma migrate deploy`). Kept separate so the
#                          runtime image does not carry the CLI.
#
# Build:  docker build -t hostelguard-api .
#         docker build --target migrate -t hostelguard-migrate .
# Run:    docker run --env-file .env -p 3001:3001 hostelguard-api
# Worker: docker run --env-file .env hostelguard-api \
#           node dist/workers/escalation.worker.js
# =============================================================================

# Pin the runtime: Alpine + Node 22 matches CI (node 22) and the lockfile.
# 22.13+ is required by locked dependencies (jwks-rsa >=22.12, vite >=22.12,
# @faker-js/faker >=22.13). Keep this pinned to a current 22.x patch.
ARG NODE_VERSION=22.23.5
FROM node:${NODE_VERSION}-alpine3.25 AS base

# Prisma's musl engine links against OpenSSL 3; Alpine does not ship it.
RUN apk add --no-cache openssl

WORKDIR /app

# ---------------------------------------------------------------------------
# Dependencies (layer cache: only re-runs when the lockfile changes)
# ---------------------------------------------------------------------------
FROM base AS deps

COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts

# ---------------------------------------------------------------------------
# Build: generate the client (native + musl engines) and compile TypeScript
# ---------------------------------------------------------------------------
FROM deps AS build

COPY prisma ./prisma
RUN npx prisma generate

COPY tsconfig.json ./
COPY src ./src
RUN npm run build

# ---------------------------------------------------------------------------
# Migrations: full node_modules (prisma CLI is a devDependency) + schema.
# This is a SEPARATE target so the runtime image stays pruned.
# ---------------------------------------------------------------------------
FROM build AS migrate

ENV NODE_ENV=production
CMD ["npx", "prisma", "migrate", "deploy"]

# ---------------------------------------------------------------------------
# Prune devDependencies for the runtime image, then PROVE the generated
# Prisma client survived. `npm prune` can drop generated engine artifacts; a
# silent failure here is an image that crashes on its first query.
# ---------------------------------------------------------------------------
FROM build AS pruned

RUN npm prune --production \
 && node -e "require('@prisma/client'); console.log('prisma client loads after prune')"

# ---------------------------------------------------------------------------
# Runtime
# ---------------------------------------------------------------------------
FROM base AS production

ENV NODE_ENV=production

# Security: run as non-root
RUN addgroup -g 1001 -S hostelguard && \
    adduser  -u 1001 -S hostelguard -G hostelguard

COPY --from=pruned --chown=hostelguard:hostelguard /app/dist          ./dist
COPY --from=pruned --chown=hostelguard:hostelguard /app/node_modules  ./node_modules
COPY --from=pruned --chown=hostelguard:hostelguard /app/prisma        ./prisma
COPY --from=pruned --chown=hostelguard:hostelguard /app/package.json  ./package.json

USER hostelguard

# Default API port (overridden by PORT env)
EXPOSE 3001

# Default CMD is the API, so the health check is valid for the image's default
# process. Container Apps uses its own HTTP probes: the API serves /health and
# /health/ready on 3001; both workers expose /health and /metrics on 4001/4002.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider "http://127.0.0.1:${PORT:-3001}/health" || exit 1

CMD ["node", "dist/index.js"]
