#!/usr/bin/env bash
# Reproduces "time to first dev start" for the torch-spyre stack: measures
# the spyre:dev image pull (cold and warm node), the RPM refresh + uv sync
# (in a build, because the RPMs need root), and prints the numbers the wiki
# table carries. The scratchy leg is repro/scratchy-dev.sh.
#
# Usage:   ./dev-start-bench.sh <spyre-inference-checkout> <rpms-dir> \
#              [cold-node] [warm-node]
#   <rpms-dir>   the 11 locked RPMs of spyre-rpms.lock
#   nodes default to p1-worker-90 (cold) and p1-worker-81 (warm) — change
#   to whatever your cluster has; "cold" must NOT have the image cached.
#   The pull-secret name (wxpe-cicd-vllm-iccr-internal in a1-vllm-spyre) is
#   the one with rights to icr.io/ibmaiu_internal/2.0/x86_64/spyre.
set -euo pipefail

REPO=$(cd "$1" && pwd)
RPMS=$(cd "$2" && pwd)
COLD=${3:-p1-worker-90}
WARM=${4:-p1-worker-81}
NS=$(oc project -q)
SECRET=wxpe-cicd-vllm-iccr-internal
IMAGE=icr.io/ibmaiu_internal/2.0/x86_64/spyre:dev

pull_on() {  # $1 = node, $2 = pod name
  oc delete pod "$2" --wait=true >/dev/null 2>&1 || true
  t0=$(date +%s)
  oc run -n "$NS" "$2" --image="$IMAGE" \
    --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$1\"},\"imagePullSecrets\":[{\"name\":\"$SECRET\"}]}}" \
    --command -- sleep 300 >/dev/null
  until [ "$(oc get pod "$2" -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ]; do sleep 2; done
  echo "pod Running on $1 after $(( $(date +%s) - t0 ))s total; pull event:"
  oc get events --field-selector involvedObject.name="$2" -o custom-columns=MSG:.message 2>/dev/null | grep -i 'pulled image' | tail -1
}

echo "== cold-node pull ($COLD)"
pull_on "$COLD" spyre-bench-cold
echo "== warm-node pull ($WARM)"
pull_on "$WARM" spyre-bench-warm

# dependency leg: RPM refresh + timed uv sync, as a build (needs root).
CTX=$(mktemp -d)
mkdir -p "$CTX/rpms-all"
cp "$RPMS"/*.rpm "$CTX/rpms-all/"
rsync -a --exclude=.venv --exclude=__pycache__ "$REPO/" "$CTX/repo/"

cat > "$CTX/Dockerfile" <<EOF
FROM image-registry.openshift-image-registry.svc:5000/$NS/spyre-dev:dev
USER root
COPY rpms-all/ /tmp/rpms-all/
COPY repo/ /src/
RUN printf '[alma-baseos]\nname=Alma 10 BaseOS\nbaseurl=https://repo.almalinux.org/almalinux/10/BaseOS/x86_64/os/\ngpgcheck=0\n[alma-appstream]\nname=Alma 10 AppStream\nbaseurl=https://repo.almalinux.org/almalinux/10/AppStream/x86_64/os/\ngpgcheck=0\n' > /etc/yum.repos.d/alma.repo \
    && source /etc/profile.d/ibm-aiu-setup.sh \
    && dnf -y --allowerasing install /tmp/rpms-all/ibm-senlib-core-*.rpm /tmp/rpms-all/ibm-senlib-dd2-*.rpm /tmp/rpms-all/ibm-deeptools-2*.rpm \
         /tmp/rpms-all/ibm-flex-2*.rpm /tmp/rpms-all/ibm-libaiupti-*.rpm \
         /tmp/rpms-all/ibm-spyre-comms-2*.rpm /tmp/rpms-all/ibm-aiu-toolbox-e2e-*.rpm \
         /tmp/rpms-all/ibm-deeptools-devel-*.rpm /tmp/rpms-all/ibm-flex-devel-*.rpm \
         /tmp/rpms-all/ibm-senlib-headers-*.rpm /tmp/rpms-all/ibm-spyre-comms-devel-*.rpm \
    && dnf clean all && echo RPM_STEP_DONE
RUN source /etc/profile.d/ibm-aiu-setup.sh \
    && export SENTIENT_BASE_INSTALL_DIR=/opt/ibm/spyre RUNTIME_INSTALL_DIR=/opt/ibm/spyre/runtime \
           DEEPTOOLS_INSTALL_DIR=/opt/ibm/spyre/deeptools SENLIB_INSTALL_DIR=/opt/ibm/spyre/senlib \
           SPYRE_COMMS_INSTALL_DIR=/opt/ibm/spyre/spyre-comms \
           LD_LIBRARY_PATH=/opt/ibm/spyre/senlib/lib:/opt/ibm/spyre/deeptools/lib:/opt/ibm/spyre/runtime/lib:/opt/ibm/spyre/spyre-comms/lib \
    && pip install --quiet 'uv>=0.13.7,<0.14' \
    && t0=\$(date +%s) \
    && cd /src && UV_PROJECT_ENVIRONMENT=/opt/venv uv sync --frozen --no-default-groups --no-install-project \
    && echo UVSYNC_SECONDS=\$(( \$(date +%s) - t0 ))
EOF
cp "$CTX/Dockerfile" "$CTX/Containerfile"

oc new-build -n "$NS" --name spyre-devsync-repro --binary >/dev/null 2>&1 || true
# the builder needs an internal-registry pull secret for the FROM image
oc set build-secret -n "$NS" --pull spyre-devsync-repro builder-dockercfg >/dev/null 2>&1 || true
( cd "$CTX" && oc start-build -n "$NS" spyre-devsync-repro --from-dir=. -F ) \
  | grep -E 'RPM_STEP_DONE|UVSYNC_SECONDS'

echo "== first launch: serve from the production image per"
echo "   repro/prod-image.sh — pod creation to 'Application startup complete',"
echo "   compile caches wiped for the cold number."
