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


def select(image, arch, available):
    kernels = {k for k in available if classify(image, arch, k)}
    if not kernels:
        raise ValueError(f"No supported headers in {image} for {arch}")
    return sorted(kernels, key=number_order, reverse=True)


def matrix(image, catalogs, request, version, existing, arm_runner):
    if image not in IMAGES or not catalogs or not set(catalogs) <= ARCHES:
        raise ValueError("Unsupported image or architecture")
    if not version or request != "all" or set(catalogs) != ARCHES:
        raise ValueError("Expected upstream ZFS, both architectures and all supported headers")
    rows = []
    for arch, headers in catalogs.items():
        for kernel in select(image, arch, headers):
            name = f"openzfs-{version}-{image.replace(':', '-')}-{arch}-{kernel}"
            if name + ".tar.gz" in existing:
                print("Already published:", name)
                continue
            rows.append(dict(arch=arch, kernel=kernel, artifact=name,
                             runner=arm_runner if arch == "arm64" else "ubuntu-24.04"))
    return rows


def batches(image, rows):
    prefix = "generic" if image in UBUNTU else "debian"
    jobs = []
    for arch in sorted(ARCHES):
        targets = [row for row in rows if row["arch"] == arch]
        for i in range(0, len(targets), BATCH_SIZE):
            group = targets[i:i+BATCH_SIZE]
            jobs.append(dict(arch=arch, runner=group[0]["runner"],
                             kernel=" ".join(row["kernel"] for row in group),
                             artifact=f"{prefix}-{arch}-{i // BATCH_SIZE + 1}"))
    if len(jobs) > 256:
        raise ValueError("Over 256 jobs. Increase batch size.")
    return jobs


def catalog(image, arch):
    output = subprocess.check_output([
        "docker", "run", "--rm", "--platform", f"linux/{arch}", image,
        "bash", "-ec", 'set -o pipefail; test "$(dpkg --print-architecture)" = "$1"; '
        'apt-get -o APT::Update::Error-Mode=any update -qq >&2; '
        'apt-cache dumpavail | sed -n "s/^Package: //p" | grep "^linux-headers-"', "catalog", arch], text=True)
    return {line.removeprefix("linux-headers-") for line in output.splitlines()
            if line.startswith("linux-headers-")}


def restrict(rows, targets):
    if not targets.strip():
        return rows
    wanted = set(words(targets))
    selected = [row for row in rows if row["arch"] + "/" + row["kernel"] in wanted]
    missing = wanted - {r["arch"] + "/" + r["kernel"] for r in selected}
    if missing:
        raise ValueError(f"Targets unavailable or already published: {sorted(missing)}")
    return selected


def main():
    env = os.environ
    image = env["IMAGE"]
    arches = words(env["ARCHITECTURES"])
    if image not in IMAGES or not set(arches) <= ARCHES:
        raise ValueError("Unsupported selection")
    rows = matrix(image, {a: catalog(image, a) for a in arches}, env["KERNELS"].strip(),
                  env["VERSION"],
                  set(Path("existing.txt").read_text().splitlines()), env["ARM_RUNNER"])
    rows = restrict(rows, env.get("RETRY_TARGETS", ""))
    jobs = batches(image, rows)
    print(json.dumps(jobs, indent=2))
    with open(env["GITHUB_OUTPUT"], "a") as out:
        print("matrix=" + json.dumps({"include": jobs}, separators=(",", ":")), file=out)
        print(f"count={len(rows)}", file=out)
    with open(env["GITHUB_STEP_SUMMARY"], "a") as summary:
        print(f"### {image} · ZFS {env['VERSION']} · {len(rows)} new targets · {len(jobs)} jobs", file=summary)
        for row in rows:
            print("- " + row["artifact"] + ".tar.gz", file=summary)


if __name__ == "__main__":
    main()
