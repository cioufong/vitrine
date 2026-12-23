import Foundation
import VitrineCore

/// The desktop a Linux VM installs on its first boot, minutes after its agent is in.
public struct GuestDesktop: Equatable, Sendable {
    public enum State: String, Sendable { case installing, done, stopped }

    private let install: Install
    private enum Install { case cloudInit, script }

    /// nil for a VM without one, or whose cloud-init disc is gone. The disc tells, not the
    /// configuration, so VMs made by an older Vitrine are covered too.
    public init?(of bundle: VMBundle, _ config: VMConfig) {
        guard config.guestOS == .linux, config.disks.contains(where: { $0.path == "seed.iso" }),
              let seed = try? Data(contentsOf: bundle.resolve("seed.iso"), options: .mappedIfSafe) else { return nil }
        self.init(seed: seed)
    }

    init?(seed: Data) {
        // Both as cloud-init's file has them, where a quote in the user's full name has a backslash.
        if seed.range(of: Data("- path: \(CloudImageInstaller.desktopInstaller)\n".utf8)) != nil {
            install = .script
        } else if seed.range(of: Data(#", "task-xfce-desktop""#.utf8)) != nil {
            install = .cloudInit
        } else {
            return nil
        }
    }

    /// What can be done about a stopped install. Nothing that tells an agent to delete a VM: the user may have
    /// removed the desktop.
    public var remedy: String {
        switch install {
        case .script:
            return "To repair it, check the guest's network and run `sudo vitrine-install-desktop` in it. The log is \(CloudImageInstaller.desktopLog)"
        case .cloudInit:
            // cloud-init runs only once, and Debian has no script of ours.
            return "Debian doesn't try again by itself; a new VM would. Ask the user what to do and keep this VM until then. The guest's log is /var/log/cloud-init-output.log"
        }
    }

    // MARK: Asking the guest

    /// Prints the state behind `answer`; for the account, without root.
    var command: String {
        let say = "say() { echo \"\(Self.answer)$1\"; exit 0; }"
        let busy = "{ \(CloudImageInstaller.cloudInitIsBusy); }"
        switch install {
        case .script:
            let marker = CloudImageInstaller.desktopMarker, lock = CloudImageInstaller.desktopLock
            let lines: [String] = [
                say,
                "[ -e \(marker) ] || say done",
                "\(busy) && say installing",
                "[ -e \(lock) ] && ! flock -n \(lock) true && say installing",
                "[ -e \(marker) ] || say done", // it may have ended since the first look
                "say stopped",
            ]
            return lines.joined(separator: "\n")
        case .cloudInit:
            let lines: [String] = [
                say,
                "state() { dpkg-query -W -f '${db:Status-Status}' $1 2>/dev/null; }",
                "complete() {",
                "case \"$(state task-xfce-desktop)\" in",
                "installed) true ;;",
                // Never installed, or removed by the user, who still has the rest then, the share too.
                "''|not-installed|config-files) [ \"$(state lightdm)\" = installed ] && grep -q virtiofs /etc/fstab ;;",
                "*) false ;;",
                "esac",
                "}",
                // The share is the last thing cloud-init sets up. On later boots it is busy for some seconds too.
                "complete && grep -q virtiofs /etc/fstab && say done",
                "\(busy) && say installing",
                "complete && say done",
                "say stopped",
            ]
            return lines.joined(separator: "\n")
        }
    }

    private static let answer = "vitrine-desktop: "

    static func state(in output: String) -> State? {
        for line in output.components(separatedBy: .newlines) where line.hasPrefix(answer) {
            return State(rawValue: String(line.dropFirst(answer.count)))
        }
        return nil
    }

    /// nil when the guest doesn't answer, for whatever reason.
    public func state(in bundle: VMBundle) async -> State? {
        await state(agent: { try VMControl.send($0, to: bundle, timeout: $1) },
                    ssh: { try await AgentInstaller.run(in: bundle, command: $0, timeout: $1) })
    }

    func state(agent: (VMControl.Request, TimeInterval) throws -> VMControl.Response,
               ssh: (String, TimeInterval) async throws -> String) async -> State? {
        let request = VMControl.Request(op: .exec, command: command, timeout: 5)
        guard let outcome = try? RemoteRouting.ask(request, timeout: 10, send: agent) else { return nil }
        switch outcome {
        case .agent(let response): return Self.state(in: response.stdout ?? "")
        case .ssh: return (try? await ssh(command, 8)).flatMap(Self.state(in:))
        }
    }

    // MARK: Following it in the window

    /// Whether the guest has a script of ours that finishes a stopped install.
    public var canBeRepaired: Bool { install == .script }

    /// Asks until the desktop is done, or the guest hasn't answered for minutes. `report` gets every change of what
    /// the user should see: installing, stopped, or nil for nothing.
    @MainActor
    public func watch(ask: () async -> State?,
                      pause: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                      report: (State?) -> Void) async {
        var shown: State?
        var installing = 0, unanswered = 0
        func show(_ state: State?) {
            if state != shown { report(state) }
            shown = state
        }
        while !Task.isCancelled {
            let state = await ask()
            if Task.isCancelled { return }
            unanswered = state == nil ? unanswered + 1 : 0
            switch state {
            case .done:
                return show(nil)
            case .installing:
                installing += 1
                show(.installing)
                await pause(5)
            case .stopped:
                // Debian without a desktop: stopped, or removed by the user, when cloud-init is busy only for a moment.
                show(canBeRepaired || installing > 5 ? .stopped : nil)
                await pause(15)
            case nil:
                if unanswered == 30 { return show(nil) }
                await pause(10)
            }
        }
    }
}
