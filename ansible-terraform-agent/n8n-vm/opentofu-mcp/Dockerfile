# OpenTofu MCP-server (registry-documentatie) over Streamable HTTP.
# Upstream publiceert geen image en het npm-pakket is verouderd (0.1.5, enkel stdio):
# daarom een build vanaf een vaste commit. Bijwerken: zie README, "OpenTofu MCP-server bijwerken".
FROM node:24-alpine AS build
# main op 2026-09-04 = versie 1.0.1
ARG OPENTOFU_MCP_COMMIT=2ab816e75f0176fc764b67b12c9fd61cadd45d3b
ENV CI=true
WORKDIR /src
RUN npm install -g pnpm@10
RUN wget -qO /tmp/src.tar.gz "https://github.com/opentofu/opentofu-mcp-server/archive/${OPENTOFU_MCP_COMMIT}.tar.gz" \
 && tar -xzf /tmp/src.tar.gz --strip-components=1
RUN pnpm install --frozen-lockfile --ignore-scripts
RUN pnpm exec tsc
# "agents" dient alleen voor de Cloudflare Worker, local.js alleen voor stdio.
RUN pnpm remove agents && pnpm prune --prod && rm -f dist/worker.* dist/local.*

FROM node:24-alpine
ENV NODE_ENV=production
WORKDIR /app
COPY --from=build /src/package.json ./
COPY --from=build /src/node_modules ./node_modules
COPY --from=build /src/dist ./dist
# --chmod: na scp kan het bestand 0600 zijn en dan kan gebruiker node het niet lezen.
COPY --chmod=0644 http.mjs ./
USER node
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.MCP_PORT||8080)+'/health').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"
CMD ["node", "http.mjs"]
