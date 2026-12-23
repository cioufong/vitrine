import Foundation
import VitrineCore
import VitrineVZ
import os

// `vitrinectl export` and `import` of backups (`VMBackup`). AI agents get neither: a backup holds passwords.

/// `vitrinectl export <name> <file>`.
func exportBackup(_ args: Args) throws {
    if let refusal = backupOptionRefusal(args, import: false) { die(refusal) }
    guard args.positional.count <= 2 else { die("usage: vitrinectl export <name> <file.\(VMBackup.pathExtension)> [--password-stdin]") }
    let b = try VMLibrary.find(args.arg(0, "name"))
    let (url, addedExtension) = try backupDestination(args.arg(1, "file.\(VMBackup.pathExtension)"))
    if addedExtension { note("saving it as \(url.lastPathComponent)", to: .standardError) }
    // Before anybody types a password twice; the export checks both again.
    if isThere(url) { throw BackupError.exists(url.path) }
    try b.withExclusiveLock { try VMBackup.checkCanExport(b) }

    let password = try args.password() ?? newPassword()
    if password == nil {
        let warning = unprotectedWarning(try b.loadConfig(), of: b)
        FileHandle.standardError.write(Data("warning: \(warning)\n".utf8))
    }
    stoppable(leaves: "no backup was saved") { cancellation in
        let progress = BackupProgress(writing: "writing")
        defer { progress.finish() }
        try VMBackup.export(b, to: url, password: password, vitrineVersion: MCPServer.version, cancellation: cancellation, progress: progress.show)
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64
    print("exported \(b.name) → \(url.path) (\(formatBytes(size ?? 0))\(password == nil ? "" : ", protected with a password"))")
}

/// `vitrinectl import <file>` when `isBackup(file)`.
func importBackup(_ url: URL, _ args: Args) throws {
    if let refusal = backupOptionRefusal(args, import: true) { die(refusal) }
    args.requireValues()
    guard args.positional.count == 1 else { die("usage: vitrinectl import <file.\(VMBackup.pathExtension)> [--name N] [--password-stdin]") }
    let explicit = try args.options["name"].map { try VMImportName.resolve(explicit: $0, derived: "") }
    if let explicit, isThere(VMLibrary.bundleURL(named: explicit)) { throw VitrineError.invalidConfig("a VM named \(explicit) already exists") }

    var password = args.password()
    if password == nil, try BackupArchive.isEncrypted(url) {
        guard isatty(STDIN_FILENO) != 0 else { die("\(explained(BackupError.needsPassword, for: url).localizedDescription) Give the password with --password-stdin.") }
        password = askPassword("Password of the backup: ")
    }
    let restored = stoppable(leaves: "no VM was created") { cancellation in
        let original: String
        do { original = try BackupArchive.readManifest(url, password: password).name } catch { throw explained(error, for: url) }
        let name = explicit ?? freeVMName(like: original)
        let progress = BackupProgress(writing: "unpacking")
        defer { progress.finish() }
        return try VMBackup.restore(url, name: name, password: password, cancellation: cancellation, progress: progress.show)
    }
    let b = restored.bundle, c = try b.loadConfig()
    print("imported \(url.lastPathComponent) as \(b.name) (\(c.guestOS.rawValue), \(c.effectiveArchitecture.rawValue), \(c.effectiveBackend.rawValue)) → \(b.url.path)")
    for n in restored.notes { note(text(of: n, vm: b.name)) }
    if c.features.clipboard {
        note("clipboard sharing is on: while the VM's window is in front, its guest can read what you copy on this Mac. If the backup comes from someone else, you can turn it off in Vitrine, in the VM's configuration under Sharing")
    }
}

/// Whether `import` has to restore `url`: by its extension, or by its contents for a file that no other importer
/// knows by its extension. No disk image starts as an Apple Archive does.
func isBackup(_ url: URL) -> Bool {
    let ext = url.pathExtension.lowercased()
    if ext == VMBackup.pathExtension { return true }
    if ImportSource.allExtensions.contains(ext) { return false }
    do { _ = try BackupArchive.readManifest(url, password: nil) } catch BackupError.needsPassword, BackupError.newerVersion { return true } catch { return false }
    return true
}

/// Says so when it was only the format of a file with another extension that made it a backup (`isBackup`).
func explained(_ error: Error, for url: URL) -> Error {
    guard url.pathExtension.lowercased() != VMBackup.pathExtension else { return error }
    switch error as? BackupError {
    case .wrongPasswordOrDamaged, .notABackup, .damaged, .needsPassword:
        return TakenForBackup(message: "\(error.localizedDescription) Vitrine took \(url.lastPathComponent) for a backup because it is an Apple Archive, as backups are.")
    default: return error
    }
}

private struct TakenForBackup: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: Arguments

/// Why the options can't be used, or nil. Never shows a value: it may be a password.
func backupOptionRefusal(_ args: Args, import isImport: Bool) -> String? {
    let given = (Array(args.options.keys) + args.flags + [args.withoutValue].compactMap { $0 }).sorted()
    // `--password=secret` is an option of that whole name.
    func name(_ option: String) -> String { String(option.prefix { $0 != "=" }) }
    if given.contains(where: { name($0) == "password" }) {
        return "--password can't be used for a backup: other programs can see it while the command runs, and the shell keeps it in its history. "
            + "Use --password-stdin, or leave it out to be asked in a terminal"
    }
    if let option = given.first(where: { $0.contains("=") }) { return "write --\(name(option)) without \"=\"" }
    guard let other = given.first(where: { $0 != "password-stdin" && !(isImport && $0 == "name") }) else { return nil }
    guard isImport else { return "export has no option --\(other)" }
    switch other {
    case "dry-run": return "--dry-run can't be used for a backup: there is no plan to show, because the VM isn't converted"
    // For the other formats.
    case "os", "arch", "cpus", "memory", "user": return "--\(other) can't be used for a backup: the VM keeps the settings it had (change them afterwards)"
    default: return "import has no option --\(other)"
    }
}

/// For an `import` without a file: the refusal when an option took the backup for its value, as in
/// `import --password=secret file.vitrinebackup`.
func refusalOfTakenBackup(_ args: Args) -> String? {
    guard args.options.values.contains(where: { isBackup(URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }) else { return nil }
    return backupOptionRefusal(args, import: true)
}

/// The file to write; the extension is added when it is missing.
func backupDestination(_ path: String) throws -> (url: URL, addedExtension: Bool) {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    if url.pathExtension.lowercased() == VMBackup.pathExtension { return (url, false) }
    var isFolder: ObjCBool = false
    if path.hasSuffix("/") || FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue {
        throw VitrineError.invalidConfig("\(url.path) is a folder; give the name of the new file too")
    }
    return (url.appendingPathExtension(VMBackup.pathExtension), true)
}

/// Also for a link to nothing.
private func isThere(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
}

/// A valid name like that of the exported VM, with a number when the library has that one.
func freeVMName(like original: String) -> String {
    let base = VMImportName.sanitize(original)
    var name = base, n = 1
    while isThere(VMLibrary.bundleURL(named: name)) {
        n += 1
        name = base.prefix(64 - "-\(n)".count) + "-\(n)"
    }
    return name
}

// MARK: Passwords

/// Asks twice for the password of a new backup; nil without a terminal, or when it is left empty both times.
private func newPassword() throws -> String? {
    guard isatty(STDIN_FILENO) != 0 else { return nil }
    let password = askPassword("Password for the backup, at least \(BackupArchive.minimumPasswordLength) characters (empty for none; a forgotten one can't be recovered): ")
    if !password.isEmpty { try BackupArchive.checkPassword(password) }
    guard askPassword("The same again: ") == password else { die("the passwords differ; no backup was saved") }
    return password.isEmpty ? nil : password
}

/// Reads a line from the terminal without showing it. Ctrl-C ends the process, with the terminal as it was.
private func askPassword(_ prompt: String) -> String {
    var buffer = [CChar](repeating: 0, count: 1024)
    defer { _ = memset_s(&buffer, buffer.count, 0, buffer.count) }
    guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
        die("can't ask for the password: \(String(cString: strerror(errno)))")
    }
    // A longer line would be cut without a word.
    guard strlen(buffer) < buffer.count - 1, let password = String(validatingCString: buffer) else { die("the password is too long or isn't text") }
    return password
}

// MARK: Running

/// Runs `body` so that Ctrl-C and SIGTERM cancel it. Then this waits until it has cleaned up and exits as
/// a process ended by that signal does. More signals change nothing. Any other error ends the process too.
/// After it, the signals end the process again.
func stoppable<T>(leaves nothing: String, _ body: (BackupCancellation) throws -> T) -> T {
    let cancellation = BackupCancellation()
    let received = OSAllocatedUnfairLock<Int32?>(initialState: nil)
    let sources = [SIGINT, SIGTERM].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler {
            received.withLock { $0 = $0 ?? number }
            cancellation.cancel()
        }
        source.resume()
        return source
    }
    defer {
        for source in sources { source.cancel() }
        for number in [SIGINT, SIGTERM] { signal(number, SIG_DFL) }
    }
    do { return try body(cancellation) } catch {
        if error as? VitrineError == .cancelled, let number = received.withLock({ $0 }) { die("cancelled; \(nothing)", code: 128 + number) }
        // It may quote a backup made by someone else.
        die(withoutControls(error.localizedDescription))
    }
}

/// Without characters that a terminal takes for commands, or that turn the direction of text around.
func withoutControls(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.properties.generalCategory != .control && !$0.properties.isBidiControl }))
}

/// On stderr: one line that is updated on a terminal, otherwise a line per stage.
private final class BackupProgress {
    private let isTerminal = isatty(STDERR_FILENO) != 0
    private let writing: String
    private var last: (stage: VMBackup.Progress.Stage, percent: Int)?

    init(writing: String) { self.writing = writing }

    func show(_ progress: VMBackup.Progress) {
        let percent = Int(progress.fraction * 100)
        if let last, last.stage == progress.stage, last.percent == percent || !isTerminal { return }
        last = (progress.stage, percent)
        let label = switch progress.stage {
        case .preparing: "preparing"
        case .writing: writing
        case .checking: "checking"
        }
        if isTerminal {
            progressBar(progress.fraction, label.padding(toLength: 9, withPad: " ", startingAt: 0))
        } else {
            FileHandle.standardError.write(Data("\(label)…\n".utf8))
        }
    }

    func finish() {
        if isTerminal, last != nil { FileHandle.standardError.write(Data("\n".utf8)) }
    }
}

// MARK: Texts

private func note(_ text: String, to file: FileHandle = .standardOutput) { file.write(Data("note: \(text)\n".utf8)) }

/// What anyone can read in a backup without a password.
func unprotectedWarning(_ config: VMConfig, of bundle: VMBundle) -> String {
    var contents = ["everything on the VM's disks"]
    if GuestCredentialStore.password(in: bundle) != nil { contents.append("the password of the guest's account") }
    if !config.shares.isEmpty { contents.append("the names and locations of its shared folders") }
    var paths = config.disks.map(\.path) + (config.extraMedia ?? []) + [config.installMedia, config.driverMedia].compactMap { $0 }
    let package = MCPPathPolicy.resolve(bundle.url.path)
    paths.removeAll { MCPPathPolicy.isInside(MCPPathPolicy.resolve(bundle.resolve($0).path), package) }
    if !paths.isEmpty { contents.append("the names and locations of the files it uses outside its package") }
    return "the backup has no password. Anyone who gets the file can read " + contents.joined(separator: ", ")
}

/// No `default` in here: a new note must not go unmentioned.
func text(of note: VMBackup.Note, vm: String) -> String {
    func list(_ forwards: [VMConfig.PortForward]) -> String {
        forwards.map { "\($0.proto.rawValue) \($0.hostAddress):\($0.hostPort) → guest \($0.guestPort)" }.joined(separator: ", ")
    }
    switch note {
    case .newIdentity:
        return "gave the VM a new identity (id, MAC address, machine identifier): the library still has the original, or a VM whose settings can't be read and which may be the original. The guest may take this for a different computer"
    case .sharesLeftOut(let names):
        return "left out the shared folders: \(names.joined(separator: ", ")). Add those you want with `vitrinectl share add \(vm) <folder>`"
    case .externalFilesLeftOut(let paths):
        return "left out disks and discs that aren't in the backup because they were outside the VM's package: \(paths.joined(separator: ", ")). "
            + "If you have them, add a copy of a disk with `vitrinectl disk add \(vm) <image> [--ro]`, and plug a disc into the running VM with `vitrinectl usb attach \(vm) <image> --ro`"
    case .networkReplaced(let old, let name, let new):
        let was = switch old {
        case .network: "was on the network \"\(name)\""
        case .bridged: "was bridged to \(name)"
        case .nat, .hostOnly, .none: "had another network"
        }
        let now = switch new {
        case .none: "has no network now, because the old one had no internet or that isn't known"
        case .nat: "uses the shared network (NAT) now"
        case .hostOnly: "uses the host-only network now"
        case .network, .bridged: "uses another network now"
        }
        return "the VM \(was) and \(now). Change it with `vitrinectl set \(vm) --network nat|host-only|none|network:<NAME>|bridged:<INTERFACE>`"
    case .portForwardsKept(let forwards):
        return "programs on this Mac reach the guest through port forwards: \(list(forwards)). Remove one with `vitrinectl port remove \(vm) <HOSTPORT>`"
    case .portForwardsLeftOut(let forwards):
        return "left out port forwards that were open to more than this Mac, or that need a network the VM no longer has: \(list(forwards)). Add those you want with `vitrinectl port add \(vm) [udp:][ADDR:]HOSTPORT:GUESTPORT`"
    case .turnedOff(let features):
        // The app's names of the settings; only the GDB port has a command.
        let settings = features.map { feature in
            switch feature {
            case .microphone: (name: "the microphone", setting: "\"Microphone\" under Hardware")
            case .startWithVitrine: (name: "starting with Vitrine", setting: "\"Start when Vitrine opens\" under Options")
            case .connectNewUSBDevices: (name: "connecting new USB devices without asking", setting: "\"When a USB device is connected\" under Hardware")
            case .gdbPort: (name: "the GDB port", setting: nil as String?)
            }
        }
        var ways: [String] = []
        let inApp = settings.compactMap(\.setting)
        if !inApp.isEmpty { ways.append("in Vitrine, in the VM's configuration: \(inApp.joined(separator: ", "))") }
        if features.contains(.gdbPort) { ways.append("with `vitrinectl set \(vm) --gdb <PORT>`") }
        return "turned off \(settings.map(\.name).joined(separator: ", ")). Turn on again what you want \(ways.joined(separator: "; the GDB port "))"
    case .cpusReduced(let from, let to):
        return "reduced CPUs from \(from) to \(to), the number this Mac has"
    case .memoryReduced(let from, let to):
        return "reduced memory from \(from) MiB to \(to) MiB, the amount this Mac has"
    case .notProtected:
        return "a password was given, but the backup isn't protected with one: anyone could have read or changed it"
    }
}
