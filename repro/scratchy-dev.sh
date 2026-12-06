#!/usr/bin/env bash
# Reproduces "the smallest scratchy dev image" and the scratchy leg of
# "time to first dev start": a stock rust:slim pod on the cluster, the
# checkout synced in, and CI's own linux-workspace gate passing inside it.
#
# Usage:   ./scratchy-dev.sh <scratchy-checkout> [node]
# Needs:   oc logged in to the cluster, a writable OpenShift project.
#          The checkout is rsynced EXCLUDING target/, .git/, docs/, site/,
#          bench_results/, vendored trees — source only.
set -euo pipefail

CHECKOUT=$(cd "$1" && pwd)
NODE=${2:-}
NS=$(oc project -q)
POD=scratchy-dev-repro

oc delete pod "$POD" --wait=true >/dev/null 2>&1 || true

# -- nodeSelector pin (optional) so cold vs warm pull is controlled
OVR=''
if [ -n "$NODE" ]; then
  OVR="--overrides={\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$NODE\"}}}"
fi

t0=$(date +%s)
# shellcheck disable=SC2086
oc run -n "$NS" "$POD" --image=docker.io/library/rust:slim $OVR --command -- sleep infinity >/dev/null
until [ "$(oc get pod "$POD" -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ]; do sleep 2; done
echo "pod Running: $(( $(date +%s) - t0 ))s (image pull is in the pod events below)"
oc get events --field-selector involvedObject.name="$POD" -o custom-columns=MSG:.message 2>/dev/null | grep -i pull

# rust:slim has no rsync, but oc rsync falls back to its tar — the target
# directory must exist first (the fallback does not create it).
oc exec "$POD" -- mkdir -p /tmp/work

# stage the minimal build set (path deps live under crates/ and backends/)
STAGE=$(mktemp -d)
for p in crates scripts backends/spyre backends/spyre-hw backends/cuda; do
  rsync -a --exclude=target "$CHECKOUT/$p/" "$STAGE/$p/"
done
s=$(date +%s)
oc rsync "$STAGE/" "$POD":/tmp/work >/dev/null
oc exec -i "$POD" -- bash -c 'cat > /tmp/work/Cargo.toml' < "$CHECKOUT/Cargo.toml"
oc exec -i "$POD" -- bash -c 'cat > /tmp/work/Cargo.lock' < "$CHECKOUT/Cargo.lock"
echo "source sync: $(( $(date +%s) - s ))s"
rm -rf "$STAGE"

# clippy is not in rust:slim and the image toolchain dir is root-owned
# under the restricted SCC — install a pod-local copy (skip for cargo build
# only; needed for the clippy gate).
oc exec "$POD" -- bash -c '
  export RUSTUP_HOME=/tmp/rustup CARGO_HOME=/tmp/cargo HOME=/tmp
  rustup toolchain install 1.100.1 --profile minimal --component clippy' >/dev/null

# the gate: CI's exact linux-workspace clippy command, plus the same command
# as a cargo build for the "first launch" timing.
oc exec "$POD" -- bash -c '
  cd /tmp/work && scripts/ci-senlib-stub.sh >/dev/null
  export RUSTUP_HOME=/tmp/rustup CARGO_HOME=/tmp/cargo HOME=/tmp \
         PATH=/tmp/cargo/bin:$PATH SCRATCHY_SKIP_SENDNN_CXX=1
  t0=$(date +%s)
  cargo build --workspace --features scratchy-models/granite-3.1-8b-instruct \
    --exclude scratchy-target-metal --exclude scratchy-target-metal-cli \
    --exclude scratchy-target-metal-compiler \
    --exclude scratchy-target-metal-models \
    --exclude scratchy-target-metal-worker
  echo "CARGO_BUILD_SECONDS=$(( $(date +%s) - t0 ))"
  cargo clippy --workspace --features scratchy-models/granite-3.1-8b-instruct \
    --exclude scratchy-target-metal --exclude scratchy-target-metal-cli \
    --exclude scratchy-target-metal-compiler \
    --exclude scratchy-target-metal-models \
    --exclude scratchy-target-metal-worker -- -D warnings'
