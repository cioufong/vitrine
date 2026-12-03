#!/bin/bash
# Boots a 3D-accelerated Linux VM (and optionally a Windows one) on the QEMU backend and checks the
# guest really renders on the Mac's GPU: OpenGL through virgl, Vulkan through Venus, a glmark2 score,
# and (Windows) the WebGL renderer Edge reports from the signed-in user's desktop session. Needs the 3D runtime installed (or VITRINE_QEMU3D_PREFIX).
#
#   scripts/smoke-3d.sh [--ssh-key PATH] [--ssh-user USER] [--ssh-port PORT] LINUX_VM [WINDOWS_VM]
#
# Guest commands go through `vitrinectl exec` (needs a stored guest account); when that is not
# available they go over SSH to the VM's forwarded loopback port (key from --ssh-key). The Linux
# guest needs mesa-utils, vulkan-tools and glmark2 (any of the -drm / -es2-drm / default builds).
# Exit status is non-zero if any check FAILs; SKIP (tool missing in the guest) is not a pass.
set -euo pipefail
cd "$(dirname "$0")/.."

SSH_KEY="" SSH_USER="spike" SSH_PORT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ssh-key) SSH_KEY="$2"; shift 2 ;;
    --ssh-user) SSH_USER="$2"; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    -h|--help) sed -n 2,11p "$0"; exit 0 ;;
    --) shift; break ;;
    -*) echo "unknown option $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
LINUX_VM="${1:-}"; WIN_VM="${2:-}"
[ -n "$LINUX_VM" ] || { echo "usage: $0 [--ssh-key PATH] [--ssh-user USER] [--ssh-port PORT] LINUX_VM [WINDOWS_VM]" >&2; exit 2; }

BIN=$(./scripts/build-cli.sh debug | tail -1)
FAILS=0
STARTED=()
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
skip() { echo "SKIP: $*"; }

cleanup() {
  local vm
  for vm in ${STARTED[@]+"${STARTED[@]}"}; do
    "$BIN" stop "$vm" >/dev/null 2>&1 || "$BIN" stop "$vm" --force >/dev/null 2>&1 || true
  done
  wait 2>/dev/null || true
}
trap cleanup EXIT

start_vm() {
  "$BIN" run "$1" >"${TMPDIR:-/tmp}/smoke-3d-$1.log" 2>&1 &
  STARTED+=("$1")
}

# Where the guest's SSH is: `vitrinectl ip NAME --ssh` (a QEMU user-net VM's forwarded loopback port),
# else `vitrinectl ip NAME` (a vmnet/bridged VM's own address, port 22). Prints "HOST PORT".
ssh_target_of() {
  local vm="$1" t
  if [ -n "$SSH_PORT" ]; then echo "127.0.0.1 $SSH_PORT"; return; fi
  if t=$("$BIN" ip "$vm" --ssh 2>/dev/null) && [ -n "$t" ]; then echo "$t"; return; fi
  if t=$("$BIN" ip "$vm" 2>/dev/null) && [ -n "$t" ]; then echo "$t 22"; return; fi
  return 1
}

# gexec VM CMD... : run a command in the guest, preferring `vitrinectl exec`; falls back to SSH. A mode is
# latched (GEXEC_MODE) only after it has worked, so a VM whose exec works is never probed over SSH.
GEXEC_MODE=""
gexec() {
  local vm="$1"; shift
  local out
  if [ "$GEXEC_MODE" != ssh ]; then
    if out=$("$BIN" exec "$vm" -- "$@" 2>&1); then GEXEC_MODE=exec; printf '%s\n' "$out"; return 0; fi
    if [ "$GEXEC_MODE" = exec ]; then printf '%s\n' "$out"; return 1; fi
  fi
  local target host port; target=$(ssh_target_of "$vm") || { echo "no way into $vm (exec failed, no SSH address yet)"; return 1; }
  host=${target% *}; port=${target#* }
  local keyopt=(); [ -n "$SSH_KEY" ] && keyopt=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
  if out=$(ssh "${keyopt[@]+"${keyopt[@]}"}" -p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
      -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR "$SSH_USER@$host" "$@" 2>&1); then
    GEXEC_MODE=ssh; printf '%s\n' "$out"; return 0
  fi
  printf '%s\n' "$out"; return 1
}

# wait_guest VM PROBE... : retry the probe (exec first, then SSH, each round) until one works.
wait_guest() {
  local vm="$1" i; shift
  for i in $(seq 1 90); do
    if gexec "$vm" "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

HOST_GPU=$(system_profiler SPDisplaysDataType 2>/dev/null | awk -F': ' '/Chipset Model/ {print $2; exit}')
echo "host: $(sysctl -n hw.model), macOS $(sw_vers -productVersion), GPU: ${HOST_GPU:-unknown}"

# ---- Linux ----
echo "== Linux: $LINUX_VM"
start_vm "$LINUX_VM"
if ! wait_guest "$LINUX_VM" true; then
  fail "$LINUX_VM: no shell in the guest after 180 s (exec and SSH both failed)"
else
  echo "guest access: $GEXEC_MODE"
  # OpenGL: glxinfo needs an X display; otherwise eglinfo (surfaceless/gbm) reports the same renderer.
  GL=$(gexec "$LINUX_VM" 'if command -v glxinfo >/dev/null && DISPLAY=${DISPLAY:-:0} glxinfo -B 2>/dev/null | grep -i renderer; then echo TOOL=glxinfo; elif command -v eglinfo >/dev/null; then eglinfo -B 2>/dev/null | grep -i "renderer:"; echo TOOL=eglinfo; else echo TOOL=none; fi' || true)
  TOOL=$(printf '%s\n' "$GL" | sed -n 's/^TOOL=//p' | tail -1)
  RENDERER=$(printf '%s\n' "$GL" | grep -i renderer | grep -i virgl | head -1 || true)
  if [ "$TOOL" = none ] || [ -z "$TOOL" ]; then
    skip "OpenGL renderer: neither glxinfo nor eglinfo in the guest"
  elif [ -n "$RENDERER" ] && [ -n "$HOST_GPU" ] && printf '%s' "$RENDERER" | grep -qF "$HOST_GPU"; then
    pass "OpenGL ($TOOL): $(printf '%s' "$RENDERER" | sed 's/^ *//')"
  else
    fail "OpenGL ($TOOL): need virgl and \"$HOST_GPU\" in the renderer string, got: $(printf '%s\n' "$GL" | grep -i renderer | head -2 | tr '\n' ';')"
  fi

  VK=$(gexec "$LINUX_VM" 'command -v vulkaninfo >/dev/null && { vulkaninfo --summary 2>&1 | grep -i "deviceName" || true; echo VKDONE; } || echo NOTOOL' || true)
  if printf '%s' "$VK" | grep -q NOTOOL; then
    skip "Vulkan: vulkaninfo not in the guest"
  elif printf '%s' "$VK" | grep -q "Virtio-GPU Venus"; then
    pass "Vulkan: $(printf '%s\n' "$VK" | grep 'Venus' | head -1 | sed 's/^ *//')"
  else
    fail "Vulkan: no \"Virtio-GPU Venus\" device, got: $(printf '%s' "$VK" | tr '\n' ';')"
  fi

  # glmark2: a few benchmarks (about 30 s); whichever build the guest has and can run without a desktop.
  SCORE_OUT=$(gexec "$LINUX_VM" 'for t in glmark2-es2-drm glmark2-drm "glmark2 --off-screen" glmark2-es2-surfaceless; do
      set -- $t; command -v "$1" >/dev/null || continue
      out=$(timeout 90 $t -b build -b texture -b shading -b bump -b refract --off-screen 2>&1) || out=$(timeout 90 $t -b build -b texture -b shading -b bump -b refract 2>&1) || true
      if printf "%s\n" "$out" | grep -q "glmark2 Score"; then echo "BIN=$1"; printf "%s\n" "$out" | grep "glmark2 Score"; exit 0; fi
      last="$1: $(printf "%s\n" "$out" | tail -2 | tr "\n" " ")"
    done; echo "NOSCORE ${last:-none installed}"' || true)
  SCORE=$(printf '%s\n' "$SCORE_OUT" | sed -n 's/.*glmark2 Score: *\([0-9][0-9]*\).*/\1/p' | tail -1)
  GBIN=$(printf '%s\n' "$SCORE_OUT" | sed -n 's/^BIN=//p' | tail -1)
  if [ -n "$SCORE" ]; then
    if [ "$SCORE" -gt 50 ]; then pass "glmark2 ($GBIN, subset) score $SCORE (> 50)"; else fail "glmark2 ($GBIN, subset) score $SCORE (needs > 50)"; fi
  elif printf '%s' "$SCORE_OUT" | grep -q 'NOSCORE none installed'; then
    skip "glmark2: not installed in the guest"
  else
    fail "glmark2 produced no score: $SCORE_OUT"
  fi
fi

# ---- Windows (optional) ----
if [ -n "$WIN_VM" ]; then
  echo "== Windows: $WIN_VM"
  GEXEC_MODE=""
  start_vm "$WIN_VM"
  if ! wait_guest "$WIN_VM" cmd /c ver; then
    fail "$WIN_VM: no shell in the guest after 180 s"
  else
    # Guest commands run in session 0 (the SSH service), which has no GPU, so Edge there reports
    # RENDERER=none. Run Edge in the signed-in user's desktop session instead: an interactive-only
    # scheduled task as that user, writing to C:\Users\Public (its token is not elevated).
    PS=$(cat <<'PSEOF'
$dir = 'C:\Users\Public'
$html = Join-Path $dir 'vitrine-webgl.html'
$out = Join-Path $dir 'vitrine-webgl.out'
$cmd = Join-Path $dir 'vitrine-webgl.cmd'
$task = 'vitrine-webgl'
$user = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $user) { 'RENDERER=none (nobody is signed in to the desktop)'; exit 0 }
Set-Content -Path $html -Value @'
<pre id="r"></pre><script>
var g = document.createElement('canvas').getContext('webgl');
var e = g && g.getExtension('WEBGL_debug_renderer_info');
document.getElementById('r').textContent = 'RENDERER=' + (e ? g.getParameter(e.UNMASKED_RENDERER_WEBGL) : 'none');
</script>
'@
$edge = Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'
$url = 'file:///' + ($html -replace '\\', '/')
Set-Content -Path $cmd -Encoding ASCII -Value ('"' + $edge + '" --headless --enable-gpu --user-data-dir="' + $dir + '\vitrine-edge" --virtual-time-budget=5000 --dump-dom ' + $url + ' > "' + $out + '" 2>nul')
Remove-Item $out -ErrorAction SilentlyContinue
schtasks /create /tn $task /sc once /st 23:59 /it /f /ru $user /tr $cmd | Out-Null
schtasks /run /tn $task | Out-Null
# Edge writes the dumped DOM when it exits; the task's state text is localized, so wait on the file.
$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
  Start-Sleep -Seconds 2
  if ((Test-Path $out) -and (Select-String -Path $out -Pattern 'RENDERER=' -Quiet)) { break }
}
schtasks /delete /tn $task /f | Out-Null
if (Test-Path $out) { Get-Content $out | Select-String 'RENDERER=' } else { 'RENDERER=none (the desktop-session task wrote no output)' }
PSEOF
)
    ENC=$(printf '%s' "$PS" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\n')
    WOUT=$(gexec "$WIN_VM" powershell -NoProfile -NonInteractive -EncodedCommand "$ENC" || true)
    R=$(printf '%s\n' "$WOUT" | grep -o 'RENDERER=.*' | head -1 | sed 's/<.*//')
    if [ -z "$R" ]; then fail "WebGL renderer not readable: $WOUT"
    elif printf '%s' "$R" | grep -qi 'virtio\|Direct3D11' && ! printf '%s' "$R" | grep -qi 'warp\|swiftshader\|basic render'; then pass "WebGL $R"
    else fail "WebGL renderer is not the virtual GPU: $R"; fi
  fi
fi

if [ "$FAILS" -gt 0 ]; then echo "smoke-3d: $FAILS check(s) FAILED"; exit 1; fi
echo "smoke-3d: all executed checks passed"
