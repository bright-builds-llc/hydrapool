#!/usr/bin/env bash
# Independent, isolated Stratum clients and a fresh Bitcoin Core wallet.
set -euo pipefail
umask 077

fork_root=$(cd "$(dirname "$0")/../.." && pwd)
repo_root=$(cd "${GATE_ROOT:-$fork_root/../bitaxe-turnstile-system}" && pwd)
hydra_target_dir=${CARGO_TARGET_DIR:-$fork_root/target}
pool_binary=${HYDRAPOOL_BINARY:-$hydra_target_dir/debug/hydrapool}
[[ -x "$pool_binary" ]] || {
    echo "Build hydrapool first." >&2
    exit 1
}
# shellcheck source=../bitaxe-turnstile-system/scripts/hydra-regtest-stack.sh
source "$repo_root/scripts/hydra-regtest-stack.sh"
for tool in node python3 jq shasum nc curl; do
    require_command "$tool"
done
scenario=${1:-210}
fee_bps=$scenario
case "$scenario" in
reject | malformed | policy | scaled) fee_bps=210 ;;
esac
if [[ ! "$fee_bps" =~ ^(0|[1-9][0-9]{0,3})$ || $# -gt 1 ]]; then
    echo "Usage: bash scripts/p1/regtest.sh [0-9999|reject|malformed|policy|scaled]" >&2
    exit 2
fi

step="starting the stack"
integration_root=$(mktemp -d)
cleanup() {
    local code=$?
    trap - EXIT INT TERM
    if ((code != 0)); then
        echo "Regtest failed while $step." >&2
    fi
    stop_hydra || code=1
    if [[ -n "${first_pid:-}" ]]; then
        hydra_pid=$first_pid
        stop_hydra || code=1
    fi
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

install_core() {
    local manifest="$repo_root/integration/hydra-solo/provenance.json"
    bitcoin_version=$(jq -er '.bitcoinCore.version' "$manifest")
    bitcoin_source_url=$(jq -er '.bitcoinCore.sourceUrl' "$manifest")
    bitcoin_source_digest=$(jq -er '.bitcoinCore.sha256' "$manifest")
    [[ "$bitcoin_version" == 31.1 ]] || return 1
    local digest
    case "$(uname -s)-$(uname -m)" in
    Darwin-arm64)
        require_command codesign
        install_pinned_bitcoin_core
        return
        ;;
    Linux-x86_64) digest=b80d9c3e04da78fb6f0569685673418cf686fadba9042d926d13fb87ff503f9e ;;
    Linux-aarch64) digest=dcf1873f2208ba4f962f3398d47e154c39c0084be8f4553e05c940d0ace3d004 ;;
    *)
        echo "Unsupported regtest host" >&2
        return 1
        ;;
    esac
    download_verified "https://bitcoincore.org/bin/bitcoin-core-31.1/bitcoin-31.1-$(uname -m)-linux-gnu.tar.gz" "$digest" "$integration_root/bitcoin.tar.gz"
    tar -xzf "$integration_root/bitcoin.tar.gz" -C "$integration_root"
    bitcoin_bin="$integration_root/bitcoin-31.1/bin"
    bitcoin_cli="$bitcoin_bin/bitcoin-cli"
    rpc_user=bwg-integration
    rpc_password=$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')
    rpc_port=$(free_port)
    zmq_port=$(free_port)
}

# Each endpoint has immutable terms and its own state, even during a rollout.
start_instance() {
    local rate=$1 state="$integration_root/pool-$1"
    mkdir "$state"
    local stratum_port=$2 p2p_port api_port config_path="$state/pool.toml"
    p2p_port=$(free_port)
    api_port=$(free_port)
    local rpc_port=$3
    render_hydra_config "$repo_root/integration/hydra-solo/config.toml.template" "$state"
    awk -v service="$service_address" -v bps="$rate" -v scenario="$scenario" '
      /^(require_job_admission|job_admission_timeout_ms|job_admission_max_concurrency) =/ { next }
      { print }
      /^\[stratum\]$/ && bps > 0 {
        print "solo_split = true"
        if (scenario == "scaled") print "regtest_scaled_difficulty = true"
        print "fee = " bps
        printf "fee_address = \"%s\"\n", service
      }' "$config_path" >"$config_path.new"
    mv "$config_path.new" "$config_path"
    if ((rate > 0)); then grep -qx 'solo_split = true' "$config_path"; fi
    grep -qx 'network = "regtest"' "$config_path"
    P2POOL_BITCOINRPC__USERNAME="$rpc_user" P2POOL_BITCOINRPC__PASSWORD="$rpc_password" \
        "$pool_binary" --config "$config_path" >"$state/hydrapool.log" 2>&1 &
    hydra_pid=$!
    wait_for_port "$stratum_port"
}

start_stack() {
    stratum_port=$(free_port)
    p2p_port=$(free_port)
    api_port=$(free_port)
    step="installing pinned Bitcoin Core"
    install_core
    step="starting regtest"
    start_regtest_stack
    require_pruned_without_txindex
    [[ "$(bitcoin_rpc getblockchaininfo | jq -r .chain)" == regtest ]] || return 1
    bitcoin_rpc generatetoaddress 100 "$mining_address" >/dev/null
    step="preparing the payout profile"
    payout_address=$(bitcoin_rpc getnewaddress "" bech32)
    second_address=$(bitcoin_rpc getnewaddress "" bech32m)
    service_address=$(bitcoin_rpc getnewaddress "" bech32)
    local pool_rpc=$rpc_port
    if [[ "$scenario" == reject ]]; then
        pool_rpc=$(free_port)
        P1_PROXY_PORT="$pool_rpc" P1_UPSTREAM_RPC="$rpc_port" \
            P1_REJECT_COUNT_FILE="$integration_root/rejected-count" \
            node "$fork_root/scripts/p1/reject-proposal-rpc.mjs" \
            >"$integration_root/proxy.log" 2>&1 &
        proxy_pid=$!
        wait_for_port "$pool_rpc"
    fi
    step="starting Hydrapool"
    start_instance "$fee_bps" "$stratum_port" "$pool_rpc"
    if [[ "$scenario" == policy ]]; then
        first_pid=$hydra_pid
        hydra_pid=""
        second_port=$(free_port)
        start_instance 150 "$second_port" "$pool_rpc"
    fi
}

echo 'Starting isolated Core and Hydrapool on regtest.' >&2
start_stack >"$integration_root/stack.log" 2>&1
step="checking jobs and accepted blocks"
export P1_PORT="$stratum_port" P1_A="$payout_address" P1_B="$second_address" P1_SCENARIO="$scenario"
if [[ "$scenario" == reject || "$scenario" == malformed ]]; then
    P1_REJECT_COUNT_FILE="$integration_root/rejected-count" P1_POOL_LOG="$integration_root/pool-$fee_bps/hydrapool.log" \
        node "$fork_root/scripts/p1/verify-rejection.mjs"
else
    P1_SECOND_PORT="${second_port:-}" P1_USER="$rpc_user" P1_PASSWORD="$rpc_password" P1_RPC="$rpc_port" \
        P1_SERVICE="$service_address" P1_FEE="$fee_bps" \
        node "$fork_root/scripts/p1/verify.mjs"
fi
