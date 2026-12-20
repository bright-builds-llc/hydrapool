# Bright Builds solo split profile

This profile is an experimental addition to the Hydrapool v2.7.0 application. It uses the shared P2Pool V2 library pinned by this fork's `Cargo.lock`. One miner's authorized Bitcoin address determines that miner's coinbase payout. The service receives a configured share directly in the same coinbase. Accepted lower-difficulty shares do not create a claim on another miner's block.

## Configuration

The checked-in `config.toml` still demonstrates upstream's PPLNS donation setup. For an isolated solo split run, use a separate configuration with these Stratum settings and no `donation` or `donation_address` entries.

```toml
[stratum]
mode = "hydrapool"
solo_split = true
fee = 210
fee_address = "<service Bitcoin address>"
bootstrap_address = "<valid operator Bitcoin address>"
```

Set the other required network, store, Bitcoin Core and logging fields for the chosen chain. Miner usernames contain their own network-valid Bitcoin address and optional worker suffix. An invalid or missing miner address is refused. The solo setting requires Hydrapool mode and a valid service address when the fee is positive. A zero fee produces no service output.

For each job, the available block reward includes subsidy and transaction fees. The service receives `floor(reward_satoshis × fee / 10000)` and the miner receives the remainder. The initial rate is 210 basis points, or 2.1%. The miner receives 97.9%, subject only to whole-satoshi rounding. The rate is fixed for a running process. To roll out a different rate, start a separate process with a new policy endpoint and its own data directory. Keep the previous endpoint running for existing sessions. Direct miners to the new endpoint only after they accept the new terms. The Gate must pin the selected endpoint, network, fee and service destination in the signed offer and preserve it on reconnect.

Each job passes a check of the recipient scripts, amounts, Bitcoin block commitments and a Bitcoin Core proposal request before it reaches the miner. The verifier reads the serialized payouts and checks the rounding inequality independently. The job enters the tracker only after validation and a fresh-template check. A failed or inconclusive proposal withholds the job. A submitted block has a separate response category for acceptance, duplicate, rejection, inconclusive or unavailable. Use `block_submission_timeout_ms` in the 1 to 60,000 range to bound this call. The default is 2,000 ms. The original PPLNS mode remains available when `solo_split` is absent. The earlier zero-fee Bitcoin Work Gate deployment is maintained separately.

For CPU Gate rehearsals only, `regtest_scaled_difficulty = true` divides the advertised difficulty by 10 billion. It requires `network = "regtest"` and `ignore_difficulty = true`. The adapter must enforce those targets. The solo profile refuses disabled difficulty checks on any other network. Use distinct network-valid service and miner addresses. The fee must be below 10,000 basis points, and a positive fee rounding to zero withholds the job.

## Evidence and scope

Run [the two-miner regtest harness](../scripts/p1/README.md) to exercise the actual Hydrapool binary against Bitcoin Core 31.1. It checks first jobs, a reconnect, cross-session rejection, two confirmed blocks and a fee-bearing transaction in each block. Separate runs cover zero, a 150 bp endpoint alongside an existing 210 bp session, and a balanced one-satoshi mutation in a test-only build. The harness runs without a Gate Authority or Pool Adapter.

The `reject` case makes a test RPC endpoint reject two proposal requests. Both miners authorize, and neither receives a job.

This profile has been qualified on isolated regtest. A public mainnet pool needs its own deployment, operator terms, review of payout addresses and service availability, and mainnet evidence. The full Gate journey with this profile is a separate milestone.
