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

# Sourced by build-release.sh (and test_dist.sh). build/dist of this working copy is the SDK repository every Android
# checkout builds from (ANDROID-PLAN AD67): one sdk-<version>/ folder per version, in the GitHub release's Ivy layout.
# Upstream's scripts/release.sh begins with `rm -rf build/dist`, so it never runs in this working copy: it runs in a
# copy of its files under build/release-stage, and the new version is then added to build/dist beside the others.

# A development cut (build-release.sh --dev) has fewer architectures than a release needs. Its version says so, and what it
# makes stays out of the folders a release is published from: its assets are in build/dev/assets, never in
# build/release-assets, and the working copy's own files are left as they are. Only build/dist holds both, under their names.
dist_is_release_version() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+-spiral\.[0-9]+$ ]]; }
dist_is_dev_version() { [[ $1 == *-dev ]] && dist_is_release_version "${1%-dev}"; }

# Refuses a version that build/dist already has, unless replacing was asked for.
#   dist_refuse_existing <root> <version> <replace: yes|no>
dist_refuse_existing() {
    local target=$1/build/dist/sdk-$2
    if [ -e "$target" ] && [ "$3" != yes ]; then
        echo "error: $target exists; build another version, or pass --replace to overwrite it" >&2
        return 1
    fi
}

# Runs upstream's scripts/release.sh in a copy of <root>'s working tree, then brings back what it made that belongs to this
# working copy: the stamped version file and build/release-assets. <root>/build/dist is never touched. Refuses any version
# but a release's, before it touches anything.
#
# The copy is of files, not of a commit: what is checked in (build-release.sh refuses a checkout with changes, unless told
# otherwise), and what the build put beside it and git ignores, as the native libraries in jniLibs. Every Gradle build or
# cache folder (build, .gradle) and the IDE's are left out, at any depth, and so is .git.
#   dist_stage_release <root> <version>
dist_stage_release() {
    local root=$1 version=$2
    local stage=$root/build/release-stage
    if ! dist_is_release_version "$version"; then
        echo "error: $version is not a release: build/release-assets, which is published, takes <upstream>-spiral.<n> only" >&2
        return 1
    fi
    dist_copy_to_stage "$root" "$stage"
    (cd "$stage" && scripts/release.sh "$version")
    cp "$stage/buildSrc/src/main/kotlin/BuildVersionsSDK.kt" "$root/buildSrc/src/main/kotlin/BuildVersionsSDK.kt"
    rm -rf "$root/build/release-assets"
    mv "$stage/build/release-assets" "$root/build/release-assets"
    rm -rf "$stage"
}

# The same for a development cut, whose libraries and bindings are in <root>/build/dev/src, not in the working copy: the
# assets go to build/dev/assets, and nothing else comes back.
#   dist_stage_dev <root> <version>
dist_stage_dev() {
    local root=$1 version=$2
    local stage=$root/build/release-stage module=sdk/sdk-android/src/main
    if ! dist_is_dev_version "$version"; then
        echo "error: $version is not a development cut, <upstream>-spiral.<n>-dev" >&2
        return 1
    fi
    dist_copy_to_stage "$root" "$stage"
    rm -rf "$stage/$module/jniLibs" "$stage/$module/kotlin"
    cp -Rp "$root/build/dev/src/jniLibs" "$root/build/dev/src/kotlin" "$stage/$module/"
    (cd "$stage" && scripts/release.sh "$version")
    rm -rf "$root/build/dev/assets"
    mv "$stage/build/release-assets" "$root/build/dev/assets"
    rm -rf "$stage"
}

#   dist_copy_to_stage <root> <stage>
dist_copy_to_stage() {
    local root=$1 stage=$2
    rm -rf "$stage"
    mkdir -p "$stage"
    rsync -a --exclude=/.git/ --exclude=build/ --exclude=.gradle/ --exclude=.idea/ --exclude=.cxx/ \
        --exclude=.externalNativeBuild/ "$root/" "$stage/"
}

# Adds <root>/build/release-assets, or a development cut's build/dev/assets, to build/dist as sdk-<version>/, leaving every
# other version as it is. The folder appears whole or not at all: it is filled under a hidden name and renamed into place.
#   dist_install <root> <version> <replace: yes|no>
dist_install() {
    local root=$1 version=$2 replace=$3
    local dist=$root/build/dist
    local target=$dist/sdk-$version partial=$dist/.sdk-$version.partial old=$dist/.sdk-$version.old
    local assets=$root/build/release-assets
    if dist_is_dev_version "$version"; then assets=$root/build/dev/assets; fi
    dist_refuse_existing "$root" "$version" "$replace" || return 1
    mkdir -p "$dist"
    rm -rf "$partial" "$old"
    mkdir "$partial"
    cp -p "$assets/"* "$partial/"
    if [ -e "$target" ]; then
        mv "$target" "$old"
    fi
    mv "$partial" "$target"
    rm -rf "$old"
    echo "Added $target; build/dist now has: $(cd "$dist" && ls -d sdk-* | tr '\n' ' ')"
}
