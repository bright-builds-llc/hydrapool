import { createConnection } from "node:net";
import { createInterface } from "node:readline";
import { readFileSync } from "node:fs";

const port = Number(process.env.P1_PORT);
const addresses = [process.env.P1_A, process.env.P1_B];
const sockets = [];
const observations = [];

async function inspect(address) {
    const socket = createConnection({ host: "127.0.0.1", port });
    sockets.push(socket);
    const lines = createInterface({ input: socket });
    let subscribed = false;
    let authorized = false;
    socket.write(JSON.stringify({ id: 1, method: "mining.subscribe", params: ["p1-rejection"] }) + "\n");
    for await (const line of lines) {
        const message = JSON.parse(line);
        if (message.method === "mining.notify") throw new Error("unadmitted job reached miner");
        if (message.id === 1) {
            if (!message.result) throw new Error("subscribe failed");
            subscribed = true;
            socket.write(JSON.stringify({ id: 2, method: "mining.authorize", params: [address + ".solo", "x"] }) + "\n");
        }
        if (message.id === 2) {
            if (message.result !== true) throw new Error("authorization failed");
            authorized = true;
            observations.push({ subscribed, authorized });
        }
    }
}

const processes = addresses.map(inspect);
try {
    await new Promise((resolve) => setTimeout(resolve, 5000));
    if (observations.length !== 2) throw new Error("miners did not authorize");
    const refused = Number(readFileSync(process.env.P1_REJECT_COUNT_FILE, "utf8"));
    if (refused < 2) throw new Error("proposal rejection was not exercised twice");
    console.log(JSON.stringify({ network: "regtest", authorizedMiners: 2, rejectedProposals: refused, jobsDelivered: 0 }));
} finally {
    for (const socket of sockets) socket.destroy();
    void Promise.allSettled(processes);
}
