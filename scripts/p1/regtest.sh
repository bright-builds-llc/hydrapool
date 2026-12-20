#!/usr/bin/env bash
# Two independently paying workers, using only an isolated regtest node and wallet.
set -euo pipefail
umask 077
# The sourced helper consumes the stack settings and fills in the RPC and wallet variables.

fork_root=$(cd "$(dirname "$0")/../.." && pwd)
repo_root=$(cd "${GATE_ROOT:-$fork_root/../bitaxe-turnstile-system}" && pwd)
hydra_target_dir=${CARGO_TARGET_DIR:-$fork_root/target}
[[ -x "$hydra_target_dir/debug/hydrapool" ]] || {
    echo "Build hydrapool first." >&2
    exit 1
}
[[ "$(uname -s)-$(uname -m)" == Darwin-arm64 ]] || {
    echo "The pinned runner requires macOS arm64." >&2
    exit 1
}
# shellcheck source=../bitaxe-turnstile-system/scripts/hydra-regtest-stack.sh
source "$repo_root/scripts/hydra-regtest-stack.sh"
for tool in node python3 jq openssl codesign shasum nc curl; do
    require_command "$tool"
done
reject_proposals=false
fee_bps=${1:-210}
if [[ "$fee_bps" == reject ]]; then
    reject_proposals=true
    fee_bps=210
fi
if [[ ! "$fee_bps" =~ ^(0|[1-9][0-9]{0,3})$ || $# -gt 1 ]]; then
    echo "Usage: bash scripts/p1/regtest.sh [0-9999|reject]" >&2
    exit 2
fi

step="starting the stack"
integration_root=$(mktemp -d)
cleanup() {
    local code=$?
    trap - EXIT INT TERM
    if ((code != 0)); then
        echo "Regtest failed while $step." >&2
        mkdir -p "$fork_root/target/p1"
        for log in stack hydrapool; do
            if [[ -f "$integration_root/$log.log" ]]; then
                cp "$integration_root/$log.log" "$fork_root/target/p1/last-$log.log"
            fi
        done
    fi
    stop_hydra || code=1
    if [[ -n "${proxy_pid:-}" ]] && kill -0 "$proxy_pid" 2>/dev/null; then
        kill "$proxy_pid"
        if wait "$proxy_pid"; then
            :
        else
            proxy_exit=$?
            if [[ "$proxy_exit" -ne 143 ]]; then code=1; fi
        fi
    fi
    stop_bitcoind || code=1
    rm -r "$integration_root"
    exit "$code"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

start_stack() {
    local manifest="$repo_root/integration/hydra-solo/provenance.json"
    bitcoin_version=$(jq -er '.bitcoinCore.version' "$manifest")
    bitcoin_source_url=$(jq -er '.bitcoinCore.sourceUrl' "$manifest")
    bitcoin_source_digest=$(jq -er '.bitcoinCore.sha256' "$manifest")
    stratum_port=$(free_port)
    p2p_port=$(free_port)
    api_port=$(free_port)
    step="installing pinned Bitcoin Core"
    install_pinned_bitcoin_core
    step="starting regtest"
    start_regtest_stack
    require_pruned_without_txindex
    [[ "$(bitcoin_rpc getblockchaininfo | jq -r .chain)" == regtest ]] || return 1
    # At height 132 two mature coinbases can fund independent fee-bearing transactions.
    bitcoin_rpc generatetoaddress 100 "$mining_address" >/dev/null
    step="preparing the payout profile"
    payout_address=$(bitcoin_rpc getnewaddress "" bech32)
    second_address=$(bitcoin_rpc getnewaddress "" bech32m)
    service_address=$(bitcoin_rpc getnewaddress "" bech32)
    if [[ "$reject_proposals" == true ]]; then
        local actual_rpc_port="$rpc_port"
        local proxy_port
        proxy_port=$(free_port)
        P1_PROXY_PORT="$proxy_port" P1_UPSTREAM_RPC="$actual_rpc_port" \
            P1_REJECT_COUNT_FILE="$integration_root/rejected-count" \
            node "$fork_root/scripts/p1/reject-proposal-rpc.mjs" \
            >"$integration_root/proxy.log" 2>&1 &
        proxy_pid=$!
        wait_for_port "$proxy_port"
        rpc_port=$proxy_port
    fi
    render_hydra_config "$repo_root/integration/hydra-solo/config.toml.template" "$integration_root"
    if [[ "$reject_proposals" == true ]]; then rpc_port=$actual_rpc_port; fi
    awk -v service="$service_address" -v bps="$fee_bps" -v rpc_user="$rpc_user" -v rpc_password="$rpc_password" '
      /^(require_job_admission|job_admission_timeout_ms|job_admission_max_concurrency|block_submission_timeout_ms) =/ { next }
      { print }
      /^\[bitcoinrpc\]$/ { printf "username = \"%s\"\npassword = \"%s\"\n", rpc_user, rpc_password }
      /^\[stratum\]$/ && bps > 0 {
        print "solo_split = true"
        print "fee = " bps
        printf "fee_address = \"%s\"\n", service
      }' "$config_path" >"$config_path.new"
    mv "$config_path.new" "$config_path"
    if ((fee_bps > 0)); then grep -qx 'solo_split = true' "$config_path"; fi
    grep -qx 'network = "regtest"' "$config_path"
    step="starting Hydra"
    P2POOL_BITCOINRPC_USERNAME="$rpc_user" P2POOL_BITCOINRPC_PASSWORD="$rpc_password" \
        "$hydra_target_dir/debug/hydrapool" --config "$config_path" \
        >"$integration_root/hydrapool.log" 2>&1 &
    hydra_pid=$!
    wait_for_port "$stratum_port"
}

echo 'Starting isolated Core and Hydra on regtest.' >&2
start_stack >"$integration_root/stack.log" 2>&1
step="checking jobs and accepted blocks"
if [[ "$reject_proposals" == true ]]; then
    P1_PORT="$stratum_port" P1_A="$payout_address" P1_B="$second_address" \
        P1_REJECT_COUNT_FILE="$integration_root/rejected-count" \
        node "$fork_root/scripts/p1/verify-rejection.mjs"
else
    P1_USER="$rpc_user" P1_PASSWORD="$rpc_password" P1_RPC="$rpc_port" P1_PORT="$stratum_port" \
        P1_A="$payout_address" P1_B="$second_address" P1_SERVICE="$service_address" P1_FEE="$fee_bps" \
        node "$fork_root/scripts/p1/verify.mjs"
fi
