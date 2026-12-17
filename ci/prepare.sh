#!/usr/bin/env bash
set -euo pipefail
[[ $RELEASE_TAG =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || { echo "Invalid release tag"; exit 1; }
[[ $MODE == latest ]] || { echo "Only upstream stable builds are supported"; exit 1; }
gh api repos/openzfs/zfs/releases/latest > source.json
version=$(jq -er 'select(.draft==false and .prerelease==false) | .tag_name | capture("^zfs-(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)$").v' source.json)
digest=$(jq -er --arg name "zfs-$version.tar.gz" '.assets[] | select(.name==$name) | .digest | capture("^sha256:(?<hash>[0-9a-f]{64})$").hash' source.json)
if [[ $IMAGE == debian:* && $RELEASE_TAG == Debian-ZFS ]]; then
  RELEASE_TAG="Debian-ZFS-$version"
elif [[ $IMAGE == ubuntu:* && $RELEASE_TAG == Ubuntu-ZFS ]]; then
  RELEASE_TAG="Ubuntu-ZFS-$version"
fi
[[ ${RELEASE_TAG,,} != debian-zfs ]] || { echo "Reserved legacy Release"; exit 1; }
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
