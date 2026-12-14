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

# Proves that a release build leaves the versions already in build/dist alone (dist.sh, and build-release.sh end to end),
# without a Rust or Gradle build: scratch working copies whose scripts/release.sh does what upstream's does to build/dist —
# empties it, then publishes — and writes stand-in assets; cargo, rustc, the NDK and the asset checks are stand-ins too.
#
#   Tools/Release/test_dist.sh        prints PASS or the first FAIL, exits 1 on a failure

set -euo pipefail

tools=$(cd "$(dirname "$0")" && pwd -P)
# shellcheck source=dist.sh
. "$tools/dist.sh"

scratch=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$scratch"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
tree_sum() { (cd "$1" && find . -type f | sort | xargs shasum -a 256) | shasum -a 256 | cut -d' ' -f1; }

root=$scratch/components
mkdir -p "$root/scripts" "$root/buildSrc/src/main/kotlin" "$root/sdk" "$root/build/dist/sdk-1.0.0-spiral.1"
echo 'const val patchVersion = "0"' > "$root/buildSrc/src/main/kotlin/BuildVersionsSDK.kt"
echo jni > "$root/sdk/stand-in.so"
for f in sdk-android-1.0.0-spiral.1.aar sdk-android-1.0.0-spiral.1.module PROVENANCE.json; do
    echo "spiral.1 $f" > "$root/build/dist/sdk-1.0.0-spiral.1/$f"
done
before=$(tree_sum "$root/build/dist/sdk-1.0.0-spiral.1")

# What upstream's script does to build/dist, and a check, while it runs, that the real working copy still has spiral.1.
cat > "$root/scripts/release.sh" << 'EOF'
#!/bin/bash
set -euo pipefail
version=$1
cd "$(dirname "$0")/.."
[ -d "$WATCHED" ] || echo "spiral.1 was missing while the build ran" >> "$PROBLEMS"
echo "const val patchVersion = \"$version\"" > buildSrc/src/main/kotlin/BuildVersionsSDK.kt
rm -rf build/dist build/release-assets
mkdir -p "build/dist/org/x/$version" build/release-assets
echo "aar of $version" > "build/dist/org/x/$version/sdk-android-$version.aar"
cp "build/dist/org/x/$version/sdk-android-$version.aar" build/release-assets/
echo "stamp $(cat sdk/stand-in.so)" > "build/release-assets/sdk-android-$version.module"
EOF
chmod +x "$root/scripts/release.sh"
export WATCHED=$root/build/dist/sdk-1.0.0-spiral.1 PROBLEMS=$scratch/problems

# 1. A new version is added; the old one is byte for byte as it was, also while the build ran.
dist_refuse_existing "$root" 1.0.0-spiral.2 no || fail "a new version was refused"
dist_stage_release "$root" 1.0.0-spiral.2 > /dev/null
dist_install "$root" 1.0.0-spiral.2 no > /dev/null
[ ! -e "$PROBLEMS" ] || fail "$(cat "$PROBLEMS")"
[ "$(tree_sum "$root/build/dist/sdk-1.0.0-spiral.1")" = "$before" ] || fail "sdk-1.0.0-spiral.1 changed"
[ -f "$root/build/dist/sdk-1.0.0-spiral.2/sdk-android-1.0.0-spiral.2.aar" ] || fail "sdk-1.0.0-spiral.2 was not added"
[ "$(cat "$root/build/dist/sdk-1.0.0-spiral.2/sdk-android-1.0.0-spiral.2.module")" = "stamp jni" ] \
    || fail "the staged build didn't see the working copy's files"
[ "$(ls -A "$root/build/dist" | tr '\n' ' ')" = "sdk-1.0.0-spiral.1 sdk-1.0.0-spiral.2 " ] \
    || fail "build/dist holds $(ls -A "$root/build/dist" | tr '\n' ' ')"
[ ! -e "$root/build/release-stage" ] || fail "the stage was left behind"
grep -q '"1.0.0-spiral.2"' "$root/buildSrc/src/main/kotlin/BuildVersionsSDK.kt" || fail "the version stamp didn't come back"

# 2. The same version again is refused, before any build and at the install, and nothing changes.
spiral2=$(tree_sum "$root/build/dist/sdk-1.0.0-spiral.2")
if dist_refuse_existing "$root" 1.0.0-spiral.2 no 2> /dev/null; then fail "an existing version was not refused"; fi
if dist_install "$root" 1.0.0-spiral.2 no 2> /dev/null; then fail "an existing version was overwritten"; fi
[ "$(tree_sum "$root/build/dist/sdk-1.0.0-spiral.2")" = "$spiral2" ] || fail "a refused install changed sdk-1.0.0-spiral.2"

# 3. --replace overwrites it, and only it.
echo "rebuilt" > "$root/build/release-assets/sdk-android-1.0.0-spiral.2.aar"
dist_install "$root" 1.0.0-spiral.2 yes > /dev/null
[ "$(cat "$root/build/dist/sdk-1.0.0-spiral.2/sdk-android-1.0.0-spiral.2.aar")" = rebuilt ] || fail "--replace didn't replace"
[ "$(tree_sum "$root/build/dist/sdk-1.0.0-spiral.1")" = "$before" ] || fail "--replace touched sdk-1.0.0-spiral.1"
[ -z "$(ls -A "$root/build/dist" | grep '^\.')" ] || fail "a hidden partial or old folder was left"

# 4. The control: the stand-in does to build/dist what upstream's script does when run in place, as build-release.sh did.
(cd "$root" && scripts/release.sh 1.0.0-spiral.3 > /dev/null)
[ ! -e "$root/build/dist/sdk-1.0.0-spiral.1" ] || fail "the stand-in for upstream's script doesn't empty build/dist"

# 5. build-release.sh itself, in a sandbox with stand-ins for cargo, rustc, the NDK, the asset tool and upstream's script:
#    it runs upstream's script in the stage and never in place, parses --replace and --allow-dirty, refuses a
#    working copy with changes, records the working copy's commit, and leaves the existing version alone.
box=$scratch/box
mkdir -p "$box/bin" "$box/ndk/toolchains/llvm/prebuilt/host/bin" "$box/sdk/xtask/src"
echo "Pkg.Revision = $(sed -n 's/^NDK_VERSION=//p' "$tools/build-release.sh")" > "$box/ndk/source.properties"
cat > "$box/ndk/toolchains/llvm/prebuilt/host/bin/llvm-objcopy" << 'EOF2'
#!/bin/bash
# --only-keep-debug <in> <out> writes <out>; the other calls change the library in place, here nothing.
[ "$1" = --only-keep-debug ] && cp "$2" "$3"
exit 0
EOF2
cat > "$box/bin/cargo" << 'EOF2'
#!/bin/bash
case "$1" in
    ndk) echo "cargo-ndk 0.0.0" ;;
    xtask) # ... --src-dir <module>: the libraries and the bindings
        module=${@: -1}
        for abi in arm64-v8a armeabi-v7a x86 x86_64; do mkdir -p "$module/jniLibs/$abi"; echo so > "$module/jniLibs/$abi/libmatrix_sdk_ffi.so"; done
        mkdir -p "$module/kotlin"; echo bindings > "$module/kotlin/Sdk.kt" ;;
esac
EOF2
printf '#!/bin/bash\necho "rustc 0.0.0"\n' > "$box/bin/rustc"
chmod +x "$box/bin/"* "$box/ndk/toolchains/llvm/prebuilt/host/bin/llvm-objcopy"
echo 'const FFI_FEATURES: &str = "sentry";' > "$box/sdk/xtask/src/ffi_build.rs"
git -C "$box/sdk" init -q -b fix/x && git -C "$box/sdk" add -A && git -C "$box/sdk" -c user.name=t -c user.email=t@t commit -qm sdk

repo=$box/components
mkdir -p "$repo/Tools/Release" "$repo/scripts" "$repo/buildSrc/src/main/kotlin" "$repo/buildSrc/build" "$repo/gradle/wrapper" \
    "$repo/sdk/sdk-android/src/main" "$repo/sdk/sdk-android/build" "$repo/build/dist/sdk-1.0.0-spiral.1"
cp "$tools/build-release.sh" "$tools/dist.sh" "$repo/Tools/Release/"
# The asset tool: provenance writes what it was given, check passes; the real one reads ELF files these stand-ins aren't.
cat > "$repo/Tools/Release/release_assets.py" << 'EOF2'
import json, sys
command, assets, version, commit, *extra = sys.argv[1:]
if command == "provenance":
    json.dump({"sourceCommit": commit, **dict(e.split("=", 1) for e in extra)}, open(f"{assets}/PROVENANCE.json", "w"))
EOF2
echo 'const val patchVersion = "0"' > "$repo/buildSrc/src/main/kotlin/BuildVersionsSDK.kt"
echo 'distributionUrl=https\://services.gradle.org/distributions/gradle-0.0-bin.zip' > "$repo/gradle/wrapper/gradle-wrapper.properties"
echo 'val androidGradlePlugin = "0.0"' > "$repo/buildSrc/src/main/kotlin/Dependencies.kt"
echo stale > "$repo/buildSrc/build/output" && echo stale > "$repo/sdk/sdk-android/build/output"
printf 'build/\n*.so\n' > "$repo/.gitignore"
cat > "$repo/scripts/release.sh" << 'EOF2'
#!/bin/bash
# Upstream's in effect: empties build/dist, publishes, lays out the assets. Records where it ran and what it saw.
set -euo pipefail
version=$1
cd "$(dirname "$0")/.."
echo "$PWD" >> "$RAN_IN"
[ -d "$WATCHED" ] || echo "spiral.1 was missing while the build ran" >> "$PROBLEMS"
[ ! -e buildSrc/build ] && [ ! -e sdk/sdk-android/build ] || echo "the stage holds Gradle build folders" >> "$PROBLEMS"
[ -f sdk/sdk-android/src/main/jniLibs/x86/libmatrix_sdk_ffi.so ] || echo "the stage lacks the native libraries" >> "$PROBLEMS"
echo "const val patchVersion = \"$version\"" > buildSrc/src/main/kotlin/BuildVersionsSDK.kt
rm -rf build/dist build/release-assets
mkdir -p build/release-assets
echo "aar of $version" > "build/release-assets/sdk-android-$version.aar"
EOF2
chmod +x "$repo/scripts/release.sh"
echo "spiral.1" > "$repo/build/dist/sdk-1.0.0-spiral.1/sdk-android-1.0.0-spiral.1.aar"
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm components
before=$(tree_sum "$repo/build/dist/sdk-1.0.0-spiral.1")
export WATCHED=$repo/build/dist/sdk-1.0.0-spiral.1 PROBLEMS=$scratch/problems5 RAN_IN=$scratch/ran-in
build() { PATH="$box/bin:$PATH" RUSTUP_TOOLCHAIN=stand-in ANDROID_NDK_HOME=$box/ndk bash "$repo/Tools/Release/build-release.sh" "$@" "$box/sdk"; }
commit_all() { git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm "$1"; }

build 1.0.0-spiral.2 > "$scratch/build5.log" 2>&1 || fail "build-release.sh failed: $(tail -3 "$scratch/build5.log")"
[ ! -e "$PROBLEMS" ] || fail "$(cat "$PROBLEMS")"
[ "$(cat "$RAN_IN")" = "$repo/build/release-stage" ] || fail "upstream's script ran in $(tr '\n' ' ' < "$RAN_IN"), not only in the stage"
[ "$(tree_sum "$repo/build/dist/sdk-1.0.0-spiral.1")" = "$before" ] || fail "build-release.sh changed sdk-1.0.0-spiral.1"
[ -f "$repo/build/dist/sdk-1.0.0-spiral.2/sdk-android-1.0.0-spiral.2.aar" ] || fail "build-release.sh didn't add sdk-1.0.0-spiral.2"
built_from=$(git -C "$repo" rev-parse HEAD)
grep -q "\"componentsCommit\": \"$built_from\"" "$repo/build/dist/sdk-1.0.0-spiral.2/PROVENANCE.json" \
    || fail "PROVENANCE.json doesn't name the working copy's commit $built_from"
grep -q '"sourceBranch": "fix/x"' "$repo/build/dist/sdk-1.0.0-spiral.2/PROVENANCE.json" || fail "PROVENANCE.json doesn't name the SDK's branch"

# The build leaves its stamp and provenance in the working copy: until they are committed, the next build is refused.
if build 1.0.0-spiral.3 > "$scratch/build5.log" 2>&1; then fail "a working copy with changes was not refused"; fi
grep -q "has changes" "$scratch/build5.log" || fail "the refusal doesn't say why: $(tail -1 "$scratch/build5.log")"
build --allow-dirty 1.0.0-spiral.3 > "$scratch/build5.log" 2>&1 || fail "--allow-dirty was not taken: $(tail -3 "$scratch/build5.log")"
grep -q "\"componentsCommit\": \"$built_from-dirty\"" "$repo/build/dist/sdk-1.0.0-spiral.3/PROVENANCE.json" \
    || fail "a build with --allow-dirty doesn't say -dirty"
commit_all "spiral.3"

spiral2=$(tree_sum "$repo/build/dist/sdk-1.0.0-spiral.2")
if build 1.0.0-spiral.2 > "$scratch/build5.log" 2>&1; then fail "build-release.sh rebuilt an existing version"; fi
grep -q "pass --replace" "$scratch/build5.log" || fail "the refusal doesn't name --replace: $(tail -1 "$scratch/build5.log")"
[ "$(tree_sum "$repo/build/dist/sdk-1.0.0-spiral.2")" = "$spiral2" ] || fail "a refused build changed sdk-1.0.0-spiral.2"
: > "$RAN_IN"
build --replace 1.0.0-spiral.2 > "$scratch/build5.log" 2>&1 || fail "--replace was not taken: $(tail -3 "$scratch/build5.log")"
grep -q "\"componentsCommit\": \"$(git -C "$repo" rev-parse HEAD)\"" "$repo/build/dist/sdk-1.0.0-spiral.2/PROVENANCE.json" \
    || fail "--replace didn't replace sdk-1.0.0-spiral.2"
[ "$(cat "$RAN_IN")" = "$repo/build/release-stage" ] || fail "with --replace, upstream's script ran outside the stage"
[ "$(tree_sum "$repo/build/dist/sdk-1.0.0-spiral.1")" = "$before" ] || fail "the builds changed sdk-1.0.0-spiral.1"
if build --frobnicate 1.0.0-spiral.4 > /dev/null 2>&1; then fail "an unknown option was taken"; fi
commit_all "spiral.2 again"

# A checkout detached at a branch's commit names that branch when told to; at any other commit it is refused.
git -C "$box/sdk" -c advice.detachedHead=false switch -q --detach fix/x
if build 1.0.0-spiral.4 > "$scratch/build5.log" 2>&1; then fail "a detached checkout was taken without a branch"; fi
grep -q "on no branch" "$scratch/build5.log" || fail "the refusal doesn't say why: $(tail -1 "$scratch/build5.log")"
git -C "$box/sdk" branch -q other && git -C "$box/sdk" -c user.name=t -c user.email=t@t commit -q --allow-empty -m newer
if SPIRAL_SDK_SOURCE_BRANCH=other build 1.0.0-spiral.4 > "$scratch/build5.log" 2>&1; then
    fail "a branch at another commit was named"
fi
grep -q "not at the commit of its branch" "$scratch/build5.log" || fail "the refusal doesn't say why: $(tail -1 "$scratch/build5.log")"
git -C "$box/sdk" -c advice.detachedHead=false switch -q --detach other
SPIRAL_SDK_SOURCE_BRANCH=other build 1.0.0-spiral.4 > "$scratch/build5.log" 2>&1 \
    || fail "SPIRAL_SDK_SOURCE_BRANCH was not taken: $(tail -3 "$scratch/build5.log")"
grep -q '"sourceBranch": "other"' "$repo/build/dist/sdk-1.0.0-spiral.4/PROVENANCE.json" \
    || fail "PROVENANCE.json doesn't name SPIRAL_SDK_SOURCE_BRANCH"

echo "PASS: an existing version survives a release build; a version already there is refused unless --replace;"
echo "      build-release.sh runs upstream's script only in the stage, refuses a dirty working copy unless --allow-dirty,"
echo "      and names the working copy's commit in PROVENANCE.json, and the branch a detached checkout is told it is at"
