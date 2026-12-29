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

"""Writes PROVENANCE.json for a Kotlin SDK release, or checks its assets.

    release_assets.py provenance [--dev] <assets dir> <version> <commit> [sourceBranch=…] [sourceUpstreamURL=…] [name=value ...]
    release_assets.py check [--dev] <assets dir> <version> <commit> [sourceBranch=…] [sourceUpstreamURL=…]

A release is <upstream>-spiral.<n> and has the libraries of armeabi-v7a, arm64-v8a and x86_64, no more and no fewer. A
development cut is <upstream>-spiral.<n>-dev and has arm64-v8a only; it is never published, so both commands refuse its
version unless --dev says that a development cut is meant, and with --dev they refuse a release's. PROVENANCE.json names
the architectures the AAR has ("architectures"). The cuts made before it did have 32-bit x86 too and are checked for that.

sourceBranch and sourceUpstreamURL name where the commit lives (default: spiral/main of the public fork);
componentsCommit, the commit of this repository the assets were built from, is written and checked when given. Every
other name=value goes under "build".

`check` reads the files only, so it also runs on assets downloaded from GitHub.
It prints every problem it finds and exits 1 if there is one.
"""

import hashlib
import io
import json
import os
import re
import struct
import sys
import zipfile
from pathlib import Path

GROUP = "org.matrix.rustcomponents"
MODULE = "sdk-android"
LIBRARY = "libmatrix_sdk_ffi.so"
SOURCE_URL = "https://github.com/spiral-group/matrix-rust-sdk.git"
SOURCE_BRANCH = "spiral/main"
SOURCE_KEYS = ("sourceBranch", "sourceUpstreamURL", "componentsCommit")


RELEASE_VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+-spiral\.[0-9]+")
DEV_VERSION = re.compile(RELEASE_VERSION.pattern + "-dev")


def version_problem(version, dev):
    """Why the version isn't one of the kind asked for, or None."""
    if (DEV_VERSION if dev else RELEASE_VERSION).fullmatch(version):
        return None
    if DEV_VERSION.fullmatch(version):
        return f"{version} is a development cut: it lacks architectures and is never published (--dev checks it as one)"
    return f"{version} is not <upstream>-spiral.<n>{'-dev' if dev else ''}"


def source(extra):
    """The source fields given among name=value arguments, with the public fork's as defaults, and the rest."""
    given = dict(item.split("=", 1) for item in extra)
    found = {"sourceBranch": SOURCE_BRANCH, "sourceUpstreamURL": SOURCE_URL}
    found.update({key: given.pop(key) for key in SOURCE_KEYS if key in given})  # componentsCommit has no default
    return found, given


# ABI -> (ELF class, e_machine)
ABIS = {
    "arm64-v8a": (2, 183),
    "armeabi-v7a": (1, 40),
    "x86": (1, 3),
    "x86_64": (2, 62),
}
RELEASE_ABIS = {"arm64-v8a", "armeabi-v7a", "x86_64"}
DEV_ABIS = {"arm64-v8a"}
OLD_ABIS = RELEASE_ABIS | {"x86"}  # the cuts whose PROVENANCE.json doesn't name the architectures
PAGE_SIZE_64 = 0x4000
CHECKSUMS = ("md5", "sha1", "sha256", "sha512")
# What a build that isn't remapped leaves behind, on macOS and on Linux.
PRIVATE_PATHS = re.compile(
    rb"/Users/[^/\0]{1,40}|/private/(?:tmp|var)|/var/folders/|/home/[^/\0]{1,40}/\.(?:cargo|rustup)"
)


def digest(path, algorithm="sha256"):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, algorithm).hexdigest()


def asset_names(version):
    base = f"{MODULE}-{version}"
    return [f"{base}.aar", f"{base}.module", f"{base}.pom", f"{base}-sources.jar"]


def private_paths(data):
    found = set(PRIVATE_PATHS.findall(data))
    home = os.environ.get("HOME", "").encode()
    if len(home) > 1 and home in data:
        found.add(home)
    return sorted(path.decode(errors="replace") for path in found)


def elf_problems(name, data, abi):
    if data[:4] != b"\x7fELF":
        return [f"{name}: not an ELF file"]
    bits64 = data[4] == 2
    if bits64:
        machine, phoff = struct.unpack_from("<H12xQ", data, 18)
        phentsize, phnum = struct.unpack_from("<HH", data, 54)
    else:
        machine, phoff = struct.unpack_from("<H8xI", data, 18)
        phentsize, phnum = struct.unpack_from("<HH", data, 42)
    problems = []
    if (data[4], machine) != ABIS[abi]:
        problems.append(f"{name}: ELF class {data[4]}, machine {machine} is not {abi}")
    build_id = False
    loads = 0
    for index in range(phnum):
        offset = phoff + index * phentsize
        kind = struct.unpack_from("<I", data, offset)[0]
        if bits64:
            align = struct.unpack_from("<Q", data, offset + 48)[0]
            start, size = struct.unpack_from("<Q", data, offset + 8)[0], struct.unpack_from("<Q", data, offset + 32)[0]
        else:
            align = struct.unpack_from("<I", data, offset + 28)[0]
            start, size = struct.unpack_from("<I", data, offset + 4)[0], struct.unpack_from("<I", data, offset + 16)[0]
        if kind == 1:  # PT_LOAD
            loads += 1
            if bits64 and align % PAGE_SIZE_64:
                problems.append(f"{name}: a segment is aligned to {align:#x}, not 16 KB")
        elif kind == 4:  # PT_NOTE
            build_id |= b"\x03\0\0\0GNU\0" in data[start : start + size]
    if not loads:
        problems.append(f"{name}: no loadable segment")
    if not build_id:
        problems.append(f"{name}: no build id")
    return problems


def aar_libraries(aar):
    return {name for name in aar.namelist() if name.startswith("jni/") and not name.endswith("/")}


def aar_architectures(path):
    with zipfile.ZipFile(path) as aar:
        return sorted({name.split("/")[1] for name in aar_libraries(aar)})


def aar_problems(path, commit, abis):
    problems = []
    with zipfile.ZipFile(path) as aar:
        libraries = aar_libraries(aar)
        expected = {f"jni/{abi}/{LIBRARY}" for abi in abis}
        problems += [f"{path.name}: {name} is missing" for name in sorted(expected - libraries)]
        problems += [f"{path.name}: {name} is not expected" for name in sorted(libraries - expected)]
        for abi in sorted(abis):
            name = f"jni/{abi}/{LIBRARY}"
            if name in libraries:
                data = aar.read(name)
                problems += elf_problems(name, data, abi)
                # Gone when the build assumes the AES instructions, which
                # arm64-v8a doesn't promise.
                if abi == "arm64-v8a" and b"/backends/fixslice/" not in data:
                    problems.append(f"{name}: has no software AES")
                # vergen writes the short SHA, which the linker may join to other strings.
                if commit[:7].encode() not in data:
                    problems.append(f"{name}: doesn't name the commit {commit[:9]}")
    return problems


def archive_path_problems(name, data):
    """Private paths in a file, and in the files of an archive."""
    problems = [f"{name}: {path}" for path in private_paths(data)]
    if zipfile.is_zipfile(io.BytesIO(data)):
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for entry in archive.namelist():
                problems += archive_path_problems(f"{name}!{entry}", archive.read(entry))
    return problems


def module_problems(path, version, assets):
    module = json.loads(path.read_text())
    component = module["component"]
    problems = []
    coordinates = (component["group"], component["module"], component["version"])
    if coordinates != (GROUP, MODULE, version):
        problems.append(f"{path.name}: describes {':'.join(coordinates)}")
    files = [file for variant in module["variants"] for file in variant.get("files", [])]
    if not any(file["url"] == f"{MODULE}-{version}.aar" for file in files):
        problems.append(f"{path.name}: names no AAR")
    for file in files:
        named = assets / file["url"]
        if not named.is_file():
            problems.append(f"{path.name}: names {file['url']}, which is missing")
        elif (file["size"], file["sha256"]) != (named.stat().st_size, digest(named)):
            problems.append(f"{path.name}: size or sha256 of {file['url']} differs")
    return problems


def provenance_problems(path, provenance, version, commit, assets, sources, abis):
    problems = []
    if "architectures" in provenance and provenance["architectures"] != sorted(abis):
        problems.append(f"{path.name}: architectures is {provenance['architectures']!r}, not {sorted(abis)!r}")
    for key, expected in (
        ("packageVersion", version),
        ("sourceCommit", commit),
        *((key, value) for key, value in sources.items()),
        ("artifactName", f"{MODULE}-{version}.aar"),
    ):
        if provenance.get(key) != expected:
            problems.append(f"{path.name}: {key} is {provenance.get(key)!r}, not {expected!r}")
    recorded = provenance.get("artifacts", {})
    for name in asset_names(version):
        if (assets / name).is_file() and recorded.get(name) != digest(assets / name):
            problems.append(f"{path.name}: sha256 of {name} differs")
    if provenance.get("artifactSHA256") != recorded.get(f"{MODULE}-{version}.aar"):
        problems.append(f"{path.name}: artifactSHA256 is not the AAR's")
    return problems


def check(assets, version, commit, extra, dev):
    sources, unknown = source(extra)
    if unknown:
        print(f"check takes only {', '.join(SOURCE_KEYS)}, not {', '.join(unknown)}", file=sys.stderr)
        return 2
    names = asset_names(version)
    allowed = {"PROVENANCE.json"} | set(names) | {f"{name}.{a}" for name in names for a in CHECKSUMS}
    present = {path.name for path in assets.iterdir()}
    problems = [f"{name} is missing" for name in sorted(allowed - present)]
    problems += [f"{name} is not expected" for name in sorted(present - allowed)]
    for name in names:
        path = assets / name
        if not path.is_file():
            continue
        for algorithm in CHECKSUMS:
            companion = assets / f"{name}.{algorithm}"
            if companion.is_file() and companion.read_text().strip() != digest(path, algorithm):
                problems.append(f"{companion.name} differs")
        problems += archive_path_problems(name, path.read_bytes())
    aar, module, *_ = (assets / name for name in names)
    record = assets / "PROVENANCE.json"
    provenance = json.loads(record.read_text()) if record.is_file() else None
    abis = DEV_ABIS if dev else RELEASE_ABIS
    if not dev and provenance is not None and "architectures" not in provenance:
        abis = OLD_ABIS
    if aar.is_file():
        problems += aar_problems(aar, commit, abis)
    if module.is_file():
        problems += module_problems(module, version, assets)
    if provenance is not None:
        problems += archive_path_problems(record.name, record.read_bytes())
        problems += provenance_problems(record, provenance, version, commit, assets, sources, abis)
    for problem in problems:
        print(f"PROBLEM {problem}")
    print(f"{len(problems)} problems in {assets}" + (", a development cut: not for publication" if dev else ""))
    return 1 if problems else 0


def write_provenance(assets, version, commit, extra):
    artifacts = {name: digest(assets / name) for name in asset_names(version)}
    sources, build = source(extra)
    provenance = {
        "architectures": aar_architectures(assets / f"{MODULE}-{version}.aar"),
        "artifactName": f"{MODULE}-{version}.aar",
        "artifactSHA256": artifacts[f"{MODULE}-{version}.aar"],
        "artifacts": artifacts,
        "build": build,
        "packageVersion": version,
        "sourceCommit": commit,
        **sources,
    }
    text = json.dumps(provenance, indent=2, sort_keys=True) + "\n"
    (assets / "PROVENANCE.json").write_text(text)
    return 0


def main(arguments):
    dev = "--dev" in arguments[1:2]
    if dev:
        del arguments[1]
    if len(arguments) < 4 or arguments[0] not in ("provenance", "check"):
        print(__doc__, file=sys.stderr)
        return 2
    command, assets, version, commit, *extra = arguments
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        print(f"{commit} is not a full commit SHA", file=sys.stderr)
        return 2
    problem = version_problem(version, dev)
    if problem:
        print(f"error: {problem}", file=sys.stderr)
        return 2
    if command == "check":
        return check(Path(assets), version, commit, extra, dev)
    return write_provenance(Path(assets), version, commit, extra)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
