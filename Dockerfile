# syntax=docker/dockerfile:1
# Remindly: the TanStack Start app served by `vite preview` (what it ran as on the host), with ffmpeg for the video
# agent and the host's Claude Code CLI mounted in at run time (deploy/docker-compose.yml). Runtime state (pasted
# images and texts, video-agent files, the Bunny map) lives on the /app/_local volume.
FROM node:24-trixie-slim
COPY --from=oven/bun:1-debian /usr/local/bin/bun /usr/local/bin/bun
RUN apt-get update \
    && apt-get install -y --no-install-recommends ffmpeg ca-certificates \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
# Manifests first so the install layer survives source edits.
COPY package.json bun.lock ./
COPY patches ./patches
COPY apps/web/package.json apps/web/
COPY packages/ai/package.json packages/ai/
COPY packages/config/package.json packages/config/
COPY packages/db/package.json packages/db/
COPY packages/utils/package.json packages/utils/
RUN --mount=type=cache,target=/bun-cache,sharing=locked \
    BUN_INSTALL_CACHE_DIR=/bun-cache bun install --frozen-lockfile

COPY . .
# Client-side values are baked into the bundle (the deploy passes them from /opt/remindly/remindly.env).
ARG VITE_PHOTOS_PUBLIC_URL
ARG VITE_POSTHOG_KEY
RUN VITE_PHOTOS_PUBLIC_URL="$VITE_PHOTOS_PUBLIC_URL" VITE_POSTHOG_KEY="$VITE_POSTHOG_KEY" bun run build

# Runs as uid 1000 (the host's ubuntu) with HOME=/home/ubuntu, so the mounted ~/.claude and ~/.local/bin/claude
# resolve exactly as on the host (packages/ai looks for ~/.local/bin/claude).
# `vite preview` bundles its config into apps/web/node_modules/.vite-temp at start, so that folder is the user's too.
RUN mkdir -p /home/ubuntu /app/_local /app/apps/web/node_modules/.vite-temp \
    && chown -R node:node /home/ubuntu /app/_local /app/apps/web/node_modules/.vite-temp
ENV NODE_ENV=production \
    HOME=/home/ubuntu \
    PATH=/home/ubuntu/.local/bin:$PATH
USER node
EXPOSE 3333
# Hourly, because "/" prefetches the due cards: every check is a TiDB query, and one every 15s used up the monthly
# quota. The 5s checks only run while the container starts, so the deploy's wait for "healthy" stays quick.
HEALTHCHECK --interval=1h --timeout=5s --start-period=2m --start-interval=5s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:3333/').then((r) => process.exit(r.status < 500 ? 0 : 1), () => process.exit(1))"
CMD ["bun", "run", "preview"]
