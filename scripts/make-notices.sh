#!/bin/bash
# Regenerates THIRD_PARTY_NOTICES from the license files of the Go modules (and the Go standard
# library) that are compiled into the bundled guest agents. Run after changing guest/linux-agent/go.mod.
set -euo pipefail
cd "$(dirname "$0")/.."
out=THIRD_PARTY_NOTICES
modcache=$(go env GOMODCACHE)
goroot=$(cd guest/linux-agent && go env GOROOT)
# The license files are read from the module cache, which is empty on a fresh machine (CI).
(cd guest/linux-agent && go mod download all)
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
  # The 3D runtime archive (scripts/build-3d-runtime.sh). Its components run only inside the runtime's
  # own QEMU process; Vitrine.app links none of them. Exact commits: scripts/3d-runtime.lock.
  echo "=============================================================================="
  echo "3D runtime (vitrine-runtime3d-<version>-arm64.tar.gz, downloaded on demand)"
  echo "=============================================================================="
  echo
  echo "Built from UTM's build_dependencies.sh at the commits in scripts/3d-runtime.lock; the archive's"
  echo "SOURCES.txt and manifest.json repeat them, and the release hosting the archive links the exact"
  echo "source of every component. Each component is under the licence named below; the full texts"
  echo "ship with each project's source."
  echo
  while IFS='|' read -r name licence source; do
    printf '%-34s %-28s %s\n' "$name" "$licence" "$source"
  done <<'EOF'
QEMU 10.0.12-utm|GPL-2.0-only (parts -or-later)|https://github.com/utmapp/qemu
virglrenderer (UTM fork)|MIT|https://github.com/utmapp/virglrenderer
libepoxy (UTM fork)|MIT|https://github.com/utmapp/libepoxy
ANGLE (WebKit, UTM fork)|BSD-3-Clause|https://github.com/utmapp/WebKit
MoltenVK (UTM fork)|Apache-2.0|https://github.com/utmapp/MoltenVK
Vulkan-Loader (fork)|Apache-2.0|https://github.com/osy/Vulkan-Loader
DXMT (UTM fork)|LGPL-2.1-or-later|https://github.com/utmapp/dxmt
GLib 2.83.0 (with PCRE2 10.44)|LGPL-2.1-or-later; PCRE2: BSD-3-Clause|https://gitlab.gnome.org/GNOME/glib
spice-server 0.14.3|LGPL-2.1-or-later|https://gitlab.freedesktop.org/spice/spice
GStreamer 1.19.1 (core, app, base)|LGPL-2.1-or-later|https://gstreamer.freedesktop.org
libslirp 4.9.1|BSD-3-Clause|https://gitlab.freedesktop.org/slirp/libslirp
libusb 1.0.25|LGPL-2.1-or-later|https://github.com/libusb/libusb
usbredir 0.14.0 (usbredirparser)|LGPL-2.1-or-later|https://gitlab.freedesktop.org/spice/usbredir
pixman 0.38.0|MIT|https://gitlab.freedesktop.org/pixman/pixman
libjpeg-turbo 1.5.3|IJG, BSD-3-Clause, Zlib|https://github.com/libjpeg-turbo/libjpeg-turbo
zstd 1.5.2|BSD-3-Clause|https://github.com/facebook/zstd
Opus 1.3|BSD-3-Clause|https://opus-codec.org
OpenSSL 1.1.1b|OpenSSL AND SSLeay|https://www.openssl.org
gettext 0.22.5 (libintl)|LGPL-2.1-or-later|https://www.gnu.org/software/gettext
libiconv 1.16|LGPL-2.1-or-later|https://www.gnu.org/software/libiconv
libffi 3.5.0|MIT|https://github.com/libffi/libffi
EDK II firmware (share/qemu)|BSD-2-Clause-Patent|https://github.com/tianocore/edk2
iPXE option ROMs (share/qemu)|GPL-2.0-or-later|https://ipxe.org
EOF
} > "$out"
echo "wrote $out"
