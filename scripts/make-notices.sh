#!/bin/bash
# Regenerates THIRD_PARTY_NOTICES from the license files of the Go modules (and the Go standard
# library) that are compiled into the bundled guest agents and network gateway. Run after changing a go.mod.
set -euo pipefail
cd "$(dirname "$0")/.."
out=THIRD_PARTY_NOTICES
modcache=$(go env GOMODCACHE)
goroot=$(cd guest/linux-agent && go env GOROOT)
# The license files are read from the module cache, which is empty on a fresh machine (CI).
(cd guest/linux-agent && go mod download all)
# Only what the gateway links: gVisor's own requirements are many more.
(cd gateway && go mod download gvisor.dev/gvisor && go list -deps ./cmd/vitrine-gateway >/dev/null)
{
  echo "Third-party software in Vitrine"
  echo "==============================="
  echo
  echo "Vitrine.app bundles guest agents for Linux and Windows built from guest/linux-agent. Those"
  echo "binaries statically include the following components. QEMU, swtpm and Samba are not"
  echo "distributed with Vitrine; they run as separate programs installed by the user. The optional"
  echo "3D runtime, downloaded on demand and never bundled in Vitrine.app, is listed in the last section."
  echo
  emit() { # name version license-file
    echo "------------------------------------------------------------------------------"
    echo "$1${2:+ $2}"
    echo "------------------------------------------------------------------------------"
    sed -e 's#^// \{0,1\}##' "$3"
    echo
  }
  # No toolchain version in the heading: CI and local builds may use different Go patch releases.
  emit "Go standard library" "" "$goroot/LICENSE"
  (cd guest/linux-agent && go list -m -f '{{if not .Main}}{{.Path}} {{.Version}}{{end}}' all) | while read -r path version; do
    [ -n "$path" ] || continue
    dir="$modcache/$path@$version"
    lic=""
    for f in "$dir"/LICENSE* "$dir"/COPYING*; do [ -f "$f" ] && { lic=$f; break; }; done
    [ -n "$lic" ] || { echo "no license file for $path $version" >&2; exit 1; }
    emit "$path" "$version" "$lic"
  done
  echo "=============================================================================="
  echo "Network gateway (Vitrine.app/Contents/MacOS/vitrine-gateway, built from gateway/)"
  echo "=============================================================================="
  echo
  echo "Also includes the Go standard library, above."
  echo
  (cd gateway && go list -deps -f '{{with .Module}}{{if not .Main}}{{.Path}} {{.Version}}{{end}}{{end}}' ./cmd/vitrine-gateway | sort -u) | while read -r path version; do
    [ -n "$path" ] || continue
    dir="$modcache/$path@$version"
    lic=""
    for f in "$dir"/LICENSE* "$dir"/COPYING*; do [ -f "$f" ] && { lic=$f; break; }; done
    [ -n "$lic" ] || { echo "no license file for $path $version" >&2; exit 1; }
    emit "$path" "$version" "$lic"
  done
  # The 3D runtime archive (scripts/build-3d-runtime.sh). Its components run only inside the runtime's
  # own QEMU process; Vitrine.app links none of them. Exact commits: scripts/3d-runtime.lock.
  echo "=============================================================================="
  echo "3D runtime (vitrine-runtime3d-<version>-arm64.tar.gz, downloaded on demand)"
  echo "=============================================================================="
  echo
  echo "Built from UTM's build_dependencies.sh at the commits in scripts/3d-runtime.lock; the archive's"
  echo "SOURCES.txt and manifest.json repeat them, and the release hosting the archive links the exact"
  echo "source of every component. Each component is under the licence named below; the archive's"
  echo "share/licenses/ holds every component's full licence and copyright texts."
  echo
  grep -vE '^[[:space:]]*(#|$)' scripts/3d-runtime-components.txt | while IFS='|' read -r _ name licence source _; do
    printf '%-34s %-28s %s\n' "$name" "$licence" "$source"
  done
} > "$out"
echo "wrote $out"
