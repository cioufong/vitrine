import Foundation
import AppKit
import Virtualization
import VitrineCore
import VitrineVZ
import VitrineQEMU
import VitrineAgentHost
import VitrineNet

// vitrinectl — command-line front end for Vitrine.

let usage = """
usage: vitrinectl <command> [options]

VMs
  list                                   List VMs and their state
  create <name> [--ipsw <path|latest>] [--cpus N] [--memory 8G] [--disk 80G]
                [--user NAME --password PW|--password-stdin [--full-name "Full Name"]]
                                         Create a macOS VM and install macOS
  create-linux <name> [--iso PATH] [--kernel K [--initrd I] [--cmdline "…"]] [--cpus N] [--memory 4G] [--disk 64G] [--rosetta]
                                         Create a Linux VM (UEFI + installer ISO, or direct kernel boot)
  create-linux <name> --iso PATH --backend qemu [--arch x86_64]
                                         Linux on the QEMU backend (x86_64 = full emulation)
  create-windows <name> --iso PATH [--arch x64] [--user NAME --password PW|--password-stdin] [--locale zh-TW] [--cpus N] [--memory 8G] [--disk 80G]
                                         Windows 11 on QEMU (Arm64 via HVF; x64 emulated)
  create-oldmac <name> --iso PATH --system os9|osx [--memory 512M] [--disk 10G]
                                         An emulated PowerPC Mac for Mac OS 9 or Mac OS X 10.4 and 10.5, installed
                                         from your own disc (.iso, .cdr or .toast; experimental)
  disc <name> --insert PATH | --eject    Change the disc in an old Mac's drive, also while it runs
  screenshot <name> <out.png>            Save the display of a running VM (full resolution PNG)
  read-screen <name> [--find TEXT]       Print the text on the display of a running VM and where it is ("x,y  text",
                                         as click takes them; the first use can take one to two minutes)
  create-linux <name> --distro debian-13|ubuntu-26.04|fedora-45 --user NAME --password PW|--password-stdin
                      [--full-name "Full Name"] [--desktop no]
                                         One-click Linux from an official cloud image + cloud-init. The first
                                         boot installs an Xfce desktop over the network
  run <name> [--gui] [--recovery] [--console] [--from-disc]
                                         Run a VM (headless unless --gui); --console streams the Linux serial console,
                                         --from-disc starts an old Mac from the disc in its drive once
  stop <name> [--force]                  Shut down a VM started by another vitrinectl/Vitrine process (an old Mac
                                         only shuts down from its own menu; --force pulls the plug)
  suspend <name>                         Save memory state to disk and stop
  display <name> WxH                     Change a QEMU guest's resolution (virtio-gpu guests)
  discard-state <name>                   Drop saved memory; the next start boots from disk
  info <name>                            Print config and paths
  set <name> [--cpus N] [--memory 8G] [--disk 128G] [--display WxH[@PPI]] [--eject]
             [--nested on|off]           Nested virtualization (Linux, VZ, M3+ / macOS 15+)
             [--disposable on|off]       Discard every run's changes when the VM stops
             [--isolated on|off]         Share nothing with the Mac: no clipboard, folders, dropped files, USB,
                                         camera, microphone, Bluetooth or seamless mode. The network is set apart
             [--gdb PORT|off]            QEMU GDB stub on 127.0.0.1:PORT
             [--secure-boot on|off]      x86_64 QEMU: Secure Boot with Microsoft keys (resets UEFI variables)
             [--basic-display on|off]    QEMU Windows: plain framebuffer for guests without the virtio display driver
             [--3d on|off]               3D acceleration (QEMU Arm guests; downloads the 3D runtime on first use)
  drivers <name> [--eject]               QEMU Windows: attach (or eject) a disc of virtio drivers for a guest
                                         without them, such as an imported one; run install.cmd from it
  drivers <name> --3d                    QEMU Windows with 3D on: install the 3D driver (viogpu3d) in the running guest
  clone <name> <new-name>                Instant APFS clone with a fresh identity (a full copy when the VM is on another disk)
  move <name> --to FOLDER|library        Keep a VM that is shut down in another folder or on an external disk (APFS), or bring
                                         it back. Its name and everything else stay; the original goes to the Trash
  forget <name>                          Take a VM out of the library that was moved and can't be found any more.
                                         Nothing is deleted on its disk
  convert <name>                         Move a Linux VM from Virtualization.framework to QEMU, which 3D needs.
                                         Takes a snapshot first; restoring it moves the VM back, as it was then
  export <name> <file.vitrinebackup> [--password-stdin]
                                         Save a VM that is shut down as one compressed file. Asks for a password in
                                         a terminal; without one, anybody can read the file (no snapshots inside)
  import <file.vitrinebackup> [--name N] [--password-stdin]
                                         Restore a VM from such a file, always as a new VM
  import <disk.qcow2|.vmdk|.vhdx|.vdi|.img> --name N [--os linux|windows] [--arch aarch64|x86_64] [--cpus N] [--memory 4G]
                                         New VM booting a converted copy of another tool's disk
  import <VM.utm> [--name N]             Import a UTM virtual machine
  import <VM.ova|.ovf|.vmwarevm|.vmx|.pvm|.vbox|folder> [--name N] [--cpus N] [--memory 4G] [--dry-run]
                                         Import a whole VM from an OVA/OVF package, VMware, Parallels or
                                         VirtualBox (UEFI guests; --dry-run prints the plan and writes nothing)
         … [--user NAME --password PW]   Guest account for exec, push/pull and agent installs
                                         (--password-stdin reads it from stdin, out of sight of ps)
  disk add <name> <image> [--ro]         Attach a converted copy of a disk image (VM shut down)
  delete <name>                          Delete a stopped VM
  ip <name> [--ssh]                      Guest IP address (NAT); --ssh: "127.0.0.1 <port>" of a running QEMU user-net guest's SSH forward
  exec <name> [--] <command…>            Run a command in the guest over SSH (through the guest
                                         agent when the VM is offline or limited to allowed sites)
  job start <name> [--] <command…>       Run a command that goes on when the connection ends; prints its ID
  job read <name> <id> [--from BYTE] [--wait SECONDS]
                                         Its output (the end of it without --from) and state; --wait: until it ends, at most 50 s
  job stop <name> <id> | job list <name> (through the guest agent)
  terminal <name> [-- <command…>]        A terminal in the guest, with the user's shell or a command. Ctrl-] leaves it
                                         running, and it goes on when the connection ends
  terminal <name> <id>                   Come back to it (`job list` has its ID)
  job start <name> --terminal [-- <command…>] | job write <name> <id> [TEXT | --key NAME]…
                                         The same for scripts: start one, and type into it (keys: enter, ctrl-c, up, …)
  push <name> <local-path> <guest-path>  Copy a file or folder into the guest (SSH)
  pull <name> <guest-path> <local-path>  Copy a file or folder out of the guest (SSH)
  keys <name> --text "…" [--via auto|keyboard|agent] | --combo NAME
                                     Type text (US keyboard, or the guest agent for other
                                     characters) or press a combination (e.g. ctrl+alt+delete)
  click <name> X Y [--button left|right|none] [--clicks 2]
                                         Click at a display pixel (origin top left; none = only move)
  console <name>                         Attach to the serial console (Ctrl-] detaches)
  console <name> [--send "…\n"] [--expect REGEX] [--timeout 10]
                                         Scripted: send text, print output until REGEX matches
                                         combos: ctrl-alt-delete, ctrl-alt-f1, alt-tab, … or qcodes a+b+c
  agent install <name>                   (Re)install the Vitrine Agent in the guest
  agent finalize <name>                  Mark macOS setup done so cold boots skip Setup Assistant
  agent camera <name>                    Install a guest's virtual camera (Linux v4l2loopback, Windows 11 media source)
  agent bluetooth <name>                 Install a Linux guest's Bluetooth bridge (BlueZ, hci_uart; experimental)
  agent permissions <name>               Ask in a running macOS guest to allow the agent Screen Recording and
                                         Accessibility for seamless mode; answer the prompts in the VM

Network
  set <name> --network nat|host-only|none|network:<NAME>|bridged:<INTERFACE>|offline|allow:<SITE>[,<SITE>...]
  set <name> --network wireguard:<FILE> [--sites <SITE>,...|any]
                                         A VPN of the VM's own, from its WireGuard file; --sites: only these through it
  set <name> --network socks5:<SERVER>:<PORT> [--proxy-user NAME --password-stdin] [--proxy-dns IP] [--sites ...]
                                         A proxy of the VM's own (TCP only); names are looked up through it
  set <name> --time-zone <Asia/Tokyo>|mac
                                         The guest's time zone (Linux and Windows)
  set <name> --ip <ADDRESS>|dhcp          Fixed address on a named network (DHCP reservation)
  network list                           Named networks (VMs on one reach each other and the Mac)
  network create <NAME> [--kind shared|host-only] [--subnet 192.168.100.0/24] [--dhcp on|off]
  network edit <NAME> [--kind …] [--subnet CIDR|auto] [--dhcp on|off]
  network delete <NAME>
  network interfaces                     Mac interfaces VMs can be bridged to, and who serves them
  network install-bridge-helper          Install the root helper bridged networking needs (asks for an admin password)
  network uninstall-bridge-helper
  port list <name>
  port add <name> [udp:][ADDR:]HOSTPORT:GUESTPORT   e.g. 8080:80, 0.0.0.0:2222:22 (next start)
  port remove <name> HOSTPORT

Shared folders
  share list <name>
  share add <name> <host-path> [--as <share-name>] [--ro]
  share remove <name> <share-name>

USB (running VMs)
  drop <name> <file…>                    Copy files to the guest's Desktop (like dragging onto its window)
  usb devices                            USB devices plugged into this Mac
  usb list <name>                        What is attached to the VM
  usb attach <name> <image> [--ro]       Plug a disk image (.img/.dmg/.iso) in as a USB drive
  usb attach <name> --device VID:PID     Pass a Mac USB device through (Windows/QEMU; macOS/Linux need a
                                         Developer-signed Vitrine on macOS 27)
  usb detach <name> <id>                 Unplug (ids from `usb list`)

Snapshots
  snapshot list <name>
  snapshot create <name> <snapshot-name>
  snapshot restore <name> <snapshot>
  snapshot delete <name> <snapshot>

Agents
  mcp                                    Model Context Protocol server on stdio (see docs/mcp.md)
  mcp allow|disallow <path>              Let the MCP file tools use a protected path (or stop)
  mcp allowed                            List the paths allowed that way

Restore images
  ipsw latest                            Show the newest IPSW this Mac supports
  ipsw download [--url URL]              Download (resumable) into the cache

Environment: VITRINE_HOME overrides the VM library (\(VMLibrary.root.path)).
"""

struct Args {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []
    /// The last word when it is an option that lacks its value.
    var withoutValue: String?

    static let flagNames: Set<String> = ["gui", "recovery", "force", "ro", "rosetta", "console", "all", "eject", "password-stdin", "dry-run", "ssh", "from-disc"]

    /// An option without a value ends the process, unless `keepsTrailing`: then the caller has to look at `withoutValue`.
    init(_ argv: ArraySlice<String>, flagNames: Set<String> = Args.flagNames, keepsTrailing: Bool = false) {
        var it = argv.makeIterator()
        while let a = it.next() {
            if a == "--" {
                // Everything after `--` is positional, e.g. `exec vm -- ls --color=auto`.
                while let rest = it.next() { positional.append(rest) }
            } else if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if flagNames.contains(key) { flags.insert(key) }
                else if let v = it.next() { options[key] = v }
                else { withoutValue = key }
            } else {
                positional.append(a)
            }
        }
        if !keepsTrailing { requireValues() }
    }

    /// A misspelled option must not be passed over: without `--sites` a VM reaches every site.
    func requireKnown(options known: Set<String>, flags knownFlags: Set<String>) throws {
        guard let odd = Set(options.keys).subtracting(known).union(flags.subtracting(knownFlags)).min() else { return }
        throw VitrineError.invalidConfig("there is no option --\(odd.prefix { $0 != "=" }) here")
    }

    func requireValues() {
        // After "=" there may be a password.
        if let withoutValue { die("missing value for --\(withoutValue.prefix { $0 != "=" })") }
    }

    func arg(_ i: Int, _ name: String) -> String {
        guard i < positional.count else { die("missing <\(name)>\n\n\(usage)") }
        return positional[i]
    }

    /// The guest account password: `--password PW`, or the first line of stdin with
    /// `--password-stdin` (which keeps it out of `ps`). In a terminal that one is asked for without showing
    /// it, and twice for a `new` password: nothing else would tell of a slip.
    func password(new: Bool = true) -> String? {
        if let pw = options["password"] { return pw }
        guard flags.contains("password-stdin") else { return nil }
        if isatty(STDIN_FILENO) != 0 {
            let password = askPassword("Password: ")
            guard !password.isEmpty else { die("--password-stdin: no password given") }
            if new, askPassword("The same again: ") != password { die("the passwords differ") }
            return password
        }
        guard let line = readLine(strippingNewline: true), !line.isEmpty else { die("--password-stdin: no password on stdin") }
        return line
    }
}

func networkCommand(_ args: Args) throws {
    let sub = args.arg(0, "list|create|edit|delete|interfaces|install-bridge-helper|uninstall-bridge-helper")
    var networks = VirtualNetworks.load()
    func apply(_ n: inout VirtualNetwork) throws {
        if let k = args.options["kind"] {
            switch k.lowercased() {
            case "shared", "nat": n.kind = .shared
            case "host-only", "hostonly", "host": n.kind = .hostOnly
            default: throw VitrineError.invalidConfig("bad --kind, want shared or host-only")
            }
        }
        if let v = args.options["subnet"] { n.subnet = v.lowercased() == "auto" ? nil : v }
        if let v = args.options["dhcp"] { n.dhcp = try onOff(v, "--dhcp") }
    }
    switch sub {
    case "list":
        if networks.isEmpty { print("no networks (vitrinectl network create <name>)"); return }
        for n in networks {
            let users = VMLibrary.users(ofNetwork: n.name).map { vm in vm.network.fixedIPv4.map { "\(vm.name) (\($0))" } ?? vm.name }
            let subnet = n.subnet ?? VmnetNetworks.activeSubnet(networkName: n.name).map { "auto: \($0)" } ?? "auto"
            print("\(n.name)\t\(n.kind == .shared ? "shared" : "host-only")\t\(subnet)\tDHCP \(n.dhcp ? "on" : "off")\t\(users.joined(separator: ", "))")
        }
    case "create":
        var n = VirtualNetwork(name: args.arg(1, "network name"))
        try apply(&n)
        networks.append(n)
        try VirtualNetworks.save(networks)
        print("created network \(n.name)")
    case "edit":
        let name = args.arg(1, "network name")
        guard let i = networks.firstIndex(where: { $0.name == name }) else { die("there is no network named \(name)") }
        try apply(&networks[i])
        try VirtualNetworks.save(networks)
        print("updated \(name)" + (VmnetNetworks.activeSubnet(networkName: name) != nil ? " (applies once every VM on it has stopped)" : ""))
    case "delete":
        let name = args.arg(1, "network name")
        guard networks.contains(where: { $0.name == name }) else { die("there is no network named \(name)") }
        let users = VMLibrary.users(ofNetwork: name)
        guard users.isEmpty else { die("\(users.map(\.name).joined(separator: ", ")) still use \(name); move them to another network first") }
        try VirtualNetworks.save(networks.filter { $0.name != name })
        print("deleted network \(name)")
    case "interfaces":
        for i in VmnetInterfaces.bridgeable() {
            let served: String
            switch BridgeSockets.socket(for: i)?.provider {
            case .vitrine: served = "ready (Vitrine bridge helper)"
            case .socketVmnet: served = "ready (socket_vmnet)"
            case nil: served = BridgeHelper.isInstalled ? "helper installed, not serving yet" : "needs the bridge helper"
            }
            print("\(i)\t\(served)")
        }
    case "install-bridge-helper":
        try BridgeHelper.install()
        print("installed; bridged networking is ready for \(NSUserName())")
    case "uninstall-bridge-helper":
        try BridgeHelper.uninstall()
        print("removed the bridge helper")
    default:
        die("unknown network command \(sub)\n\n\(usage)")
    }
}

func die(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("vitrinectl: \(message)\n".utf8))
    exit(code)
}

func need<T>(_ v: T?, _ message: String) -> T {
    guard let v else { die(message) }
    return v
}

func onOff(_ s: String, _ option: String) throws -> Bool {
    switch s.lowercased() {
    case "on", "yes", "true", "1": return true
    case "off", "no", "false", "0": return false
    default: throw VitrineError.invalidConfig("bad \(option), want on or off")
    }
}

func parseMiB(_ s: String) -> UInt64 {
    guard let bytes = UInt64(sizeString: s) else { die("bad size \(s)") }
    return bytes < 1 << 20 ? bytes : bytes >> 20  // bare numbers are MiB
}

/// Makes sure the 3D runtime is installed, downloading it if not. Progress goes to stderr as a bar on a
/// terminal, otherwise as plain "Downloading 3D runtime: N%" lines on stdout (once per whole percent).
func ensure3DRuntime() throws {
    if Runtime3D.locate() != nil { return }
    let tty = isatty(STDERR_FILENO) != 0
    let last = NSLock()
    nonisolated(unsafe) var lastPercent = -1
    let progress: @Sendable (Double) -> Void = { f in
        let percent = Int((min(max(f, 0), 1) * 100).rounded(.down))
        last.lock(); defer { last.unlock() }
        guard percent != lastPercent else { return }
        lastPercent = percent
        if tty { progressBar(f, "3D runtime") } else { print("Downloading 3D runtime: \(percent)%") }
    }
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var outcome: Result<Void, Error> = .success(())
    Task.detached {
        do { _ = try await Runtime3DInstaller.ensureInstalled(progress: progress); outcome = .success(()) }
        catch { outcome = .failure(error) }
        done.signal()
    }
    done.wait()
    if tty { FileHandle.standardError.write(Data("\n".utf8)) }
    try outcome.get()
}

/// Runs async work from top-level code while keeping the main run loop alive.
func runAsync(_ body: @escaping @MainActor () async throws -> Void) -> Never {
    Task { @MainActor in
        do { try await body(); exit(0) } catch { die(error.localizedDescription) }
    }
    RunLoop.main.run()
    exit(0)
}

/// Tells the VM's owner to apply edited shared folders now; returns a note for the user.
func liveReloadShares(_ b: VMBundle) -> String {
    if (try? b.loadConfig())?.features.isolated == true { return " (not used while the VM is isolated)" }
    guard b.runningPID() != nil else { return "" }
    if let r = try? VMControl.send(.init(op: .reloadShares), to: b, timeout: 10), r.ok { return " (applied to the running VM)" }
    return " (applies on next start)"
}

/// Changes the disc in an old Mac's drive, through the process that runs the VM if one does.
func changeDisc(of b: VMBundle, to disc: URL?) throws -> String {
    try b.loadConfig().requireDiscDrive()
    if let disc { try OldMacDisc.check(disc) }
    if b.runningPID() != nil {
        let r = try VMControl.send(.init(op: .disc, paths: disc.map { [$0.path] }), to: b, timeout: 20)
        guard r.ok else { die(r.error ?? "the disc couldn't be changed") }
    } else {
        try b.changeDisc(to: disc)
    }
    return disc.map { "inserted \($0.lastPathComponent) into \(b.name)" } ?? "ejected the disc from \(b.name)"
}

/// Asks whichever process runs `b` to shut it down (or suspend it) and waits up to 90 s.
func stopVM(_ b: VMBundle, suspend: Bool, force: Bool) throws -> String {
    guard let owner = b.lockOwner() else { throw VitrineError.invalidConfig("\(b.name) is not running") }
    if owner.role == .operation { throw VitrineError.invalidConfig("\(b.name) is busy (snapshot or clone in progress)") }
    let op: VMControl.Request.Op = suspend ? .suspend : force ? .forceStop : .stop
    guard FileManager.default.fileExists(atPath: VMControl.socketURL(for: b).path) else {
        throw VitrineError.backend("\(b.name) (pid \(owner.pid)) has no control socket: it may still be starting, or run in a Vitrine build too old for vitrinectl to stop")
    }
    let r = try VMControl.send(.init(op: op), to: b, timeout: 10)
    // The owner refuses a suspend up front when it can tell it would fail (e.g. a writable USB drive).
    // Or a shutdown that the guest can't be asked for (an old Mac).
    if r.refused == true { throw VitrineError.unsupported("can't \(suspend ? "suspend" : "shut down") \(b.name): \(r.error ?? "refused")") }
    // Owners answer lifecycle requests with ok or a refusal; anything else is a build from before them.
    guard r.ok else {
        let verb = suspend ? "suspend" : "stop"
        throw VitrineError.backend("\(b.name) runs in an older Vitrine build (pid \(owner.pid)) that vitrinectl can't ask to \(verb); \(verb) it there instead (\(r.error ?? "request not understood"))")
    }
    let deadline = Date().addingTimeInterval(90)
    while b.runningPID() != nil, Date() < deadline { usleep(200_000) }
    if b.runningPID() != nil { throw VitrineError.backend("\(b.name) did not stop within 90s; \(force ? "quit the Vitrine that runs it (pid \(owner.pid)), which ends the VM" : "try force")") }
    return suspend ? "suspended \(b.name)" : "stopped \(b.name)"
}

func status(of bundle: VMBundle) -> String {
    if bundle.runningPID() != nil { return "running" }
    if bundle.hasSavedState { return "suspended" }
    return "stopped"
}

func progressBar(_ fraction: Double, _ label: String) {
    let width = 30
    let filled = Int((fraction * Double(width)).rounded())
    let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
    FileHandle.standardError.write(Data("\r\(label) \(bar) \(Int(fraction * 100))%  ".utf8))
}

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)
let argv = CommandLine.arguments
guard argv.count >= 2 else { print(usage); exit(0) }
let command = argv[1]
// `--3d` is a flag for `drivers` only; `set --3d on|off` takes a value.
// `exec` and `job` read their own words (ExecRequest, Jobs): what follows the VM's name belongs to the guest.
// `export` and `import` of a backup refuse `--password` with the reason, also without a value.
let args = Args(["exec", "job"].contains(command) ? [] : argv.dropFirst(2), flagNames: command == "drivers" ? Args.flagNames.union(["3d"]) : Args.flagNames,
                keepsTrailing: ["export", "import"].contains(command))

do {
    switch command {
    case "help", "-h", "--help":
        print(usage)

    case "mcp":
        let policy = MCPPathPolicy()
        switch args.positional.first {
        case nil:
            MCPServer.run()
        case "allow", "disallow":
            let path = args.arg(1, "path")
            try policy.setAllowed(path, args.positional[0] == "allow")
            print("\(args.positional[0] == "allow" ? "allowed" : "no longer allowed"): \(MCPPathPolicy.resolve(path))")
        case "allowed":
            for p in policy.allowList() { print(p) }
        default:
            die("unknown mcp subcommand \(args.positional[0])\n\n\(usage)")
        }

    case "list":
        let vms = VMLibrary.list(), unavailable = VMLibrary.unavailable()
        if vms.isEmpty, unavailable.isEmpty { print("No VMs in \(VMLibrary.root.path)"); exit(0) }
        print("NAME".padding(toLength: 24, withPad: " ", startingAt: 0) + "STATE      CPU  MEMORY   DISK")
        for b in vms {
            // A VM whose config can't be read is still there: say so rather than leave it out.
            let c: VMConfig
            do { c = try b.loadConfig() } catch {
                print(b.name.padding(toLength: 24, withPad: " ", startingAt: 0) + "unreadable (vitrinectl info \(b.name) says why)")
                continue
            }
            let disk = c.disks.first.map { DiskImage.allocatedSize(of: b.resolve($0.path)) } ?? 0
            print(b.name.padding(toLength: 24, withPad: " ", startingAt: 0)
                  + status(of: b).padding(toLength: 11, withPad: " ", startingAt: 0)
                  + "\(c.cpuCount)".padding(toLength: 5, withPad: " ", startingAt: 0)
                  + (c.memoryMiB < 1024 ? "\(c.memoryMiB) MiB" : "\(c.memoryMiB / 1024) GiB").padding(toLength: 9, withPad: " ", startingAt: 0)
                  + formatBytes(disk))
        }
        for vm in unavailable { print(vm.name.padding(toLength: 24, withPad: " ", startingAt: 0) + "unavailable: \(vm.error.localizedDescription)") }

    case "info":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let c = try b.loadConfig()
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print("path:  \(b.url.path)\nstate: \(status(of: b))")
        print(String(decoding: try enc.encode(c), as: UTF8.self))

    case "set":
        try args.requireKnown(options: ["cpus", "memory", "disk", "display", "3d", "basic-display", "nested", "disposable", "isolated", "network", "sites",
                                        "proxy-user", "proxy-dns", "password", "ip", "time-zone", "secure-boot", "gdb"],
                              flags: ["eject", "password-stdin"])
        let b = try VMLibrary.find(args.arg(0, "name"))
        if args.flags == ["eject"], args.options.isEmpty, try b.loadConfig().guestOS == .oldMac {
            print(try changeDisc(of: b, to: nil))
            break
        }
        let growTo: UInt64? = args.options["disk"].map {
            guard let bytes = UInt64(sizeString: $0) else { die("bad --disk, want e.g. 128G") }
            return bytes
        }
        let accel3D = try args.options["3d"].map { try onOff($0, "--3d") }
        if accel3D == true {
            // Refuse before downloading anything; the locked edit below checks again.
            if b.runningPID() != nil { throw VitrineError.invalidConfig("shut \(b.name) down before changing 3D acceleration") }
            if b.hasSavedState { throw VitrineError.invalidConfig("shut \(b.name) down (not suspend) before changing 3D acceleration") }
            if let reason = try b.loadConfig().acceleration3DUnavailableReason { throw VitrineError.invalidConfig(reason) }
            try ensure3DRuntime()
        }
        let gateway = try GatewayOptions(args)
        try b.withExclusiveLock { try b.withConfigLock {
            // Re-read only after locking: no start/snapshot/config transaction may race this edit.
            var c = try b.loadConfig()
            let changingHardware = growTo != nil || args.flags.contains("eject")
                || ["cpus", "memory", "display", "nested", "isolated", "network", "sites", "secure-boot", "basic-display", "3d"].contains(where: { args.options[$0] != nil })
            if changingHardware, b.hasSavedState {
                throw VitrineError.invalidConfig("shut \(b.name) down (not suspend) before changing hardware or ejecting media")
            }
            if let v = args.options["cpus"] { c.cpuCount = need(Int(v), "bad --cpus") }
            if let v = args.options["memory"] { c.memoryMiB = parseMiB(v) }
            if let v = args.options["nested"] { c.features.nestedVirtualization = try onOff(v, "--nested") }
            if let v = args.options["isolated"] { c.features.isolated = try onOff(v, "--isolated") }
            if let v = args.options["disposable"] { c.features.disposable = try onOff(v, "--disposable") }
            if let v = args.options["network"] {
                if v.lowercased().hasPrefix("network:") {
                    let name = String(v.dropFirst("network:".count))
                    guard VirtualNetworks.named(name) != nil else {
                        throw VitrineError.invalidConfig("there is no network named “\(name)” (vitrinectl network list)")
                    }
                    c.network.mode = .network
                    c.network.networkName = name
                } else if v.lowercased().hasPrefix("bridged:") {
                    let interface = String(v.dropFirst("bridged:".count))
                    guard !interface.isEmpty else { throw VitrineError.invalidConfig("bad --network, want bridged:en0") }
                    c.network.mode = .bridged
                    c.network.bridgeInterface = interface
                } else if gateway.chosen == nil {
                    switch v.lowercased() {
                    case "nat", "shared": c.network.mode = .nat
                    case "host-only", "hostonly", "host": c.network.mode = .hostOnly
                    case "none", "off": c.network.mode = .none
                    default: throw VitrineError.invalidConfig("bad --network, want nat, host-only, none, network:<name>, bridged:<interface>, offline, allow:<site>,<site>, wireguard:<file> or socks5:<server>:<port>")
                    }
                }
            }
            try gateway.apply(to: &c)
            if let v = args.options["time-zone"] {
                guard c.guestOS == .linux || c.guestOS == .windows else { throw VitrineError.invalidConfig("--time-zone is for Linux and Windows guests; Macs set theirs themselves") }
                c.features.timeZone = v.lowercased() == "mac" ? nil : v
                if c.features.timeZone != nil { c.features.timeSync = true }
            }
            if let v = args.options["ip"] {
                if v.lowercased() == "dhcp" || v.lowercased() == "auto" {
                    c.network.fixedIPv4 = nil
                } else {
                    guard IPv4Subnet.parse(v) != nil else { throw VitrineError.invalidConfig("bad --ip, want an IPv4 address or dhcp") }
                    c.network.fixedIPv4 = v
                }
            }
            if let v = args.options["secure-boot"] { c.features.secureBoot = try onOff(v, "--secure-boot") }
            if let v = args.options["basic-display"] {
                guard c.guestOS == .windows, c.effectiveBackend == .qemu else {
                    throw VitrineError.invalidConfig("--basic-display is for Windows guests on QEMU")
                }
                let on = try onOff(v, "--basic-display")
                if !on, c.warnsTurningBasicDisplayOff(turning3DOn: accel3D == true) {
                    FileHandle.standardError.write(Data("warning: \(VMConfig.basicDisplayOffWhileRemovalPendingWarning)\n".utf8))
                }
                c.setBasicFramebuffer(on)
            }
            // The driver disc the off-path detaches: deleted only once the new config is saved.
            var driverDiscToDelete: VMConfig?
            if let on = accel3D {
                let before = c
                if c.setAcceleration3D(on, in: nil) != nil { driverDiscToDelete = before }
                if c.windows3DDriverRemovalPending == true, !on {
                    print("Basic display is on from the next start: the 3D driver shows nothing without 3D. Vitrine removes it once the running guest is reachable (through the guest agent, or over SSH), then turns Basic display off again once the VM is shut down (not suspended).")
                }
            }
            if let v = args.options["gdb"] { c.features.gdbPort = v.lowercased() == "off" ? nil : need(Int(v), "bad --gdb, want a port or off") }
            if let v = args.options["display"] {
                let parts = v.split(separator: "@", omittingEmptySubsequences: false)
                guard (1...2).contains(parts.count) else { throw VitrineError.invalidConfig("bad --display, want 2560x1600[@220]") }
                let wh = parts[0].split(separator: "x", omittingEmptySubsequences: false)
                guard wh.count == 2, let width = Int(wh[0]), let height = Int(wh[1]) else {
                    throw VitrineError.invalidConfig("bad --display, want 2560x1600[@220]")
                }
                c.display.widthPixels = width; c.display.heightPixels = height
                if parts.count == 2 {
                    guard let ppi = Int(parts[1]), ppi > 0 else { throw VitrineError.invalidConfig("bad --display pixels per inch") }
                    c.display.pixelsPerInch = ppi
                }
            }
            var mediaToEject = c
            if args.flags.contains("eject") {
                c.installMedia = nil
                c.extraMedia = nil
                c.windowsSetupAgentSeen = nil
                c.windowsSetupOffline = nil
            }
            // Validate the proposal before either disk growth or deleting generated media.
            try c.validate(bundle: b)
            if let bytes = growTo {
                c = try MainActor.assumeIsolated {
                    try VirtualMachineController(bundle: b).growSystemDiskWhileLocked(to: bytes, proposedConfig: c)
                }
            }
            try gateway.save(c, in: b)
            if var d = driverDiscToDelete, d.ejectDriverMedia(in: b) != nil {
                print("ejected the driver disc: it may carry the 3D driver")
            }
            if args.flags.contains("eject") {
                let media = mediaToEject.ejectInstallMedia(in: b)
                print("ejected \(media.joined(separator: ", "))")
            }
            if let bytes = growTo { print("grew the system disk to \(formatBytes(bytes)); the guest partition is extended on next start") }
        } }
        print("updated \(b.name)")

    case "drivers":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let guest = try b.loadConfig()
        guard guest.guestOS == .windows, guest.effectiveBackend == .qemu else {
            die("the driver disc is for Windows guests on QEMU")
        }
        func whileShutDown(_ edit: (inout VMConfig) throws -> Void) throws {
            try b.withExclusiveLock { try b.withConfigLock {
                // Re-read only after locking: no start/snapshot/config transaction may race this edit.
                var c = try b.loadConfig()
                if b.hasSavedState {
                    throw VitrineError.invalidConfig("shut \(b.name) down (not suspend) before changing its discs")
                }
                try edit(&c)
                try c.validate(bundle: b)
                try b.saveConfig(c)
            } }
        }
        if args.flags.contains("3d") {
            runAsync {
                FileHandle.standardError.write(Data("fetching the 3D driver (viogpu3d \(Windows3DDriver.version))…\n".utf8))
                let outcome = try await Windows3DDriver.install(in: b) { progressBar($0, "viogpu3d") }
                FileHandle.standardError.write(Data("\n".utf8))
                switch outcome {
                case .installed(let needsRestart):
                    print("installed the 3D driver in \(b.name)" + (needsRestart ? "; restart Windows to finish" : ""))
                case .alreadyInstalled:
                    print("\(b.name) already has the 3D driver")
                case .addedToDriverDisc:
                    print("Neither the guest agent nor SSH reached \(b.name), so the 3D driver was added to its driver disc.")
                    print("Shut Windows down and start it again, open the VITRINE_DRIVERS disc and run install.cmd; then `vitrinectl drivers \(b.name) --eject`.")
                }
            }
        }
        if args.flags.contains("eject") {
            var ejected: String?
            try whileShutDown { ejected = $0.ejectDriverMedia(in: b) }
            print(ejected == nil ? "\(b.name) has no driver disc" : "ejected the driver disc from \(b.name)")
            break
        }
        runAsync {
            FileHandle.standardError.write(Data("fetching virtio-win drivers…\n".utf8))
            let iso = try await WindowsCreator.fetchVirtioWin { progressBar($0, "virtio-win") }
            FileHandle.standardError.write(Data("\n".utf8))
            try whileShutDown { try WindowsDriverDisc.attach(to: &$0, in: b, virtioWinISO: iso) }
            print("attached the driver disc to \(b.name)")
            print("Start Windows, open the VITRINE_DRIVERS disc and run install.cmd; then `vitrinectl drivers \(b.name) --eject`.")
        }

    case "ip":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let c = try b.loadConfig()
        if args.flags.contains("ssh") {
            guard let port = QEMUMachine.sshPort(for: b) else {
                die("\(b.name) is not running or has no SSH forward (a vmnet or bridged VM has its own address): use `vitrinectl ip \(b.name)` instead")
            }
            print("127.0.0.1 \(port)")
            break
        }
        if args.flags.contains("all") {
            for ip in GuestNetwork.candidates(mac: c.network.macAddress,
                                              hostname: c.dhcpHostname) {
                print(ip, GuestNetwork.tcpReachable(ip, port: 22, timeoutMs: 500) ? "ssh-reachable" : "-")
            }
        }
        if c.network.mode == .gateway { die("\(b.name) is behind a gateway of its own: this Mac can't connect to it. Use `vitrinectl exec` through the guest agent.") }
        guard let ip = b.guestIPAddress(c) else {
            die("no DHCP lease for \(c.network.macAddress) yet (is the VM booted?)")
        }
        print(ip)

    case "netd":
        // Internal: owner process of one vmnet network (see VmnetNetworks).
        guard #available(macOS 26, *) else { die("vmnet networks need macOS 26 or later") }
        VmnetNetworks.serve(key: args.arg(0, "key"))

    case "network":
        try networkCommand(args)

    case "delete":
        let b = try VMLibrary.find(args.arg(0, "name"))
        try checkDeletable(b)
        try b.deleteSafely()
        print("deleted \(b.name)")

    case "clone":
        let src = try VMLibrary.find(args.arg(0, "name"))
        let newName = args.arg(1, "new-name")
        if let size = VMCloner.fullCopySize(of: src) {
            fputs("\(src.name) is on another disk than the library: copying \(formatBytes(size)), which can take a while\n", stderr)
        }
        let out = stoppable(leaves: "no VM was created") { cancellation in
            try VMCloner.clone(src, to: VMLibrary.bundleURL(named: newName), newName: newName, cancellation: cancellation)
        }
        print("cloned \(src.name) → \(out.url.path)")

    case "move":
        try moveVM(args)

    case "forget":
        try args.requireKnown(options: [], flags: [])
        let name = args.arg(0, "name")
        guard let vm = VMLibrary.unavailable().first(where: { $0.name.lowercased() == name.lowercased() }) else {
            _ = try VMLibrary.find(name)
            die("\(name) can be used; `vitrinectl delete` deletes it")
        }
        try VMLibrary.remove(vm)
        for problem in VMMove.finishInterrupted() { fputs("note: \(problem.localizedDescription)\n", stderr) }
        if FileManager.default.fileExists(atPath: vm.pointer.path) {
            print("\(vm.name) is again what it was before the interrupted move" + ((try? VMLibrary.find(vm.name)).map { ": \($0.url.path)" } ?? ""))
            break
        }
        print("\(vm.name) is no longer in the library; nothing was deleted on its disk. To have it back, move its folder into \(VMLibrary.root.path)")

    case "convert":
        try args.requireKnown(options: [], flags: [])
        let b = try VMLibrary.find(args.arg(0, "name"))
        nonisolated(unsafe) var shown = -1
        let result = stoppable(leaves: "\(b.name) wasn't changed") { cancellation in
            try LinuxToQEMU.convert(b, cancellation: cancellation) { f in
                let percent = Int(f * 100)
                if isatty(STDERR_FILENO) != 0, percent != shown { shown = percent; progressBar(f, "disk") }
            }
        }
        if shown >= 0 { fputs("\n", stderr) }
        print("\(b.name) runs on QEMU now; `vitrinectl set \"\(b.name)\" --3d on` turns 3D acceleration on")
        for note in result.notes { print("note: \(note.message)") }
        print("to go back (loses what changes in the VM from now on): vitrinectl snapshot restore \"\(b.name)\" \(result.snapshot.id.uuidString.prefix(8))")

    case "export":
        try exportBackup(args)

    case "import":
        if args.positional.isEmpty {
            args.requireValues()
            if let refusal = refusalOfTakenBackup(args) { die(refusal) }
        }
        let src = URL(fileURLWithPath: (args.arg(0, "path") as NSString).expandingTildeInPath).standardizedFileURL
        if ImportSource.isBackup(src) {
            try importBackup(src, args)
            break
        }
        args.requireValues()
        let b: VMBundle
        if let format = try WholeVMImporter.detectFormat(src) {
            let plan = try WholeVMImporter.inspect(src, name: args.options["name"])
            if args.flags.contains("dry-run") {
                print(plan.summary)
                exit(plan.canImport ? 0 : 2)
            }
            guard plan.canImport else {
                print(plan.summary)
                die("can't import this \(format.displayName) VM (see BLOCKED above)", code: 2)
            }
            for w in plan.warnings { print("warning: \(w.message)") }
            var overrides = WholeVMImporter.Overrides(name: args.options["name"])
            if let v = args.options["cpus"] { overrides.cpuCount = need(Int(v), "bad --cpus") }
            if let v = args.options["memory"] { overrides.memoryMiB = parseMiB(v) }
            // Ctrl-C stops the conversion and removes the half-made VM.
            let cancellation = DiskImport.Cancellation()
            signal(SIGINT, SIG_IGN)
            let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            sigint.setEventHandler { cancellation.cancel() }
            sigint.resume()
            defer { sigint.cancel(); signal(SIGINT, SIG_DFL) }
            b = try WholeVMImporter.execute(plan, overrides: overrides, cancellation: cancellation) { print($0) }
            let c = try b.loadConfig()
            print("imported \(src.lastPathComponent) as \(b.name) (\(c.guestOS.rawValue), \(c.effectiveArchitecture.rawValue), \(c.effectiveBackend.rawValue)) → \(b.url.path)")
        } else if args.flags.contains("dry-run") {
            die("--dry-run applies to whole-VM imports (OVA/OVF, VMware, Parallels, VirtualBox)")
        } else if src.pathExtension.lowercased() == "utm" {
            let r = try UTMImporter.importVM(src, name: args.options["name"])
            b = r.bundle
            print("imported \(src.lastPathComponent) as \(b.name) → \(b.url.path)")
            for note in r.notes { print("note: \(note)") }
        } else {
            var o = VMImporter.DiskOptions(name: try VMImportName.resolve(explicit: args.options["name"], derived: src.deletingPathExtension().lastPathComponent))
            if let v = args.options["os"] { o.guestOS = need(VMConfig.GuestOS(rawValue: v.lowercased()), "bad --os, want linux or windows") }
            if let v = args.options["arch"] { o.architecture = need(VMConfig.Architecture(rawValue: v.lowercased() == "x64" ? "x86_64" : v.lowercased()), "bad --arch") }
            if let v = args.options["cpus"] { o.cpuCount = need(Int(v), "bad --cpus") }
            if let v = args.options["memory"] { o.memoryMiB = parseMiB(v) }
            b = try VMImporter.importDisk(src, o)
            let c = try b.loadConfig()
            print("imported \(src.lastPathComponent) as \(b.name) (\(c.guestOS.rawValue), \(c.effectiveArchitecture.rawValue), \(c.effectiveBackend.rawValue)) → \(b.url.path)")
            if c.display.basicFramebuffer { print("  note: \(VMConfig.DisplayConfig.basicFramebufferImportNote)") }
        }
        // The guest account lets vitrinectl exec/push/pull and agent installs log in over SSH.
        if let user = args.options["user"] {
            var c = try b.loadConfig()
            c.account = .init(fullName: user, username: user)
            c.account?.setupFinalized = true
            try b.saveConfig(c)
            if let pw = args.password() { try GuestCredentialStore.setPassword(pw, in: b) }
        }

    case "disk":
        guard args.arg(0, "add") == "add" else { die("usage: vitrinectl disk add <name> <image> [--ro]") }
        let b = try VMLibrary.find(args.arg(1, "name"))
        let src = URL(fileURLWithPath: (args.arg(2, "image") as NSString).expandingTildeInPath).standardizedFileURL
        let name = try VMImporter.addDisk(src, to: b, readOnly: args.flags.contains("ro"))
        print("added \(name) to \(b.name)")

    case "port":
        let sub = args.arg(0, "list|add|remove")
        let b = try VMLibrary.find(args.arg(1, "name"))
        if sub == "list" {
            let c = try b.loadConfig()
            if c.network.portForwards.isEmpty { print("no port forwards") }
            for f in c.network.portForwards { print("\(f.proto.rawValue)\t\(f.hostAddress):\(f.hostPort) → guest \(f.guestPort)") }
            break
        }
        let request: VMControl.Request
        switch sub {
        case "add":
            let spec = args.arg(2, "[udp:][ADDR:]HOSTPORT:GUESTPORT")
            guard let f = VMConfig.PortForward(spec: spec) else { throw VitrineError.invalidConfig("bad port forward \(spec), want e.g. 8080:80") }
            request = .init(op: .portAdd, portForward: f)
        case "remove":
            request = .init(op: .portRemove, hostPort: need(Int(args.arg(2, "HOSTPORT")), "bad port"))
        default:
            die("usage: vitrinectl port list|add|remove <name> …")
        }
        if let owner = b.lockOwner(), owner.role != .operation {
            let response = try VMControl.send(request, to: b)
            guard response.ok else { throw VitrineError.backend(response.error ?? "could not edit port forwards") }
        } else {
            try b.withExclusiveLockIfStopped {
                try b.updateConfig { c in
                    if let f = request.portForward {
                        c.network.portForwards.removeAll { $0.hostPort == f.hostPort && $0.proto == f.proto }
                        c.network.portForwards.append(f)
                    } else if let port = request.hostPort {
                        c.network.portForwards.removeAll { $0.hostPort == port }
                    }
                    try c.validate(bundle: b)
                }
            }
        }
        if let f = request.portForward {
            print("forwarding \(f.hostAddress):\(f.hostPort) → guest \(f.guestPort) (\(f.proto.rawValue)); takes effect when \(b.name) next starts")
        } else if let port = request.hostPort {
            print("removed port \(port); takes effect when \(b.name) next starts")
        }

    case "share":
        let sub = args.arg(0, "list|add|remove")
        let b = try VMLibrary.find(args.arg(1, "name"))
        switch sub {
        case "list":
            let c = try b.loadConfig()
            if c.shares.isEmpty { print("no shared folders") }
            for s in c.shares { print("\(s.name)\t\(s.hostPath)\(s.readOnly ? "\t(read-only)" : "")") }
            switch c.guestOS {
            case .oldMac: break
            case .macOS: print("Guest path: /Volumes/My Shared Files/<name>")
            case .linux where c.effectiveBackend == .qemu:
                for s in c.shares { print("mount -t 9p -o trans=virtio,version=9p2000.L \(s.mountTag) /mnt/\(s.mountTag)") }
            case .linux: print("Guest path: /mnt/vitrine/<name>")
            case .windows: print("Guest path: drives Z:, Y:, … labelled \"<name> (Mac)\" (needs `brew install samba`)")
            }
        case "add":
            let path = URL(fileURLWithPath: (args.arg(2, "host-path") as NSString).expandingTildeInPath).standardizedFileURL.path
            let name = args.options["as"] ?? URL(fileURLWithPath: path).lastPathComponent
            try b.updateConfig { c in
                // Replacing a folder of the same name keeps its drive letter.
                let letter = c.shares.first { $0.name == name }?.driveLetter
                c.shares.removeAll { $0.name == name }
                var share = VMConfig.SharedDirectory(hostPath: path, name: name, readOnly: args.flags.contains("ro"))
                share.driveLetter = letter
                c.shares.append(share)
                if c.guestOS == .windows { c.assignDriveLetters() }
                try c.validate(bundle: b)
            }
            print("shared \(path) as \(name)\(liveReloadShares(b))")
        case "remove":
            let name = args.arg(2, "share-name")
            try b.updateConfig { $0.shares.removeAll { $0.name == name } }
            print("removed \(name)\(liveReloadShares(b))")
        default: die("unknown share subcommand \(sub)")
        }

    case "drop":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let files = args.positional.dropFirst().map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL.path
        }
        guard !files.isEmpty else { die("missing <file>") }
        for f in files where !FileManager.default.fileExists(atPath: f) { die("no such file: \(f)") }
        let r = try VMControl.send(.init(op: .dropFiles, paths: files), to: b)
        guard r.ok else { die(r.error ?? "failed") }
        print("dropped \(files.count) file(s) into \(b.name)")

    case "usb":
        let sub = args.arg(0, "devices|list|attach|detach")
        if sub == "devices" {
            let devices = HostUSB.devices()
            if devices.isEmpty { print("no USB devices plugged into this Mac") }
            for d in devices { print(String(format: "%04x:%04x", d.vendorID, d.productID) + "\tbus \(d.busNumber) addr \(d.address)\t\(d.displayName)") }
            break
        }
        let b = try VMLibrary.find(args.arg(1, "name"))
        func control(_ r: VMControl.Request) throws -> VMControl.Response {
            let resp = try VMControl.send(r, to: b)
            guard resp.ok else { die(resp.error ?? "failed") }
            return resp
        }
        func show(_ list: [AttachedUSB]?) {
            let list = list ?? []
            if list.isEmpty { print("nothing attached") }
            for a in list { print("\(a.id)\t\(a.attachment.label)") }
        }
        switch sub {
        case "list":
            show(try control(.init(op: .usbList)).usb)
        case "attach":
            let attachment: USBAttachment
            if let spec = args.options["device"] {
                let matches = HostUSB.devices().filter { $0.matches(spec) }
                guard let d = matches.first else { die("no USB device \(spec) plugged in (see `vitrinectl usb devices`)") }
                if matches.count > 1 { die("\(matches.count) devices match \(spec); use the full id, e.g. \(d.id)") }
                attachment = .host(d)
            } else {
                let path = URL(fileURLWithPath: (args.arg(2, "image") as NSString).expandingTildeInPath).standardizedFileURL.path
                guard FileManager.default.isReadableFile(atPath: path) else { die("can't read \(path)") }
                attachment = .image(path: path, readOnly: args.flags.contains("ro"))
            }
            let r = try control(.init(op: .usbAttach, attachment: attachment))
            print("attached \(r.attached?.id ?? "?")\t\(attachment.label)")
            if let warning = r.error { print("warning: \(warning)") }
        case "detach":
            _ = try control(.init(op: .usbDetach, id: args.arg(2, "id")))
            print("detached \(args.arg(2, "id"))")
        default: die("unknown usb subcommand \(sub)")
        }

    case "snapshot":
        let sub = args.arg(0, "list|create|restore|delete")
        let b = try VMLibrary.find(args.arg(1, "name"))
        let store = SnapshotStore(bundle: b)
        switch sub {
        case "list":
            let fmt = DateFormatter(); fmt.dateStyle = .short; fmt.timeStyle = .short
            let snaps = store.list()
            if snaps.isEmpty { print("no snapshots") }
            for s in snaps {
                print("\(s.id.uuidString.prefix(8))  \(fmt.string(from: s.createdAt))  \(s.name)\(s.includesMemory ? "  [memory]" : "")")
            }
        case "create":
            let s = try store.create(name: args.arg(2, "snapshot-name"))
            print("snapshot \(s.name) (\(s.id.uuidString.prefix(8))) created\(s.includesMemory ? " with memory state" : "")")
        case "restore", "delete":
            let key = args.arg(2, "snapshot")
            let s = try store.resolve(key)
            if sub == "restore" { try store.restore(s.id); print("restored \(s.name)\(try b.loadConfig().features.isolated ? "; \(b.name) is isolated" : "")") }
            else { try store.delete(s.id); print("deleted snapshot \(s.name)") }
        default: die("unknown snapshot subcommand \(sub)")
        }

    case "ipsw":
        let sub = args.arg(0, "latest|download")
        runAsync {
            switch sub {
            case "latest":
                let info = try await RestoreImages.latestSupported()
                print("macOS \(info.osVersion) (\(info.buildVersion))\n\(info.url.absoluteString)")
            case "download":
                let url: URL
                if let u = args.options["url"] { url = need(URL(string: u), "bad --url") }
                else { url = try await RestoreImages.latestSupported().url }
                print("downloading \(url.lastPathComponent)")
                let path = try await RestoreImages.download(url) { f, got, total in
                    progressBar(f, "\(formatBytes(UInt64(got)))/\(formatBytes(UInt64(max(total, 0))))")
                }
                print("\n\(path.path)")
            default: die("unknown ipsw subcommand \(sub)")
            }
        }

    case "create":
        let name = args.arg(0, "name")
        var opts = MacInstaller.Options(name: name)
        if let v = args.options["cpus"] { opts.cpuCount = need(Int(v), "bad --cpus") }
        if let v = args.options["memory"] { opts.memoryMiB = parseMiB(v) }
        if let v = args.options["disk"] { opts.diskBytes = need(UInt64(sizeString: v), "bad --disk") }
        if let user = args.options["user"] {
            guard let pw = args.password() else { die("--user needs --password or --password-stdin") }
            guard #available(macOS 27, *) else { die("automatic account setup needs a macOS 27 host") }
            opts.account = (args.options["full-name"] ?? user, user, pw)
        }
        if let screen = NSScreen.main {
            let px = CoherenceDisplay.pixels(for: screen)
            opts.display = VMConfig.DisplayConfig(widthPixels: px.width, heightPixels: px.height, pixelsPerInch: px.ppi)
        }
        runAsync {
            let source = args.options["ipsw"] ?? "latest"
            let ipswPath: URL
            if source == "latest" {
                let info = try await RestoreImages.latestSupported()
                print("latest: macOS \(info.osVersion) (\(info.buildVersion))")
                ipswPath = try await RestoreImages.download(info.url) { f, got, total in
                    progressBar(f, "download \(formatBytes(UInt64(got)))/\(formatBytes(UInt64(max(total, 0))))")
                }
                FileHandle.standardError.write(Data("\n".utf8))
            } else {
                ipswPath = URL(fileURLWithPath: (source as NSString).expandingTildeInPath)
            }
            let image = try await RestoreImages.load(ipswPath)
            // Locked and hidden from `list` until installed; an interrupted install (Ctrl-C) leaves
            // a marked bundle that Vitrine.app moves to the Trash at its next launch.
            let bundle = try await MacInstaller().createAndInstall(options: opts, restoreImage: image, ipsw: ipswPath) { phase in
                if case .installing(let f) = phase { progressBar(f, "install") }
            }
            print("\ninstalled macOS into \(bundle.name). Start it with: vitrinectl run \(bundle.name) --gui")
        }

    case "create-linux" where args.options["distro"] != nil:
        let id = args.options["distro"]!
        guard let distro = CloudImageInstaller.all.first(where: { $0.id == id }) else {
            die("unknown distro \(id); available: \(CloudImageInstaller.all.map(\.id).joined(separator: ", "))")
        }
        guard let user = args.options["user"], let pw = args.password() else { die("--distro needs --user and --password (or --password-stdin)") }
        var o = CloudImageInstaller.Options(name: args.arg(0, "name"), fullName: args.options["full-name"] ?? user,
                                            username: user, password: pw)
        o.distro = distro
        if let v = args.options["cpus"] { o.cpuCount = need(Int(v), "bad --cpus") }
        if let v = args.options["memory"] { o.memoryMiB = parseMiB(v) }
        if let v = args.options["disk"] { o.diskBytes = need(UInt64(sizeString: v), "bad --disk") }
        if args.options["desktop"] == "no" { o.desktop = false }
        let options = o
        runAsync {
            let b = try await CloudImageInstaller.create(options) { phase in
                switch phase {
                case .downloading(let f): progressBar(f, "download")
                case .extracting: FileHandle.standardError.write(Data("\nextracting disk image…\n".utf8))
                case .configuring: FileHandle.standardError.write(Data("building cloud-init seed…\n".utf8))
                }
            }
            let next = options.desktop ? "First boot installs the desktop (several minutes). Start: vitrinectl run \(b.name) --gui" : "Start: vitrinectl run \(b.name)"
            print("created \(b.url.path)\n\(next)")
        }

    case "create-linux":
        var o = LinuxCreator.Options(name: args.arg(0, "name"))
        if let v = args.options["cpus"] { o.cpuCount = need(Int(v), "bad --cpus") }
        if let v = args.options["memory"] { o.memoryMiB = parseMiB(v) }
        if let v = args.options["disk"] { o.diskBytes = need(UInt64(sizeString: v), "bad --disk") }
        func path(_ s: String) -> URL { URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL }
        if let iso = args.options["iso"] { o.installISO = path(iso) }
        if let k = args.options["kernel"] {
            o.kernel = (path(k), args.options["initrd"].map(path), args.options["cmdline"] ?? "console=hvc0")
        }
        o.rosetta = args.flags.contains("rosetta")
        if args.options["backend"] == "qemu" || args.options["arch"] == "x86_64" {
            o.backend = .qemu
            o.architecture = args.options["arch"] == "x86_64" ? .x86_64 : .aarch64
        }
        if o.installISO == nil && o.kernel == nil { die("create-linux needs --iso or --kernel") }
        let b = try LinuxCreator.create(o)
        print("created \(b.url.path)\nStart it with: vitrinectl run \(b.name) --gui   (or --console for a headless serial console)")

    case "create-oldmac":
        try args.requireKnown(options: ["iso", "system", "memory", "disk"], flags: [])
        guard let iso = args.options["iso"] else { die("create-oldmac needs --iso PATH, the image of your Mac OS disc") }
        guard let system = args.options["system"].flatMap({ VMConfig.OldMacSystem(rawValue: $0.lowercased()) }) else {
            die("create-oldmac needs --system os9 (Mac OS 9) or --system osx (Mac OS X 10.4 or 10.5)")
        }
        var o = OldMacCreator.Options(name: args.arg(0, "name"), system: system,
                                      disc: URL(fileURLWithPath: (iso as NSString).expandingTildeInPath).standardizedFileURL)
        if let v = args.options["memory"] { o.memoryMiB = parseMiB(v) }
        if let v = args.options["disk"] { o.diskBytes = need(UInt64(sizeString: v), "bad --disk") }
        let b = try OldMacCreator.create(o)
        print("created \(b.url.path)\nStart it with: vitrinectl run \(b.name) --gui   (it starts from the disc until something is installed)")

    case "disc":
        try args.requireKnown(options: ["insert"], flags: ["eject"])
        let b = try VMLibrary.find(args.arg(0, "name"))
        guard (args.options["insert"] != nil) != args.flags.contains("eject") else { die("usage: vitrinectl disc <name> --insert PATH | --eject") }
        print(try changeDisc(of: b, to: args.options["insert"].map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL
        }))

    case "create-windows":
        guard let iso = args.options["iso"] else { die("create-windows needs --iso PATH (\(WindowsCreator.downloadPageArm))") }
        var o = WindowsCreator.Options(name: args.arg(0, "name"),
                                       installISO: URL(fileURLWithPath: (iso as NSString).expandingTildeInPath))
        if args.options["arch"] == "x86_64" || args.options["arch"] == "x64" { o.architecture = .x86_64 }
        if let v = args.options["cpus"] { o.cpuCount = need(Int(v), "bad --cpus") }
        if let v = args.options["memory"] { o.memoryMiB = parseMiB(v) }
        if let v = args.options["disk"] { o.diskBytes = need(UInt64(sizeString: v), "bad --disk") }
        // Setup's language; default: the ISO's own (sources/lang.ini).
        if let v = args.options["locale"] { o.locale = v }
        if let user = args.options["user"] {
            guard let pw = args.password() else { die("--user needs --password or --password-stdin") }
            o.account = (args.options["full-name"] ?? user, user, pw)
        }
        o.agentExecutable = AgentInstaller.windowsAgentExecutable(arch: o.architecture)
        let options = o
        runAsync {
            let opts = try await WindowsCreator.prepare(options: options) { phase in
                switch phase {
                case .fetchingVirtioWin: FileHandle.standardError.write(Data("fetching virtio-win drivers…\n".utf8))
                case .virtioWin(let f): progressBar(f, "virtio-win")
                case .fetchingOpenSSH: FileHandle.standardError.write(Data("\nfetching OpenSSH…\n".utf8))
                case .openSSH(let f): progressBar(f, "OpenSSH")
                case .openSSHUnavailable(let why):
                    FileHandle.standardError.write(Data("\nOpenSSH download failed (\(why)); Setup will use Windows Update\n".utf8))
                case .languageUndetected(let why):
                    FileHandle.standardError.write(Data("installer language unknown (\(why)); answering en-US: pass --locale if Setup stops at its language page\n".utf8))
                }
            }
            if opts.account != nil { FileHandle.standardError.write(Data("\n".utf8)) }
            let b = try WindowsCreator.create(opts)
            print("created \(b.url.path) (\(opts.architecture == .aarch64 ? "Arm64, HVF" : "x64, emulated"))")
            print(opts.account != nil ? "Unattended setup: Windows installs and signs in by itself. Start it in Vitrine.app."
                                      : "Start it in Vitrine.app (the installer needs a display).")
        }

    case "console":
        let b = try VMLibrary.find(args.arg(0, "name"))
        if args.options["send"] == nil && args.options["expect"] == nil {
            try SerialConsole.attach(b)
        }
        let timeout = args.options["timeout"].flatMap(Double.init) ?? 10
        exit(try SerialConsole.exchange(b, send: args.options["send"], expect: args.options["expect"], timeout: timeout))

    case "keys":
        let b = try VMLibrary.find(args.arg(0, "name"))
        if let text = args.options["text"] {
            let raw = args.options["via"] ?? "auto"
            guard let method = VMAutomation.TypingMethod(rawValue: raw) else { die("--via is auto, keyboard or agent") }
            let typed = text.replacingOccurrences(of: "\\n", with: "\n")
            let used = try VMAutomation.type(b, typed, method: method)
            print("typed \(typed.count) character(s) into \(b.name) \(used)")
        } else if let name = args.options["combo"] {
            try VMAutomation.keys(b, [try KeyNames.chord(named: name)])
            print("sent 1 key chord to \(b.name)")
        } else {
            die("keys needs --text \"…\" or --combo NAME")
        }

    case "click":
        let b = try VMLibrary.find(args.arg(0, "name"))
        guard let x = Int(args.arg(1, "x")), let y = Int(args.arg(2, "y")) else { die("usage: vitrinectl click <name> X Y") }
        let button = args.options["button"] ?? "left"
        try VMAutomation.pointer(b, x: x, y: y, button: button == "none" ? nil : button,
                                 clicks: args.options["clicks"].flatMap(Int.init) ?? 1)
        print(button == "none" ? "moved to (\(x), \(y))" : "clicked \(button) at (\(x), \(y))")

    case "screenshot":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let out = URL(fileURLWithPath: (args.arg(1, "out.png") as NSString).expandingTildeInPath).standardizedFileURL
        let size = try VMAutomation.screenshot(b, to: out)
        print("\(out.path) (\(size.width)×\(size.height))")

    case "read-screen":
        let b = try VMLibrary.find(args.arg(0, "name"))
        if let query = args.options["find"], query.allSatisfy(\.isWhitespace) { die("--find is empty") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-read-\(UUID().uuidString).png")
        let lines = try {
            defer { try? FileManager.default.removeItem(at: file) }
            _ = try VMAutomation.screenshot(b, to: file)
            return try ScreenText.read(file).lines
        }()
        let places = args.options["find"].map { ScreenText.find($0, in: lines) } ?? ScreenText.places(lines)
        guard !places.isEmpty else { die(args.options["find"] == nil ? "no text on the screen" : "not found on the screen") }
        print(ScreenText.format(places))

    case "stop", "suspend":
        let b = try VMLibrary.find(args.arg(0, "name"))
        print(try stopVM(b, suspend: command == "suspend", force: args.flags.contains("force")))

    case "display":
        // QEMU guests with a resizable display (virtio-gpu + driver): `vitrinectl display win 2560x1440`.
        // VNC VMs are resized over a second VNC connection; 3D (SPICE) VMs by their owner, which
        // needs spice-vdagent in the guest (see QEMUMachine.setDisplaySize).
        let b = try VMLibrary.find(args.arg(0, "name"))
        let wh = args.arg(1, "WIDTHxHEIGHT").split(separator: "x").compactMap { Int($0) }
        guard wh.count == 2 else { die("usage: vitrinectl display <name> 2560x1440") }
        runAsync {
            let (w, h) = try await QEMUMachine.setDisplaySize(bundle: b, width: wh[0], height: wh[1])
            print("\(b.name) display is now \(w)x\(h)")
        }

    case "discard-state":
        // Drops a suspended VM's saved memory so the next start boots from disk.
        let b = try VMLibrary.find(args.arg(0, "name"))
        let finished: Bool = try b.withExclusiveLock {
            // With the state gone, a config that can't be updated only keeps Basic display on.
            do { return try b.discardSavedStateFinishingWindows3DDriverRemoval() } catch {
                if b.hasSavedState { throw error }
                FileHandle.standardError.write(Data("warning: couldn't update the config: \(error.localizedDescription)\n".utf8))
                return false
            }
        }
        print("discarded the saved state of \(b.name)")
        if finished { print("the 3D driver was removed; Basic display is off from the next start") }

    case "push":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let local = URL(fileURLWithPath: (args.arg(1, "local-path") as NSString).expandingTildeInPath).standardizedFileURL
        let remote = args.arg(2, "guest-path")
        guard FileManager.default.fileExists(atPath: local.path) else { die("\(local.path) not found") }
        if try AgentRoute.applies(to: b) {
            let note = try AgentRoute.push(local, to: remote, in: b)
            print("copied \(local.lastPathComponent) to \(b.name):\(remote)\(note)")
            break
        }
        runAsync { try await AgentInstaller.push(in: b, local: local, remote: remote); print("copied \(local.lastPathComponent) to \(b.name):\(remote)") }

    case "pull":
        let b = try VMLibrary.find(args.arg(0, "name"))
        let remote = args.arg(1, "guest-path")
        let local = URL(fileURLWithPath: (args.arg(2, "local-path") as NSString).expandingTildeInPath).standardizedFileURL
        if try AgentRoute.applies(to: b) {
            let note = try AgentRoute.pull(remote, to: local, in: b)
            print("copied \(b.name):\(remote) to \(local.path)\(note)")
            break
        }
        runAsync { try await AgentInstaller.pull(in: b, remote: remote, local: local); print("copied \(b.name):\(remote) to \(local.path)") }

    case "exec":
        let request = try ExecRequest(argv.dropFirst(2))
        let b = try VMLibrary.find(request.vm)
        if try AgentRoute.applies(to: b) { exit(try AgentRoute.exec(request.command, in: b)) }
        runAsync { print(try await AgentInstaller.run(in: b, command: request.command), terminator: "") }

    case "job":
        let (vm, call) = try Jobs.parse(argv.dropFirst(2))
        let b = try VMLibrary.find(vm)
        var answer = try call.action == .read ? Jobs.read(call, in: b) : Jobs.ask(call, in: b)
        switch call.action {
        case .write: break
        case .start: print(call.id ?? "")
        case .list: print(Jobs.formatList(answer.jobs))
        case .stop: print(answer.jobs.first.map { Jobs.state($0) } ?? "stopped")
        case .read:
            // The output alone on stdout; what it is on stderr.
            // A terminal's would change this one, and ask it questions.
            let raw = answer.jobs.first?.terminal != true || isatty(STDOUT_FILENO) == 0
            if !raw {
                let (text, left) = TerminalText.plain(answer.output)
                answer.output = text + "\n"
                answer.nextOffset = max(answer.offset, answer.nextOffset - Int64(left))
            }
            print(answer.output, terminator: "")
            fflush(stdout)
            let state = answer.jobs.first.map { Jobs.state($0) } ?? ""
            FileHandle.standardError.write(Data("[\(state); \(Jobs.position(answer))]\n".utf8))
        }

    case "terminal":
        let (vm, open) = try TerminalSession.parse(argv.dropFirst(2))
        try TerminalSession.run(open, in: try VMLibrary.find(vm))

    case "agent":
        let sub = args.arg(0, "install")
        let b = try VMLibrary.find(args.arg(1, "name"))
        switch sub {
        case "install": runAsync { print(try await AgentInstaller.install(into: b), terminator: "") }
        case "finalize": runAsync { try await AgentInstaller.finalizeSetup(in: b); print("setup marked complete") }
        case "camera":
            runAsync { print("virtual camera ready: \(try await AgentInstaller.installCameraSupport(in: b))") }
        case "bluetooth":
            runAsync { print("Bluetooth bridge ready: \(try await AgentInstaller.installBluetoothSupport(in: b))") }
        case "permissions":
            let r = try VMControl.send(.init(op: .requestPermissions), to: b, timeout: 10)
            guard r.ok else { die(r.error ?? "failed") }
            print(r.error ?? "asked in \(b.name): allow Vitrine Agent there (the Screen Recording and Accessibility prompts first, then Full Disk Access in System Settings; run this again for each); the agent then restarts by itself to use them")
        case "probe":
            let png = args.positional.count > 2 ? URL(fileURLWithPath: (args.positional[2] as NSString).expandingTildeInPath) : nil
            runAsync { try await AgentProbe.run(bundle: b, framePNG: png, editorTitle: args.options["editor"]) }
        default: die("unknown agent subcommand \(sub)")
        }

    case "run":
        let b = try VMLibrary.find(args.arg(0, "name"))
        VMRunner.run(bundle: b, gui: args.flags.contains("gui"), recovery: args.flags.contains("recovery"),
                     console: args.flags.contains("console"), fromDisc: args.flags.contains("from-disc"))

    default:
        die("unknown command \(command)\n\n\(usage)")
    }
} catch {
    die(error.localizedDescription)
}
