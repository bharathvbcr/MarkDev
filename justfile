# MarkDev build orchestration.
#
# The Rust staticlib must be built before the Swift targets link against it,
# and in the *matching* configuration — a debug Swift build linking a release
# .a (or vice versa) is the classic stale-artifact trap.

set shell := ["zsh", "-cu"]

# xcode-select on this machine points at CommandLineTools, whose SDK cannot
# build a macOS app. Setting DEVELOPER_DIR per-invocation fixes that without
# needing sudo.
# In CI, tools/ci/select-pinned-xcode.sh hands its choice to later steps through
# this same variable, which this default must not override.
export DEVELOPER_DIR := env_var_or_default("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
# C-backed tree-sitter grammars inherit the host SDK version unless this is
# explicit, producing objects that cannot actually run on the app's 15.0
# deployment target.
export MACOSX_DEPLOYMENT_TARGET := "15.0"

# Every Xcode entry point consumes the checked-in transitive lock and refuses
# to rewrite it as a side effect of building, testing, or locating products.
locked_package_flags := "-onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates"

default: build

# --- Rust core -------------------------------------------------------------

build-core:
    #!/usr/bin/env zsh
    set -euo pipefail
    targets=(aarch64-apple-darwin x86_64-apple-darwin)
    for target in $targets; do
        cargo build --locked --manifest-path core/Cargo.toml --release --target "$target"
    done

    output=core/target/release/libmarkdev.a
    mkdir -p "${output:h}"
    staging=$(mktemp -d "${output:h}/.universal-core.XXXXXX")
    trap 'rm -rf "$staging"' EXIT
    staged=$staging/libmarkdev.a
    lipo -create \
        core/target/aarch64-apple-darwin/release/libmarkdev.a \
        core/target/x86_64-apple-darwin/release/libmarkdev.a \
        -output "$staged"
    lipo "$staged" -verify_arch arm64 && lipo "$staged" -verify_arch x86_64
    actual_arches=$(lipo -archs "$staged")
    if ! print -r -- "$actual_arches" | awk '
        {
            if (NF != 2) exit 1
            for (field = 1; field <= NF; field += 1) seen[$field] += 1
            exit !(seen["arm64"] == 1 && seen["x86_64"] == 1)
        }
    '; then
        echo "universal Rust archive has unexpected slices: $actual_arches" >&2
        exit 1
    fi
    mv -f "$staged" "$output"
    rmdir "$staging"
    trap - EXIT
    echo "universal Rust archive: $output ($actual_arches)"

build-core-debug:
    cd core && cargo build --locked

test-core:
    cd core && cargo test --locked
    cd core && cargo test --locked -p markdev-corpus

bench-core:
    cd core && cargo bench --locked --bench pipeline_stages

# CI repeats a regressed benchmark once (docs/performance.md, section 5). Criterion
# gets an empty directory, so a repeat that stops early cannot pass off the first
# run's leftover results as its own.
#
# Measure the Rust stages again and collect them into OUTPUT
bench-core-repeat $RUNNER $COMMIT $OUTPUT:
    #!/usr/bin/env zsh
    set -euo pipefail
    export CRITERION_HOME="$PWD/build/perf/criterion-repeat"
    rm -rf "$CRITERION_HOME"
    (cd core && cargo bench --locked --bench pipeline_stages)
    python3 tools/perf/trend_store.py collect-rust \
        --criterion-dir "$CRITERION_HOME" \
        --conformance-dir contracts/conformance \
        --spec-results-dir build/perf/spec-results \
        --runner "$RUNNER" --commit "$COMMIT" --output "$OUTPUT"

# Measure the repository corpus again and collect it into OUTPUT
bench-corpus-repeat $RUNNER $COMMIT $OUTPUT:
    #!/usr/bin/env zsh
    set -euo pipefail
    root=$PWD
    mkdir -p "$root/build/perf"
    report="$root/build/perf/corpus-report-${RUNNER}-repeat.json"
    rm -f "$report"
    (cd core && cargo run --locked --release -p markdev-corpus -- \
        --root "MarkDev=$root" \
        --output "$report" \
        --fail-on-errors \
        --fail-on-mermaid-fallbacks)
    python3 tools/perf/trend_store.py collect-corpus \
        --input "$report" \
        --runner "$RUNNER" --commit "$COMMIT" --output "$OUTPUT"

# When the repeat confirms a regression, CI asks whether the code or the machine is
# slow (docs/performance.md, section 5). COMMIT must be checked out, and its first
# parent fetched. The parent gets its own source and target directories, so neither
# build disturbs the other, and it must hold the same benchmark to be comparable.
#
# Alternate this commit's Rust stages with the previous commit's, into DIRECTORY
bench-core-control $RUNNER $COMMIT $DIRECTORY:
    #!/usr/bin/env zsh
    set -euo pipefail
    test "$(git rev-parse HEAD)" = "$(git rev-parse "$COMMIT^{commit}")"
    previous=$(git rev-parse --verify "$COMMIT^1")
    if ! git diff --quiet "$previous" "$COMMIT" -- core/benches; then
        echo "error: the benchmark itself changed since $previous, so the two cannot be compared" >&2
        exit 1
    fi
    root=$PWD
    source=$root/build/perf/control-source
    results=$root/build/perf/criterion-control
    mkdir -p "$DIRECTORY" "$source"
    git archive "$previous" core | tar -x -C "$source"
    measure() {
        local side=$1 commit=$2 round=$3 core=$4 target=$5
        export CRITERION_HOME="$results/$side-$round"
        (cd "$core" && CARGO_TARGET_DIR="$target" cargo bench --locked --bench pipeline_stages)
        python3 tools/perf/trend_store.py collect-rust \
            --criterion-dir "$CRITERION_HOME" \
            --conformance-dir contracts/conformance \
            --runner "$RUNNER" --commit "$commit" --output "$DIRECTORY/$side-$round.json"
    }
    rm -rf "$results"
    (cd "$source/core" && CARGO_TARGET_DIR="$root/build/perf/control-target" cargo bench --locked --bench pipeline_stages --no-run)
    for round in 1 2 3; do
        measure previous "$previous" "$round" "$source/core" "$root/build/perf/control-target"
        measure current "$COMMIT" "$round" "$root/core" "$root/core/target"
    done

# Exercise every optional-library configuration used by embedding hosts.
# Default ffi+highlight is covered by test-core; these cover the other three.
# markdev-corpus is a scanning tool, not an embedder-facing crate, and it depends
# on markdev-html and markdev-highlight with their default features. Selecting it
# would unify `highlight` back on for every crate in the run, so it is excluded.
test-core-features:
    cd core && cargo test --locked --no-default-features --workspace --exclude markdev-corpus
    cd core && cargo test --locked --no-default-features --features highlight --workspace --exclude markdev-corpus
    cd core && cargo test --locked --no-default-features --features ffi --workspace --exclude markdev-corpus

lint-core:
    cd core && cargo clippy --locked --all-targets -- -D warnings
    cd core && cargo clippy --locked -p markdev-corpus --all-targets -- -D warnings

fmt:
    cd core && cargo fmt

fmt-check:
    cd core && cargo fmt --check

# Regenerate include/markdev.h from the FFI surface.
header:
    cd core && touch build.rs && cargo build --locked

# --- Brand -----------------------------------------------------------------

# Regenerate the tracked standalone PNG/SVG brand assets and website favicon
# from MarkDevLogo.swift so docs, web, and native app never drift.
brand:
    #!/usr/bin/env zsh
    set -euo pipefail
    mkdir -p build/tools docs/assets
    xcrun swiftc -O tools/icongen/main.swift app/MarkDevKit/Brand/MarkDevLogo.swift -o build/tools/icongen
    build/tools/icongen --brand docs/assets website/favicon.svg

# Render the app icon and the Markdown document icon from MarkDevLogo.
#
# Neither is checked in: both are compiled from the same geometry the app
# draws, so there is nothing for a stale PNG to disagree with. Rebuilds only
# when the geometry or the renderer changes, since this sits in front of every
# build.
#
# The app icon goes into the asset catalog; the document icon has to be a real
# .icns in Resources, because `CFBundleTypeIconFile` resolves against a file
# and actool only emits an .icns for the app icon.
icons:
    #!/usr/bin/env zsh
    set -euo pipefail
    catalog=app/MarkDev/Assets.xcassets
    resources=app/MarkDev/Resources
    document=$resources/DocumentIcon.icns
    validator=tools/icongen/validate.py
    sources=(tools/icongen/main.swift app/MarkDevKit/Brand/MarkDevLogo.swift)
    freshness_sources=($sources $validator)
    if python3 "$validator" "$catalog" "$document" $freshness_sources; then
        echo "icons: up to date"
        exit 0
    fi
    mkdir -p build/tools $resources
    xcrun swiftc -O $sources -o build/tools/icongen
    build/tools/icongen $catalog build/DocumentIcon.iconset
    xcrun iconutil -c icns build/DocumentIcon.iconset -o $document
    python3 "$validator" "$catalog" "$document" $freshness_sources

# --- Xcode project ---------------------------------------------------------

# Regenerate MarkDev.xcodeproj from project.yml. Run after changing targets,
# settings, or adding a new source directory.
#
# Depends on `icons` because xcodegen snapshots the file list: a catalog that
# does not exist yet is simply absent from the project.
generate: icons
    xcodegen generate

# --- App -------------------------------------------------------------------

build: build-core-debug generate
    xcodebuild -project MarkDev.xcodeproj -scheme MarkDev -configuration Debug {{ locked_package_flags }} -skipPackagePluginValidation -derivedDataPath build/DerivedData/Debug build

# The generic destination is what makes a Release universal. Without one,
# xcodebuild picks this Mac and builds only its own architecture.
build-release: verify-toolchain build-core generate
    python3 tools/release/project_contract.py -v
    xcodebuild -project MarkDev.xcodeproj -scheme MarkDev -configuration Release -destination 'generic/platform=macOS' MARKDEV_SOURCE_COMMIT="$(git rev-parse HEAD)" {{ locked_package_flags }} -skipPackagePluginValidation -derivedDataPath build/DerivedData/Release clean build

# A Release signed with a real identity.
#
# A real identity is what allows hardened runtime, which an ad-hoc build
# cannot have. It does not by itself prove that another Mac will accept the
# app or that Quick Look registered the embedded extension: Developer ID signing
# and notarisation are separate distribution gates, and `install-only` checks
# the local plug-in registry after installation rather than inferring success
# from the signature.
#
# Hardened runtime is turned back on here and *only* here. It travels with the
# identity: a hardened-runtime process cannot load an ad-hoc signed framework,
# so enabling it on the unsigned path produces an app that dies in dyld before
# `main` — which is exactly what shipped until it was caught by launching one.
#
# Overridden on the command line rather than in project.yml so that a clone
# with no certificate still builds and runs.
#
#     just build-release-signed                      # Apple Development
# just build-release-signed "Developer ID Application: You (TEAMID)"
build-release-signed IDENTITY="Apple Development": verify-toolchain build-core generate
    #!/usr/bin/env zsh
    set -euo pipefail
    identity={{ quote(IDENTITY) }}
    identity_info=$(python3 tools/release/signing_identity.py resolve "$identity")
    IFS=$'\t' read -r fingerprint team <<< "$identity_info"
    python3 tools/release/project_contract.py -v
    echo "signing with exact certificate $fingerprint (team $team)"
    # Manual signing: a Mac app with no team-restricted entitlements needs no
    # provisioning profile, and automatic signing would insist on fetching one.
    # The App Group is Team-ID-prefixed (`$team.dev.markdev.MarkDev`), which
    # macOS grants without registration or a profile.
    xcodebuild -project MarkDev.xcodeproj -scheme MarkDev -configuration Release \
        -destination 'generic/platform=macOS' \
        MARKDEV_SOURCE_COMMIT="$(git rev-parse HEAD)" \
        CODE_SIGN_IDENTITY="$fingerprint" \
        DEVELOPMENT_TEAM="$team" \
        MARKDEV_APP_GROUP_SIGNING=YES \
        CODE_SIGN_STYLE=Manual \
        ENABLE_HARDENED_RUNTIME=YES \
        {{ locked_package_flags }} \
        -skipPackagePluginValidation \
        -derivedDataPath build/DerivedData/Release \
        clean build
    app=build/DerivedData/Release/Build/Products/Release/MarkDev.app
    python3 tools/release/signing_identity.py verify "$app" "$fingerprint" "$team"

# Copy a built Release into /Applications and make the system notice it.
#
# The registration steps are not optional bookkeeping. Launch Services caches
# document-icon artwork per bundle path and version, and Icon Services caches
# by path, so a bundle that once had no icon keeps showing the placeholder
# grid — which reads as "the icon is broken" — until the caches are dropped.
#
# `install` installs the ad-hoc build. `install-signed` installs a build with
# the requested identity and hardened runtime. Neither signature choice is
# treated as proof that Finder can use the extension; `install-only` requires
# the registry to contain this exact installed bundle before it reports success.
install: build-release install-only
install-signed IDENTITY="Apple Development": (build-release-signed IDENTITY) install-only

install-only:
    #!/usr/bin/env zsh
    set -euo pipefail
    products=$(xcodebuild -project MarkDev.xcodeproj -scheme MarkDev \
        -configuration Release {{ locked_package_flags }} -showBuildSettings 2>/dev/null \
        -derivedDataPath build/DerivedData/Release \
        | awk -F' = ' '/ BUILT_PRODUCTS_DIR/ {print $2; exit}')
    app=$products/MarkDev.app
    tools/release/install-app.sh "$app"

test: test-core test-app

test-app $TEST_FILTER="": build-core-debug generate
    python3 tools/release/project_contract.py -v
    xcodebuild -project MarkDev.xcodeproj -scheme MarkDev -configuration Debug {{ locked_package_flags }} -skipPackagePluginValidation -derivedDataPath build/DerivedData/Debug test ${TEST_FILTER:+"-only-testing:$TEST_FILTER"}

# Build and run the standalone Release Swift benchmark executable linked
# against shipping Release MarkDevKit and universal libmarkdev.a.
bench-app-release OUTPUT="build/perf/swift-bench.json": verify-toolchain build-core generate
    python3 tools/release/project_contract.py -v
    just build-app-bench
    mkdir -p "$(dirname "{{ OUTPUT }}")"
    build/DerivedData/Release/Build/Products/Release/MarkDevBench --output "{{ OUTPUT }}"

# The one way MarkDevBench is built, for this commit and for the previous one
# that `bench-app-control` compares it with.
build-app-bench:
    xcodebuild -project MarkDev.xcodeproj -scheme MarkDevBench -configuration Release {{ locked_package_flags }} -skipPackagePluginValidation -derivedDataPath build/DerivedData/Release build

# The Swift counterpart of `bench-core-repeat`. Builds nothing: it runs the
# MarkDevBench that `bench-app-release` built.
#
# Measure the Release Swift editor again and collect it into OUTPUT
bench-app-repeat $RUNNER $COMMIT $OUTPUT:
    #!/usr/bin/env zsh
    set -euo pipefail
    raw=build/perf/swift-bench-repeat.json
    rm -f "$raw"
    build/DerivedData/Release/Build/Products/Release/MarkDevBench --output "$raw"
    python3 tools/perf/trend_store.py collect-swift --input "$raw" \
        --runner "$RUNNER" --commit "$COMMIT" --output "$OUTPUT"

# The Swift counterpart of `bench-core-control`. COMMIT must be checked out, with
# its first parent fetched, and `bench-app-release` must have built its
# MarkDevBench. The parent is built by this justfile's recipes from its own
# sources, in its own directory, so it has its own core archive and derived data.
# The two must hold the same benchmark: app/MarkDevBench, and the MarkDevBench
# entries of project.yml (the rest of that file, such as the version, is part of
# what is measured).
#
# Alternate this commit's Swift benchmarks with the previous commit's, into DIRECTORY
bench-app-control $RUNNER $COMMIT $DIRECTORY:
    #!/usr/bin/env zsh
    set -euo pipefail
    test "$(git rev-parse HEAD)" = "$(git rev-parse "$COMMIT^{commit}")"
    previous=$(git rev-parse --verify "$COMMIT^1")
    if ! git diff --quiet "$previous" "$COMMIT" -- app/MarkDevBench; then
        echo "error: the benchmark itself changed since $previous, so the two cannot be compared" >&2
        exit 1
    fi
    # The MarkDevBench lines under `targets:` and `schemes:`, without comments.
    bench_entries() {
        git show "$1:project.yml" | awk '
            /^[^ #]/ { section = $1 }
            /^  [^ #]/ { name = $1 }
            (section == "targets:" || section == "schemes:") && name == "MarkDevBench:" && !/^ *#/ && NF
        '
    }
    before=$(bench_entries "$previous")
    after=$(bench_entries "$COMMIT")
    if [[ -z "$after" || "$before" != "$after" ]]; then
        echo "error: MarkDevBench in project.yml changed since $previous, or was not found" >&2
        exit 1
    fi
    root=$PWD
    product=build/DerivedData/Release/Build/Products/Release/MarkDevBench
    source=$root/build/perf/app-control-source
    if [[ ! -x $product ]]; then
        echo "error: $product is missing; bench-app-release builds it" >&2
        exit 1
    fi
    rm -rf "$source"
    mkdir -p "$source" "$DIRECTORY"
    # -m: a commit's own file times can look older than a cached build of it.
    git archive "$previous" | tar -xm -C "$source"
    # The packages this build fetched, so that the same pins are not fetched again.
    packages=build/DerivedData/Release/SourcePackages
    if [[ -d $packages ]]; then
        mkdir -p "$source/build/DerivedData/Release"
        cp -R "$packages" "$source/build/DerivedData/Release/"
    fi
    env -u CARGO_TARGET_DIR just --justfile "$root/justfile" --working-directory "$source" build-core generate build-app-bench
    measure() {
        local side=$1 commit=$2 round=$3 bench=$4
        local raw=$DIRECTORY/raw-$side-$round.json
        rm -f "$raw"
        "$bench" --output "$raw"
        python3 tools/perf/trend_store.py collect-swift --input "$raw" \
            --runner "$RUNNER" --commit "$commit" --output "$DIRECTORY/$side-$round.json"
    }
    for round in 1 2 3; do
        measure previous "$previous" "$round" "$source/$product"
        measure current "$COMMIT" "$round" "$root/$product"
    done

# Build the test bundle with Xcode 27 so a macOS 15 runner can execute
# `xcodebuild test-without-building` and verify runtime compatibility on Sequoia.
build-tests-for-macos15: build-core-debug generate
    python3 tools/release/project_contract.py -v
    xcodebuild -project MarkDev.xcodeproj -scheme MarkDev -configuration Debug {{ locked_package_flags }} -skipPackagePluginValidation -derivedDataPath build/DerivedData/Debug build-for-testing

run: build
    open "$(xcodebuild -project MarkDev.xcodeproj -scheme MarkDev -configuration Debug {{ locked_package_flags }} -derivedDataPath build/DerivedData/Debug -showBuildSettings 2>/dev/null | awk -F' = ' '/ BUILT_PRODUCTS_DIR/ {print $2; exit}')/MarkDev.app"

# --- Quick Look ------------------------------------------------------------

# Ask the system Quick Look service to preview a file. Building MarkDev does
# not prove which provider macOS will use, so first require at least one
# existing extension whose bundle identifier is exactly MarkDev's. `qlmanage`
# opens the system preview UI but cannot attribute the rendered preview to a
# provider; `just preview-status` checks the /Applications registration.
preview FILE: build
    #!/usr/bin/env zsh
    set -euo pipefail
    target={{ quote(FILE) }}
    bundle_id=dev.markdev.MarkDev.QuickLook
    registrations=$(pluginkit -mAD -p com.apple.quicklook.preview \
        -i "$bundle_id" -v 2>/dev/null || true)
    found=0
    while IFS= read -r appex; do
        [[ -d "$appex" ]] || continue
        actual_bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
            "$appex/Contents/Info.plist" 2>/dev/null || true)
        if [[ "$actual_bundle_id" == "$bundle_id" ]]; then
            echo "registered MarkDev Quick Look candidate: $appex"
            found=1
        fi
    done < <(print -r -- "$registrations" | awk -F '\t' -v id="$bundle_id" '
        {
            candidate = $1
            sub(/^[[:space:]]+/, "", candidate)
            if (index(candidate, id "(") == 1) print $NF
        }
    ')
    if (( ! found )); then
        echo "no existing Quick Look extension with bundle identifier $bundle_id is registered" >&2
        exit 1
    fi
    echo "qlmanage is opening the system preview; it does not report which provider rendered it."
    qlmanage -p "$target"

# Verify the registration for the installed MarkDev extension and show
# the content types macOS assigns to representative filename extensions.
#
# `qlmanage -m plugins` lists only the *legacy* .qlgenerator plugins and never
# mentions a modern .appex. `pluginkit -mAD` is queried by exact bundle ID and
# a record must resolve to the exact /Applications path; another
# checkout or a competing Markdown extension is not accepted as success.
preview-status:
    #!/usr/bin/env zsh
    set -euo pipefail
    appex=/Applications/MarkDev.app/Contents/PlugIns/MarkDevQuickLook.appex
    python3 tools/release/quicklook_registration.py check "$appex"

# --- Release ---------------------------------------------------------------

# Release arguments are environment values, never interpolated shell source.
verify-tag $TAG:
    python3 tools/release/release.py verify-tag "$TAG"

release-preflight $TAG:
    python3 tools/release/release.py preflight "$TAG"

# Build first with `just build-release`. Staging verifies all owned bundles,
# architecture, the extracted archive, source/tag identity, and checksums.
release-stage $TAG:
    python3 tools/release/release.py stage "$TAG"

release-verify $TAG:
    python3 tools/release/release.py verify-assets "$TAG"

# Retry missing uploads without replacing an asset. The command refuses a
# release observed as published; publication must not race this remote workflow.
release-draft $TAG: verify-github-cli
    python3 tools/release/release.py draft "$TAG"

# Publish a verified draft release as Latest after checking every uploaded asset.
release-publish $TAG: verify-github-cli
    python3 tools/release/release.py publish "$TAG"

# Package a Developer ID signed universal DMG, submit to Apple notarization,
# staple the notarization ticket, and verify Gatekeeper acceptance.
release-dmg $TAG IDENTITY="Developer ID Application":
    python3 tools/release/notarize.py package-dmg "$TAG" --identity {{ quote(IDENTITY) }}

release-notarize $TAG:
    python3 tools/release/notarize.py notarize "$TAG"

# Generate and verify the Homebrew Cask formula for a tagged release.
release-cask $TAG:
    python3 tools/release/homebrew_cask.py generate "$TAG"

test-release:
    python3 -m unittest discover -s tools/release -p 'test_*.py' -v

# The release tests that exercise the system itself: atomic renames, file locks
# and codesign. Naming them makes a renamed test an error instead of zero tests,
# and the first command fails when tests have gone missing from the module.
#
# The part of `test-release` whose result can depend on the CPU
test-release-native:
    python3 tools/release/project_contract.py -v ProjectVersionTests.test_native_release_tests_all_exist_and_run
    PYTHONPATH=tools/release python3 -m unittest -v test_atomic_install test_signing_identity.EmbeddedCertificateTests.test_leaf_fingerprint_is_read_from_a_real_signature

# --- Housekeeping ----------------------------------------------------------

clean:
    cd core && cargo clean
    rm -rf build/ app/MarkDev/Assets.xcassets app/MarkDev/Resources

check-palette:
    python3 tools/theme/generate_palette.py --check
    python3 -m unittest discover -s tools/theme -p 'test_*.py' -v

generate-palette:
    python3 tools/theme/generate_palette.py --generate

check: check-palette check-site check-specs test-release fmt-check lint-core test

# The full hosted core job (local runs include the release tests everywhere)
ci-core: verify-core-toolchain test-release ci-core-shared

# All of `test-release` takes 10 to 17 minutes on a hosted Intel runner; the native
# part takes seconds.
#
# `ci-core` for the macos-26-intel CI leg, with only the native release tests
ci-core-intel: verify-core-toolchain test-release-native ci-core-shared

# What `ci-core` and `ci-core-intel` have in common
ci-core-shared: verify-core-toolchain check-palette check-site fmt-check lint-core test-core test-core-features build-core
    python3 tools/docs/sync_contracts.py --check
    python3 -m unittest discover -s tools/perf -p 'test_*.py' -v
    just test-core-perf
    cd core && cargo bench --locked --bench pipeline_stages

# The export-stage and parse-frame budgets are recorded here and judged
# afterwards: a stage that breaks one is compared with the previous commit on this machine before it fails
# (docs/performance.md, section 3). Every other test fails the cargo command.
#
# The Release timing gates
test-core-perf:
    #!/usr/bin/env zsh
    set -euo pipefail
    commit=$(git rev-parse HEAD)
    host_target=$(rustc -vV | awk -F': ' '/^host:/ {print $2}')
    records=$PWD/build/perf/core-records
    rm -rf "$records"
    (cd core && MARKDEV_PERF_RECORD_DIR="$records" MARKDEV_PERF_COMMIT="$commit" \
        cargo test --locked --release --target "$host_target" --test performance --test export_performance -- --nocapture)
    python3 tools/perf/budget_gate.py --commit "$commit" --records "$records" \
        --control-dir build/perf/core-control \
        --control-command "just core-perf-control $commit build/perf/core-control"

# `test-core-perf` runs this only after a stage broke a budget. COMMIT must be
# checked out, with its first parent fetched. The parent's sources are timed by
# this checkout's tests and budgets, so a change to the tests does not stop the
# comparison. It gets its own source and target directories.
#
# Alternate the timed stages with the previous commit's, into DIRECTORY
core-perf-control $COMMIT $DIRECTORY:
    #!/usr/bin/env zsh
    set -euo pipefail
    test "$(git rev-parse HEAD)" = "$(git rev-parse "$COMMIT^{commit}")"
    previous=$(git rev-parse --verify "$COMMIT^1")
    host_target=$(rustc -vV | awk -F': ' '/^host:/ {print $2}')
    root=$PWD
    source=$root/build/perf/core-control-source
    target=$root/build/perf/control-target
    rm -rf "$source"
    mkdir -p "$source"
    # -m: a commit's own file times can look older than a cached build of it.
    git archive "$previous" core | tar -xm -C "$source"
    rm -rf "$source/core/tests/timing"
    cp -R core/tests/timing core/tests/export_performance.rs core/tests/performance.rs core/tests/perf_baselines.json "$source/core/tests/"
    run=(cargo test --locked --release --target "$host_target")
    # Absolute before any `cd`: cargo and the tests run in each side's core/.
    records=${DIRECTORY:a}
    measure() {
        local side=$1 commit=$2 round=$3 core=$4
        shift 4
        export MARKDEV_PERF_RECORD_DIR="$records/$side-$round" MARKDEV_PERF_COMMIT="$commit"
        (cd "$core" && env "$@" $run --test export_performance -- --nocapture)
        # The parse gate alone: the scaling gates beside it are not judged here.
        # A name that matches nothing records nothing, which the judge refuses.
        (cd "$core" && env "$@" $run --test performance -- --exact full_parse_of_ten_thousand_lines_fits_in_a_frame --nocapture)
    }
    (cd "$source/core" && CARGO_TARGET_DIR="$target" $run --test export_performance --test performance --no-run)
    for round in 1 2 3; do
        measure previous "$previous" "$round" "$source/core" CARGO_TARGET_DIR="$target"
        measure current "$COMMIT" "$round" "$root/core"
    done

verify-core-toolchain:
    #!/usr/bin/env zsh
    set -euo pipefail
    expected_rust='rustc 1.100.0 (0ef1bc386 2026-11-09)'
    expected_cargo='cargo 1.100.0 (3acc79c0c 2026-11-05)'
    expected_just='just 1.59.0'
    actual_rust=$(rustc --version)
    actual_cargo=$(cargo --version)
    actual_just=$(just --version)
    [[ "$actual_rust" == "$expected_rust" ]] || {
        echo "Rust toolchain mismatch: expected $expected_rust, got $actual_rust" >&2
        exit 1
    }
    [[ "$actual_cargo" == "$expected_cargo" ]] || {
        echo "Cargo toolchain mismatch: expected $expected_cargo, got $actual_cargo" >&2
        exit 1
    }
    [[ "$actual_just" == "$expected_just" ]] || {
        echo "just mismatch: expected $expected_just, got $actual_just" >&2
        exit 1
    }
    installed_targets=$(rustup target list --installed)
    for required_target in aarch64-apple-darwin x86_64-apple-darwin; do
        if ! print -r -- "$installed_targets" | grep -Fxq "$required_target"; then
            echo "missing Rust release target: $required_target" >&2
            exit 1
        fi
    done
    echo "$actual_rust"
    echo "$actual_cargo"
    echo "$actual_just"

verify-github-cli:
    #!/usr/bin/env zsh
    set -euo pipefail
    expected='gh version 2.95.0 '
    actual=$(gh --version | sed -n '1p')
    if [[ "$actual" != "$expected"* ]]; then
        echo "GitHub CLI mismatch: expected ${expected}..., got $actual" >&2
        exit 1
    fi
    echo "$actual"

verify-release-toolchain: verify-toolchain verify-github-cli

verify-toolchain: verify-core-toolchain
    #!/usr/bin/env zsh
    set -euo pipefail
    min_xcodegen='2.45.4'
    actual_xcodegen=$(xcodegen --version)
    if [[ ! "$actual_xcodegen" =~ '^Version: ([0-9]+\.[0-9]+\.[0-9]+)$' ]]; then
        echo "XcodeGen mismatch: expected Version: >= $min_xcodegen, got $actual_xcodegen" >&2
        exit 1
    fi
    xcodegen_semver="${match[1]}"
    IFS=. read -r xg_major xg_minor xg_patch <<< "$xcodegen_semver"
    if (( 10#$xg_major < 2 || (10#$xg_major == 2 && (10#$xg_minor < 45 || (10#$xg_minor == 45 && 10#$xg_patch < 4))) )); then
        echo "XcodeGen mismatch: expected Version: >= $min_xcodegen, got $actual_xcodegen" >&2
        exit 1
    fi
    version=$(xcodebuild -version)
    xcode_line=$(print -r -- "$version" | sed -n '1p')
    build_line=$(print -r -- "$version" | sed -n '2p')
    expected_xcode_major='27'
    if [[ ! "$xcode_line" =~ "^Xcode ${expected_xcode_major}(\.[0-9]+)*$" ]] || [[ ! "$build_line" =~ "^Build version ${expected_xcode_major}[A-Za-z0-9]+$" ]]; then
        echo "Xcode toolchain mismatch; expected: Xcode ${expected_xcode_major}.x / Build version ${expected_xcode_major}*" >&2
        echo "selected toolchain reports:" >&2
        echo "$version" >&2
        exit 1
    fi
    echo "$actual_xcodegen"
    echo "$version"

ci-local: verify-toolchain check-specs ci-core test-app build-release

ci: ci-local

# --- Documentation and product website -------------------------------------

check-site:
    python3 tools/docs/check_site.py

# Validate every DevCouncil 7-layer specification under specs/. Needs the
# `devcouncil` binary on PATH and fails loudly without it; local only, since
# CI runners do not carry the binary.
check-specs:
    devcouncil spec validate --all --strict

sync-docs:
    python3 tools/docs/sync_contracts.py

check-docs: check-site
    python3 tools/docs/sync_contracts.py --check
    cd core && cargo test --locked --test docs_contract

# Static preview: no build or package installation, loopback only.
website $PORT="8000":
    python3 -m http.server "$PORT" --bind 127.0.0.1 --directory website
