// Only a local regtest stack launched by regtest.sh supplies this environment.
import { createHash } from "node:crypto";
import { createConnection } from "node:net";
import { createInterface } from "node:readline";
import { setTimeout as sleep } from "node:timers/promises";

const env = process.env;
const rate = Number(env.P1_FEE);
const clients = new Set();
const sats = (value) => Math.round(value * 1e8);
const bytes = (hex) => Buffer.from(hex, "hex");
const reverse = (hex) => bytes(hex).reverse();
let stage = "validating isolated regtest";

function check(condition, message) {
    // No raw shares, RPC responses, addresses or keys in logs.
    if (!condition) {
        stage += " — " + message;
        throw new Error(message);
    }
}

async function rpc(method, ...params) {
    const response = await fetch(`http://127.0.0.1:${env.P1_RPC}/`, {
        method: "POST",
        headers: {
            Authorization:
                "Basic " + Buffer.from(env.P1_USER + ":" + env.P1_PASSWORD).toString("base64"),
            "Content-Type": "application/json",
        },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
        signal: AbortSignal.timeout(8000),
    });
    const data = await response.json();
    check(response.ok && !data.error, method + " failed");
    return data.result;
}

async function connect(label, address, port = Number(env.P1_PORT), expectedRate = rate) {
    const socket = createConnection({ host: "127.0.0.1", port });
    clients.add(socket);
    socket.setTimeout(30000, () => socket.destroy());
    const lines = createInterface({ input: socket })[Symbol.asyncIterator]();
    const username = address + ".solo";
    const queue = [];
    const difficulties = [];
    let id = 0;

    async function receive() {
        const { value, done } = await lines.next();
        check(!done, label + " closed unexpectedly");
        const message = JSON.parse(value);
        if (message.method === "mining.set_difficulty") difficulties.push(message.params[0]);
        if (message.method === "mining.notify") queue.push(message.params);
        return message;
    }

    async function send(method, params) {
        socket.write(JSON.stringify({ id: ++id, method, params }) + "\n");
        for (;;) {
            const message = await receive();
            if (message.id === id) return message;
        }
    }

    const subscription = await send("mining.subscribe", ["p1-regtest/1"]);
    const [, extra1, size] = subscription.result;
    const authorized = await send("mining.authorize", [username, "x"]);
    check(authorized.result === true, label + " authorization failed");
    const extra2 = "00".repeat(size);
    return {
        label,
        address,
        expectedRate,
        difficulties,
        close() {
            socket.destroy();
        },
        async next() {
            while (!queue.length) await receive();
            const job = queue.shift();
            const coinbase = job[2] + extra1 + extra2 + job[3];
            return { job, coinbase };
        },
        submit(job, nonce) {
            return send("mining.submit", [username, job[0], extra2, job[7], nonce]);
        },
    };
}

// Regtest's standard compact target gives a mean of two attempts per block.
function solve({ job, coinbase }) {
    check(job[6] === "207fffff", "unexpected regtest bits");
    const hash = (data) => createHash("sha256").update(data).digest();
    const hash256 = (data) => hash(hash(data));
    let merkle = hash256(bytes(coinbase));
    for (const sibling of job[4]) merkle = hash256(Buffer.concat([merkle, bytes(sibling)]));
    const header = Buffer.concat([
        reverse(job[5]),
        bytes(job[1]).swap32(),
        merkle,
        reverse(job[7]),
        reverse(job[6]),
        Buffer.alloc(4),
    ]);
    const target = bytes("7fffff" + "00".repeat(29));
    for (let nonce = 0; nonce < 1024; nonce++) {
        header.writeUInt32LE(nonce, 76);
        const digest = hash256(header).reverse();
        if (digest.compare(target) <= 0) {
            return { nonce: nonce.toString(16).padStart(8, "0"), hash: digest.toString("hex") };
        }
    }
    throw new Error("regtest block not found");
}

// The fee is the exact difference between a mature input and a single wallet output.
async function payFee(fee) {
    const [input] = await rpc("listunspent", 101);
    const recipient = await rpc("getnewaddress");
    const raw = await rpc("createrawtransaction", [{ txid: input.txid, vout: input.vout }], {
        [recipient]: (sats(input.amount) - fee) / 1e8,
    });
    const signed = await rpc("signrawtransactionwithwallet", raw);
    check(signed.complete, "wallet signing incomplete");
    return rpc("sendrawtransaction", signed.hex);
}

async function templateFor(txid) {
    // Core may cache a template briefly after its mempool changes.
    for (let attempt = 0; attempt < 80; attempt++) {
        const template = await rpc("getblocktemplate", { rules: ["segwit"] });
        if (template.transactions.length === 1 && template.transactions[0].txid === txid)
            return template;
        await sleep(200);
    }
    check(false, "fee transaction absent from template");
}

function validateOutputs(tx, winner, template, rate) {
    const total = template.coinbasevalue;
    const service = Math.floor((total * rate) / 10000);
    check(tx.vout.length === (rate ? 5 : 4), "unexpected output count");
    const [minerOutput, feeOutput] = tx.vout;
    const witness = tx.vout[rate ? 2 : 1];
    const padding = tx.vout.at(-2);
    const commitment = tx.vout.at(-1);
    check(minerOutput.scriptPubKey.address === winner, "wrong miner recipient");
    if (rate) check(feeOutput.scriptPubKey.address === env.P1_SERVICE, "wrong service recipient");
    check(sats(minerOutput.value) === total - service, "wrong miner satoshis");
    if (rate) check(sats(feeOutput.value) === service, "wrong service satoshis");
    check(
        witness.value === 0 && witness.scriptPubKey.hex === template.default_witness_commitment,
        "witness commitment mismatch",
    );
    check(padding.value === 0 && padding.scriptPubKey.type === "nulldata", "padding output mismatch");
    check(commitment.value === 0 && commitment.scriptPubKey.type === "nulldata", "share commitment output mismatch");
    return { minerSats: total - service, serviceSats: service };
}

async function checkJob(client, template) {
    for (;;) {
        const variant = await client.next();
        const job = variant.job;
        if (bytes(job[1]).swap32().reverse().toString("hex") !== template.previousblockhash)
            continue;
        if (template.transactions.length && job[4].length === 0) continue;
        const decoded = await rpc("decoderawtransaction", variant.coinbase, false);
        validateOutputs(decoded, client.address, template, client.expectedRate);
        return variant;
    }
}

async function mine(winner, maybePeer, fee, samePolicy = true) {
    stage = "building fee transaction " + winner.label;
    const txid = await payFee(fee);
    const template = await templateFor(txid);
    stage = "verifying both job payouts " + winner.label;
    const variant = await checkJob(winner, template);
    if (maybePeer) await checkJob(maybePeer, template);
    const solution = solve(variant);
    if (maybePeer && samePolicy) {
        stage = "testing cross-session rejection " + winner.label;
        const wrong = await maybePeer.submit(variant.job, solution.nonce);
        check(wrong.error?.[0] === 21, "expected job-not-found for the other session");
    }
    stage = "submitting winning block " + winner.label;
    const result = await winner.submit(variant.job, solution.nonce);
    check(result.result === true, "Stratum submission rejected");
    check((await rpc("getbestblockhash")) === solution.hash, "submitted header is not the tip");
    const block = await rpc("getblock", solution.hash, 2);
    check(
        block.confirmations > 0 && block.tx.length === 2 && block.tx[1].txid === txid,
        "expected confirmed block with exactly the test transaction",
    );
    const stats = await rpc("getblockstats", solution.hash, ["totalfee", "subsidy"]);
    check(
        stats.totalfee === fee && stats.subsidy + fee === template.coinbasevalue,
        "fee or subsidy mismatch",
    );
    const outputs = validateOutputs(block.tx[0], winner.address, template, winner.expectedRate);
    return { worker: winner.label, height: block.height, feeSats: fee, ...outputs };
}

async function verify() {
    check(Number.isInteger(rate) && rate >= 0 && rate < 10000, "invalid rate");
    check((await rpc("getblockchaininfo")).chain === "regtest", "regtest required");
    check(new Set([env.P1_A, env.P1_B, env.P1_SERVICE]).size === 3, "duplicate payout address");
    stage = "checking both initial jobs";
    const initial = await rpc("getblocktemplate", { rules: ["segwit"] });
    if (rate === 0) {
        const a = await connect("A", env.P1_A);
        await checkJob(a, initial);
        const block = await mine(a, undefined, 1047);
        console.log(
            JSON.stringify({ network: "regtest", basisPoints: 0, confirmedBlocks: [block] }),
        );
        return;
    }
    if (env.P1_SCENARIO === "policy") {
        const existing = await connect("A", env.P1_A);
        await checkJob(existing, initial);
        const enrolled = await connect("B", env.P1_B, Number(env.P1_SECOND_PORT), 150);
        await checkJob(enrolled, initial);
        const first = await mine(enrolled, existing, 1047, false);
        const second = await mine(existing, enrolled, 1048, false);
        check(second.height === first.height + 1, "nonconsecutive policy heights");
        console.log(JSON.stringify({
            network: "regtest", concurrentPolicies: true,
            confirmedBlocks: [{...first, basisPoints: 150}, {...second, basisPoints: 210}],
        }));
        return;
    }
    const [a, b] = await Promise.all([connect("A", env.P1_A), connect("B", env.P1_B)]);
    await Promise.all([checkJob(a, initial), checkJob(b, initial)]);
    if (env.P1_SCENARIO === "scaled") {
        check(a.difficulties[0] === 1e-10 && b.difficulties[0] === 1e-10, "fractional difficulty mismatch");
        console.log(JSON.stringify({network: "regtest", advertisedDifficulty: 1e-10, clients: 2}));
        return;
    }
    check(a.difficulties[0] === 1 && b.difficulties[0] === 1, "unexpected default difficulty");
    const first = await mine(a, b, 1047);
    stage = "reconnecting worker B";
    b.close();
    const reconnected = await connect("B", env.P1_B);
    const second = await mine(reconnected, a, 1048);
    check(second.height === first.height + 1, "nonconsecutive heights");
    console.log(
        JSON.stringify({
            network: "regtest",
            basisPoints: rate,
            initialJobs: 2,
            reconnects: 1,
            crossSessionRefusals: 2,
            confirmedBlocks: [first, second],
        }),
    );
}

const watchdog = setTimeout(() => {
    console.error("Timed out during " + stage);
    process.exit(1);
}, 90000);
try {
    await verify();
} catch {
    console.error("P1 failed during " + stage);
    process.exitCode = 1;
} finally {
    clearTimeout(watchdog);
    for (const socket of clients) socket.destroy();
}
