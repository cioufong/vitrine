#!/bin/bash
# Checks a 3D runtime archive made by scripts/build-3d-runtime.sh. Usage: 3d-runtime-check.sh ARCHIVE
# Expects manifest.json next to the archive. Extracts to a temp dir and fails (listing every failed
# check) if:
#   (a) any Mach-O's dependencies, install name or LC_RPATH mention /Users/ or a build sysroot,
#   (b) bin/qemu-system-aarch64 --version fails with no DYLD_* variables set,
#   (c) -device help lacks virtio-gpu-gl-pci,
#   (d) the QEMU binary lacks the com.apple.security.hypervisor entitlement,
#   (e) the archive's SHA-256 differs from manifest.json,
# plus layout checks: required files exist (including the dlopened EGL, GLESv2, dxmt-native and
# MoltenVK, which (b) and (c) never load), every Mach-O has a valid signature, and the MoltenVK ICD
# JSON has a relative library_path that resolves inside the runtime, and:
#   (f) libepoxy's dlopen names for ANGLE are the @rpath forms (no working-directory-relative path
#       left), they resolve through QEMU's ../Frameworks rpath, and (on a Mac with Hypervisor access) a
#       QEMU started from / with SPICE GL actually maps EGL/GLESv2 from the runtime,
#   (g) share/licenses/ has COMPONENTS.txt and a non-empty licence directory for every component,
#       including the GPL-2.0 and LGPL-2.1 texts.
#   (h) no file in the archive, binaries included (grep -a), contains a build-machine path: /Users/,
#       /private/tmp/, /private/var/folders/ or build/runtime3d/.
#   (i) QEMU's data directories (-L help) relocate into the runtime's share/ (share/qemu must be among
#       them), and the option ROM its virtio-net needs (efi-virtio.rom) is there.
#   (j) every tar entry is owned by root:wheel, 0:0 (no builder login name or group in the headers).
set -uo pipefail

archive=${1:?usage: 3d-runtime-check.sh ARCHIVE}
[ -f "$archive" ] || { echo "no such archive: $archive" >&2; exit 2; }
archive=$(cd "$(dirname "$archive")" && pwd)/$(basename "$archive")
manifest=$(dirname "$archive")/manifest.json

tmp=$(mktemp -d "${TMPDIR:-/tmp}/runtime3d-check.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
failures=0
fail() { echo "FAIL $*"; failures=$((failures + 1)); }
pass() { echo "ok   $*"; }

tar -xzf "$archive" -C "$tmp" || { echo "cannot extract $archive" >&2; exit 2; }
root=$tmp
qemu=$root/bin/qemu-system-aarch64

# Layout.
for f in bin/qemu-system-aarch64 bin/virgl_render_server lib/libMoltenVK.dylib \
  Frameworks/EGL.framework/Versions/A/EGL Frameworks/GLESv2.framework/Versions/A/GLESv2 \
  Frameworks/dxmt-native.framework/Versions/A/dxmt-native share/vulkan/icd.d/MoltenVK_icd.json SOURCES.txt; do
  [ -e "$root/$f" ] || fail "layout: missing $f"
done

machos=()
while IFS= read -r -d '' f; do
  case $(file -b "$f") in *Mach-O*) machos+=("$f") ;; esac
done < <(find "$root" -type f -print0)
[ ${#machos[@]} -gt 0 ] || fail "layout: no Mach-O files in archive"

# (a) No absolute build paths in load commands.
bad=0
for f in "${machos[@]}"; do
  rel=${f#"$root"/}
  hits=$( { otool -L "$f" | tail -n +2; otool -l "$f" | awk '/cmd LC_RPATH/{r=1} r&&/ path /{print; r=0}'; } |
    grep -E '/Users/|sysroot' || true)
  if [ -n "$hits" ]; then
    bad=1
    fail "(a) $rel references a build path:"
    echo "$hits" | head -5 | sed 's/^/       /'
  fi
done
[ $bad = 0 ] && pass "(a) no /Users/ or sysroot paths in ${#machos[@]} Mach-O files"

# (h) No build-machine path anywhere, in any file.
nfiles=$(find "$root" -type f | wc -l | tr -d ' ')
hits=$(cd "$root" && grep -rlaE '/Users/|/private/tmp/|/private/var/folders/|build/runtime3d/' . || true)
if [ -n "$hits" ]; then
  fail "(h) build-machine paths in:"
  echo "$hits" | sed 's/^/       /'
else
  pass "(h) no /Users/, /private/tmp/, /private/var/folders/ or build/runtime3d/ in any of $nfiles files"
fi

# (j) Tar headers: every entry owned by root:wheel, by name and by number.
names=$(/usr/bin/tar -tvzf "$archive" | awk '$3 != "root" || $4 != "wheel"')
ids=$(/usr/bin/tar --numeric-owner -tvzf "$archive" | awk '$3 != "0" || $4 != "0"')
nent=$(/usr/bin/tar -tzf "$archive" | wc -l | tr -d ' ')
if [ -n "$names$ids" ]; then
  fail "(j) tar entries not owned by root:wheel (0:0):"
  printf '%s\n%s\n' "$names" "$ids" | grep -v '^$' | head -5 | sed 's/^/       /'
else
  pass "(j) all $nent tar entries owned by root:wheel (0:0)"
fi

# (b) Runs with a clean environment (no DYLD_*), from an unrelated working directory.
if [ -x "$qemu" ]; then
  if out=$(cd / && env -i PATH=/usr/bin:/bin "$qemu" --version 2>&1); then
    pass "(b) --version: $(echo "$out" | head -1)"
  else
    fail "(b) qemu-system-aarch64 --version failed:"
    echo "$out" | head -10 | sed 's/^/       /'
  fi
  # (c) The GL virtio-gpu device is compiled in.
  if out=$(cd / && env -i PATH=/usr/bin:/bin "$qemu" -device help 2>&1) && grep -q '"virtio-gpu-gl-pci"' <<<"$out"; then
    pass "(c) -device help lists virtio-gpu-gl-pci"
  else
    fail "(c) -device help lacks virtio-gpu-gl-pci"
    echo "$out" | head -5 | sed 's/^/       /'
  fi
  # (d) Hypervisor entitlement.
  ents=$(codesign -d --entitlements - "$qemu" 2>&1 || true)
  if grep -q 'com.apple.security.hypervisor' <<<"$ents"; then
    pass "(d) com.apple.security.hypervisor entitlement present"
  else
    fail "(d) qemu-system-aarch64 lacks com.apple.security.hypervisor"
  fi
  # (i) Data directories relative to the executable, not baked-in build paths.
  rroot=$(cd "$root" && pwd -P)
  iok=0
  sawqemu=0
  ldirs=$("$qemu" -L help 2>&1)
  [ -n "$ldirs" ] && iok=1
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    # (qemu-firmware need not exist; resolve its parent then)
    rd=$( (cd "$d" 2>/dev/null && pwd -P) || (cd "$(dirname "$d")" 2>/dev/null && echo "$(pwd -P)/$(basename "$d")") || echo "$d")
    case $rd in "$rroot"/share/*) ;; *) iok=0; fail "(i) QEMU data directory outside the runtime: $d" ;; esac
    [ "$rd" = "$rroot/share/qemu" ] && sawqemu=1
  done <<<"$ldirs"
  [ $sawqemu = 1 ] || { iok=0; fail "(i) -L help does not list <runtime>/share/qemu (output: ${ldirs:-nothing})"; }
  [ -f "$root/share/qemu/efi-virtio.rom" ] || { iok=0; fail "(i) share/qemu/efi-virtio.rom missing"; }
  [ $iok = 1 ] && pass "(i) QEMU data directories (-L help) relocate into share/; efi-virtio.rom present"
else
  fail "(b) bin/qemu-system-aarch64 missing or not executable"
  fail "(c) skipped: no QEMU binary"
  fail "(d) skipped: no QEMU binary"
  fail "(i) skipped: no QEMU binary"
fi

# (e) SHA-256 matches manifest.json.
actual=$(shasum -a 256 "$archive" | awk '{print $1}')
if [ -f "$manifest" ]; then
  expected=$(plutil -extract sha256 raw -o - "$manifest" 2>/dev/null || true)
  if [ "$expected" = "$actual" ]; then
    pass "(e) sha256 $actual matches manifest.json"
  else
    fail "(e) sha256 $actual != manifest.json's '${expected}'"
  fi
else
  fail "(e) no manifest.json next to the archive"
fi

# Signatures.
badsig=0
for f in "${machos[@]}"; do
  codesign --verify --strict "$f" 2>/dev/null || { badsig=1; fail "signature: ${f#"$root"/} is not validly signed"; }
done
[ $badsig = 0 ] && pass "signature: all ${#machos[@]} Mach-O files verify"

# (f) EGL dlopen: static check of libepoxy's strings, then a short GL launch.
epoxy=$root/lib/libepoxy.0.dylib
if [ -f "$epoxy" ]; then
  estr=$(strings -a "$epoxy")
  fok=1
  for fw in EGL GLESv2; do
    if ! grep -qxF "@rpath/$fw.framework/$fw" <<<"$estr"; then fok=0; fail "(f) libepoxy has no @rpath/$fw.framework/$fw dlopen name"; fi
    if grep -qE "^$fw\.framework/" <<<"$estr"; then fok=0; fail "(f) libepoxy still has a relative $fw.framework dlopen name"; fi
    # @rpath -> @executable_path/../Frameworks (QEMU's rpath) -> <root>/Frameworks/<fw>.framework/<fw>
    [ -f "$root/Frameworks/$fw.framework/$fw" ] || { fok=0; fail "(f) @rpath/$fw.framework/$fw does not resolve under Frameworks/"; }
  done
  rps=$(otool -l "$qemu" 2>/dev/null | awk '/cmd LC_RPATH/{r=1} r&&/ path /{print $2; r=0}')
  grep -qxF '@executable_path/../Frameworks' <<<"$rps" || { fok=0; fail "(f) qemu-system-aarch64 lacks the @executable_path/../Frameworks rpath"; }
  [ $fok = 1 ] && pass "(f) libepoxy dlopens @rpath/EGL.framework/EGL and @rpath/GLESv2.framework/GLESv2; both resolve"
  if [ -x "$qemu" ] && [ "$(sysctl -n kern.hv_support 2>/dev/null)" = 1 ]; then
    sock=$(mktemp -d "${TMPDIR:-/tmp}/r3d.XXXXXX")
    (cd / && exec env -i PATH=/usr/bin:/bin ANGLE_DEFAULT_PLATFORM=metal "$qemu" -nodefaults -S \
      -machine virt -accel hvf -cpu host -m 256 -device virtio-gpu-gl-pci \
      -spice "unix=on,addr=$sock/s,disable-ticketing=on,gl=es" -display none >"$sock/out" 2>&1) &
    qpid=$!
    loaded=""
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      sleep 1
      kill -0 $qpid 2>/dev/null || break
      maps=$(vmmap "$qpid" 2>/dev/null || true)
      if grep -q "/Frameworks/EGL.framework/Versions/A/EGL" <<<"$maps" && grep -q "/Frameworks/GLESv2.framework/Versions/A/GLESv2" <<<"$maps"; then
        loaded=1; break
      fi
    done
    kill $qpid 2>/dev/null; wait $qpid 2>/dev/null
    if [ -n "$loaded" ]; then
      pass "(f) QEMU started from / with SPICE gl=es mapped the runtime's EGL and GLESv2"
    else
      fail "(f) QEMU started from / with SPICE gl=es did not map EGL/GLESv2:"
      head -5 "$sock/out" | sed 's/^/       /'
    fi
    rm -rf "${sock:?}"
  else
    echo "skip (f) GL launch: no Hypervisor support on this machine"
  fi
else
  fail "(f) lib/libepoxy.0.dylib missing"
fi

# (g) Licence texts.
lic=$root/share/licenses
if [ -f "$lic/COMPONENTS.txt" ]; then
  gok=1
  dirs=$(awk 'NR > 3 && $1 ~ /\/$/ { print $1 }' "$lic/COMPONENTS.txt")
  [ -n "$dirs" ] || { gok=0; fail "(g) COMPONENTS.txt lists no components"; }
  for d in $dirs; do
    if [ -z "$(find "$lic/$d" -type f -size +0 2>/dev/null)" ]; then gok=0; fail "(g) share/licenses/$d has no licence texts"; fi
  done
  grep -rqs 'GNU GENERAL PUBLIC LICENSE' "$lic/qemu" && grep -rqs 'Version 2, June 1991' "$lic/qemu" ||
    { gok=0; fail "(g) share/licenses/qemu lacks the GPL-2.0 text"; }
  grep -rqs 'GNU LESSER GENERAL PUBLIC LICENSE' "$lic/qemu" "$lic/glib" ||
    { gok=0; fail "(g) LGPL-2.1 text missing"; }
  [ $gok = 1 ] && pass "(g) share/licenses: $(wc -w <<<"$dirs" | tr -d ' ') components with licence texts"
else
  fail "(g) share/licenses/COMPONENTS.txt missing"
fi

# ICD JSON: relative library_path that resolves from the JSON's directory.
icd=$root/share/vulkan/icd.d/MoltenVK_icd.json
if [ -f "$icd" ]; then
  lib=$(plutil -extract ICD.library_path raw -o - "$icd" 2>/dev/null || true)
  case $lib in
    "") fail "icd: no ICD.library_path" ;;
    /*) fail "icd: library_path is absolute: $lib" ;;
    *) if [ -f "$(dirname "$icd")/$lib" ]; then pass "icd: library_path $lib resolves"; else fail "icd: $lib does not resolve"; fi ;;
  esac
fi

if [ $failures -gt 0 ]; then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
