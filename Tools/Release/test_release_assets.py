#!/usr/bin/env python3
# Copyright 2026 the Spiral authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""Tests release_assets.py on small stand-in assets: which architectures and which versions it takes.

    test_release_assets.py                                                   runs the tests
    test_release_assets.py library <abi> <commit> <file>                     writes a stand-in library
    test_release_assets.py assets <version> <jniLibs dir> <kotlin dir> <dir> writes the assets Gradle would, from those

The last two are for test_dist.sh, whose stand-in build runs the real release_assets.py on them.
"""

import contextlib
import hashlib
import io
import json
import struct
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True
import release_assets  # noqa: E402

COMMIT = "0123456789abcdef0123456789abcdef01234567"
RELEASE = "1.0.0-spiral.5"
DEV = RELEASE + "-dev"
THREE = ("arm64-v8a", "armeabi-v7a", "x86_64")


def library(abi, commit):
    """An ELF file with one 16 KB aligned segment, a build id, the software AES and the commit, as `check` wants."""
    bits, machine = release_assets.ABIS[abi]
    note = b"\x04\0\0\0\x14\0\0\0\x03\0\0\0GNU\0" + bytes(20)
    ident = b"\x7fELF" + bytes((bits, 1, 1)) + bytes(9)
    if bits == 2:
        start = 64 + 2 * 56
        header = ident + struct.pack("<HHIQQQIHHHHHH", 3, machine, 1, 0, 64, 0, 0, 64, 56, 2, 0, 0, 0)
        segments = struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, start, start, 0x4000)
        segments += struct.pack("<IIQQQQQQ", 4, 4, start, start, start, len(note), len(note), 4)
    else:
        start = 52 + 2 * 32
        header = ident + struct.pack("<HHIIIIIHHHHHH", 3, machine, 1, 0, 52, 0, 0, 52, 32, 2, 0, 0, 0)
        segments = struct.pack("<IIIIIIII", 1, 0, 0, 0, start, start, 5, 0x1000)
        segments += struct.pack("<IIIIIIII", 4, start, start, start, len(note), len(note), 4, 4)
    return header + segments + note + b"/backends/fixslice/ " + commit[:9].encode()


def write_assets(assets, version, libraries, kotlin=b"bindings"):
    """The four files of a release and their checksums; `libraries` is ABI -> bytes."""
    assets.mkdir(parents=True, exist_ok=True)
    aar, module, pom, sources = (assets / name for name in release_assets.asset_names(version))
    for path, entries in (
        (aar, {f"jni/{abi}/{release_assets.LIBRARY}": data for abi, data in libraries.items()}),
        (sources, {"Sdk.kt": kotlin}),
    ):
        with zipfile.ZipFile(path, "w") as archive:
            for name, data in entries.items():
                archive.writestr(zipfile.ZipInfo(name), data)
    pom.write_text(f"<version>{version}</version>")
    file = {"url": aar.name, "size": aar.stat().st_size, "sha256": release_assets.digest(aar)}
    component = {"group": release_assets.GROUP, "module": release_assets.MODULE, "version": version}
    module.write_text(json.dumps({"component": component, "variants": [{"files": [file]}]}))
    write_checksums(assets, version)


def write_checksums(assets, version):
    for name in release_assets.asset_names(version):
        for algorithm in release_assets.CHECKSUMS:
            (assets / f"{name}.{algorithm}").write_text(hashlib.new(algorithm, (assets / name).read_bytes()).hexdigest())


class Cuts(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.assets = Path(folder.name) / "assets"

    def run_tool(self, command, version, *options):
        """The exit code and everything the tool said."""
        said = io.StringIO()
        with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
            code = release_assets.main([command, *options, str(self.assets), version, COMMIT])
        return code, said.getvalue()

    def cut(self, version, abis, *options):
        write_assets(self.assets, version, {abi: library(abi, COMMIT) for abi in abis})
        self.assertEqual(self.run_tool("provenance", version, *options), (0, ""))

    def edit_provenance(self, edit):
        path = self.assets / "PROVENANCE.json"
        provenance = json.loads(path.read_text())
        edit(provenance)
        path.write_text(json.dumps(provenance))

    def assert_refused(self, result, *reasons):
        code, said = result
        self.assertNotEqual(code, 0, said)
        for reason in reasons:
            self.assertIn(reason, said)

    def test_a_release_has_three_architectures_and_names_them(self):
        self.cut(RELEASE, THREE)
        provenance = json.loads((self.assets / "PROVENANCE.json").read_text())
        self.assertEqual(provenance["architectures"], list(THREE))
        code, said = self.run_tool("check", RELEASE)
        self.assertEqual(code, 0, said)

    def test_a_release_with_a_fourth_architecture_fails(self):
        self.cut(RELEASE, (*THREE, "x86"))
        self.assert_refused(self.run_tool("check", RELEASE), "jni/x86/libmatrix_sdk_ffi.so is not expected", "architectures is")

    def test_a_release_that_lacks_an_architecture_fails(self):
        for missing in THREE:
            with self.subTest(missing=missing):
                self.cut(RELEASE, [abi for abi in THREE if abi != missing])
                self.assert_refused(self.run_tool("check", RELEASE), f"jni/{missing}/libmatrix_sdk_ffi.so is missing")

    def test_the_architectures_named_are_the_aars(self):
        self.cut(RELEASE, THREE)
        self.edit_provenance(lambda provenance: provenance.update(architectures=["arm64-v8a"]))
        self.assert_refused(self.run_tool("check", RELEASE), "PROVENANCE.json: architectures is ['arm64-v8a']")

    def test_an_older_cut_has_four_architectures_and_names_none(self):
        self.cut(RELEASE, (*THREE, "x86"))
        self.edit_provenance(lambda provenance: provenance.pop("architectures"))
        code, said = self.run_tool("check", RELEASE)
        self.assertEqual(code, 0, said)
        # Leaving the record out is no way around the three.
        self.cut(RELEASE, ["arm64-v8a"])
        self.edit_provenance(lambda provenance: provenance.pop("architectures"))
        self.assert_refused(self.run_tool("check", RELEASE), "jni/x86_64/libmatrix_sdk_ffi.so is missing")

    def test_a_dev_cut_is_checked_only_as_one(self):
        self.cut(DEV, ["arm64-v8a"], "--dev")
        provenance = json.loads((self.assets / "PROVENANCE.json").read_text())
        self.assertEqual(provenance["architectures"], ["arm64-v8a"])
        code, said = self.run_tool("check", DEV, "--dev")
        self.assertEqual(code, 0, said)
        self.assertIn("not for publication", said)
        self.assert_refused(self.run_tool("check", DEV), "is a development cut", "never published")

    def test_a_dev_version_is_refused_whatever_it_holds(self):
        self.cut(DEV, THREE, "--dev")
        self.assert_refused(self.run_tool("provenance", DEV), "is a development cut")
        self.assert_refused(self.run_tool("check", DEV), "is a development cut")
        self.assert_refused(self.run_tool("check", DEV, "--dev"), "jni/x86_64/libmatrix_sdk_ffi.so is not expected")

    def test_dev_takes_no_release(self):
        self.cut(RELEASE, THREE)
        self.assert_refused(self.run_tool("check", RELEASE, "--dev"), "is not <upstream>-spiral.<n>-dev")
        self.assert_refused(self.run_tool("provenance", RELEASE, "--dev"), "is not <upstream>-spiral.<n>-dev")

    def test_a_version_of_neither_kind_is_refused(self):
        for version in ("1.0.0", "1.0.0-spiral.5-DEV", "1.0.0-spiral.5-dev.1", "1.0.0-spiral.5-dev\n"):
            for options in ((), ("--dev",)):
                with self.subTest(version=version, options=options):
                    self.assert_refused(self.run_tool("check", version, *options), "is not <upstream>-spiral.<n>")

    def test_a_dev_cut_renamed_to_the_release_fails(self):
        self.cut(DEV, ["arm64-v8a"], "--dev")
        for path in list(self.assets.iterdir()):
            path.rename(self.assets / path.name.replace(DEV, RELEASE))
        self.assert_refused(
            self.run_tool("check", RELEASE),
            "jni/armeabi-v7a/libmatrix_sdk_ffi.so is missing",
            "jni/x86_64/libmatrix_sdk_ffi.so is missing",
            f"packageVersion is '{DEV}'",
            f"describes org.matrix.rustcomponents:sdk-android:{DEV}",
        )
        # Even when every name inside is changed too, the architectures give it away.
        write_assets(self.assets, RELEASE, {"arm64-v8a": library("arm64-v8a", COMMIT)})
        self.run_tool("provenance", RELEASE)
        self.assert_refused(self.run_tool("check", RELEASE), "jni/x86_64/libmatrix_sdk_ffi.so is missing")


def main(arguments):
    if arguments[:1] == ["library"]:
        abi, commit, path = arguments[1:]
        Path(path).write_bytes(library(abi, commit))
    elif arguments[:1] == ["assets"]:
        version, libraries, kotlin, assets = arguments[1:]
        found = {path.parent.name: path.read_bytes() for path in sorted(Path(libraries).glob("*/*.so"))}
        write_assets(Path(assets), version, found, b"".join(p.read_bytes() for p in sorted(Path(kotlin).rglob("*.kt"))))
    else:
        unittest.main()


if __name__ == "__main__":
    main(sys.argv[1:])
