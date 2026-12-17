#!/usr/bin/env bash
set -euo pipefail
mkdir -p output
if [[ -n $VERSION ]]; then
  cmd=(bash ci/build-openzfs.sh)
else
  cmd=(bash zfs-builder.sh --ci --kernel "$KERNEL")
fi
docker run --rm --platform "linux/$ARCH" -e DEBIAN_FRONTEND=noninteractive \
  -e VERSION -e DIGEST -e KERNEL -e DEB_TARGET_ARCH="$ARCH" -e ARTIFACT \
  -v "$GITHUB_WORKSPACE:/workspace" -w /workspace "$IMAGE" "${cmd[@]}"
cd output
read -ra kernels <<< "$KERNEL"
for kernel in "${kernels[@]}"; do
  if [[ -n $VERSION ]]; then
    file="openzfs-$VERSION-${IMAGE/:/-}-$ARCH-$kernel.tar.gz"
  else
    file="$ARTIFACT.tar.gz"
    tar -xOf "$file" --wildcards '*/metadata.txt' | grep -Fx "kernel_version=$kernel"
  fi
  tar -tzf "$file" >/dev/null
  sha256sum "$file" > "$file.sha256"
done
