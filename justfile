set shell := ["bash", "-euo", "pipefail", "-c"]

APP := "/Applications/Kiri.app"
ARCHIVE_DIR := env_var("HOME") / ".cache/kiri/versions"

[private]
_default:
    @just --list --unsorted --list-heading '' --list-prefix='- '

# rebase local changes onto upstream (main carries them, so the fork can't be synced by gh); publish with push-fork
pull:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "→ fetching upstream"
    git fetch upstream
    echo "→ rebasing $(git branch --show-current) onto upstream/main"
    git rebase --autostash upstream/main
    echo "✓ pull complete, $(git rev-list --count upstream/main..HEAD) local commits on top"

# force-push main to the fork after a pull rewrote it; asks first
push-fork:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ "$(git branch --show-current)" == main ]] || { echo "✗ not on main" >&2; exit 1; }
    git fetch origin
    echo "→ origin/main: $(git log -1 --format='%h %s' origin/main)"
    echo "→ main:        $(git log -1 --format='%h %s' main)"
    read -r -p "Force-push main to origin, replacing its history? [y/N] " confirm
    [[ "$confirm" == [yY] ]] || exit 0
    git push --force-with-lease=main:origin/main origin main
    echo "✓ pushed"

# add the guest's Rust target and check a Docker engine is up for the kernel build
setup:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "→ adding Rust target aarch64-unknown-linux-musl"
    rustup target add aarch64-unknown-linux-musl
    echo "→ checking for a Docker engine"
    docker info >/dev/null 2>&1 || { echo "✗ no Docker engine answers; start OrbStack first" >&2; exit 1; }
    echo "✓ setup complete"

# build Kiri.app, sign it with your keychain certificate and install it to /Applications
install:
    #!/usr/bin/env bash
    set -euo pipefail
    log=$(mktemp); trap 'rm -f "$log"' EXIT
    run_quiet() {
        local label="$1"; shift
        echo "→ $label"
        "$@" >"$log" 2>&1 || { local rc=$?; echo "✗ $label failed:" >&2; cat "$log" >&2; exit $rc; }
    }
    if [[ -z "${KIRI_SIGN_IDENTITY:-}" ]]; then
        ids=$(security find-identity -v -p codesigning | grep -E '^ +[0-9]+\) [0-9A-F]{40} "' | sed -E 's/^ +[0-9]+\) //' || true)
        [[ -n "$ids" ]] || { echo "✗ no code signing certificate in the keychain (KIRI_SIGN_IDENTITY=- signs ad hoc)" >&2; exit 1; }
        if [[ $(wc -l <<<"$ids") -gt 1 ]]; then
            command -v fzf >/dev/null || { echo "fzf required: brew install fzf"; exit 1; }
            ids=$(fzf --header="Select the signing certificate" <<<"$ids") || exit 0
        fi
        export KIRI_SIGN_IDENTITY="${ids%% *}"
        echo "→ signing with ${ids#* }"
    fi
    # the global DOCKER_DEFAULT_PLATFORM=linux/amd64 would run the kernel build under Rosetta
    export DOCKER_DEFAULT_PLATFORM=linux/arm64
    if [[ ! -f guest/out/Image || -n $(find guest/kernel -newer guest/out/Image -print -quit) ]]; then
        run_quiet "building guest kernel (the first build takes several minutes)" cargo xtask kernel
    fi
    if [[ ! -f guest/out/data.img ]]; then
        run_quiet "building data disk template" cargo xtask disk
    fi
    run_quiet "building guest agent" cargo xtask guest
    run_quiet "building and signing Kiri.app" cargo xtask app
    just _stop
    if [[ -d "{{ APP }}" ]]; then
        mkdir -p "{{ ARCHIVE_DIR }}"
        prev_version=$(defaults read "{{ APP }}/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo unknown)
        archive_path="{{ ARCHIVE_DIR }}/Kiri-${prev_version}-$(stat -f %Sm -t %Y%m%d-%H%M%S "{{ APP }}/Contents/MacOS/kiri").app"
        echo "→ archiving previous install to $archive_path (rollback via: just install-rollback)"
        rm -rf "$archive_path"
        mv "{{ APP }}" "$archive_path"
    fi
    echo "→ installing to {{ APP }}"
    ditto target/Kiri.app "{{ APP }}"
    open "{{ APP }}"
    echo "✓ installed $(git rev-parse --short HEAD), try: docker --context kiri run --rm alpine echo hello"

# restore an archived Kiri.app
[private]
install-rollback:
    #!/usr/bin/env bash
    set -euo pipefail
    command -v fzf >/dev/null || { echo "fzf required: brew install fzf"; exit 1; }
    [[ -n "$(ls -A "{{ ARCHIVE_DIR }}" 2>/dev/null)" ]] || { echo "No archived versions to roll back to."; exit 0; }
    sel=$(ls -t "{{ ARCHIVE_DIR }}" | fzf --header="Select the Kiri.app to restore") || exit 0
    read -r -p "Replace {{ APP }} with $sel? [y/N] " confirm
    [[ "$confirm" == [yY] ]] || exit 0
    just _stop
    rm -rf "{{ APP }}"
    ditto "{{ ARCHIVE_DIR }}/$sel" "{{ APP }}"
    open "{{ APP }}"
    echo "✓ restored $sel"

# undo kiri setup, remove the app and build outputs; asks before deleting images and volumes
uninstall:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -d "{{ APP }}" ]]; then
        echo "→ undoing kiri setup (contexts, LaunchAgent, PATH line, *.kiri.local, docker.sock)"
        "{{ APP }}/Contents/MacOS/kiri" setup --uninstall
        just _stop
        echo "→ removing {{ APP }}"
        rm -rf "{{ APP }}"
    fi
    data="$HOME/Library/Application Support/Kiri"
    if [[ -d "$data" || -d "$HOME/.kiri" ]]; then
        read -r -p "Delete Kiri's images, volumes and containers ($data, ~/.kiri)? This cannot be undone. [y/N] " confirm
        if [[ "$confirm" == [yY] ]]; then
            echo "→ removing Kiri's data"
            rm -rf "$data" "$HOME/.kiri"
        fi
    fi
    echo "→ removing build outputs"
    rm -rf target guest/out
    docker volume rm kiri-kbuild >/dev/null 2>&1 || true
    echo "✓ uninstall complete"

# remove the app and build outputs, then build and install from scratch
reinstall: uninstall setup install

[private]
_stop:
    #!/usr/bin/env bash
    set -euo pipefail
    pgrep -f "{{ APP }}/Contents/MacOS/kiri" >/dev/null || exit 0
    echo "→ stopping Kiri (its running containers stop too)"
    launchctl bootout "gui/$(id -u)/dev.kiri.daemon" 2>/dev/null || true
    pkill -TERM -f "{{ APP }}/Contents/MacOS/kiri" || true
    for _ in $(seq 350); do
        pgrep -f "{{ APP }}/Contents/MacOS/kiri" >/dev/null || exit 0
        sleep 0.1
    done
    echo "⚠ Kiri did not stop within 35 s, killing it"
    pkill -KILL -f "{{ APP }}/Contents/MacOS/kiri" || true
