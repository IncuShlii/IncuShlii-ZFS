#!/usr/bin/env bash
# Run only inside the build container. Never load modules into the runner.
set -euo pipefail
: "${VERSION:?}" "${DIGEST:?}" "${KERNEL:?}" "${DEB_TARGET_ARCH:?}" "${ARTIFACT:?}"
# Kbuild infers ARCH from the native container. Debian amd64 is not a Kbuild ARCH.
unset ARCH
ID=$(source /etc/os-release; echo "$ID")
VERSION_CODENAME=$(source /etc/os-release; echo "$VERSION_CODENAME")
[[ $(dpkg --print-architecture) == "$DEB_TARGET_ARCH" ]]
read -ra kernels <<< "$KERNEL"
(( ${#kernels[@]} > 0 ))
apt-get -o APT::Update::Error-Mode=any update -qq
packages=(build-essential autoconf automake libtool debhelper dh-python fakeroot
  libaio-dev libblkid-dev libcurl4-openssl-dev libelf-dev libpam0g-dev libssl-dev
  libtirpc-dev libudev-dev lsb-release po-debconf python3-all-dev python3-cffi
  python3-setuptools python3-sphinx uuid-dev zlib1g-dev ca-certificates curl
  kmod file bc flex bison dwarves gawk pkg-config)
# Older debhelper plugins are provided by the dkms package itself.
if apt-cache show dh-dkms >/dev/null 2>&1 && apt-cache show dh-dkms | grep '^Package: dh-dkms$' >/dev/null; then
  packages+=(dh-dkms)
else
  packages+=(dkms)
fi
apt-get install -y -qq --no-install-recommends "${packages[@]}"
work=$(mktemp -d)
cd "$work"
curl -fLsS --retry 3 --max-time 180 "https://github.com/openzfs/zfs/releases/download/zfs-$VERSION/zfs-$VERSION.tar.gz" -o src.tgz
echo "$DIGEST  src.tgz" | sha256sum -c -
export DEB_BUILD_OPTIONS="parallel=$(nproc) nocheck"
# Userland does not depend on the target ABI. Build once per container.
mkdir utils
tar -xzf src.tgz --strip-components=1 -C utils
(
  cd utils
  ./configure --with-config=user
  make native-deb-utils
)

# A fresh source tree and subshell isolate configure caches and compiler settings.
build_kernel() (
  local KERNEL=$1
  local name="openzfs-$VERSION-$ID-$VERSION_CODENAME-$DEB_TARGET_ARCH-$KERNEL"
  echo "Building $name"
  apt-get install -y -qq --no-install-recommends "linux-headers-$KERNEL"
  obj=$(readlink -e "/lib/modules/$KERNEL/build")
  src=$(readlink -e "/lib/modules/$KERNEL/source" || echo "$obj")
  test -s "$obj/Module.symvers"
  compiler=$(sed -nE 's/^CONFIG_GCC_VERSION=([0-9]+)$/\1/p' "$obj/.config" || true)
  if [[ -n "$compiler" ]]; then
    major=$((compiler / 10000))
    if [[ $(gcc -dumpversion | cut -d. -f1) != "$major" ]]; then
      apt-get install -y -qq --no-install-recommends "gcc-$major"
      export CC="gcc-$major"
    fi
  fi

  mkdir "$KERNEL"
  tar -xzf src.tgz --strip-components=1 -C "$KERNEL"
  (
    cd "$KERNEL"
    ./configure --with-config=user
    if ! make native-deb-kmod KVERS="$KERNEL" KSRC="$src" KOBJ="$obj"; then
      for log in build/build.log* build/config_modules/build.log*; do
        [[ -f "$log" ]] || continue
        echo "Kernel probe log: $log"
        tail -n 60 "$log"
      done
      exit 1
    fi
  )

  pkgdir="$work/$KERNEL/bundle"
  mkdir "$pkgdir"
  module="openzfs-zfs-modules-$KERNEL"
  for pkg in "$module" openzfs-{libnvpair3,libuutil3,libzfs7,libzfsbootenv1,libzpool7,zfsutils,zfs-zed}; do
    deb=("$pkg"_*_"$DEB_TARGET_ARCH".deb)
    [[ ${#deb[@]} == 1 && -f $deb ]]
    [[ $(dpkg-deb -f "$deb" Package) == "$pkg" ]]
    [[ $(dpkg-deb -f "$deb" Architecture) == "$DEB_TARGET_ARCH" ]]
    [[ $(dpkg-deb -f "$deb" Version) == "$VERSION"-* ]]
    cp "$deb" "$pkgdir/"
  done
  dpkg-deb -x "$pkgdir/$module"_*.deb "$work/$KERNEL/extracted"
  for mod in spl zfs; do
    path=$(find "$work/$KERNEL/extracted" -type f -name "$mod.ko" -print -quit)
    test -n "$path"
    [[ $(modinfo -F vermagic "$path" | cut -d' ' -f1) == "$KERNEL" ]]
    case "$DEB_TARGET_ARCH" in
      amd64) file "$path" | grep -q 'x86-64' ;;
      arm64) file "$path" | grep -q 'aarch64' ;;
    esac
  done
  [[ $(modinfo -F version "$path") == "$VERSION"-* ]]
  cd "$pkgdir"
  apt-get -s --no-install-recommends install ./*.deb > "$work/install-plan" || { cat "$work/install-plan"; exit 1; }
  if grep -E '^Inst (openzfs-zfs-dkms|zfs-dkms|dkms) ' "$work/install-plan"; then exit 1; fi
  cat > metadata.txt <<META
distribution=$ID
codename=$VERSION_CODENAME
architecture=$DEB_TARGET_ARCH
kernel_version=$KERNEL
headers_version=$(dpkg-query -W -f='${Version}' "linux-headers-$KERNEL")
zfs_version=$VERSION
source_sha256=$DIGEST
META
  sha256sum ./*.deb metadata.txt > SHA256SUMS
  sha256sum -c SHA256SUMS
  tar -czf "/workspace/output/$name.part" ./*.deb metadata.txt SHA256SUMS
  mv "/workspace/output/$name.part" "/workspace/output/$name.tar.gz"
)
failed=0
for kernel in "${kernels[@]}"; do
  # An if/|| around a bash function would suppress errexit inside the build.
  log="$work/$kernel.log"
  build_kernel "$kernel" >"$log" 2>&1 &
  pid=$!
  if wait "$pid"; then
    tail -n 12 "$log"
  else
    failed=1
    tail -n 80 "$log"
    reason=build-failed
    if grep -Fq "GPL-only symbol 'mnt_user_ns'" "$log"; then
      reason=incompatible-GPL-only-mnt_user_ns
    fi
    echo "FAILED $DEB_TARGET_ARCH/$kernel $reason" >&2
    echo "$reason" > "/workspace/output/$kernel.failed"
  fi
done
exit "$failed"
