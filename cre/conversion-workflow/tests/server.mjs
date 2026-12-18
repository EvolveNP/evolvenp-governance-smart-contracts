// Loopback-only JSON-RPC and GraphQL fixtures for the non-broadcast CLI simulator.
import { createServer } from "node:http";
import { respond } from "./fixture.ts";

for (const port of [18080, 18545]) {
  createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    res.setHeader("content-type", "application/json");
    try {
      const input = JSON.parse(body);
      if (port === 18080) {
        res.end(
          JSON.stringify({
            data: { contributions: [{ contributionId: "1" }] },
          }),
        );
        return;
      }
      const rpc = (r) => {
        switch (r.method) {
          case "eth_chainId":
            return "0xaa36a7";
          case "eth_blockNumber":
            return "0x100";
          case "eth_call":
            return respond(r.params[0].data ?? r.params[0].input, {
              timestamp: BigInt(Math.floor(Date.now() / 1000)),
            });
          default:
            throw new Error("Unsupported local RPC method " + r.method);
        }
      };
      const handle = (r) => ({ id: r.id, jsonrpc: "2.0", result: rpc(r) });
      res.end(
        JSON.stringify(
          Array.isArray(input) ? input.map(handle) : handle(input),
        ),
      );
    } catch (e) {
      console.error(e);
      res.writeHead(400).end();
    }
  }).listen(port, "127.0.0.1");
}
