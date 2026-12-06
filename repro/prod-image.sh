#!/usr/bin/env bash
# Reproduces "building a production torch-spyre image": assembles the binary
# build context, builds the image in OpenShift, and serves a model from it.
#
# Usage:   ./prod-image.sh <spyre-inference-checkout> <rpms-dir> [model]
#   <spyre-inference-checkout>  a git checkout of spyre-inference (its .git
#                               is needed by the wheel build: setuptools_scm
#                               ships the git-tracked package data)
#   <rpms-dir>                  the 11 locked RPMs of spyre-rpms.lock, e.g.
#                               resolved from Artifactory with the repo's own
#                               .github/scripts/resolve_rpms.py + the
#                               artifactory-creds namespace secret
#   [model]                     model id to serve (default
#                               ibm-granite/granite-3.1-2b-instruct)
#
# The Containerfile below is the one from the wiki page, verbatim.
set -euo pipefail

REPO=$(cd "$1" && pwd)
RPMS=$(cd "$2" && pwd)
MODEL=${3:-ibm-granite/granite-3.1-2b-instruct}
NS=$(oc project -q)
CTX=$(mktemp -d)

mkdir -p "$CTX/rpms-all" "$CTX/repo" "$CTX/git-meta"
cp "$RPMS"/*.rpm "$CTX/rpms-all/"
rsync -a --exclude=.venv --exclude=__pycache__ "$REPO/" "$CTX/repo/"
# oc start-build --from-dir strips .git from the uploaded context; ship it
# under a survivable name and restore it inside the build.
cp -R "$REPO/.git" "$CTX/git-meta/"

cat > "$CTX/Dockerfile" <<'EOF'
FROM registry.access.redhat.com/ubi10/ubi-minimal:latest

COPY rpms-all/ /tmp/rpms-all/
RUN printf '[alma-baseos]\nname=Alma 10 BaseOS\nbaseurl=https://repo.almalinux.org/almalinux/10/BaseOS/x86_64/os/\ngpgcheck=0\n[alma-appstream]\nname=Alma 10 AppStream\nbaseurl=https://repo.almalinux.org/almalinux/10/AppStream/x86_64/os/\ngpgcheck=0\n' > /etc/yum.repos.d/alma.repo \
    && microdnf -y install python3.12 python3.12-pip shadow-utils gcc gcc-c++ make cmake git openssl python3.12-devel dnf \
    && dnf -y install /tmp/rpms-all/ibm-senlib-core-*.rpm /tmp/rpms-all/ibm-senlib-dd2-*.rpm /tmp/rpms-all/ibm-deeptools-2*.rpm \
         /tmp/rpms-all/ibm-flex-2*.rpm /tmp/rpms-all/ibm-libaiupti-*.rpm \
         /tmp/rpms-all/ibm-spyre-comms-2*.rpm /tmp/rpms-all/ibm-aiu-toolbox-e2e-*.rpm \
    && dnf clean all \
    && rm -rf /var/cache/dnf /var/cache/libdnf5

RUN useradd -u 1234 -g 0 -m -d /home/senuser senuser

COPY repo/ /src/
COPY git-meta/ /tmp/git-meta/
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
EOF
cp "$CTX/Dockerfile" "$CTX/Containerfile"   # binary builds want "Dockerfile"

oc new-build -n "$NS" --name spyre-prod-repro --binary >/dev/null 2>&1 || true
( cd "$CTX" && oc start-build -n "$NS" spyre-prod-repro --from-dir=. -F ) | tail -5

echo "== image:  image-registry.openshift-image-registry.svc:5000/$NS/spyre-prod-repro:latest"
echo "== serve it with the manifest from the wiki page, command:"
echo "   vllm serve $MODEL --tensor-parallel-size 2 --max-model-len 4096"
echo "   (card pods need schedulerName: spyre-scheduler, nodeSelector pinning,"
echo "    and the cache PVC for TORCHINDUCTOR_CACHE_DIR — see the page)"
