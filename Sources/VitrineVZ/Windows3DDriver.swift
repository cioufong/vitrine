import Foundation
import VitrineCore
import VitrineQEMU
import VitrineAgentHost

/// The viogpu3d display driver (utmapp/viogpu-wddm, Microsoft-signed) that lets a Windows 11 Arm
/// guest's Direct3D 11 run on the Mac's GPU once 3D acceleration is on. Vitrine downloads a pinned
/// release, copies it into the guest and installs it with pnputil, through the guest agent or SSH.
/// When neither reaches the guest, the driver goes on the driver disc for `install.cmd` instead.
public enum Windows3DDriver {
    public static let version = "0.6"
    /// arm64x only: 3D acceleration is for aarch64 guests.
    public static let url = URL(string: "https://github.com/utmapp/viogpu-wddm/releases/download/v\(version)/viogpu3d-arm64x-signed.zip")!
    /// The GitHub asset digest of the zip; bump with `version`.
    public static let sha256 = "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f"

    /// Where the driver folder is copied in the guest.
    public static let guestFolder = #"C:\Windows\Temp\vitrine-viogpu3d"#
    public static let installCommand = #"pnputil /add-driver \#(guestFolder)\viogpu3d.inf /install"#
    /// Removes viogpu3d (as verified on a guest: pnputil wants the published oemN.inf name, so it is
    /// looked up) and fails unless it is gone. Any error stops it (exit 1): a non-terminating one
    /// would otherwise let it end in exit 0 with the driver still installed.
    public static let uninstallScript = #"""
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        Get-WindowsDriver -Online | ? OriginalFileName -like '*\viogpu3d.inf' | % { pnputil /delete-driver $_.Driver /uninstall /force }
        if (Get-WindowsDriver -Online | ? OriginalFileName -like '*\viogpu3d.inf') { exit 1 }
        """#
    /// `uninstallScript` for cmd.exe, encoded so its quoting and `%` can't touch the script.
    public static let uninstallCommand = "powershell -NoProfile -NonInteractive -EncodedCommand "
        + Data(uninstallScript.utf16.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] }).base64EncodedString()
    /// Clears an earlier copy: a folder copied onto an existing one would land inside it.
    static let clearCommand = #"if exist "\#(guestFolder)" rmdir /s /q "\#(guestFolder)""#
    static let completeMarker = ".complete"

    public enum InstallOutcome: Equatable, Sendable {
        /// pnputil installed it; `needsRestart` when it said so (exit code 3010).
        case installed(needsRestart: Bool)
        /// pnputil updated no device (exit code 259): the guest already has this driver.
        case alreadyInstalled
        /// Nothing reached the guest: the driver is on the driver disc for the next start.
        case addedToDriverDisc
    }

    /// The cached, extracted release: `drivers/viogpu3d/` inside it.
    public static func cacheDirectory(base: URL = VMLibrary.cacheDirectory) -> URL {
        base.appendingPathComponent("windows/viogpu3d-\(version)", isDirectory: true)
    }

    // MARK: Install

    /// Installs viogpu3d in a running Windows VM that has 3D acceleration on, from the app that runs it.
    @MainActor
    public static func install(on controller: VirtualMachineController,
                               progress: @escaping @Sendable (Double) -> Void) async throws -> InstallOutcome {
        try checkCanInstall(controller.config, running: controller.state == .running)
        let bundle = controller.bundle
        let driver = try await ensureDownloaded(progress: progress)
        let guest = GuestAccess.routed(bundle: bundle) { [weak controller] request, _ in
            guard let controller else { throw VMControl.OwnerUnreachable(message: "\(bundle.name) is no longer open") }
            return await controller.handleRemote(request)
        }
        return try await install(driver: driver, guest: guest) { driver in
            let disc = try await makeDriverDisc(driver, for: bundle)
            _ = try await MainActor.run { [weak controller] in
                guard let controller else { throw VitrineError.backend("\(bundle.name) is no longer open") }
                return try controller.updateConfig { $0.driverMedia = disc }
            }
        }
    }

    /// Installs viogpu3d in a Windows VM that has 3D acceleration on, from another process
    /// (vitrinectl): through the owner's control socket, else SSH, else the driver disc.
    public static func install(in bundle: VMBundle, progress: @escaping @Sendable (Double) -> Void) async throws -> InstallOutcome {
        try checkCanInstall(try bundle.loadConfig(), running: bundle.runningPID() != nil)
        let driver = try await ensureDownloaded(progress: progress)
        let guest = GuestAccess.routed(bundle: bundle) { request, timeout in
            try await Task.detached { try VMControl.send(request, to: bundle, timeout: timeout) }.value
        }
        return try await install(driver: driver, guest: guest) { driver in
            let disc = try await makeDriverDisc(driver, for: bundle)
            try bundle.updateConfig { c in
                c.driverMedia = disc
                try c.validate(bundle: bundle)
            }
        }
    }

    static func checkCanInstall(_ config: VMConfig, running: Bool) throws {
        guard config.guestOS == .windows, config.effectiveBackend == .qemu else {
            throw VitrineError.invalidConfig("the 3D driver is for Windows guests on QEMU")
        }
        guard config.display.acceleration3D else {
            throw VitrineError.invalidConfig("turn 3D acceleration on first")
        }
        // The driver disc is only for a guest that runs but can't be reached.
        guard running else {
            throw VitrineError.invalidConfig("start \(config.name) first: the 3D driver is installed in the running guest")
        }
    }

    /// Copies `driver` (the local viogpu3d folder) into the guest and runs pnputil; when nothing
    /// reaches the guest, hands the folder to `addToDriverDisc` instead.
    static func install(driver: URL, guest: GuestAccess,
                        addToDriverDisc: (URL) async throws -> Void) async throws -> InstallOutcome {
        let result: CommandResult
        do {
            let cleared = try await guest.exec(clearCommand, 60)
            guard cleared.exitCode == 0 else {
                throw VitrineError.backend("couldn't clear \(guestFolder) in the guest (exit code \(describe(cleared.exitCode)))")
            }
            try await guest.push(driver, guestFolder)
            result = try await guest.exec(installCommand, 600)
        } catch RemoteOpsError.unavailable {
            try await addToDriverDisc(driver)
            return .addedToDriverDisc
        }
        switch result.exitCode {
        case 0: return .installed(needsRestart: false)
        case 3010: return .installed(needsRestart: true) // ERROR_SUCCESS_REBOOT_REQUIRED
        case 259: return .alreadyInstalled // ERROR_NO_MORE_ITEMS: no device needed updating
        default:
            // Not pnputil's output: it is in the guest's console code page (CP950 on zh-TW
            // Windows), which doesn't survive being read as UTF-8.
            throw VitrineError.backend("pnputil couldn't install the 3D driver (exit code \(describe(result.exitCode)))")
        }
    }

    private static func describe(_ code: Int?) -> String { code.map(String.init) ?? "unknown" }

    /// Builds the driver disc with viogpu3d in `bundle` (the VM may be running: the disc is used
    /// from its next start) and returns its name for `driverMedia`.
    static func makeDriverDisc(_ driver: URL, for bundle: VMBundle) async throws -> String {
        if bundle.hasSavedState {
            throw VitrineError.invalidConfig("shut \(bundle.name) down (not suspend) before changing its discs")
        }
        let iso = try await WindowsCreator.fetchVirtioWin { _ in }
        let arch = try bundle.loadConfig().architecture ?? .aarch64
        try await Task.detached {
            try WindowsDriverDisc.make(at: bundle.resolve(VMConfig.driverDiscFileName), virtioWinISO: iso, arch: arch, viogpu3d: driver)
        }.value
        return VMConfig.driverDiscFileName
    }

    // MARK: Removal after turning 3D off

    /// When `config` asks for the driver to be removed (3D was turned off), runs `uninstallCommand`
    /// through `exec` and, once it succeeded, saves through `updateConfig` that it was removed:
    /// Basic display goes off at the next stop that leaves no saved state
    /// (`VMConfig.finishWindows3DDriverRemovalAtStop`). Returns false when nothing was asked;
    /// throws when the guest couldn't be reached or the removal failed, saving only the reason
    /// (`windows3DDriverRemovalFailure`); the next agent connection tries again, as does the
    /// attempt `removalWithoutAgentDelay` after the next start (over SSH when the agent can't take it).
    public static func removeIfPending(_ config: VMConfig,
                                       exec: (String, TimeInterval) async throws -> CommandResult,
                                       updateConfig: ((inout VMConfig) throws -> Void) throws -> Void) async throws -> Bool {
        guard config.windows3DDriverRemovalPending == true, config.guestOS == .windows else { return false }
        do {
            let r = try await exec(uninstallCommand, 300)
            guard r.exitCode == 0 else {
                throw VitrineError.backend("couldn't remove the 3D driver (exit code \(describe(r.exitCode)))")
            }
        } catch {
            let reason = String(error.localizedDescription.prefix(400))
            try? updateConfig { c in
                guard c.windows3DDriverRemovalPending == true else { return }
                c.windows3DDriverRemovalFailure = reason
            }
            throw error
        }
        try updateConfig { c in
            // Turned back on meanwhile: the driver is wanted again, and Basic display is the user's.
            guard c.windows3DDriverRemovalPending == true else { return }
            c.windows3DDriverRemovalPending = nil
            c.windows3DDriverRemovalFailure = nil
            c.windows3DDriverRemoved = true
        }
        return true
    }

    /// How long after a start the owner waits for the guest agent before trying the removal
    /// anyway, for a guest reachable only by SSH (`triesRemovalWithoutAgent`).
    public static let removalWithoutAgentDelay: TimeInterval = 120

    /// `removalWithoutAgentDelay` after a start: whether to try the removal without waiting for
    /// the agent any longer (routed agent → SSH). Not once a later run started, the VM stopped, or
    /// an agent reached `.ready` in this run (its connection tried already).
    static func triesRemovalWithoutAgent(_ config: VMConfig, sameRun: Bool, running: Bool, agentReadyThisRun: Bool) -> Bool {
        sameRun && running && !agentReadyThisRun
            && config.guestOS == .windows && config.windows3DDriverRemovalPending == true
    }

    // MARK: Guest access

    public struct CommandResult: Sendable, Equatable {
        public var exitCode: Int?
        public var output: String
        public init(exitCode: Int?, output: String) { self.exitCode = exitCode; self.output = output }
    }

    /// How the install reaches the guest. Both throw `RemoteOpsError.unavailable` when nothing
    /// reached it, which sends the driver to the driver disc instead.
    public struct GuestAccess: Sendable {
        public var exec: @Sendable (_ command: String, _ timeout: TimeInterval) async throws -> CommandResult
        public var push: @Sendable (_ local: URL, _ guestPath: String) async throws -> Void
        public init(exec: @escaping @Sendable (String, TimeInterval) async throws -> CommandResult,
                    push: @escaping @Sendable (URL, String) async throws -> Void) {
            self.exec = exec; self.push = push
        }

        public typealias Send = @Sendable (VMControl.Request, TimeInterval) async throws -> VMControl.Response

        /// The SSH side of `routed` (replaced in tests).
        struct SSH: Sendable {
            /// Runs a command and returns ssh's status and output, without reading 255 as anything.
            var run: @Sendable (_ command: String, _ timeout: TimeInterval) async throws -> (status: Int32, output: String)
            var push: @Sendable (_ local: URL, _ guestPath: String) async throws -> Void

            static func live(_ bundle: VMBundle) -> SSH {
                SSH(run: { command, timeout in
                    try await AgentInstaller.runReturningRawStatus(in: bundle, command: command, timeout: timeout)
                }, push: { local, guestPath in
                    try await AgentInstaller.push(in: bundle, local: local, remote: guestPath)
                })
            }
        }

        /// `RemoteRouting`: the owner's agent through `send`, SSH when nothing reached the guest that way.
        static func routed(bundle: VMBundle, send: @escaping Send, ssh: SSH? = nil) -> GuestAccess {
            let ssh = ssh ?? .live(bundle)
            return GuestAccess(exec: { command, timeout in
                let seconds = Int(timeout.rounded(.up))
                switch try await RemoteRouting.ask(VMControl.Request(op: .exec, command: command, timeout: seconds),
                                                   timeout: VMControl.remoteTimeout(forExec: seconds), through: send) {
                case .agent(let r):
                    if r.timedOut == true { throw VitrineError.backend("`\(command)` didn't finish in time in the guest") }
                    return CommandResult(exitCode: r.exitCode, output: [r.stdout, r.stderr].compactMap { $0 }.joined())
                case .ssh(let why):
                    do {
                        let (status, output) = try await ssh.run(sshCommand(command), timeout)
                        return try sshResult(status: status, output: output)
                    } catch {
                        throw unavailableOrFailure(agent: why, ssh: error)
                    }
                }
            }, push: { local, guestPath in
                switch try await RemoteRouting.ask(VMControl.Request(op: .pushFile, localPath: local.path, guestPath: guestPath),
                                                   timeout: 3600 + 60, through: send) {
                case .agent: return
                case .ssh(let why):
                    do { try await ssh.push(local, guestPath) } catch {
                        throw unavailableOrFailure(agent: why, ssh: error)
                    }
                }
            })
        }

        static let exitMarker = "VITRINE_EXIT="

        /// `command` for the guest's cmd.exe over SSH, printing its exit code on a last line: ssh's
        /// own status keeps only the low 8 bits (pnputil's 3010 would read 194, 259 would read 3).
        /// Delayed expansion (`/v:on`, `!errorlevel!`) reads the code after the command has run; it
        /// is kept in a variable while `echo.` starts a new line, since output that ends without
        /// one (powershell's progress records on stderr, merged by ssh) would run into the marker.
        /// So this only suits a command without `!` or `^` (delayed expansion eats them), with
        /// balanced parentheses and an even number of `"`: otherwise the marker is missed or
        /// garbled and the result reads as a failure.
        static func sshCommand(_ command: String) -> String {
            #"cmd /v:on /c "(\#(command)) & set "VITRINE_RC=!errorlevel!" & echo.& echo \#(exitMarker)!VITRINE_RC!""#
        }

        /// The result of an `sshCommand`: the printed exit code, whatever ssh's status says. The
        /// last marker counts wherever it starts, as long as only whitespace follows its number.
        /// Without it, 255 is ssh's own failure (nothing reached the guest) and anything else a
        /// failure with no code, never a success.
        static func sshResult(status: Int32, output: String) throws -> CommandResult {
            if let marker = output.range(of: exitMarker, options: .backwards),
               let code = Int(output[marker.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) {
                return CommandResult(exitCode: code, output: String(output[..<marker.lowerBound]))
            }
            if status == 255 { throw AgentInstaller.SSHError.unreachable("ssh failed (255): \(output.suffix(400))") }
            return CommandResult(exitCode: status == 0 ? nil : Int(status), output: output)
        }

        /// SSH that never connected (no account or password, no address, refused) means nothing
        /// reached the guest either way; a command or copy that failed over SSH is SSH's answer.
        static func unavailableOrFailure(agent: String, ssh: Error) -> Error {
            switch ssh {
            case AgentInstaller.SSHError.unreachable, is VitrineError:
                return RemoteOpsError.unavailable("the guest agent couldn't be used (\(agent)), nor SSH (\(ssh.localizedDescription))")
            default:
                return RemoteRouting.bothFailed(agent: agent, ssh: ssh)
            }
        }
    }

    // MARK: Download

    /// Downloads, verifies (SHA-256) and extracts the pinned release into `dir` unless already
    /// there, and returns its `drivers/viogpu3d` folder. The verified zip is extracted next to
    /// `dir` and gets `.complete` before one rename puts it in place, so `dir` is never seen half
    /// written; a damaged download is never kept.
    public static func ensureDownloaded(from url: URL = url, sha256: String = sha256,
                                        into dir: URL = cacheDirectory(),
                                        progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let fm = FileManager.default
        let driver = dir.appendingPathComponent("drivers/viogpu3d", isDirectory: true)
        func isComplete() -> Bool {
            fm.fileExists(atPath: dir.appendingPathComponent(completeMarker).path)
                && fm.fileExists(atPath: driver.appendingPathComponent("viogpu3d.inf").path)
        }
        if isComplete() { progress(1); return driver }

        let base = dir.deletingLastPathComponent()
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        // Private names: the app and vitrinectl may download at the same time.
        let unique = UUID().uuidString
        let part = base.appendingPathComponent(".\(dir.lastPathComponent)-\(unique).zip.part")
        let tmp = base.appendingPathComponent(".\(dir.lastPathComponent)-\(unique).tmp", isDirectory: true)
        defer {
            try? fm.removeItem(at: part)
            try? fm.removeItem(at: tmp)
        }
        do {
            if url.isFileURL {
                try fm.copyItem(at: url, to: part)
                progress(1)
            } else {
                _ = try await QEMUDownload.download(url, to: part, progress: progress)
            }
        } catch let e as CancellationError {
            throw e
        } catch let e as URLError where e.code == .cancelled {
            throw e
        } catch {
            throw VitrineError.io("couldn't download the 3D driver: \(error.localizedDescription); try again")
        }
        guard try Runtime3DInstaller.sha256Hex(of: part) == sha256.lowercased() else {
            throw VitrineError.io("the 3D driver download is damaged (checksum mismatch); try again")
        }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        try unzip(part, into: tmp)
        guard fm.fileExists(atPath: tmp.appendingPathComponent("drivers/viogpu3d/viogpu3d.inf").path) else {
            throw VitrineError.io("the 3D driver download has no drivers/viogpu3d/viogpu3d.inf")
        }
        guard fm.createFile(atPath: tmp.appendingPathComponent(completeMarker).path, contents: Data()) else {
            throw VitrineError.io("cannot finish saving the 3D driver")
        }
        // Another download may have finished meanwhile; an incomplete leftover is replaced.
        if isComplete() { return driver }
        if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
        try fm.moveItem(at: tmp, to: dir)
        return driver
    }

    private static func unzip(_ zip: URL, into dir: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", zip.path, dir.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw VitrineError.io("the 3D driver download could not be extracted; try again") }
    }
}
