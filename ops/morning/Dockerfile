FROM node:24-bookworm-slim@sha256:57701ab7c5e907b8a28c043c4ae5dad66156fc2016bc05602f07d688cf2c0202
RUN apt-get update && apt-get install -y --no-install-recommends chromium fonts-liberation && apt-get clean
WORKDIR /app
COPY package*.json ./
COPY apps/web/package.json apps/web/
COPY apps/backend/package.json apps/backend/
RUN npm ci --ignore-scripts
COPY apps/ apps/
COPY ops/morning/replay.mjs ops/morning/
RUN NECKARDT_APPS_SUPABASE_URL=https://abcdefghijklmnopqrst.supabase.co \
    NECKARDT_APPS_SUPABASE_PUBLISHABLE_KEY=sb_publishable_synthetic \
    node apps/web/scripts/build-pages.mjs
USER node
CMD ["node","ops/morning/replay.mjs"]
