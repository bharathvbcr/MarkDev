#!/usr/bin/env bash
set -euo pipefail

# GitHub-hosted macOS images carry several Xcode versions and change which one
# is the default independently of this repository. Select the newest installed
# stable Xcode within the pinned major version family enforced by
# `just verify-toolchain`.
#
# Usage: select-pinned-xcode.sh [applications-directory]
#
# The argument exists so tests can point the search at fake app bundles. It
# changes nothing else, and GitHub Actions refuses it: a workflow always
# searches /Applications.

applications_directory=/Applications
if (( $# > 0 )); then
    if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
        echo "::error::select-pinned-xcode.sh takes no arguments in GitHub Actions" >&2
        exit 2
    fi
    if (( $# > 1 )) || [[ ! -d "$1" ]]; then
        echo "usage: ${BASH_SOURCE[0]} [applications-directory]" >&2
        exit 2
    fi
    applications_directory=$(cd -- "$1" && pwd -P)
fi

script_directory=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repository_root=$(cd -- "$script_directory/../.." && pwd -P)

expected_major=$(
    sed -n "s/^[[:space:]]*expected_xcode_major='\([0-9]*\)'.*/\1/p" \
        "$repository_root/justfile" | head -n 1
)
if [[ -z "$expected_major" ]]; then
    echo "could not read the pinned Xcode major version from justfile" >&2
    exit 1
fi

# One to three numeric components, bounded to the width of the sort key below.
version_pattern="^${expected_major}(\.[0-9]{1,5}){0,2}$"
build_pattern="^${expected_major}[A-Za-z0-9]+$"

# A stable bundle is named Xcode.app or Xcode plus a plain version. The hosted
# images put the stage in the name of a prerelease (Xcode_27.3_Release_Candidate
# .app, Xcode_16_beta_4.app) and install the Metal toolchain only for links that
# are a plain version. A release candidate has no other mark: its build number
# and licence type are those of the final release.
stable_name_pattern='^Xcode([-_]?[0-9]+(\.[0-9]+)*)?\.app$'

best_application=
best_developer=
best_version_key=
best_build=
seen=$'\n'
rejected=

reject() {
    rejected+="  $1: $2"$'\n'
}

for candidate in "$applications_directory"/Xcode*.app; do
    [[ -d "$candidate" ]] || continue
    # The images alias a release candidate as a plain Xcode_27.3.app symlink, so
    # only the real bundle's name can be judged.
    application=$(cd -- "$candidate" && pwd -P)
    [[ "$seen" != *$'\n'"$application"$'\n'* ]] || continue
    seen+="$application"$'\n'

    developer="$application/Contents/Developer"
    if ! output=$(DEVELOPER_DIR="$developer" "$developer/usr/bin/xcodebuild" -version 2>/dev/null); then
        reject "$application" "xcodebuild -version failed"
        continue
    fi
    xcode_ver=$(printf '%s\n' "$output" | sed -n 's/^Xcode //p' | head -n 1)
    build=$(printf '%s\n' "$output" | sed -n 's/^Build version //p' | head -n 1)
    description="Xcode ${xcode_ver:-?} (build ${build:-?})"
    if [[ ! "$xcode_ver" =~ $version_pattern || ! "$build" =~ $build_pattern ]]; then
        reject "$application" "$description is not ${expected_major}.x"
        continue
    fi
    if [[ ! "${application##*/}" =~ $stable_name_pattern ]]; then
        reject "$application" "$description is named as a prerelease"
        continue
    fi
    if ! license_type=$(plutil -extract licenseType raw -o - \
        "$application/Contents/Resources/LicenseInfo.plist" 2>/dev/null); then
        reject "$application" "$description does not state its licence type"
        continue
    fi
    if [[ "$license_type" =~ [Bb][Ee][Tt][Aa] ]]; then
        reject "$application" "$description has a $license_type licence"
        continue
    fi

    IFS=. read -r major minor patch <<< "$xcode_ver"
    # 10# because a leading zero would otherwise make "08" an invalid octal.
    version_key=$(printf '%05d%05d%05d %s' \
        "$((10#$major))" "$((10#${minor:-0}))" "$((10#${patch:-0}))" "$build")
    if [[ -z "$best_version_key" || "$version_key" > "$best_version_key" ]]; then
        best_application=$application
        best_developer=$developer
        best_version_key=$version_key
        best_build=$build
    fi
done

if [[ -z "$best_developer" ]]; then
    echo "::error::No installed stable Xcode matches pinned major version ${expected_major}.x. Not usable:" >&2
    if [[ -n "$rejected" ]]; then
        printf '%s' "$rejected" >&2
    else
        echo "  no Xcode in $applications_directory" >&2
    fi
    exit 1
fi

if [[ -n "$rejected" ]]; then
    printf 'Passed over:\n%s' "$rejected"
fi
sudo xcode-select --switch "$best_developer"
# The justfile exports DEVELOPER_DIR, defaulting to /Applications/Xcode.app, and
# that variable outranks xcode-select. Hand later steps the same choice.
if [[ -n "${GITHUB_ENV:-}" ]]; then
    printf 'DEVELOPER_DIR=%s\n' "$best_developer" >> "$GITHUB_ENV"
else
    echo "just reads DEVELOPER_DIR, not xcode-select; to build with this Xcode: export DEVELOPER_DIR='$best_developer'"
fi
echo "Selected $best_application (build $best_build)"
xcodebuild -version
