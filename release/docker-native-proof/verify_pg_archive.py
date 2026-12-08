"""Draft audited assurance for the native Docker scratch PostgreSQL artifact.

Works on Docker image-save archives, not docker container export. Candidate is
one raw layer. Stock and candidate platform/serialized image config and exact
uncompressed layer identities are validated independently of Docker inspection.
No archive filesystem is extracted and no external scanner result is suppressed.
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import dataclasses
import gzip
import hashlib
import json
from pathlib import PurePosixPath
import re
import sys
import tarfile


BASE = "sha256:5f667e716d3899b935aa34bea216fafc64aab6aa26636dae2db76881b526e614"
STOCK_IDS = {
    "amd64": "sha256:1041b4d17c2e92c48f1a882907c9a8adc558a9662addf35f351b22e4f629d3ab",
    "arm64": "sha256:5810fae7469b1a5c6d9e3f232867d048f4d2351aea660569793f05c952fbf7da",
}
GOSU = "usr/local/bin/gosu"
SU_EXEC = "usr/local/bin/su-exec"
PG_LICENSE = "usr/local/share/licenses/postgresql/COPYRIGHT"
ENTRY = "usr/local/bin/docker-entrypoint.sh"
ADD_DIRS = {"usr/local/share/licenses", "usr/local/share/licenses/postgresql"}
LICENSE_SHA = "3d6af92ff8a4c2cdf69afb1cf44edea727922f5cd0cf8b5f72b11cdecac8fdfd"
ENTRY_SHA = "48647812e68165e2943abe82a1a7cb8364d6e9f8b6b6aefc179868b66a327c46"


def check(condition, reason):
    if not condition:
        raise ValueError(reason)


def hash_stream(file):
    digest = hashlib.sha256()
    while piece := file.read(1024 * 1024):
        digest.update(piece)
    return digest.hexdigest()


def norm(name):
    item = PurePosixPath(name.removeprefix("./"))
    check(not item.is_absolute() and ".." not in item.parts, "unsafe archive path")
    return item.as_posix()


@dataclasses.dataclass(frozen=True)
class Item:
    kind: bytes
    uid: int
    gid: int
    mode: int
    mtime: int
    extra: tuple
    content: str
    device: tuple


@contextmanager
def open_raw_layer(archive, path):
    with archive.extractfile(path) as layer:
        signature = layer.read(4)
        layer.seek(0)
        check(signature != b"\x28\xb5\x2f\xfd", "unsupported archive compression: zstd")
        if signature[:2] == b"\x1f\x8b":
            with gzip.GzipFile(fileobj=layer) as raw:
                yield raw
        else:
            yield layer


def image(path, *, forbid_whiteouts=False):
    with tarfile.open(path) as archive:
        manifest = json.load(archive.extractfile("manifest.json"))
        check(len(manifest) == 1, "image save must contain exactly one native image")
        entry = manifest[0]
        cfg_name = norm(entry["Config"])
        serialized = archive.extractfile(cfg_name).read()
        config_id = "sha256:" + hashlib.sha256(serialized).hexdigest()
        config = json.loads(serialized)
        check(config["os"] == "linux" and config["architecture"] in STOCK_IDS, "wrong image platform")
        state, links = {}, {}
        layers = config["rootfs"]["diff_ids"]
        check(len(entry["Layers"]) == len(layers), "wrong layer inventory")
        for layer, diff_id in zip(entry["Layers"], layers):
            path = norm(layer)
            with open_raw_layer(archive, path) as stream:
                check("sha256:" + hash_stream(stream) == diff_id, "raw image layer digest mismatch")
            with open_raw_layer(archive, path) as stream, tarfile.open(fileobj=stream, mode="r:") as contents:
                read_layer(contents, state, links, forbid_whiteouts=forbid_whiteouts)
        groups = {}
        for name, key in links.items():
            groups.setdefault(key, set()).add(name)
        memberships = {name: frozenset(groups[key]) for name, key in links.items()}
        return config_id, config, state, memberships


def read_layer(archive, state, links, *, forbid_whiteouts=False):
    members = [(norm(x.name), x) for x in archive]
    check(len(members) == len({name for name, _ in members}), "duplicate layer paths")
    # OCI whiteouts mask lower layer paths, never same-layer replacements.
    for name, info in members:
        p = PurePosixPath(name)
        if p.name.startswith(".wh."):
            check(not forbid_whiteouts, "candidate contains whiteout")
            parent = "" if str(p.parent) == "." else p.parent.as_posix() + "/"
            if p.name == ".wh..wh..opq":
                removed = [x for x in state if x != "." and x.startswith(parent)]
            else:
                target = parent + p.name[len(".wh."):]
                removed = [x for x in state if x == target or x.startswith(target + "/")]
            for x in removed:
                state.pop(x)
                links.pop(x, None)
            check(info.isreg() and not info.size, "unexpected whiteout format")
    for name, info in members:
        if PurePosixPath(name).name.startswith(".wh."):
            continue
        if name in state and state[name].kind == tarfile.DIRTYPE and not info.isdir():
            old_children = [x for x in state if x.startswith(name + "/")]
            for x in old_children:
                state.pop(x)
                links.pop(x, None)
        links.pop(name, None)
        if info.islnk():
            dest = norm(info.linkname)
            check(dest in state and dest in links, "unknown/non-regular hardlink target")
            state[name] = state[dest]
            links[name] = links[dest]
            continue
        if info.isfile():
            content = hash_stream(archive.extractfile(info))
            links[name] = object()
        else:
            content = info.linkname if info.issym() else ""
        extra = tuple(sorted((k, v) for k, v in info.pax_headers.items() if k not in {
            "path", "linkpath", "atime", "ctime", "mtime", "size", "uid", "gid", "uname", "gname",
        }))
        state[name] = Item(info.type, info.uid, info.gid, info.mode, int(info.mtime), extra, content, (info.devmajor, info.devminor))



def compare_runtime_config(expected, observed, *, os_name, architecture):
    # Docker BuildKit writes ArgsEscaped even for exec-form CMD. In native
    # Linux it has no argv effect (OCI image-spec Windows compatibility).
    # Recognize just that marker after validating both exact PostgreSQL argv
    # vectors. Non-boolean, wrong argv, wrong OS/arch and other drift fail.
    valid_flags = all("ArgsEscaped" not in cfg or type(cfg["ArgsEscaped"]) is bool
                      for cfg in (expected, observed))
    native_exec = os_name == "linux" and architecture in STOCK_IDS and all(
        cfg.get("Entrypoint") == ["docker-entrypoint.sh"] and cfg.get("Cmd") == ["postgres"]
        for cfg in (expected, observed)
    )
    actual = observed
    if native_exec and valid_flags:
        actual = {k: v for k, v in observed.items() if k != "ArgsEscaped"}
        expected = {k: v for k, v in expected.items() if k != "ArgsEscaped"}
    if actual == expected and valid_flags:
        return

    def fingerprint(value):
        return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()

    def typed(mapping, key):
        if key not in mapping:
            return {"present": False}
        value = mapping[key]
        row = {"present": True, "type": type(value).__name__, "sha256": fingerprint(value)}
        if key == "ArgsEscaped" and type(value) is bool:
            row["public_builder_flag"] = value
        return row

    safe = {
        "ArgsEscaped", "Cmd", "Entrypoint", "Env", "ExposedPorts", "Healthcheck",
        "Labels", "OnBuild", "Shell", "StopSignal", "User", "Volumes", "WorkingDir",
    }
    differences = {}
    for k in sorted(set(expected) | set(actual)):
        if typed(expected, k) != typed(actual, k):
            label = k if k in safe else "unknown-field:" + fingerprint(k)
            differences[label] = {"expected": typed(expected, k), "observed": typed(actual, k)}

    # Known official keys only: when Env differs, log which indexed values
    # changed as fingerprints, never the strings or unexpected key names.
    if "Env" in differences:
        known = {"PATH", "GOSU_VERSION", "LANG", "PG_MAJOR", "PG_VERSION",
                 "PG_SHA256", "DOCKER_PG_LLVM_DEPS", "PGDATA"}

        def env_receipt(cfg):
            rows = cfg.get("Env", [])
            if not isinstance(rows, list):
                return {"not_list": True}
            result = {}
            unknown = 0
            for index, item in enumerate(rows):
                key = item.partition("=")[0] if isinstance(item, str) else None
                if key in known:
                    result.setdefault(key, []).append({"index": index, "sha256": fingerprint(item)})
                else:
                    unknown += 1
            return {"known": result, "unknown_count": unknown}

        differences["Env"]["expected_items"] = env_receipt(expected)
        differences["Env"]["observed_items"] = env_receipt(actual)

    print(json.dumps({"gate": "stock_runtime_config", "status": "FAIL", "differences": differences},
                     sort_keys=True), file=sys.stderr)
    raise ValueError("stock runtime config divergence")

def verify(stock_tar, trial_tar, revision, architecture, expected_id):
    sid, stock, orig, orig_links = image(stock_tar)
    cid, trial, dest, dest_links = image(trial_tar, forbid_whiteouts=True)
    check(sid == STOCK_IDS[architecture], "incorrect official reference config")
    check(cid == expected_id, "saved image doesn't match the actual Docker image ID")
    check(trial["architecture"] == stock["architecture"] == architecture, "wrong native architecture")
    check(len(trial["rootfs"]["diff_ids"]) == 1, "candidate does not consist of one raw layer")
    check(not set(trial["rootfs"]["diff_ids"]) & set(stock["rootfs"]["diff_ids"]), "inherited raw layer")
    expected_config = dict(stock["config"])
    expected_config["User"] = "70:70"
    expected_config["Labels"] = {
        **(stock["config"].get("Labels") or {}),
        "org.opencontainers.image.base.name": "docker.io/library/postgres:16-alpine",
        "org.opencontainers.image.base.digest": BASE,
        "org.opencontainers.image.source": "https://github.com/hzjanuary/multi-agent-system",
        "org.opencontainers.image.revision": revision,
        "org.opencontainers.image.title": "Multi-Agent OS PostgreSQL 16 nonroot",
    }
    compare_runtime_config(expected_config, trial["config"], os_name=trial["os"],
                           architecture=trial["architecture"])
    check(orig[GOSU].kind == tarfile.REGTYPE and orig[SU_EXEC].kind == tarfile.SYMTYPE and orig[SU_EXEC].content == "gosu", "stock helper changed")
    for image_path, entry in dest.items():
        check("gosu" not in PurePosixPath(image_path).name.lower() and not (
            entry.kind == tarfile.SYMTYPE and "gosu" in PurePosixPath(entry.content).name.lower()
        ) and not (entry.kind == tarfile.REGTYPE and entry.content == orig[GOSU].content), "removed helper found in candidate")
    check(set(orig) - set(dest) == {GOSU, SU_EXEC}, "unexpected omissions")
    check(set(dest) - set(orig) <= ADD_DIRS | {PG_LICENSE} and PG_LICENSE not in orig, "unexpected additions")
    check(dest[PG_LICENSE].content == LICENSE_SHA and dest[PG_LICENSE].mode == 0o644, "PostgreSQL license differs")
    check(dest[ENTRY].content == ENTRY_SHA, "stock entrypoint differs")
    check("lib/apk/db/installed" in dest, "missing Alpine package inventory")
    differences = []
    for name in sorted(set(orig) & set(dest)):
        old_entry, new_entry = orig[name], dest[name]
        fields = [
            f.name for f in dataclasses.fields(Item)
            if getattr(old_entry, f.name) != getattr(new_entry, f.name)
        ]
        if name in orig_links and (orig_links[name] - {GOSU, SU_EXEC}) != dest_links.get(name):
            fields.append("hardlink_membership")
        if fields:
            differences.append({"stock_path": name, "differing_fields": fields})
    if differences:
        # Sort and cap diagnostics; do not emit values, content, xattrs, path
        # targets or digests. Any original equality failure still blocks.
        print(json.dumps({"gate": "stock_filesystem", "status": "FAIL",
                          "count": len(differences), "first": differences[:20]},
                         sort_keys=True), file=sys.stderr)
        raise ValueError("stock filesystem metadata or bytes differ")
    print(json.dumps({
        "status": "PASS", "source": revision, "arch": architecture, "image": cid, "stock_config": sid,
        "base": BASE, "candidate_diff_id": trial["rootfs"]["diff_ids"][0],
        "stock_filesystem_entries": len(orig), "candidate_entries": len(dest),
        "removed": [GOSU, SU_EXEC], "added": sorted(set(dest) - set(orig)),
    }, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stock", required=True)
    parser.add_argument("--candidate", required=True)
    parser.add_argument("--revision", required=True)
    parser.add_argument("--arch", choices=STOCK_IDS, required=True)
    parser.add_argument("--candidate-image-id", required=True)
    p = parser.parse_args()
    check(bool(re.fullmatch(r"[a-f0-9]{40}", p.revision)), "wrong source revision")
    check(bool(re.fullmatch(r"sha256:[a-f0-9]{64}", p.candidate_image_id)), "wrong image ID")
    verify(p.stock, p.candidate, p.revision, p.arch, p.candidate_image_id)
