# Production image for the torch-spyre stack (x86_64)

How to build — and how to size — a production serving image for the
torch-spyre / spyre-inference stack, built properly from `spyre-inference`'s
own lockfiles rather than by staging a dev pod's venv. Measured on the
`a1-vllm-spyre` OpenShift cluster (2026-12-06).

## Results

| | |
|---|---|
| Image size (compressed, registry) | **1.09 GB** |
| First boot, cold compile caches | **3 min 46 s** (pod creation → "Application startup complete") |
| Second boot, warm compile caches | **1 min 39 s** (fresh pod, caches on a volume) |

For comparison:

- `icr.io/ibmaiu_internal/2.0/x86_64/spyre:dev` (the dev image the pods run):
  **6.07 GB** — source trees, uv caches, devel/test RPMs, multi-chip senlib
  variants, nested podman machinery.
- `vllm/vllm` on GPU (docker hub): **~10.5 GB** — the delta vs ours is almost
  entirely the NVIDIA stack (CUDA base image, CUDA-bundled torch wheel, GPU
  kernel compilation incl. flashinfer/xformers, nvcc kept for runtime
  compilation). The Spyre image has none of that: torch is the `+cpu` wheel,
  vLLM is built with `VLLM_TARGET_DEVICE=empty`, and the device stack is the
  ~490 MB of Spyre RPMs.

Verified by serving `ibm-granite/granite-3.1-2b-instruct` at tp/2 on two Spyre
chips and getting coherent chat completions from `/v1/chat/completions` on
both boots.

## What the image is

`FROM registry.access.redhat.com/ubi10/ubi-minimal`, then:

1. **The exact locked Spyre RPM bundle** — the 11 packages `spyre-rpms.lock`
   pins for the bundle the venv's torch-spyre was built against, resolved from
   Artifactory with the repo's own `resolve_rpms.py` and the namespace's
   `artifactory-creds` secret. Do **not** hand-pick RPMs off a dev pod: a
   torch-spyre rev expects a matching flex/senlib API, and an older bundle
   fails to compile (`'CompilerReserved' is not a member of
   'flex::MemoryType'`).
2. **A C/C++ toolchain + `python3.12-devel` + `openssl`**, kept in the image:
   Inductor compiles CPU-side kernels/wrappers at warmup, any unseen shape
   recompiles, and its precompiled-header step shells out to `openssl`. UBI
   minimal ships none of these.
3. **The serving venv built from the lock**: `uv sync --frozen
   --no-default-groups --no-install-project` with `UV_PROJECT_ENVIRONMENT`
   pointing at `/opt/spyre-stack`, then the project's own wheel via
   `uv build --wheel` installed non-editable. vLLM and torch-spyre compile
   from their pinned public git sources (`VLLM_TARGET_DEVICE=empty` comes from
   the pyproject itself).
4. **Runtime env baked in**: `LD_LIBRARY_PATH` over the RPM lib dirs,
   `LIB_VERSION_FILE=/opt/ibm/spyre/components.txt` (written by CI's
   `write_components_file.py` from the installed RPM filenames — torch-spyre
   keys its kernel cache on it), `VLLM_PLUGINS=spyre_inference`, and
   `PATH` including `/opt/ibm/spyre/deeptools/bin` so Inductor's bundle path
   can find **dbo-opt**, plus `DEEPTOOLS_PATH=/opt/ibm/spyre/deeptools/share`
   for its DDL lookup.

Build-only pieces that must not survive into the shipped layers:

- The four devel/header RPMs (`ibm-deeptools-devel`, `ibm-flex-devel`,
  `ibm-senlib-headers`, `ibm-spyre-comms-devel`) — needed to compile
  torch-spyre; installed and removed again **in the same layer** via
  `dnf history undo last`, so the layer diff carries only the runtime RPMs.
- The build context itself (repo, git metadata, uv caches, `/tmp/rpms-all`)
  — deleted in the same RUN that builds the venv. (One wart: the `COPY
  git-meta/` layer is ~33 MB of dead weight on pull; merging the copies into
  the build layer would shave it.)

## The Containerfile

Everything below is the exact file that produced the measured image.

```dockerfile
# Production image for the torch-spyre stack (x86_64), built properly:
#   - Spyre RPMs are exactly spyre-inference's spyre-rpms.lock bundle
#     (main_snap_2026_12_03_01), resolved from Artifactory — the same set the
#     repo's CI builds against. dbo-opt ships in ibm-deeptools and is on PATH:
#     Inductor's bundle compile shells out to it at warmup.
#   - the serving venv is created by `uv sync --frozen` from spyre-inference's
#     own uv.lock — vllm and torch-spyre compiled from their pinned git sources
#   - components.txt is written from the installed RPM filenames (CI's
#     write_components_file.py), so torch-spyre's kernel cache keys on the
#     libraries actually in the image
FROM registry.access.redhat.com/ubi10/ubi-minimal:latest

COPY rpms-all/ /tmp/rpms-all/
# microdnf (dnf5) cannot install local rpm files; dnf can. Runtime deps of the
# Spyre RPMs (boost 1.83 etc.) come from the el10-compatible AlmaLinux mirror,
# the same bits the entitled RHEL repos provide on the dev pods.
# The toolchain (gcc/g++/make/cmake, python3.12-devel, openssl for inductor's
# precompiled-header hashing) stays in the image: Inductor compiles CPU-side
# kernels at warmup and any unseen shape recompiles.
RUN printf '[alma-baseos]\nname=Alma 10 BaseOS\nbaseurl=https://repo.almalinux.org/almalinux/10/BaseOS/x86_64/os/\ngpgcheck=0\n[alma-appstream]\nname=Alma 10 AppStream\nbaseurl=https://repo.almalinux.org/almalinux/10/AppStream/x86_64/os/\ngpgcheck=0\n' > /etc/yum.repos.d/alma.repo \
    && microdnf -y install python3.12 python3.12-pip shadow-utils gcc gcc-c++ make cmake git openssl python3.12-devel dnf \
    && dnf -y install /tmp/rpms-all/ibm-senlib-core-*.rpm /tmp/rpms-all/ibm-senlib-dd2-*.rpm /tmp/rpms-all/ibm-deeptools-2*.rpm \
         /tmp/rpms-all/ibm-flex-2*.rpm /tmp/rpms-all/ibm-libaiupti-*.rpm \
         /tmp/rpms-all/ibm-spyre-comms-2*.rpm /tmp/rpms-all/ibm-aiu-toolbox-e2e-*.rpm \
    && dnf clean all \
    && rm -rf /var/cache/dnf /var/cache/libdnf5

RUN useradd -u 1234 -g 0 -m -d /home/senuser senuser

COPY repo/ /src/
# oc's binary-build upload strips .git from the context, but the wheel needs
# it: setuptools_scm's file-finder is what ships the git-tracked package data
# (model_configs.yaml) — an editable install never notices, a wheel does.
# git-meta/ is the repo's .git, restored to its name before uv build.
COPY git-meta/ /tmp/git-meta/
# Build the venv from the lock. The devel/header RPMs exist only for this
# layer: torch-spyre's extension compiles against the senlib headers. The
# dnf history undo removes them (and their pulled-in -devel deps) again, so
# nothing build-only survives into the layer diff.
RUN dnf -y install /tmp/rpms-all/ibm-deeptools-devel-*.rpm /tmp/rpms-all/ibm-flex-devel-*.rpm \
         /tmp/rpms-all/ibm-senlib-headers-*.rpm /tmp/rpms-all/ibm-spyre-comms-devel-*.rpm \
    && python3.12 -m pip install --no-cache-dir 'uv>=0.13.7,<0.14' \
    && python3 /src/.github/scripts/write_components_file.py \
         --lock /src/spyre-rpms.lock --rpm-dir /tmp/rpms-all --arch x86_64 \
         --output /opt/ibm/spyre/components.txt \
    && mv /tmp/git-meta /src/.git \
    && cd /src \
    && export SENTIENT_BASE_INSTALL_DIR=/opt/ibm/spyre \
           RUNTIME_INSTALL_DIR=/opt/ibm/spyre/runtime \
           DEEPTOOLS_INSTALL_DIR=/opt/ibm/spyre/deeptools \
           SENLIB_INSTALL_DIR=/opt/ibm/spyre/senlib \
           SPYRE_COMMS_INSTALL_DIR=/opt/ibm/spyre/spyre-comms \
           LD_LIBRARY_PATH=/opt/ibm/spyre/senlib/lib:/opt/ibm/spyre/deeptools/lib:/opt/ibm/spyre/runtime/lib:/opt/ibm/spyre/spyre-comms/lib \
    && UV_PROJECT_ENVIRONMENT=/opt/spyre-stack uv sync --frozen --no-default-groups --no-install-project \
    && uv build --wheel --out-dir /tmp/wheel \
    && uv pip install --python /opt/spyre-stack/bin/python --no-deps /tmp/wheel/spyre_inference-*.whl \
    && dnf -y history undo last \
    && dnf clean all \
    && cd / \
    && rm -rf /tmp/rpms-all /tmp/wheel /src /root/.cache/uv /root/.cache/pip \
    && python3.12 -m pip uninstall -y uv

# OpenShift's restricted SCC runs the container as a randomized uid with gid 0,
# not the USER above: HOME must be writable by that uid or vLLM's engine-core
# spawn (os.chdir to cwd) and every cache mkdir under $HOME die at boot.
RUN chmod 775 /home/senuser

ENV SENTIENT_BASE_INSTALL_DIR=/opt/ibm/spyre \
    PYTHONPATH=/opt/ibm/spyre/runtime/lib \
    LD_LIBRARY_PATH=/opt/ibm/spyre/runtime/lib:/opt/ibm/spyre/deeptools/lib:/opt/ibm/spyre/senlib/lib:/opt/ibm/spyre/spyre-comms/lib \
    LIB_VERSION_FILE=/opt/ibm/spyre/components.txt \
    DEEPTOOLS_PATH=/opt/ibm/spyre/deeptools/share \
    FLEX_COMPUTE=SENTIENT \
    FLEX_DEVICE=PF \
    VLLM_PLUGINS=spyre_inference \
    VLLM_USE_V1=1 \
    TOKENIZERS_PARALLELISM=false \
    TORCH_SENDNN_LOG=CRITICAL \
    HOME=/home/senuser \
    PATH=/opt/spyre-stack/bin:/opt/ibm/spyre/deeptools/bin:/opt/ibm/spyre/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

USER 1234:0
WORKDIR /home/senuser
CMD ["python3.12", "-c", "import torch, vllm, spyre_inference, torch_spyre; print('spyre production stack ok')"]
```

## Assembling the build context

```bash
CTX=~/spyre-prod-context && mkdir -p $CTX
cp Containerfile $CTX/Dockerfile        # the binary build's docker strategy wants this name

# the 11 RPMs the lock pins, resolved from Artifactory (creds: the namespace's
# `artifactory-creds` secret — ARTIFACTORY_URL / ARTIFACTORY_RPM_REPO / ARTIFACTORY_TOKEN)
cd <spyre-inference checkout>
python3 .github/scripts/resolve_rpms.py resolve --arch x86_64 > rpm-relpaths.txt
BASE="$ARTIFACTORY_URL/artifactory/$ARTIFACTORY_RPM_REPO"
while read -r rel; do curl -fsSL -H "Authorization: Bearer $ARTIFACTORY_TOKEN"     -o "$CTX/rpms-all/$(basename $rel)" "$BASE/$rel"; done < rpm-relpaths.txt
cp spyre-rpms.lock $CTX/

# the repo snapshot, and its .git under a name oc's uploader will not strip
rsync -a --exclude 'spyre-tp/' --exclude '.bob/' <spyre-inference checkout>/ $CTX/repo/
rsync -a <spyre-inference checkout>/.git/ $CTX/git-meta/
```

## Building and serving

```bash
# OpenShift binary build (needs schedulerName-aware cluster; card pods also
# require `schedulerName: spyre-scheduler`, node pinning only via nodeSelector)
oc new-build --binary --name spyre-prod -D $'FROM registry.access.redhat.com/ubi10/ubi-minimal'
oc patch buildconfig spyre-prod -p '{"spec":{"completionDeadlineSeconds":14400}}'
oc start-build spyre-prod --from-dir=$CTX -F          # ~12 min: vllm compiles from source
```

Serve pod manifest (the one the timings came from):

```yaml
apiVersion: v1
kind: Pod
metadata:
  name: spyre-prod-serve
spec:
  schedulerName: spyre-scheduler
  nodeSelector: {spyre.node-classification: all}
  securityContext: {fsGroup: 1000840000}
  containers:
  - name: serve
    image: image-registry.openshift-image-registry.svc:5000/a1-vllm-spyre/spyre-prod@sha256:758b1e4e...
    command: ["vllm","serve","ibm-granite/granite-3.1-2b-instruct",
              "--tensor-parallel-size","2","--max-model-len","4096"]
    env:
    - {name: HF_HOME, value: /cache/hf-home}
    - {name: HF_HUB_OFFLINE, value: "1"}
    - {name: TORCHINDUCTOR_CACHE_DIR, value: /cache/inductor}
    - {name: SPYRE_KERNEL_CACHE, value: "1"}
    resources:
      requests: {cpu: "16", memory: 64Gi, ibm.com/spyre_pf: "2"}
      limits:   {cpu: "16", memory: 64Gi, ibm.com/spyre_pf: "2"}
    volumeMounts:
    - {name: cache, mountPath: /cache}
    - {name: dshm, mountPath: /dev/shm}
  volumes:
  - name: cache
    persistentVolumeClaim: {claimName: spyre-prod-cache}
  - name: dshm
    emptyDir: {medium: Memory, sizeLimit: 8Gi}
```

## Pitfalls found by actually booting it (each one cost a build)

Ordered by how far the boot got before dying:

1. **`oc start-build --from-dir` strips `.git`** from the uploaded context —
   and the spyre-inference wheel needs it: setuptools_scm's file finder is
   what ships the git-tracked package data (`spyre_inference/config/
   model_configs.yaml`). An editable install never notices; a wheel does.
   Fix: ship the repo's `.git` under a different name (`git-meta/`) and
   `mv` it back to `/src/.git` before `uv build`.
2. **OpenShift's restricted SCC runs the container as a randomized uid with
   gid 0**, not the image's `USER`. A mode-700 `/home/senuser` kills vLLM's
   engine-core spawn (`os.chdir` → `PermissionError`) and every cache mkdir
   under `$HOME`. Fix: `chmod 775 /home/senuser` (group 0 is what the SCC
   always runs as).
3. **`openssl` must be in the image** — Inductor's precompiled-header hashing
   shells out to the binary; UBI-minimal doesn't ship it.
4. **`dbo-opt` must be on `PATH`** — the runtime compiles bundles by
   subprocess to `/opt/ibm/spyre/deeptools/bin/dbo-opt`; it ships in the
   `ibm-deeptools` RPM but nothing puts it on PATH for you
   (`ibm-aiu-setup.sh` does this on dev pods; that script is image-baked,
   not RPM-shipped).
5. **`DEEPTOOLS_PATH=/opt/ibm/spyre/deeptools/share`** — dbo-opt's DDL
   conversion fails without it (`sbf-ddc: DtException: Please specify
   DEEPTOOLS_PATH`).
6. Binary builds want a `Dockerfile`, not a `Containerfile`; the docker
   strategy also has no cross-build layer cache (the context tar differs each
   upload), so every build recompiles the venv (~10 min).

Cluster-side notes:

- Card pods need `schedulerName: spyre-scheduler` (an admission webhook
  enforces it) and must not set `.spec.nodeName` — pin nodes via
  `nodeSelector: {kubernetes.io/hostname: ...}`.
- **p1-worker-79's cards were wedged** (VFIO regions not mmap-able; no other
  pod would schedule there). Not touched; reported.
- The shared `/models` HF cache had a stub snapshot for
  `granite-3.1-2b-instruct` (only `config.json`) — check a snapshot has its
  safetensors before blaming the image for tokenizer failures.

## Boot-time measurement method

- Caches on a PVC (`TORCHINDUCTOR_CACHE_DIR=/cache/inductor` — the dbo-opt
  bundle cache lives under `inductor-spyre-cache` inside it — and
  `SPYRE_KERNEL_CACHE=1`; note the spyre-inference default is **off**).
- Boot 1: PVC's compile caches wiped, fresh pod, time from
  `metadata.creationTimestamp` to the "Application startup complete" log line.
- Boot 2: pod deleted and recreated against the same PVC.
- The ~2 minutes saved on boot 2 is exactly the Inductor + dbo-opt
  compilation; the 1:39 floor is image pull + model load + graph setup.
  Pre-warming the cache volume per model config (or baking it into a derived
  image) is the lever if that floor matters.

## Artifacts (as of 2026-12-06)

- Image: `image-registry.openshift-image-registry.svc:5000/a1-vllm-spyre/spyre-prod@sha256:758b1e4e7f90aad2d2d1b55798c7292a72a8db4ff21cf470cc6bed748758c44c`
- BuildConfig `spyre-prod` + build context (Containerfile, locked RPMs,
  repo snapshot) in `~/.claude/prodimg-proper/`
- Cache PVC `spyre-prod-cache` (HF model + compile caches)
- Serve pod manifest with all runtime env: `~/.claude/prodimg-proper/serve.yaml`

## Repro script

[`repro/prod-image.sh`](repro/prod-image.sh) — assembles the build context
(RPMs, repo snapshot, `.git` under a survivable name), builds the image in
OpenShift, and prints the serve command and the caveats (card scheduling,
cache PVC).
