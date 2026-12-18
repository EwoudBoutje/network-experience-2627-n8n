// Streamable HTTP-startpunt voor opentofu/opentofu-mcp-server.
// Upstream levert enkel stdio (src/local.ts) en een Cloudflare Worker (src/worker.ts).
// Stateless zoals de Worker: per verzoek een nieuwe McpServer met een eigen transport.
import { createServer } from "node:http";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { serverInstructions as instructions, setupRegistry } from "./dist/servers/registry/index.js";
import { PACKAGE_NAME, PACKAGE_VERSION } from "./dist/utils.js";

const HOST = process.env.MCP_HOST ?? "0.0.0.0";
const PORT = Number(process.env.MCP_PORT ?? "8080");
const PATH = process.env.MCP_PATH ?? "/mcp";

// Upstream roept fetch aan zonder time-out: een hangende registry zou de tool-call blokkeren.
const registryFetch = (url, init) => fetch(url, { ...init, signal: AbortSignal.timeout(30_000) });

function sendJson(res, status, body, headers = {}) {
  res.writeHead(status, { "Content-Type": "application/json", ...headers });
  res.end(JSON.stringify(body));
}
const rpcError = (code, message) => ({ jsonrpc: "2.0", error: { code, message }, id: null });

async function handleMcp(req, res) {
  const server = new McpServer({ name: PACKAGE_NAME, version: PACKAGE_VERSION }, { instructions });
  await setupRegistry(server, registryFetch);
  const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
  res.on("close", () => {
    transport.close();
    server.close();
  });
  await server.connect(transport);
  await transport.handleRequest(req, res);
}

const httpServer = createServer(async (req, res) => {
  const path = (req.url ?? "/").split("?")[0];
  if (path === "/health") return sendJson(res, 200, { status: "ok" });
  if (path !== PATH) return sendJson(res, 404, rpcError(-32000, "Not found"));
  // Stateless: geen aparte SSE-stream (GET) en geen sessie om af te sluiten (DELETE).
  if (req.method !== "POST") return sendJson(res, 405, rpcError(-32000, "Method not allowed"), { Allow: "POST" });
  try {
    await handleMcp(req, res);
  } catch (error) {
    console.error("Verzoek mislukt:", error);
    if (!res.headersSent) sendJson(res, 500, rpcError(-32603, "Internal server error"));
    else res.end();
  }
});

httpServer.listen(PORT, HOST, () => console.log(`${PACKAGE_NAME} ${PACKAGE_VERSION} luistert op http://${HOST}:${PORT}${PATH}`));
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, () => {
    httpServer.close(() => process.exit(0));
    httpServer.closeAllConnections();
  });
}
