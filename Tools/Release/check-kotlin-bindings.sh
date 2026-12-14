#!/bin/bash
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

# Compiles the Kotlin bindings of an SDK checkout on this machine, without the NDK or an Android build: a Kotlin name clash in an FFI
# change (`SpiralFeedViewValue::List` shadowing `kotlin.collections.List`, 2026-12-02) fails here in minutes, not in a release build.
#
#   Tools/Release/check-kotlin-bindings.sh [--no-build] <SDK checkout>
#
# 1. builds matrix-sdk-ffi for the host (debug; skipped with --no-build, which takes the library already built);
# 2. generates the Kotlin bindings from that library with the checkout's uniffi-bindgen, as the I2 lane did (2026-12-03);
# 3. compiles them with the Kotlin compiler and the libraries this repository's AAR is built with (buildSrc's Dependencies.kt),
#    straight from Gradle's cache, against android.jar.
# Prints `kotlin bindings: ok (<n> files, Kotlin <v>)` and exits 0, or the compiler's errors and exits 1; a missing tool or jar is
# named with what to do (exit 2). Pushes nothing, changes nothing in the SDK checkout but its target folder.
#
# Environment: CARGO_TARGET_DIR (default <SDK checkout>/target), SPIRAL_CARGO_JOBS (default 6), SPIRAL_KOTLIN_VERSION (default
# Dependencies.kt's), JAVA_HOME (default a JDK 17), ANDROID_HOME (default ~/Library/Android/sdk), SPIRAL_BINDINGS_OUT (default
# build/kotlin-bindings-check of this repository), GRADLE_USER_HOME (default ~/.gradle).

set -euo pipefail

fail() { echo "error: $*" >&2; exit 2; }
usage() { sed -n 19,19p "$0" | sed 's/^# *//' >&2; exit 2; }

build=1
[ "${1:-}" = --no-build ] && { build=; shift; }
[ $# = 1 ] || usage
sdk=$(cd "$1" 2>/dev/null && pwd) || fail "no SDK checkout at $1"
[ -f "$sdk/bindings/matrix-sdk-ffi/Cargo.toml" ] || fail "$sdk is not a matrix-rust-sdk checkout (no bindings/matrix-sdk-ffi)"
here=$(cd "$(dirname "$0")/../.." && pwd)
out=${SPIRAL_BINDINGS_OUT:-$here/build/kotlin-bindings-check}
jobs=${SPIRAL_CARGO_JOBS:-6}
target=${CARGO_TARGET_DIR:-$sdk/target}

# The versions this repository's AAR compiles the bindings with
deps=$here/buildSrc/src/main/kotlin/Dependencies.kt
version() { sed -n "s/.*const val $1 = \"\\([^\"]*\\)\".*/\\1/p" "$deps" | head -1; }
kotlin=${SPIRAL_KOTLIN_VERSION:-$(version kotlin)}
[ -n "$kotlin" ] || fail "no Kotlin version in $deps; set SPIRAL_KOTLIN_VERSION"

case "$(uname -s)" in
    Darwin) library=$target/debug/libmatrix_sdk_ffi.dylib ;;
    *) library=$target/debug/libmatrix_sdk_ffi.so ;;
esac

cd "$sdk"
if [ -n "$build" ]; then
    command -v cargo >/dev/null || fail "no cargo on PATH"
    echo "building matrix-sdk-ffi for the host in $sdk ($(git rev-parse --short HEAD 2>/dev/null || echo 'no git'))"
    nice -n 10 cargo build -q -j "$jobs" -p matrix-sdk-ffi || fail "the host build of matrix-sdk-ffi failed (its errors are above)"
fi
[ -f "$library" ] || fail "no $library: run without --no-build"

rm -rf "$out/kotlin" "$out/classes"
mkdir -p "$out/kotlin"
nice -n 10 cargo run -q -j "$jobs" -p uniffi-bindgen -- generate --library "$library" --language kotlin --out-dir "$out/kotlin" >/dev/null \
    || fail "uniffi-bindgen could not generate the Kotlin bindings (its errors are above)"
sources=()
while IFS= read -r f; do sources+=("$f"); done < <(find "$out/kotlin" -name '*.kt' | sort)
[ ${#sources[@]} -gt 0 ] || fail "uniffi-bindgen wrote no Kotlin file into $out/kotlin"

# The compiler and the libraries, with what they depend on, from Gradle's cache (the POMs name them)
# (a file, not $(…): macOS's bash 3.2 can't read a heredoc inside a command substitution)
python3 -I - "${GRADLE_USER_HOME:-$HOME/.gradle}/caches/modules-2/files-2.1" "$kotlin" \
    "$(version coroutines)" "$(version jna)" "$(version annotations)" >"$out/classpaths" <<'PY' || exit 2
import glob, os, sys
import xml.etree.ElementTree as ET
cache, kotlin, coroutines, jna, annotations = sys.argv[1:]
NS = '{http://maven.apache.org/POM/4.0.0}'

def files(group, artifact, version, ext):
    return sorted(f for f in glob.glob(f'{cache}/{group}/{artifact}/{version}/*/{artifact}-{version}.{ext}'))

def jar(group, artifact, version, required):
    found = files(group, artifact, version, 'jar')
    if not found and not required:
        # A POM-only module (kotlin-stdlib-common), or one only another platform needs
        return None
    if not found:
        sys.exit(f'error: {group}:{artifact}:{version} is not in the Gradle cache ({cache}); build this repository or the app once')
    return found[0]

def closure(roots):
    """The jars of [roots] and of what their POMs need at run time; the first version met of an artifact wins."""
    seen, jars, todo = set(), [], [(*root, True) for root in roots]
    while todo:
        group, artifact, version, required = todo.pop(0)
        if (group, artifact) in seen:
            continue
        seen.add((group, artifact))
        found = jar(group, artifact, version, required)
        if found:
            jars.append(found)
        for pom in files(group, artifact, version, 'pom')[:1]:
            for dep in ET.parse(pom).getroot().iter(NS + 'dependency'):
                get = lambda name: (dep.findtext(NS + name) or '').strip()
                if get('scope') in ('test', 'provided', 'system') or get('optional') == 'true':
                    continue
                if get('groupId') and get('artifactId') and get('version') and '$' not in get('version'):
                    todo.append((get('groupId'), get('artifactId'), get('version'), False))
    return jars

compiler = closure([('org.jetbrains.kotlin', 'kotlin-compiler-embeddable', kotlin)])
# What the bindings import: the AAR's dependencies (Dependencies.kt), the JVM jars of them
libraries = closure([
    ('org.jetbrains.kotlin', 'kotlin-stdlib', kotlin),
    ('org.jetbrains.kotlinx', 'kotlinx-coroutines-core-jvm', coroutines),
    ('net.java.dev.jna', 'jna', jna),
    ('androidx.annotation', 'annotation-jvm', annotations),
])
print(os.pathsep.join(compiler))
print(os.pathsep.join(libraries))
PY
compiler_cp=$(sed -n 1p "$out/classpaths")
library_cp=$(sed -n 2p "$out/classpaths")

android=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}
[ -d "$android/platforms" ] || fail "no $android/platforms; set ANDROID_HOME"
android_jar=$(find "$android/platforms" -maxdepth 2 -name android.jar 2>/dev/null | sort -V | tail -1 || true)
[ -n "$android_jar" ] || fail "no android.jar under $android/platforms; set ANDROID_HOME"

if [ -z "${JAVA_HOME:-}" ] && [ -x /usr/libexec/java_home ]; then JAVA_HOME=$(/usr/libexec/java_home -v 17 2>/dev/null || true); fi
java=${JAVA_HOME:+$JAVA_HOME/bin/}java
# macOS's /usr/bin/java is a stub that is there without a JDK: it has to run
"$java" -version >/dev/null 2>&1 || fail "no JDK 17 ($java does not run): set JAVA_HOME"

echo "compiling ${#sources[@]} files with Kotlin $kotlin against $(basename "$(dirname "$android_jar")")"
log=$out/kotlinc.log
if ! "$java" -Xmx6g -cp "$compiler_cp" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler -no-stdlib -no-reflect -jvm-target 17 \
    -cp "$library_cp:$android_jar" -d "$out/classes" "${sources[@]}" >"$log" 2>&1; then
    # Nothing to show (a compiler crash) or more than 20 lines (head closes the pipe): either way the FAIL line follows
    { grep -E '^e: |: error: |^error: ' "$log" || true; } | head -20 >&2
    echo "kotlin bindings: FAIL, the compiler's whole output in $log" >&2
    exit 1
fi
echo "kotlin bindings: ok (${#sources[@]} files, Kotlin $kotlin)"
