# Time to first dev start: scratchy vs torch-spyre/spyre-inference

How long does it take a developer to go from nothing to developing, in the
cluster? Measured on the `a1-vllm-spyre` OpenShift cluster's 96-core worker
nodes (2026-12-06). The metric is the full gamut: image pull (cold node and
warm node), dependency install (cargo crates / uv sync), and first launch.

## Results

| leg | scratchy (`rust:slim`, 314 MiB) | torch-spyre (`spyre:dev`, 6.07 GB) |
|---|---|---|
| image pull, cold node | **7.2 s** | **1 m 26 s** |
| image pull, warm node | ~0 (pod Running ~2 s) | ~0 (pod Running ~6 s) |
| source into pod (`oc rsync`) | 4 s (69 MB) | 4 s (76 MB) |
| dependency install | **30 s** — one `cargo build`, all crate downloads included (fresh `CARGO_HOME` on every pod, so this cost is the same warm and cold; CI's granite-3.1-8b scope, dev profile; 406 rlibs, 2.4 GB target) | **84 s** `uv sync` (vllm + torch-spyre compiled from git) **+ ~2–3 min RPM refresh** |
| first launch | the build *is* the launch — the workspace is compiled at that point | **3 m 46 s** — `vllm serve` cold boot to "Application startup complete" (tp/2 on cards, cold compile caches) |
| **TOTAL, cold node** | **~43 s** | **~8–9 min** |
| **TOTAL, warm node** | **~36 s** | **~7 min** |

The scratchy leg is the recipe from [the smallest scratchy dev image for spyre](The-smallest-scratchy-dev-image-for-spyre):
`oc run` a stock `rust:slim` pod, `oc rsync` the checkout (tar fallback),
`cargo build`. Nothing else.

## The warm dev loop: targeted touch → rebuild → restart

Cold/warm is not only about the image pull — the case that matters daily is
the returning developer: dependencies local, one targeted change, rebuild,
restart. Measured with everything cached in the same pod:

| action | scratchy | torch-spyre |
|---|---|---|
| dependency check, no change | **0.24 s** (`cargo build`, nothing dirty) | **3 ms** (`uv sync`, "Checked 157 packages") |
| touch one kernel → rebuild | **7 s** (`touch backends/spyre/kernels/page_attn_head_major_decode.py` + `cargo build` of the spyre models crate — the kernel text feeds the `#[forward]` expansion, so the model re-expands and recompiles; a mid-tree crate touch is 3 s) | **72 s** (touch `torch_spyre/csrc/spyre_stream.cpp` + `uv build --wheel`; the extension rebuild stays near its cold cost — most objects recompile and the .so relinks) |
| restart | the rebuild **is** the restart — everything is compile-time (`#[forward]` expansion, tapes); running a model needs the metal CLI (a Mac) or the card host | **1 m 39 s** — warm `vllm serve` boot to "Application startup complete" (compile caches on a volume; unchanged by the rebuild — the kernel cache keys on `components.txt`, not the extension's build) |
| **TOTAL (touch kernel → rebuilt and restarted)** | **~7 s** | **~2 m 51 s** (72 s rebuild + 1:39 restart) |

So a one-attention-kernel iteration is ~7 s on scratchy vs ~2 min 51 s on
torch-spyre (72 s rebuild + 1:39 restart). (The spyre workspace's own cold
build — the same crate from scratch, expansion included — is 54 s.)

## How each number was measured

- **Image pulls**: from the kubelet's own pull events on the pod
  (`Successfully pulled image ... in 1m26s`). Cold = a node that had never
  pulled the image; warm = a node with it cached. Both stacks were measured
  on the same nodes, back to back.
- **scratchy deps + build**: a fresh pod on a cold node, fresh `CARGO_HOME`,
  `scripts/ci-senlib-stub.sh`, then
  `cargo build --workspace --features scratchy-models/granite-3.1-8b-instruct`
  (metal crates excluded — they are Apple-only). 30 s wall clock, verified by
  the artifact: 406 rlibs, 2.4 GB `target/`.
- **torch-spyre deps**: `uv sync --frozen --no-default-groups
  --no-install-project` on a spyre-inference checkout (compiles vllm and
  torch-spyre from their pinned git sources). Timed inside a build because
  the RPM refresh that must precede it needs root, which plain pods do not
  have under the restricted SCC.
- **torch-spyre first launch**: the production-image measurement from
  [Building a production torch-spyre image](Building-a-production-torch-spyre-image):
  pod creation → "Application startup complete" with wiped compile caches.

## Findings a developer actually hits (each one cost a failed attempt)

1. **`spyre:dev` needs a pull secret on any uncached node.** A bare `oc run`
   of `icr.io/ibmaiu_internal/2.0/x86_64/spyre:dev` fails with
   `unauthorized` unless the pod carries `imagePullSecrets`. Of the
   namespace's candidate secrets, `wxpe-cicd-vllm-iccr-internal` is the one
   with rights to that repository. (There is nothing node-specific about
   this — a node that "could" pull was just a cache hit from an earlier pod
   that carried the secret.)
2. **The dev image's uv is stale.** It ships uv 0.11.21; spyre-inference's
   lock requires `>=0.13.7, <0.14` — the first `uv sync` refuses until you
   `pip install` the pinned uv.
3. **The dev image's senlib/flex RPMs are stale** for current
   spyre-inference: torch-spyre's compile dies with
   `'CompilerReserved' is not a member of 'flex::MemoryType'` until you
   install the locked RPM bundle from `spyre-rpms.lock` (el10 — needs the
   Alma 10 repos for its boost deps, `dnf --allowerasing` to replace the
   image's el9 stack, and root, so it happens in a build context, not a
   plain pod).
4. **The venv build needs explicit env exports** (`SPYRE_COMMS_INSTALL_DIR`
   and family); the image's own `/etc/profile.d/ibm-aiu-setup.sh` does not
   cover a venv build.

## Bottom line

Getting to developing scratchy is a ~40-second operation on a cold node:
pull a 314 MiB public image, rsync, `cargo build`. Getting to developing
torch-spyre is ~7 minutes on a warm node (~9 cold) with three environment
repairs along the way, a 19× larger image that uncached nodes refuse without
the right pull secret, and a first serve boot of nearly 4 more minutes after
that. Most of the spyre delta is not download size — it is the RPM refresh
and the source compiles that the dev image does not pre-contain, plus the
repairs.

## Artifacts (as of 2026-12-06)

- Timed RPM-refresh + `uv sync` build: BuildConfig `spyre-devsync`, image
  `image-registry.openshift-image-registry.svc:5000/a1-vllm-spyre/spyre-devsync`,
  log at `~/.claude/scrdev/devsync-build.log` (the timed steps print
  `RPM_STEP_DONE` / `UVSYNC_SECONDS=84`).
- scratchy leg: the recipe and caveats on
  [the smallest scratchy dev image for spyre](The-smallest-scratchy-dev-image-for-spyre) page.

## Repro scripts

- [`repro/dev-start-bench.sh`](repro/dev-start-bench.sh) — the torch-spyre
  leg: cold and warm `spyre:dev` pulls (with the working pull secret), and
  the RPM-refresh + timed `uv sync` build.
- [`repro/scratchy-dev.sh`](repro/scratchy-dev.sh) — the scratchy leg.
