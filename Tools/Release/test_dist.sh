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
# empties it, then publishes — and writes stand-in assets; cargo, rustc and the NDK are stand-ins too. The asset checks are
# the real ones, on the small libraries and assets that test_release_assets.py makes. Also proves what a --dev cut is.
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

# 5. build-release.sh itself, in a sandbox with stand-ins for cargo, rustc, the NDK and upstream's script:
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
    xtask) # ... --only-target <target> --src-dir <module>: the libraries and the bindings; every target without the option
        module=${@: -1}
        echo "$*" | sed 's/ --src-dir .*//' >> "$CARGO_CALLS"
        case "$*" in
            *"--only-target aarch64-linux-android "*) abis=arm64-v8a ;;
            *"--only-target armv7-linux-androideabi "*) abis=armeabi-v7a ;;
            *"--only-target x86_64-linux-android "*) abis=x86_64 ;;
            *) abis="arm64-v8a armeabi-v7a x86 x86_64" ;;
        esac
        for abi in $abis; do
            mkdir -p "$module/jniLibs/$abi"
            python3 -I "$MAKE" library "$abi" "$(git rev-parse HEAD)" "$module/jniLibs/$abi/libmatrix_sdk_ffi.so"
        done
        mkdir -p "$module/kotlin"; echo "bindings made in ${module##*/components/}" > "$module/kotlin/Sdk.kt" ;;
esac
EOF2
printf '#!/bin/bash\necho "rustc 0.0.0"\n' > "$box/bin/rustc"
chmod +x "$box/bin/"* "$box/ndk/toolchains/llvm/prebuilt/host/bin/llvm-objcopy"
echo 'const FFI_FEATURES: &str = "sentry";' > "$box/sdk/xtask/src/ffi_build.rs"
git -C "$box/sdk" init -q -b fix/x && git -C "$box/sdk" add -A && git -C "$box/sdk" -c user.name=t -c user.email=t@t commit -qm sdk

repo=$box/components
mkdir -p "$repo/Tools/Release" "$repo/scripts" "$repo/buildSrc/src/main/kotlin" "$repo/buildSrc/build" "$repo/gradle/wrapper" \
    "$repo/sdk/sdk-android/src/main" "$repo/sdk/sdk-android/build" "$repo/build/dist/sdk-1.0.0-spiral.1"
cp "$tools/build-release.sh" "$tools/dist.sh" "$tools/release_assets.py" "$repo/Tools/Release/"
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
[ -f sdk/sdk-android/src/main/jniLibs/arm64-v8a/libmatrix_sdk_ffi.so ] || echo "the stage lacks the native libraries" >> "$PROBLEMS"
echo "const val patchVersion = \"$version\"" > buildSrc/src/main/kotlin/BuildVersionsSDK.kt
rm -rf build/dist build/release-assets
python3 -I "$MAKE" assets "$version" sdk/sdk-android/src/main/jniLibs sdk/sdk-android/src/main/kotlin build/release-assets
EOF2
chmod +x "$repo/scripts/release.sh"
echo "spiral.1" > "$repo/build/dist/sdk-1.0.0-spiral.1/sdk-android-1.0.0-spiral.1.aar"
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.name=t -c user.email=t@t commit -qm components
before=$(tree_sum "$repo/build/dist/sdk-1.0.0-spiral.1")
export WATCHED=$repo/build/dist/sdk-1.0.0-spiral.1 PROBLEMS=$scratch/problems5 RAN_IN=$scratch/ran-in
export MAKE=$tools/test_release_assets.py CARGO_CALLS=$scratch/cargo-calls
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

# 6. A development cut: arm64-v8a alone, under a version that says so, beside the others and outside what is published.
commit_all "spiral.4"
git -C "$box/sdk" switch -q other
at() { python3 -I -c 'import json, sys; print(json.dumps(json.load(open(sys.argv[1]))[sys.argv[2]]))' "$@"; }
libraries() { unzip -l "$repo/build/dist/sdk-$1/sdk-android-$1.aar" | sed -n 's|.* jni/\(.*\)/.*|\1|p' | sort | tr '\n' ' '; }
refused() { # <what the refusal says> <build arguments...>
    local says=$1; shift
    : > "$CARGO_CALLS"
    if build "$@" > "$scratch/build6.log" 2>&1; then fail "build $* was not refused"; fi
    grep -q -e "$says" "$scratch/build6.log" || fail "the refusal of $* doesn't say why: $(tail -1 "$scratch/build6.log")"
    [ ! -s "$CARGO_CALLS" ] || fail "$* was refused only after a build"
}
refused "pass --dev" 1.0.0-spiral.5-dev
refused "as a --dev cut is named" --dev 1.0.0-spiral.5
refused "as a --dev cut is named" --dev 1.0.0-spiral.5-dev-dev
refused "is not <upstream>-spiral.<n>" 1.0.0-spiral.5-DEV

published=$(tree_sum "$repo/build/release-assets") symbols=$(tree_sum "$repo/build/debuginfo") others=$(tree_sum "$repo/build/dist")
: > "$CARGO_CALLS"; : > "$RAN_IN"
build --dev 1.0.0-spiral.5-dev > "$scratch/build6.log" 2>&1 || fail "--dev was not taken: $(tail -3 "$scratch/build6.log")"
[ "$(cat "$RAN_IN")" = "$repo/build/release-stage" ] || fail "with --dev, upstream's script ran outside the stage"
xtask="xtask kotlin build-android-library --package full-sdk --profile small-release-stripped --only-target"
[ "$(cat "$CARGO_CALLS")" = "$xtask aarch64-linux-android" ] || fail "--dev built $(cat "$CARGO_CALLS")"
dev=$repo/build/dist/sdk-1.0.0-spiral.5-dev
[ "$(libraries 1.0.0-spiral.5-dev)" = "arm64-v8a " ] || fail "the --dev AAR has $(libraries 1.0.0-spiral.5-dev)"
[ "$(at "$dev/PROVENANCE.json" architectures)" = '["arm64-v8a"]' ] || fail "PROVENANCE.json doesn't name arm64-v8a alone"
case "$(unzip -p "$dev/"*-sources.jar)" in
    *"bindings made in build/dev/src"*) ;;
    *) fail "the --dev cut's sources aren't the bindings of its own run" ;;
esac
[ "$(at "$dev/PROVENANCE.json" componentsCommit)" = "\"$(git -C "$repo" rev-parse HEAD)\"" ] || fail "--dev: wrong componentsCommit"
[ "$(at "$dev/PROVENANCE.json" build)" = "$(at "$repo/build/dist/sdk-1.0.0-spiral.4/PROVENANCE.json" build)" ] \
    || fail "a --dev cut's profile, features or tools are not a release's"
[ -z "$(git -C "$repo" status --porcelain)" ] || fail "--dev changed the working copy: $(git -C "$repo" status --short)"
[ "$(tree_sum "$repo/build/release-assets")" = "$published" ] || fail "--dev changed build/release-assets"
[ "$(tree_sum "$repo/build/debuginfo")" = "$symbols" ] || fail "--dev changed the release's debug info"
devsum=$(tree_sum "$dev")
mv "$dev" "$scratch/dev" && [ "$(tree_sum "$repo/build/dist")" = "$others" ] || fail "--dev changed another version"
mv "$scratch/dev" "$dev"
refused "pass --replace" --dev 1.0.0-spiral.5-dev

# What is published can't be laid out from it, by dist.sh or by the check that each release passes.
if (dist_stage_release "$repo" 1.0.0-spiral.5-dev) 2> /dev/null; then fail "dist_stage_release took a -dev version"; fi
[ "$(tree_sum "$repo/build/release-assets")" = "$published" ] || fail "a refused stage changed build/release-assets"
if (dist_stage_dev "$repo" 1.0.0-spiral.5) 2> /dev/null; then fail "dist_stage_dev took a release's version"; fi
if python3 -I "$tools/release_assets.py" check "$dev" 1.0.0-spiral.5-dev "$(git -C "$box/sdk" rev-parse HEAD)" sourceBranch=other \
    > "$scratch/check6.log" 2>&1; then fail "the release check took a -dev version"; fi
grep -q "development cut" "$scratch/check6.log" || fail "the release check doesn't say why: $(cat "$scratch/check6.log")"

# The release of the same number is built from nothing, with its three architectures, and is another version in every file.
: > "$CARGO_CALLS"
build 1.0.0-spiral.5 > "$scratch/build6.log" 2>&1 || fail "the release after a --dev cut failed: $(tail -3 "$scratch/build6.log")"
[ "$(cat "$CARGO_CALLS")" = "$(printf "$xtask %s\n" x86_64-linux-android armv7-linux-androideabi aarch64-linux-android)" ] \
    || fail "the release built $(cat "$CARGO_CALLS")"
[ "$(libraries 1.0.0-spiral.5)" = "arm64-v8a armeabi-v7a x86_64 " ] || fail "the release's AAR has $(libraries 1.0.0-spiral.5)"
[ "$(at "$repo/PROVENANCE.json" architectures)" = '["arm64-v8a", "armeabi-v7a", "x86_64"]' ] || fail "the release doesn't name three"
[ "$(tree_sum "$dev")" = "$devsum" ] || fail "the release changed the --dev cut"
release=$repo/build/dist/sdk-1.0.0-spiral.5
for extension in aar module pom; do
    ours=$dev/sdk-android-1.0.0-spiral.5-dev.$extension theirs=$release/sdk-android-1.0.0-spiral.5.$extension
    [ -f "$ours" ] && [ -f "$theirs" ] || fail "no .$extension to compare"
    ! cmp -s "$ours" "$theirs" || fail "the --dev cut and the release have the same .$extension"
    [ "$(cat "$ours.sha256")" != "$(cat "$theirs.sha256")" ] || fail "the two have the same sha256 of the .$extension"
done
for file in "$dev"/sdk-android-*; do
    [ ! -e "$release/$(basename "$file")" ] || fail "the two share the file name $(basename "$file")"
done

echo "PASS: an existing version survives a release build; a version already there is refused unless --replace;"
echo "      build-release.sh runs upstream's script only in the stage, refuses a dirty working copy unless --allow-dirty,"
echo "      and names the working copy's commit in PROVENANCE.json, and the branch a detached checkout is told it is at;"
echo "      a --dev cut is arm64-v8a alone, touches nothing that is published or committed, and no release step takes it"
