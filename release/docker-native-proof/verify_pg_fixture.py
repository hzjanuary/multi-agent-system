"""Positive and negative synthetic archive checks, zero Docker interaction."""
from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import gzip
import hashlib
import io
import json
from pathlib import Path
import tarfile
from tempfile import TemporaryDirectory
import unittest

import verify_pg_archive as gate


def t(entries):
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode='w') as ar:
        for name, value in entries.items():
            m = tarfile.TarInfo(name)
            m.uid, m.gid = 70, 70
            m.mode = 0o644
            m.mtime = 1700000000
            if isinstance(value, tuple) and isinstance(value[1], dict):
                value, metadata = value
                for k, v in metadata.items():
                    setattr(m, k, v)
            if isinstance(value, str):
                m.type = tarfile.SYMTYPE
                m.linkname = value
                ar.addfile(m)
            elif isinstance(value, tuple):
                m.type = value[0]
                m.linkname = value[1]
                ar.addfile(m)
            else:
                m.size = len(value)
                ar.addfile(m, io.BytesIO(value))
    return data.getvalue()


def digest(raw):
    return "sha256:" + hashlib.sha256(raw).hexdigest()


def saved(path, entries, config, *, compressed=False, extra_top=None):
    layers = [t(entries)] + ([t(extra_top)] if extra_top else [])
    top = {"os": "linux", "architecture": "amd64", "rootfs": {
        "type": "layers", "diff_ids": list(map(digest, layers))},
        "config": config}
    data = json.dumps(top).encode()
    names = [f"layers/layer-{i}.tar" for i in range(len(layers))]
    with tarfile.open(path, 'w') as ar:
        blobs = {"manifest.json": json.dumps([{"Config": "cfg.json", "Layers": names}]).encode(),
                 "cfg.json": data}
        blobs.update(zip(names, [gzip.compress(x) if compressed else x for x in layers]))
        for label, contents in blobs.items():
            m = tarfile.TarInfo(label)
            m.size = len(contents)
            ar.addfile(m, io.BytesIO(contents))
    return digest(data)


class Fixture(unittest.TestCase):
    def test_archive(self):
        revision = "a" * 40
        config = {"Entrypoint": ["docker-entrypoint.sh"], "Cmd": ["postgres"]}
        candidate = {**config, "User": "70:70", "Labels": {
            "org.opencontainers.image.base.name": "docker.io/library/postgres:16-alpine",
            "org.opencontainers.image.base.digest": gate.BASE,
            "org.opencontainers.image.source": "https://github.com/hzjanuary/multi-agent-system",
            "org.opencontainers.image.revision": revision,
            "org.opencontainers.image.title": "Multi-Agent OS PostgreSQL 16 nonroot",
        }}
        shared = {gate.ENTRY: b"entry", "lib/apk/db/installed": b"apk_inventory",
                  "usr/bin/dummy": b"bin", "usr/bin/dummy2": (tarfile.LNKTYPE, "usr/bin/dummy")}
        before = {**shared, gate.GOSU: b"gosu example bytes", gate.SU_EXEC: "gosu"}
        after = {**shared, gate.PG_LICENSE: b"license"}
        with TemporaryDirectory() as tmp:
            p = Path(tmp)
            sid = saved(p / "before.tar", before, config, extra_top={"var/.wh.old": b""})
            gate.STOCK_IDS["amd64"] = sid
            gate.LICENSE_SHA = digest(b"license").split(":")[1]
            gate.ENTRY_SHA = digest(b"entry").split(":")[1]

            def verify(e, cfg, *, compression=False, check_id=None):
                cid = saved(p / "after.tar", e, cfg, compressed=compression)
                with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                    gate.verify(p / "before.tar", p / "after.tar", revision, "amd64", check_id or cid)

            verify(after, candidate, compression=True)
            with self.assertRaisesRegex(ValueError, "whiteout"):
                verify({**after, "usr/local/bin/.wh.gosu": b""}, candidate)
            with self.assertRaisesRegex(ValueError, "removed helper"):
                verify({**after, "usr/local/bin/misnamed": before[gate.GOSU]}, candidate)
            with self.assertRaisesRegex(ValueError, "metadata or bytes differ"):
                verify({**after, "usr/bin/dummy": b"changed"}, candidate)
            metadata_drift = (
                {"mode": 0o755}, {"uid": 71}, {"gid": 71}, {"mtime": 1700000001},
                {"pax_headers": {"SCHILY.xattr.user.proof": "fixture-xattr"}},
            )
            for change in metadata_drift:
                with self.subTest(change=change):
                    with self.assertRaisesRegex(ValueError, "stock filesystem metadata or bytes differ"):
                        verify({**after, "usr/bin/dummy": (b"bin", change)}, candidate)
            with self.assertRaisesRegex(ValueError, "stock filesystem metadata or bytes differ"):
                verify({**after, "usr/bin/dummy2": after["usr/bin/dummy"]}, candidate)
            with self.assertRaisesRegex(ValueError, "stock runtime config"):
                verify(after, {**deepcopy(candidate), "User": "0:0"})
            with self.assertRaisesRegex(ValueError, "actual Docker image ID"):
                verify(after, candidate, check_id="sha256:"+"b"*64)


    def test_diagnostic_remains_strict_and_has_no_raw_env(self):
        expected = {"Env": ["LANG=official-value"], "User": "70:70",
                    "Entrypoint": ["docker-entrypoint.sh"], "Cmd": ["postgres"]}
        observed = {**expected, "Env": ["LANG=sentinel-private-value", "UNEXPECTED_SENTINEL=do-not-log"],
                    "User": "70:70", "ArgsEscaped": True, "UnrecognizedSentinel": []}
        sink = io.StringIO()
        with redirect_stderr(sink), self.assertRaisesRegex(ValueError, "stock runtime config"):
            gate.compare_runtime_config(expected, observed, os_name="linux", architecture="amd64")
        log = sink.getvalue()
        for value in ("official-value", "sentinel-private-value", "UNEXPECTED_SENTINEL",
                      "do-not-log", "UnrecognizedSentinel"):
            self.assertNotIn(value, log)
        fields = json.loads(log)["differences"]
        self.assertNotIn("ArgsEscaped", fields)
        self.assertEqual(fields["Env"]["observed_items"]["unknown_count"], 1)
        self.assertEqual(fields["Env"]["observed_items"]["known"]["LANG"][0]["index"], 0)
        self.assertNotIn("User", fields)

    def test_legacy_marker_only_native_exact_exec_form(self):
        expected = {"Entrypoint": ["docker-entrypoint.sh"], "Cmd": ["postgres"]}
        compare = gate.compare_runtime_config
        for arch in ("amd64", "arm64"):
            for flag in (False, True):
                compare(expected, {**expected, "ArgsEscaped": flag},
                        os_name="linux", architecture=arch)
        bad = (
            ("windows", "amd64", {}),
            ("linux", "386", {}),
            ("linux", "amd64", {"Entrypoint": []}),
            ("linux", "amd64", {"Entrypoint": ["sh", "-c", "docker-entrypoint.sh"]}),
            ("linux", "amd64", {"Cmd": ["postgres", "-c", "some-setting"]}),
            ("linux", "amd64", {"Cmd": ["not-postgres"]}),
            ("linux", "amd64", {"Env": ["UNRELATED=safe-fixture"]}),
            ("linux", "amd64", {"ArgsEscaped": "true"}),
            ("linux", "amd64", {"ArgsEscaped": 1}),
            ("linux", "amd64", {"ArgsEscaped": None}),
        )
        for os_name, arch, changes in bad:
            with self.subTest(os_name=os_name, arch=arch, changes=changes):
                with redirect_stderr(io.StringIO()), self.assertRaisesRegex(ValueError, "stock runtime config"):
                    compare(expected, {**expected, "ArgsEscaped": True, **changes},
                            os_name=os_name, architecture=arch)
        with redirect_stderr(io.StringIO()), self.assertRaisesRegex(ValueError, "stock runtime config"):
            invalid = {**expected, "ArgsEscaped": "true"}
            compare(invalid, invalid, os_name="linux", architecture="amd64")


if __name__ == "__main__":
    unittest.main()
