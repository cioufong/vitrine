#!/bin/bash
# Builds the 3D runtime archive: UTM's fork of QEMU (qemu-system-aarch64 with virtio-gpu-gl),
# virgl_render_server, and the libraries and frameworks they load (virglrenderer, libepoxy, ANGLE,
# Vulkan loader, MoltenVK, DXMT). Vitrine downloads it on demand; it is never bundled in Vitrine.app.
#
# Usage: scripts/build-3d-runtime.sh [--from-sysroot DIR] [--sources DIR] [--version V]
#   --from-sysroot DIR  package an existing UTM sysroot (e.g. …/UTM/sysroot-macOS-arm64) instead of
#                       cloning UTM at the commit in scripts/3d-runtime.lock and running its
#                       build_dependencies.sh (hours, tens of GB).
#   --sources DIR       UTM's unpacked source tree the sysroot was built from, for the licence texts
#                       (default: build-macOS-arm64 next to the sysroot)
#   --version V         archive version (default: dev)
# Signing: ad-hoc unless VITRINE_SIGN_IDENTITY is set; hardened runtime on every Mach-O. Ad-hoc builds
# also get com.apple.security.cs.disable-library-validation on the two executables (see below).
#
# Output (dist/ is gitignored):
#   dist/runtime3d/vitrine-runtime3d-<V>-arm64.tar.gz
#   dist/runtime3d/manifest.json   { "version", "sha256", "sources": [{ "name", "repo", "commit" }],
#                                    "patches": [{ "component", "file", "sha256" }] }
# Archive layout: bin/qemu-system-aarch64, bin/virgl_render_server, Frameworks/ (EGL, GLESv2,
# dxmt-native, vulkan.1), lib/ (QEMU's dylib closure, Vulkan loader, MoltenVK),
# share/vulkan/icd.d/MoltenVK_icd.json, share/qemu/ (keymaps, option ROMs, aarch64 edk2),
# share/licenses/ (COMPONENTS.txt + every component's licence texts, per scripts/3d-runtime-components.txt),
# share/patches/ (Vitrine's patches, see below), SOURCES.txt.
#
# Vitrine patches: every scripts/patches/<component>/*.patch (git format-patch output, applied in name
# order) is applied to a clean export of that component's checkout in the UTM source tree at the commit
# in scripts/3d-runtime.lock, and the component is rebuilt as UTM's build_dependencies.sh builds it
# (same meson options and cross file, --wrap-mode=nodownload) and installed over an APFS clone of the
# sysroot (build/runtime3d/sysroot), which is what gets packaged; the sysroot itself is never modified.
# Full builds and --from-sysroot builds both do this. Needs meson and ninja on PATH. Only components with
# a rebuild_<component> recipe in this script can carry patches (today: virglrenderer and qemu; QEMU is
# UTM's release tarball, checked against a pinned SHA-256, with UTM's patch applied, then Vitrine's). The
# patches are listed with their SHA-256 in SOURCES.txt and manifest.json ("patches") and shipped in
# share/patches/.
#
# No build-machine paths are shipped: the sysroot prefix that UTM's components bake in (default data
# directories, the render server path, ...) and any other /Users/<name> path are rewritten in every staged
# file to a neutral path of the same length (/opt/vitrine-runtime3d, /build, padded with "/." segments),
# so that no string changes length; the runtime never uses those defaults (see the launch contract).
# scripts/tests/3d-runtime-check.sh fails if any remains.
#
# Launch contract (no DYLD_* variables needed):
#   RENDER_SERVER_EXEC_PATH=<runtime>/bin/virgl_render_server  (the baked-in default is not a real path)
#   VK_DRIVER_FILES=<runtime>/share/vulkan/icd.d/MoltenVK_icd.json
#   ANGLE_DEFAULT_PLATFORM=metal; Windows guests: NPT_BACKEND=dxmt and NPT_D3D11/D3D12/DXGI_LIBRARY_PATH
#   = <runtime>/Frameworks/dxmt-native.framework/Versions/A/dxmt-native.
#   Any working directory works: libepoxy's dlopen of ANGLE is patched to @rpath/EGL.framework/EGL and
#   @rpath/GLESv2.framework/GLESv2, which dyld resolves through the executable's ../Frameworks rpath.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=$(pwd)
LOCK=scripts/3d-runtime.lock

SYSROOT=""
SOURCES=""
VERSION=dev
while [ $# -gt 0 ]; do
  case $1 in
    --from-sysroot) SYSROOT=${2:?--from-sysroot needs a directory}; shift 2 ;;
    --sources) SOURCES=${2:?--sources needs a directory}; shift 2 ;;
    --version) VERSION=${2:?--version needs a value}; shift 2 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ $VERSION =~ ^[A-Za-z0-9._-]+$ ]] || { echo "bad version: $VERSION" >&2; exit 2; }

say() { echo "==> $*" >&2; }
die() { echo "error: $*" >&2; exit 1; }
# quiet <tool> <args…> <file>: runs a Mach-O tool, hides its routine warnings, fails on errors.
quiet() {
  local out
  out=$("$@" 2>&1) || { echo "$out" >&2; die "$1 failed on ${*: -1}"; }
  [ -z "$out" ] || grep -vE 'invalidate the code signature|replacing existing signature' <<<"$out" >&2 || true
}

# Lock entries: "name repo commit [utm-var]" lines.
lock_entries() { grep -vE '^[[:space:]]*(#|$)' "$LOCK"; }
lock_field() { lock_entries | awk -v n="$1" -v f="$2" '$1 == n { print $f }'; }

# check_sources <patches/sources>: the UTM checkout's fork commits must equal the lock's.
check_sources() {
  local sources=$1 name repo commit var
  while read -r name repo commit var; do
    [ -n "${var:-}" ] || continue
    grep -q "^${var}_REPO=\"$repo\"" "$sources" || die "$name: $sources has a different ${var}_REPO than $LOCK"
    grep -q "^${var}_COMMIT=\"$commit\"" "$sources" || die "$name: $sources has a different ${var}_COMMIT than $LOCK"
  done < <(lock_entries)
}

WORK=$REPO/build/runtime3d
if [ -z "$SYSROOT" ]; then
  utm=$WORK/UTM
  utm_repo=$(lock_field utm 2) utm_commit=$(lock_field utm 3)
  if [ ! -d "$utm/.git" ]; then
    say "cloning UTM $utm_commit"
    mkdir -p "$WORK"
    git clone --quiet "$utm_repo" "$utm"
  fi
  git -C "$utm" fetch --quiet origin "$utm_commit" 2>/dev/null || true
  git -C "$utm" checkout --quiet --detach "$utm_commit"
  check_sources "$utm/patches/sources"
  say "building UTM dependencies (macOS arm64); this takes hours"
  (cd "$utm" && env -u LDFLAGS -u CPPFLAGS ./scripts/build_dependencies.sh -p macos -a arm64)
  SYSROOT=$utm/sysroot-macOS-arm64
  SOURCES=${SOURCES:-$utm/build-macOS-arm64}
else
  [ -d "$SYSROOT" ] || die "no such sysroot: $SYSROOT"
  SYSROOT=$(cd "$SYSROOT" && pwd)
  # A sysroot inside a UTM checkout: make sure it was built from the locked fork commits.
  if [ -f "$SYSROOT/../patches/sources" ]; then
    check_sources "$SYSROOT/../patches/sources"
    have=$(git -C "$SYSROOT/.." rev-parse HEAD 2>/dev/null || true)
    [ "$have" = "$(lock_field utm 3)" ] || echo "warning: $SYSROOT/.. is UTM $have, lock says $(lock_field utm 3)" >&2
  else
    echo "warning: cannot verify that $SYSROOT matches $LOCK (no UTM checkout around it)" >&2
  fi
fi
SOURCES=${SOURCES:-$SYSROOT/../build-macOS-arm64}
[ -d "$SOURCES" ] || die "no UTM source tree at $SOURCES (needed for licence texts; pass --sources DIR)"
SOURCES=$(cd "$SOURCES" && pwd)
for f in bin/qemu-system-aarch64 libexec/virgl_render_server lib/libMoltenVK.dylib \
  Frameworks/EGL.framework Frameworks/GLESv2.framework Frameworks/dxmt-native.framework; do
  [ -e "$SYSROOT/$f" ] || die "$SYSROOT has no $f"
done

# ---- Patch: rebuild components that carry Vitrine patches ------------------------------------------
# scripts/patches/<component>/*.patch (git format-patch output, applied in name order) are applied to a
# clean export of that component's checkout in $SOURCES, taken at the commit in $LOCK; the component is
# rebuilt the way UTM's build_dependencies.sh builds it and installed over a clone (cp -c) of the
# sysroot, and that clone is packaged. The sysroot itself is never modified. Both a full build and
# --from-sysroot go through here. A component needs a rebuild_<component> recipe below.
PATCHES=scripts/patches
# The sysroot's own install prefix, which the rebuilt component is configured with so that the paths it
# bakes in (and its install names, rewritten to @rpath below anyway) are those of the rest of the sysroot.
ORIG_SYSROOT=$SYSROOT
patched_components() {
  local d
  for d in "$PATCHES"/*/; do
    [ -d "$d" ] || continue
    if ls "$d"*.patch >/dev/null 2>&1; then basename "$d"; fi
  done
}

# export_source <component> <checkout> <out>: the locked commit of the checkout, patched, in <out>.
export_source() {
  local name=$1 src=$2 out=$3 commit have p
  commit=$(lock_field "$name" 3)
  [ -n "$commit" ] || die "$name has patches but no entry in $LOCK"
  [ -d "$src/.git" ] || die "$name: no git checkout at $src"
  have=$(git -C "$src" rev-parse HEAD)
  [ "$have" = "$commit" ] || die "$name: $src is at $have, $LOCK says $commit"
  rm -rf "$out"
  mkdir -p "$out"
  git -C "$src" archive --format=tar "$commit" | tar -xf - -C "$out"
  git -C "$out" init -q  # so that git apply resolves paths against $out, not the Vitrine checkout
  for p in "$PATCHES/$name"/*.patch; do
    say "applying $p"
    git -C "$out" apply --whitespace=nowarn "$REPO/$p" || die "$p does not apply to $name $commit"
  done
}

# mq <string>: the string as a meson literal (no quote characters expected in paths).
mq() { printf "'%s'" "$1"; }

# meson_cross_file <out> <min-macos>: the cross file UTM's generate_meson_cross writes for a macOS arm64
# build against $ORIG_SYSROOT (the "darwin" variant used for virglrenderer).
meson_cross_file() {
  local out=$1 min=$2 sdk flags link target
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  target="'-target','arm64-apple-macos$min'"
  flags="'-arch','arm64','-isysroot',$(mq "$sdk"),$(mq "-I$ORIG_SYSROOT/include"),$(mq "-F$ORIG_SYSROOT/Frameworks")"
  link="'-arch','arm64','-isysroot',$(mq "$sdk"),$(mq "-L$ORIG_SYSROOT/lib"),$(mq "-F$ORIG_SYSROOT/Frameworks"),$target"
  cat > "$out" <<EOF
[properties]
needs_exe_wrapper = true
has_function_pipe2 = false
has_function_dup3 = false
[built-in options]
c_args = [$flags]
cpp_args = [$flags,$target]
objc_args = [$flags,$target]
objcpp_args = [$flags,$target]
c_link_args = [$link]
cpp_link_args = [$link]
objc_link_args = [$link]
objcpp_link_args = [$link]
[binaries]
c = [$(mq "$(xcrun --sdk macosx --find gcc)"),$target]
cpp = [$(mq "$(xcrun --sdk macosx --find g++)")]
objc = [$(mq "$(xcrun --sdk macosx --find clang)")]
objcpp = [$(mq "$(xcrun --sdk macosx --find clang)")]
ar = [$(mq "$(xcrun --sdk macosx --find ar)")]
nm = [$(mq "$(xcrun --sdk macosx --find nm)")]
pkgconfig = [$(mq "$ORIG_SYSROOT/host/bin/pkg-config")]
ranlib = [$(mq "$(xcrun --sdk macosx --find ranlib)")]
strip = [$(mq "$(xcrun --sdk macosx --find strip)"), '-x']
python = [$(mq "$(command -v python3)")]
[host_machine]
system = 'darwin'
kernel = 'xnu'
subsystem = 'macos'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF
}

# The macOS deployment target UTM builds with (MAC_SDKMINVER in its build_dependencies.sh).
utm_min_macos() {
  local script=$SOURCES/../scripts/build_dependencies.sh v=""
  [ -f "$script" ] && v=$(sed -n 's/^MAC_SDKMINVER="\(.*\)"$/\1/p' "$script")
  [ -n "$v" ] || die "cannot read MAC_SDKMINVER from $script"
  echo "$v"
}

# rebuild_virglrenderer <sysroot clone>: build_dependencies.sh's virglrenderer build (meson, release,
# render server as a separate process), patched, installed over the clone.
rebuild_virglrenderer() {
  local dest=$1 src=$SOURCES/virglrenderer.git dir=$WORK/patched/virglrenderer
  export_source virglrenderer "$src" "$dir/src"
  # A git-ignored meson subproject the checkout already fetched; copied so that meson needs no network.
  [ -d "$src/subprojects/directx-native" ] || die "virglrenderer: $src/subprojects/directx-native is missing"
  cp -R "$src/subprojects/directx-native" "$dir/src/subprojects/"
  meson_cross_file "$dir/meson-darwin.cross" "$(utm_min_macos)"
  rm -rf "$dir/build" "$dir/destdir"
  env -u CC -u CXX -u OBJC -u CFLAGS -u CPPFLAGS -u CXXFLAGS -u OBJCFLAGS -u LDFLAGS \
    meson setup "$dir/build" "$dir/src" --prefix="$ORIG_SYSROOT" --buildtype=release \
      --cross-file "$dir/meson-darwin.cross" --wrap-mode=nodownload \
      -Dtests=false -Dcheck-gl-errors=false -Dvenus=true -Dneptune=true -Dvulkan-dload=false \
      -Drender-server-mode=process > "$dir/setup.log" 2>&1 || { tail -30 "$dir/setup.log" >&2; die "virglrenderer: meson setup failed ($dir/setup.log)"; }
  ninja -C "$dir/build" > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log" >&2; die "virglrenderer: build failed ($dir/build.log)"; }
  meson install -C "$dir/build" --no-rebuild --destdir "$dir/destdir" > "$dir/install.log" 2>&1 \
    || { tail -30 "$dir/install.log" >&2; die "virglrenderer: install failed"; }
  [ -f "$dir/destdir$ORIG_SYSROOT/lib/libvirglrenderer.1.dylib" ] && [ -f "$dir/destdir$ORIG_SYSROOT/libexec/virgl_render_server" ] \
    || die "virglrenderer: install produced no libvirglrenderer.1.dylib / virgl_render_server"
  ditto "$dir/destdir$ORIG_SYSROOT" "$dest"
  # build_dependencies.sh ends with fixup_all (UTM's scripts/fixup.sh): every lib/*.dylib also becomes a
  # framework, and libexec executables are relinked against those frameworks. Do the same for the files
  # replaced here, so that virgl_render_server loads vulkan.1.framework exactly as in an unpatched build.
  local fixup=$SOURCES/../scripts/fixup.sh
  [ -x "$fixup" ] || die "no UTM scripts/fixup.sh next to $SOURCES"
  "$fixup" -p macos -s "$dest" -m "$(utm_min_macos)" "$dest/lib/libvirglrenderer.1.dylib" > "$dir/fixup.log" 2>&1 \
    && "$fixup" -p macos -s "$dest" -i "$dest/libexec/virgl_render_server" >> "$dir/fixup.log" 2>&1 \
    || { cat "$dir/fixup.log" >&2; die "virglrenderer: UTM's fixup.sh failed"; }
}

# The release tarball UTM's patches/sources names for QEMU (v10.0.12-utm); the lock's qemu commit is that
# tag's target, which a tarball cannot be checked against, so the tarball itself is pinned.
QEMU_TARBALL_SHA256=7c9605290b34152debb842e965a55d2e4fbba4793e536ab677b4027e5dc0ba1a

# rebuild_qemu <sysroot clone>: build_dependencies.sh's QEMU build (its configure flags for macOS, its
# compiler and flag environment), patched, with qemu-system-aarch64 and libqemu-aarch64-softmmu.dylib
# (the only QEMU files the runtime ships) installed over the clone. Differences from UTM's configure:
# --prefix=/opt/vitrine-runtime3d instead of the sysroot (QEMU finds share/qemu by relocating its baked-in
# data directory against its baked-in prefix, and clang compiles that prefix comparison into instruction
# immediates, which scrub_paths cannot rewrite: the prefix has to be neutral from the start; nothing is
# installed there, the files are copied below), --disable-download (nothing may be fetched; the dtc
# subproject the UTM tree already fetched is copied in) and --with-coroutine=sigaltstack (what UTM's
# build selected: it configured QEMU before QEMU's own install put libucontext.pc into the sysroot,
# which would otherwise switch the backend to ucontext).
rebuild_qemu() {
  local dest=$1 dir=$WORK/patched/qemu sources=$SOURCES/../patches/sources url tarball name src p rev
  [ -f "$sources" ] || die "qemu: no UTM patches/sources at $sources"
  url=$(sed -n 's/^QEMU_SRC="\(.*\)"$/\1/p' "$sources")
  [ -n "$url" ] || die "qemu: no QEMU_SRC in $sources"
  tarball=$SOURCES/$(basename "$url")
  name=$(basename "$url"); name=${name%.tar.*}
  [ -f "$tarball" ] || die "qemu: $tarball is missing (UTM's build downloads it)"
  [ "$(shasum -a 256 "$tarball" | awk '{print $1}')" = "$QEMU_TARBALL_SHA256" ] || die "qemu: $tarball is not the pinned tarball"
  rm -rf "$dir"
  mkdir -p "$dir/build"
  tar -xf "$tarball" -C "$dir"
  src=$dir/$name
  [ -d "$src" ] || die "qemu: $tarball did not unpack to $name"
  # build_dependencies.sh's download step: UTM's patch and data for this tarball.
  if [ -f "$SOURCES/../patches/$name.patch" ]; then
    patch -s -d "$src" -p1 < "$SOURCES/../patches/$name.patch" || die "qemu: UTM's $name.patch does not apply"
  fi
  [ ! -d "$SOURCES/../patches/data/$name" ] || cp -r "$SOURCES/../patches/data/$name/" "$src"
  # patch(1), not git apply: the tree stays a plain tarball tree, as UTM configured it.
  for p in "$PATCHES/qemu"/*.patch; do
    say "applying $p"
    patch -s -d "$src" -p1 < "$REPO/$p" || die "$p does not apply to $name"
  done
  rev=$(sed -n 's/^revision = //p' "$src/subprojects/dtc.wrap")
  [ -d "$SOURCES/$name/subprojects/dtc" ] && [ "$(git -C "$SOURCES/$name/subprojects/dtc" rev-parse HEAD 2>/dev/null)" = "$rev" ] \
    || die "qemu: $SOURCES/$name/subprojects/dtc is not dtc at $rev"
  cp -R "$SOURCES/$name/subprojects/dtc" "$src/subprojects/"
  local sdk min t
  sdk=$(xcrun --sdk macosx --show-sdk-path) min=$(utm_min_macos)
  t="-target arm64-apple-macos$min"
  (cd "$dir/build" && env -u CFLAGS -u CPPFLAGS -u CXXFLAGS -u OBJCFLAGS -u LDFLAGS \
    PATH="$ORIG_SYSROOT/host/bin:$PATH" PKG_CONFIG="$ORIG_SYSROOT/host/bin/pkg-config" MACOSX_DEPLOYMENT_TARGET="$min" \
    CC="$(xcrun --sdk macosx --find gcc) $t" CPP="$(xcrun --sdk macosx --find gcc) -E" \
    CXX="$(xcrun --sdk macosx --find g++)" OBJCC="$(xcrun --sdk macosx --find clang)" \
    CFLAGS="-arch arm64 -isysroot $sdk -I$ORIG_SYSROOT/include -F$ORIG_SYSROOT/Frameworks" \
    CPPFLAGS="-arch arm64 -isysroot $sdk -I$ORIG_SYSROOT/include -F$ORIG_SYSROOT/Frameworks $t" \
    CXXFLAGS="-arch arm64 -isysroot $sdk -I$ORIG_SYSROOT/include -F$ORIG_SYSROOT/Frameworks $t" \
    OBJCFLAGS="-arch arm64 -isysroot $sdk -I$ORIG_SYSROOT/include -F$ORIG_SYSROOT/Frameworks $t" \
    LDFLAGS="-arch arm64 -isysroot $sdk -L$ORIG_SYSROOT/lib -F$ORIG_SYSROOT/Frameworks $t" \
    "$src/configure" --prefix=/opt/vitrine-runtime3d --host=aarch64-apple-darwin --cross-prefix="" \
      --enable-shared-lib --disable-cocoa --disable-sdl --cpu=aarch64 --disable-debug-info \
      --disable-download --with-coroutine=sigaltstack) > "$dir/configure.log" 2>&1 \
    || { tail -30 "$dir/configure.log" >&2; die "qemu: configure failed ($dir/configure.log)"; }
  env -u CFLAGS -u CPPFLAGS -u LDFLAGS ninja -C "$dir/build" libqemu-aarch64-softmmu.dylib qemu-system-aarch64 \
    > "$dir/build.log" 2>&1 || { tail -30 "$dir/build.log" >&2; die "qemu: build failed ($dir/build.log)"; }
  # What meson install would leave: the library's install name and the executable's reference to it
  # are absolute sysroot paths, like every other library in the sysroot (staging rewrites them).
  local lib=$ORIG_SYSROOT/lib/libqemu-aarch64-softmmu.dylib
  cp "$dir/build/libqemu-aarch64-softmmu.dylib" "$dest/lib/"
  cp "$dir/build/qemu-system-aarch64" "$dest/bin/"
  quiet install_name_tool -id "$lib" "$dest/lib/libqemu-aarch64-softmmu.dylib"
  quiet install_name_tool -change @rpath/libqemu-aarch64-softmmu.dylib "$lib" "$dest/bin/qemu-system-aarch64"
  while read -r rp; do
    quiet install_name_tool -delete_rpath "$rp" "$dest/bin/qemu-system-aarch64"
  done < <(otool -l "$dest/bin/qemu-system-aarch64" | awk '/cmd LC_RPATH/{r=1} r&&/ path /{print $2; r=0}')
  local fixup=$SOURCES/../scripts/fixup.sh
  "$fixup" -p macos -s "$dest" -m "$min" "$dest/lib/libqemu-aarch64-softmmu.dylib" > "$dir/fixup.log" 2>&1 \
    || { cat "$dir/fixup.log" >&2; die "qemu: UTM's fixup.sh failed"; }
}

PATCHED=$(patched_components)
if [ -n "$PATCHED" ]; then
  command -v meson >/dev/null && command -v ninja >/dev/null || die "patched components need meson and ninja on PATH"
  for c in $PATCHED; do
    declare -F "rebuild_$c" >/dev/null || die "$PATCHES/$c has patches, but this script has no rebuild_$c recipe"
  done
  clone=$WORK/sysroot
  say "cloning $SYSROOT to $clone"
  rm -rf "$clone"
  cp -cR "$SYSROOT" "$clone"
  for c in $PATCHED; do
    say "rebuilding $c with $(ls "$PATCHES/$c"/*.patch | wc -l | tr -d ' ') patch(es)"
    "rebuild_$c" "$clone"
  done
  SYSROOT=$clone
fi

NAME=vitrine-runtime3d-$VERSION-arm64
STAGE=$WORK/stage/$NAME
rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/Frameworks" "$STAGE/share/vulkan/icd.d" "$STAGE/share/qemu"

# ---- Collect: the two executables, then everything they (and the dlopened pieces) load -------------
queue=()  # staged Mach-O files whose dependencies are still to be walked

stage_lib() { # basename in $SYSROOT/lib
  local name=$1
  [ -e "$STAGE/lib/$name" ] && return 0
  [ -e "$SYSROOT/lib/$name" ] || die "dependency $name not found in $SYSROOT/lib"
  cp -L "$SYSROOT/lib/$name" "$STAGE/lib/$name"
  chmod u+w "$STAGE/lib/$name"
  queue+=("$STAGE/lib/$name")
}

stage_framework() { # name without .framework
  local name=$1 bin
  [ -e "$STAGE/Frameworks/$name.framework" ] && return 0
  [ -d "$SYSROOT/Frameworks/$name.framework" ] || die "framework $name not found in $SYSROOT/Frameworks"
  cp -RP "$SYSROOT/Frameworks/$name.framework" "$STAGE/Frameworks/"
  bin=$(cd "$STAGE/Frameworks/$name.framework" && cd "$(dirname "$(readlink "$name")")" && pwd -P)/$name
  [ -f "$bin" ] || die "framework $name has no binary"
  chmod u+w "$bin"
  queue+=("$bin")
}

# deps <macho>: its dependent library paths, without its own install name.
deps() {
  local id
  id=$(otool -D "$1" | tail -n +2)
  otool -L "$1" | tail -n +2 | awk '{print $1}' | { if [ -n "$id" ]; then grep -vxF "$id" || true; else cat; fi; }
}

cp "$SYSROOT/bin/qemu-system-aarch64" "$STAGE/bin/"
cp "$SYSROOT/libexec/virgl_render_server" "$STAGE/bin/"
chmod u+w "$STAGE/bin/"*
queue+=("$STAGE/bin/qemu-system-aarch64" "$STAGE/bin/virgl_render_server")
# Loaded at run time, not linked: ANGLE (libepoxy dlopens EGL/GLESv2.framework), MoltenVK (the Vulkan
# loader reads the ICD JSON), DXMT (virglrenderer's Neptune path, for Windows guests).
stage_framework EGL
stage_framework GLESv2
stage_framework dxmt-native
stage_lib libMoltenVK.dylib

while [ ${#queue[@]} -gt 0 ]; do
  f=${queue[0]}
  queue=("${queue[@]:1}")
  while read -r dep; do
    case $dep in
      /usr/lib/*|/System/*) ;;
      @rpath/*.framework/*) fw=${dep#@rpath/}; stage_framework "${fw%%.framework/*}" ;;
      @rpath/*) stage_lib "$(basename "$dep")" ;;
      /*) stage_lib "$(basename "$dep")" ;;
      *) die "$(basename "$f") loads $dep, which this script cannot resolve" ;;
    esac
  done < <(deps "$f")
done

# ---- Fix: install names to @rpath, rpaths on the executables ---------------------------------------
say "fixing install names"
machos=()
while IFS= read -r -d '' f; do
  case $(file -b "$f") in *Mach-O*) machos+=("$f") ;; esac
done < <(find "$STAGE" -type f -print0)

for f in "${machos[@]}"; do
  args=()
  if [[ $f == "$STAGE/lib/"* ]]; then
    id=$(otool -D "$f" | tail -n +2)
    [ "$id" = "@rpath/$(basename "$f")" ] || args+=(-id "@rpath/$(basename "$f")")
  fi
  while read -r dep; do
    case $dep in
      /usr/lib/*|/System/*|@rpath/*) ;;
      /*) args+=(-change "$dep" "@rpath/$(basename "$dep")") ;;
      *) die "$(basename "$f") still loads $dep" ;;
    esac
  done < <(deps "$f")
  # Drop rpaths that point into the build machine (none should be left after this).
  while read -r rp; do
    case $rp in /*) args+=(-delete_rpath "$rp") ;; esac
  done < <(otool -l "$f" | awk '/cmd LC_RPATH/{r=1} r&&/ path /{print $2; r=0}')
  if [ ${#args[@]} -gt 0 ]; then quiet install_name_tool "${args[@]}" "$f"; fi
done

for exe in "$STAGE/bin/qemu-system-aarch64" "$STAGE/bin/virgl_render_server"; do
  have=$(otool -l "$exe" | awk '/cmd LC_RPATH/{r=1} r&&/ path /{print $2; r=0}')
  for rp in @executable_path/../Frameworks @executable_path/../lib; do
    grep -qxF "$rp" <<<"$have" || quiet install_name_tool -add_rpath "$rp" "$exe"
  done
done

# libepoxy dlopens ANGLE by the relative path "EGL.framework/Versions/Current/EGL" (and the same for
# GLESv2). Recent dyld happens to search such a path through the main executable's LC_RPATHs, but older
# macOS resolves it against the working directory (the spike had to run from Frameworks/). Rewrite the
# C strings in place to @rpath paths (shorter, NUL-padded), which every supported dyld resolves through
# the @executable_path/../Frameworks rpath. scripts/tests/3d-runtime-check.sh checks the result.
patch_epoxy() {
  local lib=$STAGE/lib/libepoxy.0.dylib
  [ -f "$lib" ] || die "libepoxy.0.dylib was not staged"
  perl -0777 -i -pe '
    for my $pair (["EGL.framework/Versions/Current/EGL", "\@rpath/EGL.framework/EGL"],
                  ["GLESv2.framework/Versions/Current/GLESv2", "\@rpath/GLESv2.framework/GLESv2"]) {
      my ($old, $new) = @$pair;
      my $n = () = /\0\Q$old\E\0/g;
      die "libepoxy: expected one \"$old\", found $n\n" unless $n == 1;
      my $pad = $new . ("\0" x (length($old) - length($new)));
      s/\0\Q$old\E\0/\0$pad\0/;
    }' "$lib"
  for fw in EGL GLESv2; do
    [ -e "$STAGE/Frameworks/$fw.framework/$fw" ] || die "Frameworks/$fw.framework/$fw missing (epoxy's dlopen target)"
  done
}
patch_epoxy

# ---- Data: ICD JSON, QEMU data files, sources ---------------------------------------------------
# The Vulkan loader resolves a relative library_path against the JSON file's directory.
cat > "$STAGE/share/vulkan/icd.d/MoltenVK_icd.json" <<'EOF'
{
    "file_format_version": "1.0.0",
    "ICD": {
        "library_path": "../../../lib/libMoltenVK.dylib",
        "api_version": "1.4.0",
        "is_portability_driver": true
    }
}
EOF

# QEMU finds its data directory relative to the executable (../share/qemu). Keep what an aarch64 virt
# machine can ask for: keymaps, network option ROMs and the aarch64 edk2 build. Not the firmware
# descriptor (firmware/60-edk2-aarch64.json): it holds absolute sysroot paths, only management tools read
# it, and Vitrine passes the edk2 files to QEMU itself.
q=$SYSROOT/share/qemu
cp -R "$q/keymaps" "$STAGE/share/qemu/"
cp "$q"/efi-*.rom "$q/edk2-aarch64-code.fd" "$q/edk2-arm-vars.fd" "$q/edk2-licenses.txt" "$STAGE/share/qemu/"

{
  echo "Vitrine 3D runtime $VERSION (macOS arm64)"
  echo
  echo "Built by scripts/build-3d-runtime.sh in https://github.com/cioufong/vitrine from UTM's"
  echo "scripts/build_dependencies.sh. Source of every component, as pinned in scripts/3d-runtime.lock:"
  echo
  lock_entries | awk '{ printf "%-15s %s @ %s\n", $1, $2, $3 }'
  echo
  echo "The tarball dependencies (GLib with PCRE2, pixman, libjpeg-turbo, zstd, libslirp, spice-server,"
  echo "GStreamer, libusb, usbredir, gettext, libiconv, libffi, Opus, OpenSSL) and the edk2 and iPXE"
  echo "firmware in share/qemu are the versions in patches/sources at the UTM commit above (QEMU's"
  echo "tarball for the firmware), with UTM's patches from patches/ applied."
  echo "Licences: share/licenses/ (COMPONENTS.txt lists each component, its licence and its files)."
  if [ -n "$PATCHED" ]; then
    echo
    echo "Modified by Vitrine: these components were rebuilt from the commits above with the patches"
    echo "below applied in order (scripts/patches/ in the Vitrine repository; copies in share/patches/):"
    echo
    for c in $PATCHED; do
      for p in "$PATCHES/$c"/*.patch; do
        printf '%-15s %s  sha256 %s\n' "$c" "$(basename "$p")" "$(shasum -a 256 "$p" | awk '{print $1}')"
      done
    done
  fi
} > "$STAGE/SOURCES.txt"
for c in $PATCHED; do
  mkdir -p "$STAGE/share/patches/$c"
  cp "$PATCHES/$c"/*.patch "$STAGE/share/patches/$c/"
done

# Licence texts, copied from the sources the runtime was built from (GPL/LGPL require the licence to
# accompany the binaries; BSD/MIT/Apache/OpenSSL/IJG require their notices to be reproduced).
LIC=$STAGE/share/licenses
mkdir -p "$LIC"
{
  echo "Components of the Vitrine 3D runtime and their licences. Each directory under share/licenses/"
  echo "holds that component's licence and copyright texts, copied from its source tree."
  echo
  printf '%-16s %-58s %-40s %s\n' "DIRECTORY" "COMPONENT" "LICENCE" "SOURCE"
  while IFS='|' read -r key name licence source files; do
    printf '%-16s %-58s %-40s %s\n' "$key/" "$name" "$licence" "$source"
    mkdir -p "$LIC/$key"
    for rel in $files; do
      case $rel in sysroot:*) src=$SYSROOT/${rel#sysroot:} ;; *) src=$SOURCES/$rel ;; esac
      [ -s "$src" ] || die "licence file for $key not found: $src"
      cp "$src" "$LIC/$key/$(tr / _ <<<"${rel#sysroot:}")"
    done
  done < <(grep -vE '^[[:space:]]*(#|$)' scripts/3d-runtime-components.txt)
  if [ -n "$PATCHED" ]; then
    echo
    echo "Modified by Vitrine (patches in share/patches/<component>/, listed in SOURCES.txt):" $PATCHED
  fi
} > "$LIC/COMPONENTS.txt"

# ---- Scrub: no build-machine paths in any shipped file ----------------------------------------------
# Every staged file, binaries included. A path is replaced by a neutral one of exactly the same length
# (padded with "/." segments, which name the same directory), so that no offset, string length or
# embedded blob (the Metal libraries inside GLESv2 and dxmt-native) changes. Longest prefixes first:
# the work directory, the sysroot (its baked-in defaults, which QEMU also relocates against, so every
# occurrence gets the same replacement), the UTM source tree, then any other /Users/<name>.
scrub_paths() {
  local f
  while IFS= read -r -d '' f; do
    grep -qaE '/Users/|/private/tmp/|/private/var/folders/|/build/runtime3d/' "$f" || continue
    SCRUB_SYSROOT=$ORIG_SYSROOT SCRUB_SOURCES=$SOURCES SCRUB_WORK=$WORK perl -0777 -i -pe '
      sub pad { my ($base, $len) = @_;
        die "scrub: cannot fit $base into $len bytes\n" if length($base) > $len;
        my $s = $base; $s .= "/." while length($s) + 2 <= $len; $s .= "/" if length($s) < $len; $s }
      for my $pair ([$ENV{SCRUB_WORK}, "/build"], [$ENV{SCRUB_SYSROOT}, "/opt/vitrine-runtime3d"],
                    [$ENV{SCRUB_SOURCES}, "/opt/vitrine-runtime3d-src"]) {
        my ($old, $base) = @$pair; my $new = pad($base, length $old); s/\Q$old\E/$new/g;
      }
      s{/Users/[^/\0"\s]+}{pad("/build", length $&)}ge;
    ' "$f" || die "scrub: rewriting $f failed"
  done < <(find "$STAGE" -type f -print0)
  if grep -rlaE '/Users/|/private/tmp/|/private/var/folders/|/build/runtime3d/' "$STAGE"; then
    die "build-machine paths remain in the files above"
  fi
}
say "scrubbing build paths"
scrub_paths

# ---- Sign: libraries and frameworks first, the executables last ------------------------------------
IDENTITY=${VITRINE_SIGN_IDENTITY:--}
say "signing with identity '$IDENTITY'"
xattr -cr "$STAGE"
# entitlements <out> <key…>: a plist granting each key.
entitlements() {
  local out=$1 key; shift
  {
    echo '<?xml version="1.0" encoding="UTF-8"?>'
    echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
    echo '<plist version="1.0">'
    echo '<dict>'
    for key in "$@"; do printf '    <key>%s</key>\n    <true/>\n' "$key"; done
    echo '</dict>'
    echo '</plist>'
  } > "$out"
}
# Under the hardened runtime, library validation only accepts libraries signed by the same team.
# Ad-hoc signatures have no team, so an ad-hoc build must turn library validation off to load its
# own dylibs; a build signed with a real identity keeps it on.
extra=()
[ "$IDENTITY" = "-" ] && extra+=(com.apple.security.cs.disable-library-validation)
QEMU_ENT=$WORK/qemu.entitlements RS_ENT=$WORK/render-server.entitlements
entitlements "$QEMU_ENT" com.apple.security.hypervisor ${extra[@]+"${extra[@]}"}
entitlements "$RS_ENT" ${extra[@]+"${extra[@]}"}
for f in "${machos[@]}"; do
  case $f in "$STAGE/bin/"*) continue ;; esac
  quiet codesign -s "$IDENTITY" -f --options runtime "$f"
done
quiet codesign -s "$IDENTITY" -f --options runtime --entitlements "$RS_ENT" "$STAGE/bin/virgl_render_server"
quiet codesign -s "$IDENTITY" -f --options runtime --entitlements "$QEMU_ENT" "$STAGE/bin/qemu-system-aarch64"
for f in "${machos[@]}"; do codesign --verify --strict "$f" || die "signature check failed: $f"; done

# ---- Package -------------------------------------------------------------------------------------
OUT=$REPO/dist/runtime3d
ARCHIVE=$OUT/$NAME.tar.gz
mkdir -p "$OUT"
rm -f "$ARCHIVE"
say "packing $ARCHIVE"
# Entries are owned by root:wheel (0:0): the builder's login name and group stay out of the headers.
COPYFILE_DISABLE=1 /usr/bin/tar --uid 0 --gid 0 --uname root --gname wheel \
  -czf "$ARCHIVE" -C "$STAGE" bin Frameworks lib share SOURCES.txt
SHA=$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')
{
  printf '{\n  "version": "%s",\n  "sha256": "%s",\n  "sources": [\n' "$VERSION" "$SHA"
  lock_entries | awk '{ printf "%s    { \"name\": \"%s\", \"repo\": \"%s\", \"commit\": \"%s\" }", (NR > 1 ? ",\n" : ""), $1, $2, $3 } END { print "" }'
  printf '  ],\n  "patches": ['
  sep=""
  for c in $PATCHED; do
    for p in "$PATCHES/$c"/*.patch; do
      printf '%s\n    { "component": "%s", "file": "%s", "sha256": "%s" }' "$sep" "$c" "$p" "$(shasum -a 256 "$p" | awk '{print $1}')"
      sep=","
    done
  done
  [ -z "$sep" ] || printf '\n  '
  printf ']\n}\n'
} > "$OUT/manifest.json"
plutil -convert xml1 -o /dev/null "$OUT/manifest.json" || die "manifest.json is not valid JSON"
size=$(stat -f %z "$ARCHIVE")
echo "$ARCHIVE ($((size / 1024 / 1024)) MiB, $size bytes)"
echo "sha256 $SHA"
