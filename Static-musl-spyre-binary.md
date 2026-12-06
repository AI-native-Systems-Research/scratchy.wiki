# Static musl cross-build of the card-scope spyre binary

From issue [#1573](https://github.com/AI-native-Systems-Research/scratchy/issues/1573).
Cross-compiled the full card-scope `spyre` binary from an Apple Silicon Mac to
`x86_64-unknown-linux-musl`, fully statically linked, and ran it on a spyre
dev pod — including the real card path.

Scope: `-Fspyre-hw,model/granite-3.1-8b-instruct,quant/fp8-dynamic-per-channel,snt1p0,tp/8`
with `--config patches/oco.toml` (red's export-controlled facts compiled in
from source — under the patch there is **no `libsenlib_oco` link edge at
all**, so nothing blocks static linking).

## Results

| question | answer |
|---|---|
| cross-compile from macOS? | yes — rustc's self-contained musl + `rust-lld` as target linker; the only C compilation in the graph is `zstd-sys` (card crate's zstd dep), served by Homebrew `musl-cross` |
| size (fat LTO, codegen-units=1, stripped) | **36 MB, static-pie, `NeededLibraries []`, 0 undefined symbols** |
| runs on the pods? | yes — kernel 5.14 el9; `spyre --version` and **`spyre card info`** both work, the latter enumerating all 8 real cards through flex-rs/senlib-host (sysfs walk, topology, health) |
| image story | `FROM scratch` + the binary = **~36 MB total image**; weights (~8–9 GB fp8) load at runtime from a path/layer as today |
| perf | **not yet measured** — needs a chat/serve A/B against the glibc twin of the same scope on a card |

An earlier no-card build (`model/granite-3.1-2b-instruct,snt1p0`, no
`spyre-hw`, stub-linked) came out at **7.4 MB** static.

## Build recipe

From `backends/spyre-hw`, everything via env (no manifest edits):

```bash
rustup target add x86_64-unknown-linux-musl
brew install filosottile/musl-cross/musl-cross

CARGO_TARGET_DIR=<out-of-tree> \
SENLIB_RS_VFIO_HEADER=<copy of a pod's /usr/include/linux/vfio.h> \
CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=<toolchain>/lib/rustlib/<host>/bin/rust-lld \
CC_x86_64_unknown_linux_musl=x86_64-linux-musl-gcc AR_x86_64_unknown_linux_musl=x86_64-linux-musl-ar \
RUSTFLAGS="-C target-feature=+crt-static" \
CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_STRIP=symbols \
cargo --config patches/oco.toml build --release --target x86_64-unknown-linux-musl \
  -p scratchy-target-spyre-cli \
  -Fspyre-hw,model/granite-3.1-8b-instruct,quant/fp8-dynamic-per-channel,snt1p0,tp/8
```

`SENLIB_RS_VFIO_HEADER` matters: senlib-host's build.rs derives VFIO ioctl
numbers from the target node's own header (forked UAPI), which a Mac doesn't
have — fetch it from a pod once.

## What it took: three musl-portability fixes in senlib-rs (uncommitted, no-ops on glibc)

All in `~/git/senlib-rs/crates/host/src`:

- `sysfs.rs` — `libc::environ` → direct `unsafe extern "C" { static environ }`
  declaration (the `libc` crate's musl module doesn't re-export it; both
  glibc and musl define the POSIX `environ` global)
- `vfio.rs` — one `IoctlReq` type alias (`c_int` on musl, `c_ulong` on
  glibc), consumed by the ioctl call sites
- `iommu.rs` — the two DMA-map sites consume the same alias

Plus one finding: `spyre-emu` pulls openblas (ktir-emulator's reference
BLAS) — the card binary itself links no BLAS.

## What this buys

- **Deployment shape**: `FROM scratch`, no loader/glibc/libgcc_s/libstdc++/zstd,
  no glibc-version coupling between build host and pod, no `LD_LIBRARY_PATH`,
  one md5-able artifact, nothing to patch but the binary
- The glibc-arena/idle-RSS motivation is already banked (#1549 mappings,
  #1560 baked card bytes) — this is **not** needed for memory; it's the
  deployment/provenance story

## Open questions

1. **Perf on the serving path** — musl malloc vs glibc arenas under
   multi-threaded pipelined prefill + decode. Needs a card A/B (glibc twin
   built natively on a card host, same scope, matched sampling). Until run,
   this is a deployment-shape result, not a switch to make.
2. Whether the three senlib-rs fixes should land upstream in senlib-rs (they
   are prerequisites for any musl build).
3. LTO delta unquantified — a `lto=off, codegen-units=16` control build
   would show what fat LTO buys; expectation is single-digit percent since
   the 36 MB is dominated by baked bytes (data, not code).

## Correction — musl on s390x/z/Linux

The x86_64 recipe above does not carry to z/Linux, but not for the reason
one might assume — musl **does** have an s390x port (upstream since musl
1.2.5), and Rust carries `s390x-unknown-linux-musl` as a **tier 3** target
(std in-tree, maintained by @uweigand/@Gelbpunkt, z10 baseline, kernel 3.2+).

Tier 3 is what makes it impractical, because the two easy parts of the
x86_64 recipe don't exist there:

- **no `rustup target add`** — no prebuilt std, so building for it means
  building rustc/std yourself with the target in `bootstrap.toml`;
- **no self-contained musl in rustc** — the `rust-lld`-with-zero-C-toolchain
  trick only exists for the tier 2 musl targets; this one needs a real
  `s390x-linux-musl-gcc` cross toolchain (prebuilts are scarce — bootlin's
  musl set doesn't cover s390x — so likely building musl+gcc from source),
  which zstd's C would also need;
- untested by Rust CI entirely.

If a z/Linux leg ever materialized, static glibc on tier-2
`s390x-unknown-linux-gnu` (`+crt-static`) is the path of least resistance,
with the usual static-glibc caveats (NSS/`getaddrinfo`). Moot for the AIU
card hosts (x86_64, confirmed on the pods).
