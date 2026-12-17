"""Verify untrusted artifact data before uploading; do not extract or execute DEBs."""
import hashlib
import json
import os
import re
import subprocess
import tarfile
import time
from pathlib import Path

from plan import IMAGES, ARCHES, classify


def require(ok, message):
    if not ok:
        raise ValueError(message)


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def api(endpoint):
    return json.loads(gh("api", endpoint))


def verify(path, version, digest, distro):
    with path.open("rb") as f:
        outer = hashlib.file_digest(f, "sha256").hexdigest()
    sidecar = Path(str(path) + ".sha256")
    require(sidecar.read_text().strip() == outer + "  " + path.name, path.name)
    hashes, data = {}, {}
    with tarfile.open(path, "r|gz") as archive:
        for item in archive:
            name = item.name.removeprefix("./")
            require(item.isfile() and "/" not in name and name not in hashes, name)
            require(0 < item.size < 256 * 1024**2, name)
            content = archive.extractfile(item).read()
            if name in ("metadata.txt", "SHA256SUMS"):
                data[name] = content.decode()
            else:
                require(content.startswith(b"!<arch>\n"), name)
            hashes[name] = hashlib.sha256(content).hexdigest()
    hashes.pop("SHA256SUMS")
    sums = {n.removeprefix("./"): h for h, n in
            (line.split() for line in data["SHA256SUMS"].splitlines())}
    require(hashes == sums, "Internal checksum mismatch")
    meta = dict(line.split("=", 1) for line in data["metadata.txt"].splitlines())
    image = distro + ":" + meta["codename"]
    arch, kernel = meta["architecture"], meta["kernel_version"]
    require(meta["distribution"] == distro and image in IMAGES and arch in ARCHES
            and classify(image, arch, kernel), path.name)
    require(meta["zfs_version"] == version and meta["source_sha256"] == digest, "Wrong source")
    require(path.name == f"openzfs-{version}-{image.replace(':', '-')}-{arch}-{kernel}.tar.gz", path.name)
    packages = {"libnvpair3", "libuutil3", "libzfs7", "libzfsbootenv1", "libzpool7",
                "zfsutils", "zfs-zed", "zfs-modules-" + kernel}
    require(len(hashes) == 9 and {n.split("_")[0] for n in hashes if
            n.endswith("_" + arch + ".deb") and n.startswith("openzfs-")}
            == {"openzfs-" + n for n in packages}, "Incomplete package set")
    return outer, hashlib.sha256(sidecar.read_bytes()).hexdigest()


def inventory(repo, tag):
    # Do not infer an absent release from a stale list or an authorization error.
    result = subprocess.run(["gh", "api", f"repos/{repo}/releases/tags/{tag}", "--jq", ".id"],
                            capture_output=True, text=True)
    if result.returncode:
        if "HTTP 404" in result.stderr:
            return None
        raise RuntimeError(result.stderr)
    rid = int(result.stdout.strip())
    return {a["name"]: a.get("digest") for page in json.loads(gh(
        "api", "--paginate", "--slurp", f"repos/{repo}/releases/{rid}/assets?per_page=100"))
        for a in page}


def confirmed(repo, tag, expected):
    for pause in (0, 3, 6, 12, 24, 48):
        time.sleep(pause)
        live = inventory(repo, tag)
        if live is not None and all(live.get(k) == "sha256:" + v for k, v in expected.items()):
            return live
    raise RuntimeError(f"Release or asset digests not confirmed: {tag}")


def main():
    env = os.environ
    tag, repo = env["RELEASE_TAG"], env["GITHUB_REPOSITORY"]
    version, digest = env["VERSION"], env["DIGEST"]
    distro = env["IMAGE"].split(":")[0]
    require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", tag) and tag.lower() != "debian-zfs",
            "Invalid or reserved Release")
    os.chdir("output")
    packages = sorted(Path(".").glob("*.tar.gz"))
    require(packages, "No verified artifacts to publish")
    if env.get("PARTIAL") != "true":
        require(len(packages) == int(env["COUNT"]), "Wrong package count")
    expected = {}
    for path in packages:
        archive, sidecar = verify(path, version, digest, distro)
        expected[path.name] = archive
        expected[path.name + ".sha256"] = sidecar
    run = env.get("SOURCE_RUN") or env["GITHUB_RUN_ID"]
    sha = env.get("SOURCE_SHA") or env["GITHUB_SHA"]
    manifest = Path(f"build-{run}-{env['GITHUB_RUN_ID']}-{env['GITHUB_RUN_ATTEMPT']}.json")
    manifest.write_text(json.dumps(dict(source_run=run, commit=sha, upstream=version,
                                        source_sha256=digest, assets=expected), indent=2))
    expected[manifest.name] = hashlib.sha256(manifest.read_bytes()).hexdigest()
    live = inventory(repo, tag)
    if live is None:
        # The package provenance belongs to the manifest, not the moving publication tag.
        branch = api(f"repos/{repo}")["default_branch"]
        gh("release", "create", tag, "--target", branch, "--title", tag,
           "--notes", "Prebuilt OpenZFS packages. See build-*.json for original commits and checksums.")
        live = confirmed(repo, tag, {})
    skip = env.get("SKIP", "true") == "true"
    todo = []
    for name, value in expected.items():
        if name in live:
            if live[name] == "sha256:" + value:
                continue
            require(not skip, f"Refusing to overwrite conflicting asset {name}")
        todo.append(name)
    for i in range(0, len(todo), 20):
        gh("release", "upload", tag, *todo[i:i+20], *([] if skip else ["--clobber"]))
        print("Uploaded", min(i+20, len(todo)), "/", len(todo), flush=True)
    confirmed(repo, tag, expected)
    print(f"Verified {len(packages)} packages for {tag}, source run {run}")


if __name__ == "__main__":
    main()
