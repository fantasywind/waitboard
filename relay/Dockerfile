# syntax=docker/dockerfile:1
# WaitBoard relay for a VM: Node 24, Hono, better-sqlite3 (DESIGN 8.2, 10.5). Not the agent image.

FROM node:24-bookworm-slim AS build
WORKDIR /app
# better-sqlite3 falls back to compiling when no prebuilt binary matches the platform
RUN apt-get update && apt-get install -y --no-install-recommends python3 make g++ && apt-get clean
# build context is the repository root: docker build -f relay/Dockerfile .
COPY package.json package-lock.json ./
COPY packages/engine/package.json packages/engine/
COPY relay/package.json relay/
RUN npm ci
COPY relay/tsconfig.json relay/
COPY relay/scripts relay/scripts
COPY relay/src relay/src
RUN npm -w waitboard-relay run build && npm prune --omit=dev

FROM node:24-bookworm-slim
ENV NODE_ENV=production \
    WB_DATA_DIR=/data \
    PORT=8080
WORKDIR /app
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/relay/dist ./dist
RUN mkdir -p /data && chown node:node /data
USER node
VOLUME ["/data"]
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||8080)+'/v1/info').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"
CMD ["node", "dist/server.js"]
