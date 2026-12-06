# The smallest scratchy dev image for spyre

What is the smallest base image you can develop scratchy in? Measured on the
`a1-vllm-spyre` OpenShift cluster (2026-12-06), by running CI's own
linux-workspace clippy gate inside it.

## Verdict

**`docker.io/library/rust:slim`, unmodified — 314 MiB compressed** (2 layers).
Nothing needs to be added, installed, or built on top of it.

| candidate | compressed size |
|---|---|
| `rust:1-slim-bookworm` | 308 MiB |
| `rust:slim` (trixie-based) | **314 MiB** |
| `rust:alpine` | 338 MiB — the musl toolchain outweighs Alpine's smallness |

Why that is the floor:

- The repo pins no toolchain — no `rust-toolchain.toml`, no `rust-version`
  floor — and the image's rustc/cargo 1.100.1 is current stable.
- The Linux dev surface has **no native build deps**: no cmake, pkg-config,
  openssl-sys or C helpers in the root or spyre workspace manifests, and no
  git dependencies. The senlib-rs seam (which only `spyre-hw` card builds
  need) is covered for CI purposes by `scripts/ci-senlib-stub.sh`, which
  synthesizes a manifest-only stub beside the tree.
- Everything else the image carries — cards, senlib-rs checkouts, RPMs — is
  card-host material, not dev-surface material.

## Proof

A pod from stock `rust:slim` (no cards, no special resources), the source tree
synced in with `oc rsync`, then CI's exact linux-workspace gate:

```bash
oc run scratchy-dev --image=docker.io/library/rust:slim --command -- sleep infinity
oc exec scratchy-dev -- mkdir -p /tmp/work
# sync the checkout (source only; exclude target/, .git/, docs/, site/,
# bench_results/, vendored/worktree dirs)
oc rsync <scratchy-checkout>/ scratchy-dev:/tmp/work

oc exec scratchy-dev -- bash -c '
  cd /tmp/work &&
  scripts/ci-senlib-stub.sh &&
  SCRATCHY_SKIP_SENDNN_CXX=1 cargo clippy --workspace \
    --features scratchy-models/granite-3.1-8b-instruct \
    --exclude scratchy-target-metal --exclude scratchy-target-metal-cli \
    --exclude scratchy-target-metal-compiler \
    --exclude scratchy-target-metal-models \
    --exclude scratchy-target-metal-worker -- -D warnings'
```

Result: **exit 0, clean under `-D warnings`** — 293 build scripts, 422 crates
checked, ~800 MB of `#[forward]`-expansion output under `target/debug/build`.

## The two caveats (both solved in-pod, without touching the image)

1. **`oc rsync` works without rsync.** `rust:slim` has no rsync but does have
   GNU tar, and `oc rsync` falls back to it (`WARNING: cannot use rsync:
   rsync not available in container`). You must `mkdir` the destination
   directory yourself first — the tar fallback does not create it, and the
   failure mode is a confusing `cannot open: No such file or directory`.
2. **clippy is not in slim.** The slim images carry rustc/cargo only. Under
   OpenShift's restricted SCC the container runs as a randomized uid, so
   `rustup component add clippy` cannot write the image's toolchain dir
   (`/usr/local/rustup`). Install a pod-local copy instead:

   ```bash
   oc exec scratchy-dev -- bash -c '
     export RUSTUP_HOME=/tmp/rustup CARGO_HOME=/tmp/cargo HOME=/tmp
     rustup toolchain install 1.100.1 --profile minimal --component clippy'
   # then run the gate with PATH=/tmp/cargo/bin:$PATH
   ```

   (~1 minute, once per pod.)

## Convenience image (optional)

If you want rsync's fast path and git in-pod without the per-pod steps, the
namespace carries `scratchy-dev` — `rust:slim` + rsync + git, one 7 MiB layer
(BuildConfig `scratchy-dev` in `a1-vllm-spyre`). A truly complete one-command
dev image would also bake clippy in at build time (`rustup component add
clippy`, which the build container may do as root):

```dockerfile
FROM docker.io/library/rust:slim
RUN apt-get update && apt-get install -y --no-install-recommends rsync git \
    && rustup component add clippy \
    && rm -rf /var/lib/apt/lists/*
```

But for the question asked — the smallest base you can develop scratchy on —
the answer is stock `rust:slim`.

## Repro script

[`repro/scratchy-dev.sh`](repro/scratchy-dev.sh) — runs the whole flow:
pod (optionally node-pinned for cold/warm pull measurement), tar-fallback
rsync, pod-local clippy install, and the timed `cargo build` + clippy gate.
