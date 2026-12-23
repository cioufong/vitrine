#!/bin/bash
# `vitrinectl export` and `import` of backups: round trips with and without a password, refusals, Ctrl-C in
# both directions, and the password prompts through a pseudo-terminal. Uses made-up VMs in a throwaway
# library; boots nothing. Takes under a minute and 1 GB of disk space.
# Usage: backup-cli.sh [vitrinectl]; without the binary it makes a debug build.
set -u
unset LDFLAGS CPPFLAGS
[ $# -eq 0 ] || E2E_BIN="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
source "$(dirname "$0")/lib/e2e.sh"
e2e_setup
WORK=$(mktemp -d)
e2e_check_folder "$WORK"
E2E_CLEANUP="$WORK"
LIB="$VITRINE_HOME"
PW="correct-horse-1"
GUEST_PW="guest-secret-2"
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; [ -s "$WORK/out" ] && sed 's/^/     out: /' "$WORK/out"; [ -s "$WORK/err" ] && sed 's/^/     err: /' "$WORK/err"; fail=1; fi; }
# Runs vitrinectl in $WORK; the first argument is what it gets on stdin. Sets $rc, fills out, err and all.
ctl() {
    local input="$1"; shift
    (cd "$WORK" && printf '%s' "$input" | "$BIN" "$@" >out 2>err); rc=$?
    cat "$WORK/out" "$WORK/err" >>"$WORK/all"
}
says() { cat "$WORK/out" "$WORK/err" | grep -qF -- "$1"; }
vm() { echo "$LIB/$1.vitrinevm"; }
# A VM that was never started: a sparse 2 GB disk with $2 MB of data.
make_vm() {
    local dir; dir=$(vm "$1"); mkdir -p "$dir"
    dd if=/dev/urandom of="$dir/disk.img" bs=1m count="$2" 2>/dev/null
    python3 -c 'import os, sys; os.truncate(sys.argv[1], 2 << 30)' "$dir/disk.img"
    printf '%s' "$GUEST_PW" >"$dir/guest-account.secret"
    cat >"$dir/config.json" <<JSON
{"version": 1, "id": "$(uuidgen)", "name": "$1", "guestOS": "linux", "cpuCount": 1, "memoryMiB": 2048,
 "backend": "qemu", "architecture": "aarch64", "disks": [{"path": "disk.img", "readOnly": false, "interface": "nvme"}],
 "network": {"mode": "nat", "macAddress": "02:00:00:00:00:01", "portForwards": [{"proto": "tcp", "hostAddress": "0.0.0.0", "hostPort": 8080, "guestPort": 80}]},
 "shares": [{"hostPath": "$WORK", "name": "stuff", "readOnly": false}],
 "account": {"fullName": "Ann", "username": "ann", "autoLogin": true, "remoteLogin": true},
 "display": {"widthPixels": 1280, "heightPixels": 800, "pixelsPerInch": 96, "autoResize": true, "acceleration3D": true}, "features": {}, "notes": ""}
JSON
}
# Nothing half-made: no hidden files beside the backups, no clones and no hidden VMs in the library.
clean() { [ -z "$(find "$WORK" -name '*.partial-*')" ] && [ -z "$(find "$LIB" -maxdepth 1 -name '.vitrine*')" ] && [ -z "$(find "$LIB" -name .installing -o -name .unpacked)" ]; }
vms() { (cd "$LIB" && echo *.vitrinevm); }

make_vm work 20

# Round trip without a password, to a relative path.
ctl "" export work open.vitrinebackup
check "export to a relative path" '[ $rc -eq 0 ] && [ -f "$WORK/open.vitrinebackup" ] && grep -q "^exported work" "$WORK/out"'
check "warns that the file has no password" 'grep -q "^warning: .*password of the guest.s account.*shared folders" "$WORK/err"'
check "progress: a few lines on stderr, none on stdout" '[ "$(wc -l <"$WORK/err")" -le 5 ] && ! grep -q "writing" "$WORK/out" && grep -q writing "$WORK/err"'
ctl "" import open.vitrinebackup
check "import finds a free name" '[ $rc -eq 0 ] && [ -d "$(vm work-2)" ] && grep -q "as work-2 " "$WORK/out"'
check "the disk is the same and still sparse" 'cmp -s "$(vm work)/disk.img" "$(vm work-2)/disk.img" && [ "$(du -m "$(vm work-2)/disk.img" | cut -f1)" -lt 40 ]'
check "says what changed" 'grep -q "^note: .*new identity" "$WORK/out" && grep -q "^note: .*shared folders: stuff" "$WORK/out" && grep -q "^note: .*0.0.0.0:8080" "$WORK/out" && grep -q "^note: clipboard" "$WORK/out"'
check "says that 3D is on, and how large the disks can grow" 'grep -q "^note: 3D acceleration is on.*set work-2 --3d off" "$WORK/out" && grep -q "^note: the VM takes 20.* MB .*up to 2 GB" "$WORK/err"'
"$BIN" delete work-2 >/dev/null

# With a password; the extension is added.
ctl "$PW"$'\n' export work locked --password-stdin
check "adds the extension and says so" '[ $rc -eq 0 ] && [ -f "$WORK/locked.vitrinebackup" ] && says "locked.vitrinebackup" && ! grep -q "^warning" "$WORK/err"'
ctl "$PW"$'\n' import locked.vitrinebackup --name again --password-stdin
check "import with the password" '[ $rc -eq 0 ] && cmp -s "$(vm work)/disk.img" "$(vm again)/disk.img" && [ "$(cat "$(vm again)/guest-account.secret")" = "$GUEST_PW" ]'
"$BIN" delete again >/dev/null
ctl $'wrong-password\n' import locked.vitrinebackup --name again --password-stdin
check "a wrong password is refused" '[ $rc -eq 1 ] && says "password is wrong" && [ "$(vms)" = work.vitrinevm ] && clean'
ctl "" import locked.vitrinebackup --name again
check "a missing password is refused" '[ $rc -eq 1 ] && says "--password-stdin" && [ "$(vms)" = work.vitrinevm ]'
ctl $'short\n' export work short --password-stdin
check "a short password is refused" '[ $rc -eq 1 ] && says "at least 8" && [ ! -e "$WORK/short.vitrinebackup" ] && clean'
ctl "" export work empty --password-stdin
check "an empty password is refused" '[ $rc -eq 1 ] && says "no password on stdin" && [ ! -e "$WORK/empty.vitrinebackup" ]'
ctl "$PW"$'\n' import open.vitrinebackup --name noted --password-stdin
check "a password for an open backup is noted" '[ $rc -eq 0 ] && grep -q "^note: .*isn.t protected" "$WORK/out"'
"$BIN" delete noted >/dev/null

# Refusals.
before=$(shasum <"$WORK/open.vitrinebackup")
ctl "" export work open.vitrinebackup
check "an existing file stays" '[ $rc -eq 1 ] && says "already exists" && [ "$(shasum <"$WORK/open.vitrinebackup")" = "$before" ] && clean'
ctl "" export work open
check "also when only the extension was missing" '[ $rc -eq 1 ] && says "already exists"'
mkdir "$WORK/folder"
ctl "" export work folder
check "a folder is no file name" '[ $rc -eq 1 ] && says "is a folder" && [ ! -e "$WORK/folder.vitrinebackup" ]'
for words in "export work x --password $PW" "export work x --password" "export work x --password=$PW" "export work x --password=$PW y" \
             "import open.vitrinebackup --password $PW" "import open.vitrinebackup --password" "import open.vitrinebackup --password=$PW" "import open.vitrinebackup --password=$PW y" \
             "import --password=$PW open.vitrinebackup" "import --password open.vitrinebackup"; do
    ctl "" $words
    check "refused: ${words//$PW/…}" '[ $rc -eq 1 ] && says "--password" && [ "$(vms)" = work.vitrinevm ] && [ ! -e "$WORK/x.vitrinebackup" ]'
    check "  with the reason" 'says "the shell keeps it in its history" && ! says "$PW"'
done
ctl "" import open.vitrinebackup --cpus 2
check "an option of other imports is refused by name" '[ $rc -eq 1 ] && says "--cpus" && [ "$(vms)" = work.vitrinevm ]'
ctl "" import open.vitrinebackup --name
check "a missing value is still an error" '[ $rc -eq 1 ] && says "missing value for --name" && [ "$(vms)" = work.vitrinevm ]'
ctl "" import other.qcow2 --password=$PW
check "also for the other formats" '[ $rc -eq 1 ] && says "missing value for --password" && ! says "$PW"'
ctl "" import open.vitrinebackup --name work
check "a taken name is refused" '[ $rc -eq 1 ] && says "already exists"'
cp "$WORK/open.vitrinebackup" "$WORK/renamed.bak"
ctl "" import renamed.bak --name renamed
check "a backup is known by its contents" '[ $rc -eq 0 ] && [ -d "$(vm renamed)" ]'
"$BIN" delete renamed >/dev/null
cp "$WORK/locked.vitrinebackup" "$WORK/locked.bak"
ctl $'wrong-password\n' import locked.bak --password-stdin
check "says why an archive was taken for a backup" '[ $rc -eq 1 ] && says "password is wrong" && says "took locked.bak for a backup"'
ctl "" import locked.bak
check "also without a password" '[ $rc -eq 1 ] && says "took locked.bak for a backup" && says "--password-stdin"'
echo hello >"$WORK/text.vitrinebackup"
ctl "" import text.vitrinebackup
check "another file with the extension is refused" '[ $rc -eq 1 ] && says "not a Vitrine backup"'

make_vm big 250
# Through a pseudo-terminal: what is typed isn't shown, and Ctrl-C works.
python3 - "$BIN" "$WORK" "$PW" >"$WORK/pty.log" 2>&1 <<'PY'
import os, pty, select, signal, sys, termios, time
binary, work, password = sys.argv[1:]
os.chdir(work)

def lead(args, report):
    """In the terminal's own process, which outlives the command: its settings are gone once this one ends."""
    signal.signal(signal.SIGINT, lambda *_: None) # the command gets the default back
    pid = os.fork()
    if pid == 0:
        os.execv(binary, [binary] + args)
    end, ended = time.time() + 60, 0
    while not ended and time.time() < end:
        time.sleep(0.02)
        ended, status = os.waitpid(pid, os.WNOHANG)
    if not ended:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
        os.write(report, b"still running after 60 s")
    elif not termios.tcgetattr(0)[3] & termios.ECHO:
        os.write(report, b"the terminal no longer shows what is typed")
    else:
        os.write(report, str(os.WEXITSTATUS(status) if os.WIFEXITED(status) else -os.WTERMSIG(status)).encode())

def run(args, steps):
    result, report = os.pipe()
    pid, fd = pty.fork()
    if pid == 0:
        try: lead(args, report)
        finally: os._exit(0)
    os.close(report)
    out = b""
    while True:
        if select.select([fd], [], [], 0.05)[0]:
            try: data = os.read(fd, 65536)
            except OSError: break
            if not data: break
            out += data
        # A password is typed only once echo is off, as a person would after seeing the prompt.
        if steps and steps[0][0] in out and (steps[0][1] == b"\x03" or not termios.tcgetattr(fd)[3] & termios.ECHO):
            os.write(fd, steps.pop(0)[1])
            time.sleep(0.1)
    os.waitpid(pid, 0)
    code, out = os.read(result, 100).decode(), out.decode(errors="replace")
    os.close(result); os.close(fd)
    assert password not in out, "the password was shown"
    assert code.lstrip("-").isdigit(), "%s: %s\n%s" % (args, code, out)
    return int(code), out

typed = password.encode() + b"\n"
code, out = run(["export", "work", "typed"], [(b"Password", typed), (b"again", typed)])
print(out); assert code == 0 and os.path.exists("typed.vitrinebackup") and "\r" in out and "100%" in out, code
code, out = run(["import", "typed.vitrinebackup", "--name", "typed"], [(b"Password", typed)])
print(out); assert code == 0 and "as typed " in out, code
code, out = run(["export", "work", "differ"], [(b"Password", typed), (b"again", b"something-else\n")])
print(out); assert code == 1 and "vitrinectl: the passwords differ; no backup was saved" in out and not os.path.exists("differ.vitrinebackup"), code
code, out = run(["export", "work", "none"], [(b"Password", b"\n"), (b"again", b"\n")])
print(out); assert code == 0 and "warning:" in out, code
code, out = run(["export", "work", "stopped"], [(b"Password", b"\x03")])
print(out); assert code == -2 and not os.path.exists("stopped.vitrinebackup"), code
code, out = run(["export", "big", "stopped"], [(b"Password", typed), (b"again", typed), (b"writing", b"\x03")])
print(out); assert code == 130 and "\nvitrinectl: cancelled" in out and not os.path.exists("stopped.vitrinebackup"), code
code, out = run(["export", "work", "flag", "--password-stdin"], [(b"Password", typed), (b"again", typed)])
print(out); assert code == 0 and os.path.exists("flag.vitrinebackup"), code
code, out = run(["import", "flag.vitrinebackup", "--name", "flag", "--password-stdin"], [(b"Password", typed)])
print(out); assert code == 0 and "as flag " in out, code
code, out = run(["export", "work", "differ", "--password-stdin"], [(b"Password", typed), (b"again", b"something-else\n")])
print(out); assert code == 1 and "the passwords differ" in out and not os.path.exists("differ.vitrinebackup"), code
code, out = run(["export", "work", "typed"], [])
print(out); assert code == 1 and "exists" in out and "Password" not in out, code
PY
rc=$?; cp "$WORK/pty.log" "$WORK/out"; : >"$WORK/err"; cat "$WORK/pty.log" >>"$WORK/all"
check "password prompts" '[ $rc -eq 0 ]'
"$BIN" delete typed >/dev/null 2>&1
"$BIN" delete flag >/dev/null 2>&1

# Ctrl-C (twice) and SIGTERM, once the first data is written.
stop() { # signal, repeat, glob to wait for, command…
    local signal="$1" times="$2" glob="$3"; shift 3
    (cd "$WORK" && exec "$BIN" "$@" >out 2>err </dev/null) & local pid=$!
    local end=$((SECONDS + 60))
    until compgen -G "$glob" >/dev/null || ! kill -0 $pid 2>/dev/null || [ $SECONDS -ge $end ]; do :; done
    for _ in $(seq "$times"); do kill -"$signal" $pid 2>/dev/null; done
    while kill -0 $pid 2>/dev/null; do
        if [ $SECONDS -ge $end ]; then echo "still running after 60 s"; kill -9 $pid; break; fi
        sleep 0.05
    done
    wait $pid; rc=$?
    cat "$WORK/out" "$WORK/err" >>"$WORK/all"
}
stop INT 2 "$WORK/.*partial*" export big big
check "Ctrl-C stops an export and leaves nothing" '[ $rc -eq 130 ] && says cancelled && [ ! -e "$WORK/big.vitrinebackup" ] && clean'
stop TERM 1 "$WORK/.*partial*" export big big
check "SIGTERM too" '[ $rc -eq 143 ] && [ ! -e "$WORK/big.vitrinebackup" ] && clean'
ctl "" export big big
check "the VM can be exported afterwards" '[ $rc -eq 0 ]'
stop INT 2 "$LIB/half.vitrinevm/.unpacked/disk.img" import big.vitrinebackup --name half
check "Ctrl-C stops an import and leaves nothing" '[ $rc -eq 130 ] && says cancelled && [ ! -e "$(vm half)" ] && clean'
stop TERM 1 "$LIB/half.vitrinevm/.unpacked/disk.img" import big.vitrinebackup --name half
check "SIGTERM too" '[ $rc -eq 143 ] && [ ! -e "$(vm half)" ] && clean'

check "no password in any output" '! grep -qF -e "$PW" -e "$GUEST_PW" -e wrong-password "$WORK/all"'
[ $fail -eq 0 ] && echo "PASS" || { echo "FAILED"; exit 1; }
