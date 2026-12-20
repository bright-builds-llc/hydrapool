# Isolated solo payout checks

Run in the Bright Builds Hydrapool fork on macOS arm64 or Linux x86_64 or aarch64. Each invocation starts a fresh pruned Bitcoin Core 31.1 regtest node, wallet and loopback pool. Stratum V1 clients connect directly to Hydrapool. No Gate Authority, adapter, external wallet or physical miner is involved.

## Setup

Use Node.js 24, Rust 1.91.1, Git, jq, Python 3, nc, tar, curl and shasum. The harness reads the [Gate regtest helper](https://github.com/bright-builds-llc/bitaxe-turnstile-system/blob/f409c965cb8065a4baafafc10f00881f823dc3c1/scripts/hydra-regtest-stack.sh) and configuration template from a sibling `bitaxe-turnstile-system` checkout. Set `GATE_ROOT` to another trusted checkout when needed. Linux archive hashes use [Core 31.1 SHA256SUMS](https://bitcoincore.org/bin/bitcoin-core-31.1/SHA256SUMS). Set `CARGO_TARGET_DIR` consistently for building and running.

```bash
cargo build --locked --bin hydrapool
bash scripts/p1/regtest.sh 210
bash scripts/p1/regtest.sh 0
bash scripts/p1/regtest.sh policy
bash scripts/p1/regtest.sh scaled
bash scripts/p1/regtest.sh reject
bash scripts/p1/malformed.sh
```

## Expected results

- **210** is the default. Two miners receive jobs paying their respective native SegWit and Taproot addresses. Verify the first and subsequent jobs, reject each cross-session submission with error 21, reconnect one worker and confirm both blocks against Core. Transaction fees of 1,047 and 1,048 satoshis straddle a rounding boundary. Service outputs are 105,000,021 and 105,000,022 satoshis. Use another integer from 1 to 9,999 to try a different starting policy.
- **0** runs a one-client control using the original single-address profile.
- **policy** keeps two pool processes on the same regtest network with isolated stores and separate ports. A session on the existing 210 bp endpoint remains connected. A new session accepts the 150 bp endpoint. Both workers inspect replacement jobs, and each confirms a block with its original terms. This exercises concurrent versions, not a config reload or a consent UI.
- **scaled** checks the explicitly enabled CPU rehearsal wire difficulty on two clients. The option requires regtest and `ignore_difficulty = true`. The Gate adapter independently verifies share targets during a Gate rehearsal.
- **reject** uses an isolated RPC proxy to reject proposals. Two miners must authorize without receiving any jobs during the observation period.
- **malformed.sh** archives the pinned library in a temporary directory, changes the producer to move one satoshi from the miner to the service and builds a separate test executable. This preserves the total reward. The independent verifier must reject both jobs before delivery. The test requires both rejection diagnostics and two open Stratum sessions receiving zero jobs.

Successful runs exit zero and print a redacted JSON summary. The runner cleans up temporary logs, disposable wallet and store on exit. For static checks, run `node --check` on each module and `shfmt -i 4 -d scripts/p1/*.sh` and `shellcheck -x -P ../bitaxe-turnstile-system/scripts scripts/p1/*.sh` with the sibling checkout present.
