# Shared prologue of the QEMU end-to-end tests in scripts/tests: source it right after `set` (it sets
# no shell options itself). It moves to the repository root and provides:
#   e2e_iso <glob>     the newest cached image matching <glob> under the Linux cache, or nothing
#   e2e_setup <vm>...  builds vitrinectl (debug) into $BIN, or takes the one in $E2E_BIN, points VITRINE_HOME at a throwaway library
#                      and, on exit, force-stops those VMs and removes the library and the one path in $E2E_CLEANUP
#   e2e_check_folder   ends the script unless its argument is a new folder, as `mktemp -d` makes them
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
E2E_CACHE="${VITRINE_CACHE:-$HOME/Library/Caches/Vitrine}/linux"
E2E_CLEANUP=""
E2E_VMS=""

e2e_iso() { { ls "$E2E_CACHE"/$1 2>/dev/null || true; } | tail -1; }

e2e_setup() {
    BIN=${E2E_BIN:-$(./scripts/build-cli.sh debug | tail -1)}
    [ -x "$BIN" ] || { echo "FAIL: no vitrinectl at '$BIN'" >&2; exit 1; }
    # With an empty VITRINE_HOME, vitrinectl uses the real library.
    export VITRINE_HOME=$(mktemp -d)
    e2e_check_folder "$VITRINE_HOME"
    E2E_VMS="$*"
    trap e2e_cleanup EXIT
}

e2e_check_folder() {
    [ -n "$1" ] && [ -d "$1" ] && [ -z "$(ls -A "$1")" ] && ! [ "$1" -ef "$HOME/Library/Application Support/Vitrine/VMs" ] && return
    echo "FAIL: no new temporary folder (got '$1')" >&2
    exit 1
}

e2e_cleanup() {
    for vm in $E2E_VMS; do "$BIN" stop "$vm" --force >/dev/null 2>&1 || true; done
    rm -rf "$VITRINE_HOME" ${E2E_CLEANUP:+"$E2E_CLEANUP"}
}
