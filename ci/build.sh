#!/usr/bin/env bash
set -euo pipefail
mkdir -p output
status=0
docker run --rm --platform "linux/$ARCH" -e DEBIAN_FRONTEND=noninteractive \
  -e VERSION -e DIGEST -e KERNEL -e DEB_TARGET_ARCH="$ARCH" -e ARTIFACT \
  -v "$GITHUB_WORKSPACE:/workspace" -w /workspace "$IMAGE" bash ci/build-openzfs.sh || status=$?
cd output
read -ra kernels <<< "$KERNEL"
for kernel in "${kernels[@]}"; do
  file="openzfs-$VERSION-${IMAGE/:/-}-$ARCH-$kernel.tar.gz"
  if [[ -s $file ]] && tar -tzf "$file" >/dev/null; then
    sha256sum "$file" > "$file.sha256"
    echo "- OK $ARCH/$kernel" >> "$GITHUB_STEP_SUMMARY"
  else
    reason=$(cat "$kernel.failed" 2>/dev/null || echo incomplete)
    echo "::error::$ARCH/$kernel $reason"
    echo "- FAILED $ARCH/$kernel $reason" >> "$GITHUB_STEP_SUMMARY"
    status=1
  fi
done
exit "$status"
