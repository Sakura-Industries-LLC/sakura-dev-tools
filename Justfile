set shell := ["bash", "-cu"]

set dotenv-load

mod local 'just/local.just'

_default:
    @just --list

# Setup moon for local use/development
moon-setup:
    moon sync config-schemas

# Check if anything is outdated
outdated:
    ./tools/outdated.py

# Check if any tools have updates and update to their latest versions
outdated-update:
    ./tools/outdated.py --update

# Build the container setup for the native platform, or all release platforms.
build-setup *args:
    #!/usr/bin/env bash
    set -euo pipefail

    case "{{ args }}" in
        "")
            just _build-setup
            ;;
        --all)
            # The final image tag is reused by each single-platform build.
            # Remove a manifest from an earlier --all run before that reuse.
            podman manifest rm sakura-dev-tools:latest 2>/dev/null || true
            podman image rm sakura-dev-tools:latest 2>/dev/null || true

            for architecture in amd64 arm64; do
                CONTAINER_PLATFORM="linux/${architecture}" SKIP_PODMAN_PRUNE=1 just _build-setup
                podman tag sakura-dev-tools:latest "sakura-dev-tools:latest-${architecture}"
            done

            podman image rm sakura-dev-tools:latest
            podman manifest create sakura-dev-tools:latest
            podman manifest add sakura-dev-tools:latest sakura-dev-tools:latest-amd64
            podman manifest add sakura-dev-tools:latest sakura-dev-tools:latest-arm64
            ;;
        *)
            echo "usage: just build-setup [--all]" >&2
            exit 2
            ;;
    esac

_build-setup:
    #!/usr/bin/env bash
    set -euo pipefail

    podman_build_args=()
    if [[ -n "${CONTAINER_PLATFORM:-}" ]]; then
        podman_build_args+=(--platform "${CONTAINER_PLATFORM}")
    fi
    podman_build() {
        podman build "${podman_build_args[@]}" "$@"
    }

    podman_build --pull=always -f tools/Containerfile.00-base-os -t sakura-dev-tools:00-base-os \
        --build-arg DEBIAN_TAG .

    builder_pids=()
    start_builder() {
        local stage="$1"
        shift
        (exec podman build "${podman_build_args[@]}" \
            -f "tools/Containerfile.$stage" -t "sakura-dev-tools:$stage" "$@" .) &
        builder_pids+=("$!")
    }
    cleanup() {
        local status=$?
        trap - EXIT
        for pid in "${builder_pids[@]}"; do
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        done
        exit "$status"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    start_builder 01a-pdf2htmlex-builder --build-arg PDF2HTMLEX_COMMIT
    start_builder 01b-drawio-builder --build-arg DRAWIO_VERSION
    start_builder 01c-proverif-builder --build-arg PROVERIF_VERSION --build-arg PROVERIF_SHA256
    start_builder 01d-macos-sdk-builder --build-arg MACOS_SDK_VERSION --build-arg MACOS_SDK_SHA256
    podman_build -f tools/Containerfile.01-mise -t sakura-dev-tools:01-mise \
        --build-arg MISE_VERSION .

    start_builder 02a-android-builder \
        --build-arg ANDROID_PACKAGES --build-arg ANDROID_SYSTEM_IMAGE \
        --build-arg ANDROID_COMMAND_LINE_TOOLS_URL --build-arg ANDROID_COMMAND_LINE_TOOLS_SHA1 \
        --build-arg ANDROID_PLATFORM_TOOLS_URL --build-arg ANDROID_PLATFORM_TOOLS_SHA1 \
        --build-arg ANDROID_EMULATOR_URL --build-arg ANDROID_EMULATOR_SHA1
    podman_build -f tools/Containerfile.02-rust -t sakura-dev-tools:02-rust \
        --build-arg RUST_NIGHTLY_VERSION .

    for index in "${!builder_pids[@]}"; do
        pid="${builder_pids[$index]}"
        status=0
        wait "$pid" || status=$?
        unset 'builder_pids[index]'
        if (( status != 0 )); then
            exit "$status"
        fi
    done

    podman_build -f tools/Containerfile.zz-tools -t sakura-dev-tools:latest-all .
    # Flatten the completed image without rerunning installation or losing metadata.
    printf 'FROM sakura-dev-tools:latest-all\n' | \
        podman_build --pull=never --squash-all -f - -t sakura-dev-tools:latest .
    if [[ -z "${CI:-}" ]]; then
        scripts/report-image-sizes.py
    fi
    if [[ "${SKIP_PODMAN_PRUNE:-}" != "1" ]]; then
        echo "Cleaning up stale podman layers..."
        podman image prune --force
    fi
    echo "DONE!"

# Make sure cache-dirs exist
setup-cache-dir:
    mkdir -p .moon/cache
    mkdir -p .moon/podman-cache

# Fix what can be fixed
fix: setup-cache-dir build-setup (_container-mount "moon run :fix")

# Run a CI run inside Podman.
ci: setup-cache-dir build-setup (_container-mount "moon run :ci")

# Run Fix + CI run inside Podman.
fix-ci: setup-cache-dir build-setup (_container-mount "moon run :fix && moon run :ci")

# Execute a shell directly inside the build container.
container-shell: (_container-mount "bash")

# Common mounted container
_container-mount *cmd:
    mkdir -p .moon/podman-cache
    podman run --rm \
        --network=host \
        -it \
        -v .:/repo:rw \
        -v .moon/podman-cache:/repo/.moon/cache:rw \
        -w /repo \
        sakura-dev-tools:latest \
        bash -c '{{ cmd }}'
