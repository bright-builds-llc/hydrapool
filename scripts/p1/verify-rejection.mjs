import { createConnection } from "node:net";
import { createInterface } from "node:readline";
import { readFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";

const port = Number(process.env.P1_PORT);
const addresses = [process.env.P1_A, process.env.P1_B];
const observations = [];
let failure = "";

function inspect(address) {
    const socket = createConnection({ host: "127.0.0.1", port });
    const lines = createInterface({ input: socket });
    let authorized = false;
    let jobsDelivered = 0;
    socket.on("error", () => { failure = "connection failed"; });
    socket.write(JSON.stringify({ id: 1, method: "mining.subscribe", params: ["p1-rejection"] }) + "\n");
    lines.on("line", line => {
        const message = JSON.parse(line);
        if (message.method === "mining.notify") jobsDelivered++;
        if (message.id === 1 && message.result) {
            socket.write(JSON.stringify({ id: 2, method: "mining.authorize", params: [address + ".solo", "x"] }) + "\n");
        }
        if (message.id === 2 && message.result === true) authorized = true;
    });
    return {
        report: () => ({ authorized, jobsDelivered, connected: !socket.destroyed }),
        close() { lines.close(); socket.destroy(); },
    };
}

try {
    observations.push(...addresses.map(inspect));
    await sleep(5000);
    if (failure) throw new Error(failure);
    const clients = observations.map(client => client.report());
    if (!clients.every(client => client.authorized && client.connected && !client.jobsDelivered)) {
        throw new Error("Expected two open, authorized sessions without jobs");
    }
    const summary = { network: "regtest", authorizedMiners: clients.length, jobsDelivered: 0 };
    if (process.env.P1_SCENARIO === "malformed") {
        const logs = readFileSync(process.env.P1_POOL_LOG, "utf8");
        const withheld = logs.match(/Job admission failed: first notify[^\n]*solo reward policy mismatch/g) ?? [];
        if (withheld.length !== 2) throw new Error("missing payout mismatch evidence");
        console.log(JSON.stringify({ ...summary, malformedPayoutsWithheld: withheld.length }));
    } else {
        const refused = Number(readFileSync(process.env.P1_REJECT_COUNT_FILE, "utf8"));
        if (!Number.isInteger(refused) || refused < 2) throw new Error("missing proposal rejections");
        console.log(JSON.stringify({ ...summary, rejectedProposals: refused }));
    }
} finally {
    for (const client of observations) client.close();
}
