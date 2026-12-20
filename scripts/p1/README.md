# P1 solo payout rehearsal

Run from the Hydrapool fork on macOS arm64. This test starts its own pruned Bitcoin Core regtest node, a fresh wallet and the Hydrapool v2.7.0 binary. The clients speak Stratum V1 directly. No management service, Gate Authority, adapter, external wallet or physical miner participates.

## Setup

Use Node.js 24, the fork's Rust toolchain, and the tools required by the [Gate's regtest helper](https://github.com/bright-builds-llc/bitaxe-turnstile-system/blob/f409c965cb8065a4baafafc10f00881f823dc3c1/scripts/hydra-regtest-stack.sh). The harness reads this helper and its configuration template from a sibling `bitaxe-turnstile-system` checkout. Set `GATE_ROOT` to another trusted checkout when needed. Each run downloads and checks the pinned Core archive. The default build directory is `target`. Set `CARGO_TARGET_DIR` for both build and test to use another location.

```bash
cargo build --bin hydrapool
bash scripts/p1/regtest.sh
bash scripts/p1/regtest.sh 0
bash scripts/p1/regtest.sh reject
```

The default rate is 210 basis points. A positive integer argument up to 9999 selects a different startup rate. Zero selects the original single-address, zero-fee configuration as a separate control. Each invocation starts with a new database, so changing this argument exercises independent policies across runs.

`reject` starts a loopback RPC proxy that returns a non-success Bitcoin Core proposal response. Two miners authorize, and the check requires two rejected proposals with no jobs delivered.

## Expected results

1. Two simultaneous clients authorize distinct wallet addresses. A uses native SegWit and B uses Taproot. The first jobs must already pay the correct miner, even though A is also the bootstrap address.
1. A submits the first winning block. B reconnects and wins the next one. For each candidate, Core decodes both workers' fee-bearing jobs. The other worker must receive Stratum error 21 for the winner's job before the owner submits it successfully.
1. Each resulting active-chain block must match the submitted header, include the expected wallet transaction, and pay exactly the miner and service plus a zero-value witness commitment. The fees of 1,047 and 1,048 satoshis cross a rounding boundary at 210 basis points. At heights 133 and 134 the service should receive 105,000,021 and 105,000,022 satoshis respectively.
1. The zero-fee control uses A alone and checks one confirmed block with the entire reward going to A.

A successful run exits zero and prints a JSON summary with counts and amounts. The runner discards raw logs and wallet state at shutdown. These results cover the controlled regtest environment only. A live rate change, real network conditions and Gate consent require separate tests.

For static checks, run `node --check scripts/p1/verify.mjs`, `shfmt -d scripts/p1/regtest.sh` and `shellcheck -x scripts/p1/regtest.sh` from the fork root with the sibling checkout present.
