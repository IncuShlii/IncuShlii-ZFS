#!/usr/bin/env bash
set -euo pipefail
# Never write to the assets used by the legacy panel installer.
[[ -n $RELEASE_TAG && ${RELEASE_TAG,,} != debian-zfs ]] || exit 1
cd output
shopt -s nullglob
packages=(*.tar.gz)
[[ ${#packages[@]} -eq $COUNT && $COUNT -gt 0 ]]
for file in "${packages[@]}"; do
  [[ $(sha256sum "$file") == "$(cat "$file.sha256")" ]]
done
if ! gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
  gh release create "$RELEASE_TAG" --target "$GITHUB_SHA" --title "$RELEASE_TAG" \
    --notes "ZFS build $GITHUB_RUN_ID ($GITHUB_SHA)"
fi
flags=()
if [[ $SKIP == false ]]; then flags+=(--clobber); fi
gh release upload "$RELEASE_TAG" "${packages[@]}" *.tar.gz.sha256 "${flags[@]}"
