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

# Builds the assets of a Kotlin SDK release, or of a cut for daily development. Local only: it pushes nothing.
#
#   RUSTUP_TOOLCHAIN=<the Swift release's> ANDROID_NDK_HOME=… [SPIRAL_SDK_SOURCE_URL=…] [SPIRAL_SDK_SOURCE_BRANCH=…] \
#       Tools/Release/build-release.sh [--dev] [--replace] [--allow-dirty] <version> <SDK checkout>
#
# A release, <upstream>-spiral.<n>, has armeabi-v7a, arm64-v8a and x86_64: anything a person installs is built with one.
# With --dev it builds <upstream>-spiral.<n>-dev, arm64-v8a only and otherwise the same (profile, features, toolchain,
# checks), in less than half the time: for the development builds of the app, which take arm64 only. It can't be published:
# release_assets.py and dist.sh refuse its version, and a release is always built anew, never made from it.
#
# PROVENANCE.json names the checkout's branch, or SPIRAL_SDK_SOURCE_BRANCH when set: any checkout, detached or on another
# branch, at exactly that branch's commit (a branch is checked out in one worktree only, and spiral/main is the iOS session's),
# and SPIRAL_SDK_SOURCE_URL (default: the public fork) as the source, and
# this working copy's commit as componentsCommit. A working copy with changes is refused, unless --allow-dirty (then the
# commit is recorded with "-dirty").
#
# It lives in Tools/Release of matrix-rust-components-kotlin and leaves
#   build/release-assets   what the GitHub release carries (never a --dev cut)
#   build/debuginfo        one libmatrix_sdk_ffi.so.debug per ABI, kept private
#   build/dist/sdk-<version>  the same assets, added to the SDK repository every Android checkout builds from (AD67);
#                          the versions already there stay. A version that is there already is refused, unless --replace.
# and, in the working copy, the version stamp, the generated Kotlin and PROVENANCE.json, to commit. A --dev cut adds to
# build/dist only: what it makes on the way is in build/dev, and the working copy's files, build/release-assets and
# build/debuginfo stay as they are.

set -euo pipefail

NDK_VERSION=29.0.14206865
PROFILE=small-release-stripped
LIBRARY=libmatrix_sdk_ffi.so

fail() { echo "error: $*" >&2; exit 1; }

# <ABI>:<Rust target>; the bindings are generated from the last one, the same in both kinds of cut.
RELEASE_TARGETS="x86_64:x86_64-linux-android armeabi-v7a:armv7-linux-androideabi arm64-v8a:aarch64-linux-android"
DEV_TARGETS="arm64-v8a:aarch64-linux-android"

dev=no
replace=no
allow_dirty=no
while [ $# -gt 0 ]; do
    case "$1" in
        --dev) dev=yes; shift ;;
        --replace) replace=yes; shift ;;
        --allow-dirty) allow_dirty=yes; shift ;;
        --*) fail "unknown option $1" ;;
        *) break ;;
    esac
done
[ $# -eq 2 ] || fail "usage: $0 [--dev] [--replace] [--allow-dirty] <version> <SDK checkout>"
version=$1
sdk=$(cd "$2" && pwd -P)
tools=$(cd "$(dirname "$0")" && pwd -P)
root=$(cd "$tools/../.." && pwd -P)
# shellcheck source=dist.sh
. "$tools/dist.sh"

if [ "$dev" = yes ]; then
    dist_is_dev_version "$version" || fail "$version is not <upstream>-spiral.<n>-dev, as a --dev cut is named"
    targets=$DEV_TARGETS module=$root/build/dev/src debuginfo=$root/build/dev/debuginfo assets=$root/build/dev/assets
    asset_options=--dev
else
    dist_is_dev_version "$version" && fail "$version is a development cut: pass --dev, or drop -dev for a release"
    dist_is_release_version "$version" || fail "$version is not <upstream>-spiral.<n>"
    targets=$RELEASE_TARGETS module=$root/sdk/sdk-android/src/main debuginfo=$root/build/debuginfo assets=$root/build/release-assets
    asset_options=
fi
[ -z "$(git -C "$sdk" status --porcelain)" ] || fail "$sdk has changes"
[ -n "${RUSTUP_TOOLCHAIN:-}" ] || fail "set RUSTUP_TOOLCHAIN to the toolchain of the Swift release"
[ -z "${RUSTFLAGS+set}${CARGO_ENCODED_RUSTFLAGS+set}" ] || fail "unset RUSTFLAGS: it would drop the path remapping"
grep -q "^Pkg.Revision = $NDK_VERSION$" "${ANDROID_NDK_HOME:?}/source.properties" || fail "ANDROID_NDK_HOME is not NDK $NDK_VERSION"
dist_refuse_existing "$root" "$version" "$replace" || exit 1
commit=$(git -C "$sdk" rev-parse HEAD)
components_commit=$(git -C "$root" rev-parse HEAD)
if [ -n "$(git -C "$root" status --porcelain)" ]; then
    [ "$allow_dirty" = yes ] || fail "$root has changes: commit them (the release is built from its files), or pass --allow-dirty"
    components_commit=$components_commit-dirty
fi
# Where the commit lives, as PROVENANCE.json says it: the checkout's branch, and the repository it is (or will be) in.
if [ -n "${SPIRAL_SDK_SOURCE_BRANCH:-}" ]; then
    branch=$SPIRAL_SDK_SOURCE_BRANCH
    [ "$(git -C "$sdk" rev-parse -q --verify "refs/heads/$branch^{commit}")" = "$commit" ] \
        || fail "$sdk is not at the commit of its branch $branch"
else
    branch=$(git -C "$sdk" symbolic-ref --short -q HEAD) || fail "$sdk is on no branch; PROVENANCE.json names one"
fi
source_url=${SPIRAL_SDK_SOURCE_URL:-https://github.com/spiral-group/matrix-rust-sdk.git}
bin=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)

# Nothing of an earlier build may end up in this one.
rm -rf "$module/jniLibs" "$module/kotlin" "$debuginfo"
mkdir -p "$module"
# One target at a time: without --only-target the xtask builds 32-bit x86 too, which no app of ours takes.
for target in $targets; do
    (cd "$sdk" && cargo xtask kotlin build-android-library \
        --package full-sdk --profile "$PROFILE" --only-target "${target#*:}" --src-dir "$module")
done
git -C "$sdk" diff --quiet || fail "the build changed $sdk (Cargo.lock?)"

# cargo-ndk copies every .so it finds in the target directory.
find "$module/jniLibs" -type f ! -name "$LIBRARY" -delete
for target in $targets; do
    abi=${target%%:*}
    library=$module/jniLibs/$abi/$LIBRARY
    mkdir -p "$debuginfo/$abi"
    "$bin/llvm-objcopy" --only-keep-debug "$library" "$debuginfo/$abi/$LIBRARY.debug"
    "$bin/llvm-objcopy" --strip-debug --strip-unneeded "$library"
    (cd "$debuginfo/$abi" && "$bin/llvm-objcopy" --add-gnu-debuglink="$LIBRARY.debug" "$library")
done

# Upstream's script: stamps the version, publishes to build/dist, flattens it
# into build/release-assets and writes the checksum files. It empties build/dist
# first, which here is every Android checkout's SDK repository, so it runs in a
# clone of this working copy (dist.sh).
if [ "$dev" = yes ]; then dist_stage_dev "$root" "$version"; else dist_stage_release "$root" "$version"; fi

python3 -I "$tools/release_assets.py" provenance $asset_options "$assets" "$version" "$commit" \
    "sourceBranch=$branch" "sourceUpstreamURL=$source_url" "componentsCommit=$components_commit" \
    "rustc=$(rustc --version)" \
    "cargoNDK=$(cargo ndk --version | head -1)" \
    "ndk=$NDK_VERSION" \
    "profile=$PROFILE" \
    "features=$(sed -n 's/.*const FFI_FEATURES: &str = "\(.*\)";/\1/p' "$sdk/xtask/src/ffi_build.rs")" \
    "gradle=$(sed -n 's/.*gradle-\(.*\)-bin.zip/\1/p' "$root/gradle/wrapper/gradle-wrapper.properties")" \
    "androidGradlePlugin=$(sed -n 's/.*androidGradlePlugin = "\(.*\)"/\1/p' "$root/buildSrc/src/main/kotlin/Dependencies.kt")"
[ "$dev" = yes ] || cp "$assets/PROVENANCE.json" "$root/PROVENANCE.json"
python3 -I "$tools/release_assets.py" check $asset_options "$assets" "$version" "$commit" \
    "sourceBranch=$branch" "sourceUpstreamURL=$source_url" "componentsCommit=$components_commit"
dist_install "$root" "$version" "$replace"
