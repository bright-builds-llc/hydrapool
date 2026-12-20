#!/usr/bin/env bash
# Build a separate throwaway binary with a balanced one-satoshi payout error.
set -euo pipefail
umask 077

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
scratch=$(mktemp -d)
trap 'rm -r "$scratch"' EXIT
mkdir "$scratch/app" "$scratch/engine"
cp -R src Cargo.lock Cargo.toml "$scratch/app/"
revision=$(awk -F '#' '/^source = "git\+https:\/\/github.com\/bright-builds-llc\/p2poolv2\?rev=/ {gsub(/"/, "", $2); print $2}' Cargo.lock | sort -u)
[[ "$revision" =~ ^[a-f0-9]{40}$ ]]
library=$(cargo metadata --locked --format-version 1 | jq -er '.packages[] | select(.name=="p2poolv2_lib") | .manifest_path')
checkout=$(dirname "$(dirname "$library")")
test "$(git -C "$checkout" rev-parse HEAD)" = "$revision"
git -C "$checkout" archive "$revision" | tar -xf - -C "$scratch/engine"
cd "$scratch"
producer=engine/p2poolv2_lib/src/stratum/work/solo.rs
sed -e 's/Amount::from_sat(miner_sats)/Amount::from_sat(miner_sats - 1)/' \
    -e 's/Amount::from_sat(service_sats)/Amount::from_sat(service_sats + 1)/' \
    "$producer" >"$producer.new"
mv "$producer.new" "$producer"
grep -Fq 'Amount::from_sat(miner_sats - 1)' "$producer"
grep -Fq 'Amount::from_sat(service_sats + 1)' "$producer"

# Use a distinct target name so the control executable stays intact.
sed -e 's/^name = "hydrapool"$/name = "p1-malformed"/' \
    -e 's/^default-run = "hydrapool"$/autobins = false/' \
    -e '/^\[\[bin\]\]/,$d' app/Cargo.toml >app/Cargo.toml.new
mv app/Cargo.toml.new app/Cargo.toml
cat >>app/Cargo.toml <<'TOML'
[[bin]]
name = "p1-malformed"
path = "src/main.rs"

[patch."https://github.com/bright-builds-llc/p2poolv2"]
p2poolv2_lib = { path = "../engine/p2poolv2_lib" }
p2poolv2_api = { path = "../engine/p2poolv2_api" }
p2poolv2_cli = { path = "../engine/p2poolv2_cli" }
bitcoindrpc = { path = "../engine/bitcoindrpc" }
TOML
cd "$root"
target_dir=${CARGO_TARGET_DIR:-$root/target}
cargo build --offline --bin p1-malformed --manifest-path "$scratch/app/Cargo.toml" --target-dir "$target_dir"
HYDRAPOOL_BINARY="$target_dir/debug/p1-malformed" bash scripts/p1/regtest.sh malformed
