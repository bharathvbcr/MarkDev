#!/usr/bin/env bash
set -euo pipefail

# GitHub-hosted macOS images carry several Xcode versions and change which one
# is the default independently of this repository. Select the newest installed
# Xcode within the pinned major version family enforced by `just verify-toolchain`.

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

best_application=
best_developer=
best_version_key=
best_build=

for application in /Applications/Xcode*.app; do
    developer="$application/Contents/Developer"
    [[ -x "$developer/usr/bin/xcodebuild" ]] || continue
    output=$(DEVELOPER_DIR="$developer" "$developer/usr/bin/xcodebuild" -version 2>/dev/null || true)
    xcode_ver=$(printf '%s\n' "$output" | sed -n 's/^Xcode //p' | head -n 1)
    build=$(printf '%s\n' "$output" | sed -n 's/^Build version //p' | head -n 1)
    if [[ "$xcode_ver" =~ ^${expected_major}(\.[0-9]+)*$ ]] && [[ "$build" =~ ^${expected_major}[A-Za-z0-9]+$ ]]; then
        IFS='.' read -r v1 v2 v3 <<< "${xcode_ver}.0.0"
        version_key=$(printf '%05d%05d%05d %s' "$v1" "${v2:-0}" "${v3:-0}" "$build")
        if [[ -z "$best_version_key" || "$version_key" > "$best_version_key" ]]; then
            best_application=$application
            best_developer=$developer
            best_version_key=$version_key
            best_build=$build
        fi
    fi
done

if [[ -n "$best_developer" ]]; then
    sudo xcode-select --switch "$best_developer"
    echo "Selected $best_application (build $best_build)"
    xcodebuild -version
    exit 0
fi

echo "::error::No installed Xcode matches pinned major version ${expected_major}.x. Installed:" >&2
for application in /Applications/Xcode*.app; do
    developer="$application/Contents/Developer"
    [[ -x "$developer/usr/bin/xcodebuild" ]] || continue
    echo "  $application: $(DEVELOPER_DIR="$developer" "$developer/usr/bin/xcodebuild" -version 2>/dev/null | tr '\n' ' ')" >&2
done
exit 1
