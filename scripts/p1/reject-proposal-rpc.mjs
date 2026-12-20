import { createServer } from "node:http";
import { writeFileSync } from "node:fs";

const port = Number(process.env.P1_PROXY_PORT);
const upstream = `http://127.0.0.1:${process.env.P1_UPSTREAM_RPC}/`;
const marker = process.env.P1_REJECT_COUNT_FILE;
let refused = 0;

createServer(async (request, response) => {
    try {
        const chunks = [];
        for await (const chunk of request) chunks.push(chunk);
        const body = Buffer.concat(chunks);
        if (body.length > 1024 * 1024) throw new Error("request too large");
        const rpc = JSON.parse(body.toString("utf8"));
        if (rpc.method === "getblocktemplate" && rpc.params?.[0]?.mode === "proposal") {
            refused++;
            writeFileSync(marker, String(refused));
            response.writeHead(200, { "content-type": "application/json" });
            response.end(JSON.stringify({ result: "bad-cb-amount", error: null, id: rpc.id }));
            return;
        }
        const forwarded = await fetch(upstream, {
            method: "POST",
            headers: {
                authorization: request.headers.authorization ?? "",
                "content-type": "application/json",
            },
            body,
            signal: AbortSignal.timeout(8000),
        });
        response.writeHead(forwarded.status, { "content-type": "application/json" });
        response.end(Buffer.from(await forwarded.arrayBuffer()));
    } catch {
        response.writeHead(502);
        response.end();
    }
}).listen(port, "127.0.0.1");
