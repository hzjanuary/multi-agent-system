"""Preserve exact image/archive/DB identity; reuse the unmodified severity rule."""
from __future__ import annotations

import hashlib
import json
import subprocess
import sys
import tarfile
import tomllib
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "ops"))
from release_security import summarize  # noqa: E402

PG_GOSU = "b1892636c281590f34bc63c1118f058cd9de66c4ea463772e3909672d8b302ac"
PG_ENTRY = "48647812e68165e2943abe82a1a7cb8364d6e9f8b6b6aefc179868b66a327c46"
PG_LICENSE = "3d6af92ff8a4c2cdf69afb1cf44edea727922f5cd0cf8b5f72b11cdecac8fdfd"
REDIS_VERSIONS = {
    "busybox": "1.37.0-r21",
    "busybox-binsh": "1.37.0-r21",
    "ssl_client": "1.37.0-r21",
    "libcrypto3": "3.5.10-r0",
    "libssl3": "3.5.10-r0",
}


def sha(path: Path) -> str:
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def install(tool: Path) -> None:
    lock = json.loads((Path(__file__).parent / "trivy-tool.json").read_text())
    archive = tool.with_suffix(".tgz")
    try:
        with urllib.request.urlopen(lock["url"], timeout=120) as source:
            with archive.open("xb") as target:
                while chunk := source.read(1024 * 1024):
                    target.write(chunk)
        assert sha(archive) == lock["archive_sha256"], "wrong Trivy archive"
        with tarfile.open(archive) as t:
            member = t.getmember("trivy")
            assert member.isfile(), "invalid Trivy archive member"
            with tool.open("xb") as target:
                source = t.extractfile(member)
                while chunk := source.read(1024 * 1024):
                    target.write(chunk)
        assert sha(tool) == lock["binary_sha256"], "wrong Trivy tool"
        tool.chmod(0o700)
    finally:
        archive.unlink(missing_ok=True)


def verify(kind: str, ref: str, out: Path, raw: Path, db: Path) -> bool:
    layout = out / "oci-layout"
    index = json.loads((layout / "index.json").read_text())

    def blob(digest: str) -> Path:
        alg, value = digest.split(":", 1)
        assert alg == "sha256" and len(value) == 64
        p = layout / "blobs" / "sha256" / value
        assert sha(p) == value, p
        return p

    [descriptor] = index["manifests"]
    manifest = json.loads(blob(descriptor["digest"]).read_text())
    if "manifests" in manifest:
        [descriptor] = manifest["manifests"]
        manifest = json.loads(blob(descriptor["digest"]).read_text())
    config = manifest["config"]["digest"]
    assert json.loads(subprocess.check_output(
        ["podman", "image", "inspect", ref], text=True
    ))[0]["Id"].removeprefix("sha256:") == config.removeprefix("sha256:")
    layers = [blob(layer["digest"]) for layer in manifest["layers"]]
    cfg = json.loads(blob(config).read_text())["config"]
    if kind == "postgres":
        [layer] = layers
        assert cfg["User"] == "70:70" and "PGDATA=/var/lib/postgresql/data" in cfg["Env"]
        assert cfg["Entrypoint"] == ["docker-entrypoint.sh"]
        files = {}
        with tarfile.open(layer) as tar:
            for member in tar:
                name = member.name.removeprefix("./").strip("/")
                assert ".wh." not in name and "gosu" not in Path(name).name.lower()
                if member.isfile():
                    digest = hashlib.file_digest(tar.extractfile(member), "sha256").hexdigest()
                    assert digest != PG_GOSU
                    if name in {
                        "usr/local/bin/docker-entrypoint.sh",
                        "usr/local/share/licenses/postgresql/COPYRIGHT",
                    }:
                        files[name] = digest
        assert files == {
            "usr/local/bin/docker-entrypoint.sh": PG_ENTRY,
            "usr/local/share/licenses/postgresql/COPYRIGHT": PG_LICENSE,
        }
    report = json.loads(raw.read_text())
    gate = summarize(report)
    assert not gate["os"].get("EOSL")
    expected = {"app": ("ubuntu", "24.04", 104), "postgres": ("alpine", "3.25", 45), "redis": ("alpine", "3.22", 20)}
    family, os_release, package_count = expected[kind]
    assert gate["os"]["Family"] == family and gate["os"]["Name"].startswith(os_release)
    row = next(r for r in report["Results"] if r["Class"] == "os-pkgs")
    assert len(row["Packages"]) == package_count
    if kind == "redis":
        observed = {p["Name"]: p["Version"] for p in row["Packages"]}
        assert all(observed[k] == v for k, v in REDIS_VERSIONS.items())
    if kind == "app":
        assert cfg["User"] == "app"
        python = next(r["Packages"] for r in report["Results"] if r.get("Type") == "python-pkg")
        assert len(python) == 58
        lock = tomllib.loads((ROOT / "backend" / "poetry.lock").read_text())
        canonical = lambda s: s.lower().replace("_", "-").replace(".", "-")
        locked = {(canonical(p["name"]), p["version"]) for p in lock["package"]}
        assert {(canonical(p["Name"]), p["Version"]) for p in python} <= locked
    assert gate["counts"]["UNKNOWN"] == 0, "manual UNKNOWN disposition required"
    gate["exact_artifact"] = {
        "commit": subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip(),
        "variant": kind,
        "config": config,
        "manifest": descriptor["digest"],
        "archive_sha256": sha(out / "image.oci.tar"),
        "raw_scan_sha256": sha(raw),
        "sbom_sha256": sha(out / "sbom.cdx.json"),
        "trivy_db_sha256": sha(db / "trivy.db"),
        "trivy_db_metadata": json.loads((db / "metadata.json").read_text()),
        "os_package_count": package_count,
        "scope": "optional local artifact, not standard release evidence",
    }
    (out / "gate.json").write_text(json.dumps(gate, indent=2) + "\n")
    return gate["status"] == "PASS"


if __name__ == "__main__":
    if sys.argv[1] == "install":
        install(Path(sys.argv[2]))
    else:
        _, _, kind, ref, out, raw, db = sys.argv
        sys.exit(0 if verify(kind, ref, Path(out), Path(raw), Path(db)) else 1)
