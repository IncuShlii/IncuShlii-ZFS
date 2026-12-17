"""Resolve exact distro header packages on the runner, never its uname."""
import json
import os
import re
import subprocess
from pathlib import Path

UBUNTU = {"ubuntu:jammy", "ubuntu:noble", "ubuntu:resolute", "ubuntu:stonking"}
IMAGES = {"debian:bookworm", "debian:trixie"} | UBUNTU
ARCHES = {"amd64", "arm64"}
BATCH_SIZE = 4


def words(raw):
    items = list(dict.fromkeys(raw.replace(",", " ").split()))
    if not items:
        raise ValueError("Empty selection")
    return items


def classify(image, arch, kernel):
    if image in UBUNTU:
        if re.fullmatch(r"\d+\.\d+\.\d+-\d+-generic", kernel):
            return "generic"
    elif re.fullmatch(r"\d+\.\d+\.\d+(?:-\d+|[+~][a-z0-9.+~]+)?-(cloud-)?" + arch, kernel):
        return "cloud" if "-cloud-" in kernel else "standard"


def number_order(s):
    return tuple(map(int, re.findall(r"\d+", s)))


def select(image, arch, available, request):
    kinds = {k: classify(image, arch, k) for k in available}
    kinds = {k: v for k, v in kinds.items() if v}
    if request != "all" and not re.fullmatch(r"latest(?:-[1-9]\d?)?", request):
        return sorted(set(words(request)) & kinds.keys())
    groups = {}
    for k, group in kinds.items():
        groups.setdefault(group, []).append(k)
    if not groups:
        raise ValueError(f"No supported headers in {image} for {arch}")
    if request == "all":
        return sorted(kinds, key=number_order, reverse=True)
    count = int(request.split("-")[1]) if "-" in request else 1
    selected = []
    for group in groups.values():
        selected.extend(sorted(group, key=number_order, reverse=True)[:count])
    return selected


def matrix(image, catalogs, request, version, existing, arm_runner):
    if image not in IMAGES or not catalogs or not set(catalogs) <= ARCHES:
        raise ValueError("Unsupported image or architecture")
    if image in UBUNTU and (not version or request != "all" or set(catalogs) != ARCHES):
        raise ValueError("Ubuntu requires upstream ZFS, both architectures and all generic headers")
    rows, found = [], set()
    for arch, headers in catalogs.items():
        for kernel in select(image, arch, headers, request):
            found.add(kernel)
            name = (f"openzfs-{version}-{image.replace(':', '-')}-{arch}-{kernel}"
                    if version else f"zfs-modules-{kernel}")
            if name + ".tar.gz" in existing:
                print("Already published:", name)
                continue
            rows.append(dict(arch=arch, kernel=kernel, artifact=name,
                             runner=arm_runner if arch == "arm64" else "ubuntu-24.04"))
    if request != "all" and not re.fullmatch(r"latest(?:-[1-9]\d?)?", request):
        missing = set(words(request)) - found
        if missing:
            raise ValueError(f"Unavailable or unsupported exact headers: {sorted(missing)}")
    return rows


def batches(image, rows):
    if image not in UBUNTU:
        jobs = rows
    else:
        jobs = []
        for arch in sorted(ARCHES):
            targets = [row for row in rows if row["arch"] == arch]
            for i in range(0, len(targets), BATCH_SIZE):
                group = targets[i:i+BATCH_SIZE]
                jobs.append(dict(arch=arch, runner=group[0]["runner"],
                                 kernel=" ".join(row["kernel"] for row in group),
                                 artifact=f"generic-{arch}-{i // BATCH_SIZE + 1}"))
    if len(jobs) > 256:
        raise ValueError("Over 256 jobs. Increase batch size or narrow Debian selection.")
    return jobs


def catalog(image, arch):
    output = subprocess.check_output([
        "docker", "run", "--rm", "--platform", f"linux/{arch}", image,
        "bash", "-ec", 'set -o pipefail; test "$(dpkg --print-architecture)" = "$1"; '
        'apt-get -o APT::Update::Error-Mode=any update -qq >&2; '
        'apt-cache dumpavail | sed -n "s/^Package: //p" | grep "^linux-headers-"', "catalog", arch], text=True)
    return {line.removeprefix("linux-headers-") for line in output.splitlines()
            if line.startswith("linux-headers-")}


def main():
    env = os.environ
    image = env["IMAGE"]
    arches = words(env["ARCHITECTURES"])
    if image not in IMAGES or not set(arches) <= ARCHES:
        raise ValueError("Unsupported selection")
    rows = matrix(image, {a: catalog(image, a) for a in arches}, env["KERNELS"].strip(),
                  env["VERSION"],
                  set(Path("existing.txt").read_text().splitlines()), env["ARM_RUNNER"])
    jobs = batches(image, rows)
    print(json.dumps(jobs, indent=2))
    with open(env["GITHUB_OUTPUT"], "a") as out:
        print("matrix=" + json.dumps({"include": jobs}, separators=(",", ":")), file=out)
        print(f"count={len(rows)}", file=out)
    with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"### {image} · ZFS {env['VERSION'] or 'distro'} · {len(rows)} new targets · {len(jobs)} jobs", file=summary)
        for row in rows:
            print("- " + row["artifact"] + ".tar.gz", file=summary)


if __name__ == "__main__":
    main()
