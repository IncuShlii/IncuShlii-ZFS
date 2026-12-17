import unittest

from plan import UBUNTU, batches, matrix


class PlanTests(unittest.TestCase):
    def plan(self, headers, request="all", existing=(), image="ubuntu:noble", version="2.4.5"):
        return matrix(image, headers, request, version, existing, "ubuntu-24.04-arm")

    def test_all_ubuntu_releases_generic_only(self):
        targets = ["6.8.0-9-generic", "6.8.0-10-generic", "6.11.0-22-generic",
                   "6.14.0-6-generic", "6.14.0-7-generic", "7.3.0-15-generic"]
        headers = targets + ["6.8.0-1010-aws", "6.8.0-155", "generic", "6.8.0-155-generic-64k",
                             "6.8.0-15-lowlatency", "6.8.0-15-azure", "6.8.0-15-generic-hwe"]
        for name in ("jammy", "noble", "resolute", "stonking"):
            image = "ubuntu:" + name
            rows = self.plan({"amd64": headers, "arm64": headers}, image=image)
            self.assertEqual(len(rows), len(targets) * 2)
            self.assertEqual({r["kernel"] for r in rows}, set(targets))

    def test_batched_full_archive(self):
        kernels = [f"5.15.0-{i}-generic" for i in range(145)]
        image = "ubuntu:jammy"
        rows = self.plan({"amd64": kernels, "arm64": kernels}, image=image)
        jobs = batches(image, rows)
        self.assertEqual(len(jobs), 74)
        self.assertEqual(len({j["artifact"] for j in jobs}), 74)
        self.assertCountEqual([(j["arch"], k) for j in jobs for k in j["kernel"].split()],
                              [(r["arch"], r["kernel"]) for r in rows])
        self.assertFalse(batches(image, []))

    def test_ubuntu_arches_do_not_collide(self):
        k = "6.8.0-155-generic"
        headers = {"amd64": [k], "arm64": [k]}
        rows = self.plan(headers)
        self.assertEqual(len({x["artifact"] for x in rows}), 2)
        skip = {rows[0]["artifact"] + ".tar.gz"}
        self.assertEqual(self.plan(headers, existing=skip), rows[1:])
        self.assertEqual(len(self.plan(headers, existing=skip, version="2.4.6")), 2)

    def test_legacy_debian(self):
        k = "6.12.74+deb13+1-cloud-arm64"
        headers = {"arm64": [k, "6.12.74+deb13+1-rt-arm64", "6.12-arm64",
                             "6.12.74+deb13+1-arm64", "6.12.74+deb13+1-common"]}
        rows = self.plan(headers, "all", image="debian:trixie", version="")
        self.assertEqual(len(rows), 2)
        self.assertIn("zfs-modules-" + k, [x["artifact"] for x in rows])
        self.assertEqual(self.plan(headers, k, image="debian:trixie", version="",
                                   existing={"zfs-modules-" + k + ".tar.gz"}), [])

    def test_debian_explicit_mixed_arch(self):
        a, b = "6.1.0-37-amd64", "6.1.0-39-cloud-arm64"
        rows = self.plan({"amd64": [a], "arm64": [b]}, f"{a},{b} {a}", image="debian:bookworm")
        self.assertEqual(len(rows), 2)
        self.assertTrue(rows[0]["artifact"].startswith("openzfs-2.4.5-debian-bookworm-"))

    def test_missing_or_invalid(self):
        for image in UBUNTU:
            for request in ("all", "latest-3", "6.8.0-155-generic"):
                with self.assertRaises(ValueError):
                    self.plan({"amd64": ["6.8.0-155-generic"]}, request, image=image)
            with self.assertRaises(ValueError):
                self.plan({"amd64": ["6.8.0-155-generic"], "arm64": []}, image=image)
        with self.assertRaises(ValueError):
            self.plan({"amd64": []}, image="debian:oldstable")
        with self.assertRaises(ValueError):
            self.plan({"amd64": ["6.1.0-37-amd64"]}, "6.1.0-38-amd64", image="debian:bookworm")

    def test_matrix_limit(self):
        headers = [f"6.8.0-{i}-generic" for i in range(513)]
        with self.assertRaises(ValueError):
            batches("ubuntu:noble", self.plan({"amd64": headers, "arm64": headers}))
