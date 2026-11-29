# One image for both FlagGuard and the demo shop: the compose file picks the command.
# The project runs TypeScript directly with tsx, so there is no build step.
FROM node:22-alpine

WORKDIR /app

# Copy manifests first so `npm ci` is cached and only re-runs when dependencies change.
COPY package.json package-lock.json ./
COPY packages/core/package.json packages/core/
COPY packages/server/package.json packages/server/
COPY packages/sdk/package.json packages/sdk/
COPY examples/demo-shop/package.json examples/demo-shop/
RUN npm ci

COPY . .

# Don't run as root: a container escape should not land on a root shell.
USER node

# FlagGuard (4000) and the demo shop (3000); each container uses one.
EXPOSE 3000 4000

CMD ["npx", "tsx", "packages/server/src/index.ts"]
