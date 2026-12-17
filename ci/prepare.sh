#!/usr/bin/env bash
set -euo pipefail
[[ $RELEASE_TAG =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || { echo "Invalid release tag"; exit 1; }
version=
digest=
if [[ "$MODE" != distro ]]; then
  [[ $RELEASE_TAG != Debian-ZFS ]] || { echo "Reserve Debian-ZFS for legacy modules"; exit 1; }
  if [[ "$MODE" == latest ]]; then
    gh api repos/openzfs/zfs/releases/latest > source.json
    version=$(jq -er 'select(.draft==false and .prerelease==false) | .tag_name | capture("^zfs-(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)$").v' source.json)
    digest=$(jq -er --arg name "zfs-$version.tar.gz" '.assets[] | select(.name==$name) | .digest | capture("^sha256:(?<hash>[0-9a-f]{64})$").hash' source.json)
  elif [[ $MODE == 2.4.5 ]]; then
    version=2.4.5
    digest=d67b9492c4457e0825fe9265e5a5fd4d7563b0d0a75ca91e5bcf9674f1d3dfec
  else
    exit 1
  fi
else
  [[ $IMAGE == debian:* ]]
fi
if [[ $IMAGE == ubuntu:* && $RELEASE_TAG == Ubuntu-ZFS ]]; then
  RELEASE_TAG="Ubuntu-ZFS-$version"
fi
echo "release_tag=$RELEASE_TAG" >> "$GITHUB_OUTPUT"
echo "Release: $RELEASE_TAG"
printf 'version=%s\ndigest=%s\n' "$version" "$digest" >> "$GITHUB_OUTPUT"
export VERSION=$version
: > existing.txt
if [[ $SKIP == true ]]; then
  if rid=$(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$RELEASE_TAG" --jq .id 2>lookup.err); then
    gh api --paginate "repos/$GITHUB_REPOSITORY/releases/$rid/assets?per_page=100" --jq '.[].name' > existing.txt
  elif ! grep -q 'HTTP 404' lookup.err; then
    cat lookup.err >&2
    exit 1
  fi
fi
python3 ci/plan.py
