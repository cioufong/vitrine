import Foundation
import VitrineCore
import CryptoKit

/// One-click Linux desktops from official cloud images + cloud-init:
/// downloads the image, grows the disk, and builds a NoCloud seed ISO that creates the user, enables
/// SSH and installs a desktop with clipboard support. No installer UI to click through.
public enum CloudImageInstaller {
    /// What a publisher's checksum list holds.
    public enum Checksum: String, Sendable, Hashable {
        case sha256 = "SHA-256", sha512 = "SHA-512"
        /// Its name in lists of the form "SHA256 (file) = digest".
        var tag: String { self == .sha256 ? "SHA256" : "SHA512" }
        var hexLength: Int { self == .sha256 ? 64 : 128 }
    }

    public struct Distro: Sendable, Identifiable, Hashable {
        public var id: String
        public var name: String
        public var url: URL
        /// File inside the archive that holds the raw disk (nil when `url` is already raw).
        public var rawMember: String?
        /// The publisher's list of `checksum` digests for `url` (same directory, over HTTPS). Checked
        /// on every use, cached copy included: a "latest" image changes under the same URL.
        public var checksums: URL
        public var checksum: Checksum
        /// Groups of the account, among them the administrators'.
        public var groups = ["sudo", "adm", "audio", "video", "input"]
        public var desktopPackages: [String]
        public var desktopInstall = DesktopInstall.cloudInit
        public var displayManagerSetup: [String]
        /// The X11 session to log in to, as in /usr/share/xsessions.
        public var session = "xfce"
        /// The names an account can have.
        public var accountNames: LinuxAccountNames
    }

    /// Who installs `desktopPackages`.
    public enum DesktopInstall: Sendable, Hashable {
        /// cloud-init, once.
        case cloudInit
        /// A script in the guest with these commands, which install `$packages`. The user can run it again
        /// when the first boot had no network or was cut short.
        case script([String])
    }

    public static let debian13 = Distro(
        id: "debian-13", name: LinuxAccountNames.debian13.system,
        url: URL(string: "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.tar.xz")!,
        rawMember: "disk.raw",
        checksums: URL(string: "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS")!,
        checksum: .sha512,
        desktopPackages: ["task-xfce-desktop", "lightdm", "spice-vdagent", "xserver-xorg-video-fbdev", "fonts-noto-cjk"],
        displayManagerSetup: ["systemctl set-default graphical.target", "systemctl enable lightdm"],
        accountNames: .debian13)

    public static let ubuntu2604 = Distro(
        id: "ubuntu-26.04", name: LinuxAccountNames.ubuntu2604.system,
        url: URL(string: "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img")!,
        checksums: URL(string: "https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS")!,
        checksum: .sha256,
        desktopPackages: ["xubuntu-desktop-minimal", "lightdm", "xorg", "spice-vdagent", "fonts-noto-cjk"],
        desktopInstall: .script([
            "export DEBIAN_FRONTEND=noninteractive",
            "apt() { apt-get -o DPkg::Lock::Timeout=600 -y \"$@\"; }",
            // After an install that was cut short: a package that was just being unpacked can't be
            // configured, only installed again, and apt does that only when told which.
            "dpkg --configure -a || true",
            // apt doesn't wait for the lock of the package lists, which the daily update may hold. That may
            // take minutes; anything else gets three tries, for a lost connection. Every error counts: by itself
            // apt takes a mirror it can't reach for a warning, and the install would fail later for lack of
            // lists. What apt said last is logged once.
            "{ set +x; } 2>/dev/null",
            "updated=no waiting=no failures=0",
            "for try in {1..60}; do",
            "if said=$(apt update --error-on=any 2>&1); then updated=yes; break; fi",
            "case $said in",
            "*/var/lib/apt/lists/lock*)",
            "[ $waiting = yes ] || echo 'Waiting for another program to finish with the package lists'",
            "waiting=yes ;;",
            "*)",
            "failures=$((failures + 1))",
            "[ $failures -lt 3 ] || break ;;",
            "esac",
            "sleep 5",
            "done",
            "printf '%s\\n' \"$said\"",
            "[ $updated = yes ]",
            "set -x",
            "broken=$(dpkg-query -W -f '${db:Status-Eflag} ${Package}\\n' | sed -n 's/^reinstreq //p')",
            "[ -z \"$broken\" ] || apt --fix-broken --reinstall install $broken",
            "apt --fix-broken install $packages",
            // The server image's network belongs to systemd-networkd, so the desktop would show none.
            "printf 'network:\\n  version: 2\\n  renderer: NetworkManager\\n' > /etc/netplan/90-vitrine.yaml",
            "chmod 600 /etc/netplan/90-vitrine.yaml",
            "netplan apply || true",
        ]),
        displayManagerSetup: ["systemctl set-default graphical.target", "systemctl enable lightdm"],
        accountNames: .ubuntu2604)

    public static let fedora45 = Distro(
        id: "fedora-45", name: LinuxAccountNames.fedora45.system,
        url: URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2")!,
        checksums: URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-45-1.4-aarch64-CHECKSUM")!,
        checksum: .sha256,
        groups: ["wheel", "adm", "audio", "video", "input"],
        desktopPackages: ["@xfce-desktop", "@base-x", "lightdm", "spice-vdagent", "google-noto-sans-cjk-vf-fonts"],
        desktopInstall: .script([
            // After an install that was cut short: rpm counts packages as installed whose files never got to
            // the disk. So what came after this script did is installed again (on the first run, nothing).
            "since=$(stat -c %Y \(desktopInstaller))",
            "recent=$(rpm -qa --qf '%{INSTALLTIME} %{NAME}.%{ARCH}\\n' | awk -v since=$since '$1 >= since && !/ gpg-pubkey/ {print $2}')",
            // An older version may have left the mirror since then.
            "[ -z \"$recent\" ] || dnf -y upgrade $recent",
            "[ -z \"$recent\" ] || dnf -y reinstall --skip-unavailable $recent",
            // Without the first-run wizard, crash reports and reminders to update, which the group brings along.
            "dnf -y --exclude=initial-setup-gui,abrt-desktop,dnfdragora-updater install $packages",
        ] + wallpaperAsJPEG),
        displayManagerSetup: ["systemctl set-default graphical.target", "systemctl enable --force lightdm"],
        accountNames: .fedora45)

    /// Fedora's wallpaper is a JPEG XL image. When Xfce starts, xfdesktop often stops reading its wallpaper to
    /// begin again, and hands what it has read so far to the decoder; the one for JPEG XL (glycin 2.2.6) never
    /// returns from an incomplete file. The wallpaper then stays black, and the desktop's icons and menu don't react. So Xfce gets the same
    /// picture as a JPEG, unless that can't be made.
    static let wallpaperAsJPEG: [String] = {
        let folder = "/usr/local/share/backgrounds"
        let settings = "/etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml"
        let convert: [String] = [
            "import gi",
            "gi.require_version(\"GdkPixbuf\", \"2.0\")",
            "from gi.repository import GdkPixbuf",
            "picture = GdkPixbuf.Pixbuf.new_from_file(\"/usr/share/backgrounds/default.jxl\")",
            "picture.savev(\"\(folder)/fedora.jpg.new\", \"jpeg\", [\"quality\"], [\"95\"])",
        ]
        let xml: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<channel name="xfce4-desktop" version="1.0">"#,
            #"  <property name="backdrop" type="empty"><property name="screen0" type="empty">"#,
            #"    <property name="monitorVirtual-1" type="empty"><property name="workspace0" type="empty">"#,
            "      <property name=\"last-image\" type=\"string\" value=\"\(folder)/fedora.jpg\"/>",
            "    </property></property>",
            "  </property></property>",
            "</channel>",
        ]
        let quoted = xml.map { "'\($0)'" }.joined(separator: " ")
        return [
            "install -d -m 755 \(folder) \((settings as NSString).deletingLastPathComponent)",
            // Made anew in a repair, as a power cut can leave empty files; settings somebody else made stay.
            "if { [ ! -s \(settings) ] || grep -q \(folder)/fedora.jpg \(settings); } && timeout 60 python3 -c '\(convert.joined(separator: "; "))'; then",
            "mv -f \(folder)/fedora.jpg.new \(folder)/fedora.jpg",
            "printf '%s\\n' \(quoted) > \(settings)",
            "chmod 644 \(folder)/fedora.jpg \(settings)",
            "fi",
        ]
    }()

    public static let all = [debian13, ubuntu2604, fedora45]

    public struct Options {
        public var name: String
        public var distro: Distro = debian13
        public var cpuCount = max(2, ProcessInfo.processInfo.processorCount / 2)
        public var memoryMiB: UInt64 = 4096
        public var diskBytes: UInt64 = 32 << 30
        public var fullName: String
        public var username: String
        public var password: String
        public var desktop = true
        public var display = VMConfig.DisplayConfig(widthPixels: 1920, heightPixels: 1200, pixelsPerInch: 110)
        public init(name: String, fullName: String, username: String, password: String) {
            self.name = name; self.fullName = fullName; self.username = username; self.password = password
        }
    }

    public enum Phase: Equatable { case downloading(Double), extracting, configuring }

    @discardableResult
    public static func create(_ o: Options, progress: @escaping @Sendable (Phase) -> Void = { _ in }) async throws -> VMBundle {
        try validateAccount(o)
        let archive = try await verifiedDownload(o.distro) { progress(.downloading($0)) }
        var config = VMConfig(name: o.name, guestOS: .linux, cpuCount: o.cpuCount, memoryMiB: o.memoryMiB)
        config.boot = .efi
        config.display = o.display
        config.installedOS = o.distro.name
        config.disks = [.init(path: "disk.img"), .init(path: "seed.iso", readOnly: true)]
        config.account = .init(fullName: o.fullName, username: o.username)
        config.account?.setupFinalized = true // cloud-init handles setup; nothing like macOS Setup Assistant

        return try await VMBundle.create(at: VMLibrary.bundleURL(named: o.name), config: config) { bundle, config in
            progress(.extracting)
            try await extractDisk(archive: archive, member: o.distro.rawMember, to: bundle.resolve("disk.img"))
            try DiskImage.resize(at: bundle.resolve("disk.img"), to: max(o.diskBytes, 8 << 30))
            progress(.configuring)
            let hostname = GuestNetwork.hostname(forVMName: o.name)
            try makeSeedISO(at: bundle.resolve("seed.iso"), options: o, hostname: hostname, mac: config.network.macAddress)
            config.guestHostname = hostname
            try GuestCredentialStore.setPassword(o.password, in: bundle)
            try config.validate(bundle: bundle)
        }
    }

    /// Linux can't have these accounts: useradd would refuse them on the first boot, where nobody sees it,
    /// and leave a VM without any account.
    static func validateAccount(_ o: Options) throws {
        try o.distro.accountNames.check(o.username)
        guard !o.fullName.unicodeScalars.contains(where: isRefusedInFullName) else {
            throw VitrineError.invalidConfig("the full name can't contain ':', line breaks or other control characters in Linux")
        }
    }

    /// ':' separates the fields of /etc/passwd; the rest are line breaks and what YAML can't hold. Format
    /// characters (joiners, direction marks) are part of names in some scripts and stay.
    private static func isRefusedInFullName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case ":", "\u{2028}", "\u{2029}", "\u{FFFE}", "\u{FFFF}": return true
        default: return scalar.properties.generalCategory == .control
        }
    }

    static func extractDisk(archive: URL, member: String?, to dest: URL,
                            freeSpace: (URL) -> UInt64? = DiskImage.freeSpace) async throws {
        guard let member else {
            if Qcow2Image.isQcow2(archive) {
                try await convert(archive, to: dest, freeSpace: freeSpace)
            } else {
                try DiskImage.clone(archive, to: dest)
            }
            return
        }
        let dir = dest.deletingLastPathComponent().appendingPathComponent(".extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-xSf", archive.path, "-C", dir.path, member] // -S keeps the raw image sparse
            try p.run(); p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw VitrineError.io("could not extract \(member) from \(archive.lastPathComponent)") }
        }.value
        try FileManager.default.moveItem(at: dir.appendingPathComponent(member), to: dest)
    }

    private static func convert(_ image: URL, to dest: URL, freeSpace: (URL) -> UInt64?) async throws {
        // The disk is sparse and takes less, but how much less shows only while it is written.
        let needed = try Qcow2Image.virtualSize(of: image)
        if let free = freeSpace(dest.deletingLastPathComponent()), free < needed {
            throw VitrineError.io("not enough space for the VM's disk: \(formatBytes(needed)) must be free, \(formatBytes(free)) are. The desktop needs some more later")
        }
        let work = Task.detached { try Qcow2Image.convert(image, toRaw: dest) }
        do {
            // A detached task doesn't hear of this one's cancellation by itself.
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch {
            // Cancelled is cancelled, also when the half-written disk couldn't be removed: the bundle goes next.
            try Task.checkCancellation()
            throw error
        }
    }

    /// cloud-init user-data (YAML) for an account that passed `validateAccount`. Values are JSON-encoded, which is valid YAML, to avoid quoting bugs.
    static func userData(_ o: Options, hostname: String) -> String {
        func q(_ s: String) -> String {
            String(data: try! JSONEncoder().encode(s), encoding: .utf8)!
        }
        var packages = ["openssh-server", "curl", "ca-certificates"]
        var runcmd: [String] = []
        var files = ""
        if o.desktop {
            switch o.distro.desktopInstall {
            case .cloudInit:
                packages += o.distro.desktopPackages
                runcmd = o.distro.displayManagerSetup
                runcmd += desktopSettings(o).map { $0.joined(separator: " && ") }
                runcmd += [restartUserCommand(o), "systemctl restart lightdm || true", mountShares]
            case .script:
                files = desktopInstallFiles(o, quote: q)
                runcmd = [desktopInstallCommand]
            }
        } else {
            runcmd = [mountShares]
        }
        return """
        #cloud-config
        hostname: \(q(hostname))
        users:
          - name: \(q(o.username))
            gecos: \(q(o.fullName))
            groups: [\(o.distro.groups.joined(separator: ", "))]
            shell: /bin/bash
            sudo: "ALL=(ALL) NOPASSWD:ALL"
            lock_passwd: false
            passwd: \(q(PasswordHash.sha512Crypt(o.password)))
        ssh_pwauth: true
        package_update: true
        packages: [\(packages.map(q).joined(separator: ", "))]
        growpart: {mode: auto, devices: ["/"]}
        \(files)runcmd:
        \(runcmd.map { "  - \(q($0))" }.joined(separator: "\n"))
        final_message: "vitrine: cloud-init finished"

        """
    }

    /// Shared folders: mount the "vitrine" virtiofs tag at boot (nofail so a VM without shares still boots).
    private static let mountShares = "mkdir -p /mnt/vitrine && grep -q virtiofs /etc/fstab || echo 'vitrine /mnt/vitrine virtiofs rw,nofail 0 0' >> /etc/fstab && mount -a || true"
    /// The same for a script that stops at the first failure.
    private static let mountSharesSteps = [
        "mkdir -p /mnt/vitrine",
        "grep -q virtiofs /etc/fstab || echo 'vitrine /mnt/vitrine virtiofs rw,nofail 0 0' >> /etc/fstab",
        "mount -a || true",
    ]

    /// The user's systemd instance started (first SSH login) before apt installed
    /// dbus-user-session, so it has no session bus; Xfce would come up without one.
    private static func restartUserCommand(_ o: Options) -> String {
        "systemctl try-restart user@$(id -u \(o.username)).service || true"
    }

    /// Automatic login, the size of everything on a Retina display, and the power button: for each the
    /// commands, every one of which needs those before it.
    private static func desktopSettings(_ o: Options) -> [[String]] {
        // Autologin into an X11 session (the Linux agent needs X11).
        var settings: [[String]] = [
            ["mkdir -p /etc/lightdm/lightdm.conf.d",
             "printf '[Seat:*]\\nautologin-user=\(o.username)\\nautologin-session=\(o.distro.session)\\n' > /etc/lightdm/lightdm.conf.d/50-vitrine.conf"],
            ["groupadd -f autologin", "usermod -aG autologin \(o.username)"],
        ]
        if o.display.pixelsPerInch >= 200 {
            // Retina host: run Xfce at 2× so text is crisp (the Vitrine agent reports scale 2). 96 dpi is the
            // normal size of text; the 2× applies to it too.
            settings.append(["mkdir -p /home/\(o.username)/.config/xfce4/xfconf/xfce-perchannel-xml",
                             "printf '%s\\n' '<?xml version=\"1.0\" encoding=\"UTF-8\"?>' '<channel name=\"xsettings\" version=\"1.0\">' '  <property name=\"Gdk\" type=\"empty\"><property name=\"WindowScalingFactor\" type=\"int\" value=\"2\"/></property>' '  <property name=\"Xft\" type=\"empty\"><property name=\"DPI\" type=\"int\" value=\"96\"/></property>' '</channel>' > /home/\(o.username)/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml",
                             ownXfceSettings(o, "xsettings.xml")])
        }
        settings.append(shutDownOnPowerButton(o))
        return settings
    }

    /// Gives the account a settings file and the folders made for it.
    private static func ownXfceSettings(_ o: Options, _ file: String) -> String {
        var path = "/home/\(o.username)/.config"
        // cloud-init does this before anybody can have files there; the script may run again later.
        guard case .script = o.distro.desktopInstall else { return "chown -R \(o.username): \(path)" }
        var paths: [String] = [path]
        for part in ["xfce4", "xfconf", "xfce-perchannel-xml", file] {
            path += "/" + part
            paths.append(path)
        }
        // Ubuntu's chown leaves the group alone when only "name:" is given.
        return "chown \(o.username):$(id -g \(o.username)) " + paths.joined(separator: " ")
    }

    /// Stopping a VM presses its power button. Xfce would ask what to do, where nobody may see it, and
    /// Vitrine would cut the power after half a minute. logind may act on the button too, which Xfce prevents
    /// by default: it does so in any state of the desktop, also while that is still starting.
    private static func shutDownOnPowerButton(_ o: Options) -> [String] {
        let folder = "/home/\(o.username)/.config/xfce4/xfconf/xfce-perchannel-xml"
        let lines: [String] = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<channel name="xfce4-power-manager" version="1.0">"#,
            #"  <property name="xfce4-power-manager" type="empty">"#,
            #"    <property name="power-button-action" type="uint" value="4"/>"#,
            #"    <property name="logind-handle-power-key" type="bool" value="true"/>"#,
            "  </property>",
            "</channel>",
        ]
        let quoted = lines.map { "'\($0)'" }.joined(separator: " ")
        return [
            "mkdir -p \(folder)",
            "printf '%s\\n' \(quoted) > \(folder)/xfce4-power-manager.xml",
            ownXfceSettings(o, "xfce4-power-manager.xml"),
        ]
    }

    static let desktopInstaller = "/usr/local/sbin/vitrine-install-desktop"
    static let desktopLog = "/var/log/vitrine-install-desktop.log"
    /// Held while the script runs.
    static let desktopLock = "/run/vitrine-install-desktop.lock"
    /// The note on the text console. As long as it is there the desktop isn't complete.
    static let desktopMarker = "/etc/issue.d/50-vitrine.issue"
    private static let desktopLoginNote = "/etc/profile.d/vitrine-install-desktop.sh"

    /// cloud-init's messages push the login prompt off the screen. After a failure it is shown again, with
    /// the note above it, unless somebody has started to log in. It is no failure when the user was
    /// quicker and the script runs already.
    private static let desktopInstallCommand: String = {
        let showPrompt = "sleep 10; pgrep -t tty1 agetty && systemctl restart getty@tty1; true"
        return "\(desktopInstaller) first-boot || [ $? = \(desktopInstallRuns) ] || { systemd-run --no-block sh -c '\(showPrompt)'; exit 1; }"
    }()
    /// The script's exit status when it is running already, or cloud-init is about to run it.
    private static let desktopInstallRuns = 75
    /// Whether the last part of cloud-init, which runs the script on the first boot, is waiting for its turn or
    /// at work. On later boots that is a matter of seconds, and nothing is left when it failed.
    static let cloudInitIsBusy = "systemctl show -P Job cloud-final | grep -q '[1-9]'"

    /// Installs the desktop in the guest. Does nothing when that is done or going on: it would end the
    /// session, reinstall packages and restart the network of a VM in use. During the first boot only
    /// cloud-init runs it. The settings are in it, because cloud-init never repeats its own commands after a
    /// first boot that was cut short, and before the packages, so they are there without a mirror too.
    static func desktopInstallScript(_ o: Options) -> String {
        guard case .script(let commands) = o.distro.desktopInstall else { return "" }
        let distro: Distro = o.distro
        let restartUser: String = restartUserCommand(o)
        let packages: String = distro.desktopPackages.joined(separator: " ")
        var script: [String] = [
            "#!/bin/bash",
            "# Installs the desktop. Vitrine runs this on the first boot; run it again if that was cut short.",
            "[ $(id -u) = 0 ] || exec sudo \(desktopInstaller)",
            "[ \"$1\" = first-boot ] || ! \(cloudInitIsBusy) || { echo 'The VM is still starting and may install the desktop by itself. Try again when it is done; see \(desktopLog)' >&2; exit \(desktopInstallRuns); }",
            "exec 9> \(desktopLock)",
            // A second to spare: the note at login looks at the lock too.
            "flock -w 1 9 || { echo 'The desktop is being installed already; see \(desktopLog)' >&2; exit \(desktopInstallRuns); }",
            "[ -e \(desktopMarker) ] || { echo 'The desktop is installed already.'; exit 0; }",
            "install_desktop() {",
            "exec > >(tee -a \(desktopLog)) 2>&1",
            "set -exo pipefail",
            // Then this may be running in a window of the desktop.
            "in_use=$(systemctl is-active lightdm || true)",
            "packages='\(packages)'",
        ]
        // One command a line: bash's -e overlooks one that fails in front of an &&.
        for setting in desktopSettings(o) { script += setting }
        script += [
            // In a running desktop xfconfd would write the settings it holds over the new ones. Killed, it writes
            // nothing, and it starts again when somebody asks for a setting.
            "[ \"$in_use\" != active ] || pkill -KILL -u \(o.username) -x xfconfd || true",
        ]
        script += mountSharesSteps
        script += commands
        script += distro.displayManagerSetup
        script += [
            "if [ \"$in_use\" != active ]; then",
            restartUser,
            "systemctl reset-failed lightdm || true",
            "systemctl restart lightdm || true",
            "sleep 5", // it may give up only after some tries
            "fi",
            "systemctl is-active --quiet lightdm || { echo 'LightDM does not run; see: journalctl -u lightdm'; exit 1; }",
            "sync", // the packages before the note that says they are missing
            "rm -f \(desktopLoginNote) \(desktopMarker)",
            "[ \"$in_use\" != active ] || echo 'The desktop is complete now. Restart the VM to get all of it.'",
            "}",
            // Without the lock: a program the packages start would hold it for good.
            "install_desktop 9>&-",
        ]
        return script.joined(separator: "\n") + "\n"
    }

    /// cloud-init's `write_files` for a desktop the guest installs itself: the script, and a note on the
    /// text console and at login that stays until the desktop runs.
    private static func desktopInstallFiles(_ o: Options, quote: (String) -> String) -> String {
        let script: String = desktopInstallScript(o)
        let missing = "The desktop is not installed yet."
        let help = "If it does not appear, check the network and run: sudo vitrine-install-desktop"
        let log = "What went wrong is in \(desktopLog)"
        let console: [String] = [
            missing + " The first start does that and takes some minutes; it may still be going on.",
            help, log, "", "",
        ]
        let login: [String] = [
            "if \(cloudInitIsBusy) || { [ -e \(desktopLock) ] && ! flock -n \(desktopLock) true; }; then",
            "echo 'The desktop is being installed; it takes some minutes. Progress is in \(desktopLog)'",
            "else",
            "echo '\(missing) Check the network and run: sudo vitrine-install-desktop'",
            "echo '\(log)'",
            "fi",
            "",
        ]
        var yaml = "write_files:\n"
        func add(_ path: String, _ mode: String, _ content: String) {
            yaml += "  - path: \(path)\n"
            yaml += "    permissions: \"\(mode)\"\n"
            yaml += "    content: \(quote(content))\n"
        }
        add(desktopInstaller, "0755", script)
        add(desktopMarker, "0644", console.joined(separator: "\n"))
        add(desktopLoginNote, "0644", login.joined(separator: "\n"))
        return yaml
    }

    // MARK: Image integrity

    /// Downloads (or reuses) the distro's image and checks it against the publisher's checksum list.
    /// A cached copy that no longer matches (a newer "latest", or a damaged file) is downloaded again
    /// once; a fresh download that does not match is deleted and the install fails.
    static func verifiedDownload(
        _ distro: Distro,
        list: @Sendable (Distro) async throws -> String = { try await expectedDigest(for: $0) },
        download: @Sendable (Distro, @escaping @Sendable (Double) -> Void) async throws -> URL = { try await cachedImage(of: $0, progress: $1) },
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        for attempt in 0..<2 {
            // Fetched per attempt: "latest" may have moved on while the first copy was checked.
            let expected = try await list(distro)
            let file = try await download(distro, progress)
            // Another process may find the same outdated image and delete it before this one has read it.
            let found = try unlessGone { try digest(of: file, distro.checksum) }
            if found == expected { return file }
            try deleteImage(file)
            if attempt == 1 {
                throw VitrineError.backend("\(distro.url.lastPathComponent) does not match its published \(distro.checksum.rawValue) checksum; the download was deleted")
            }
        }
        preconditionFailure("unreachable")
    }

    static func deleteImage(_ file: URL) throws {
        _ = try unlessGone { try FileManager.default.removeItem(at: file) }
    }

    /// nil when the file no longer exists.
    private static func unlessGone<T>(_ work: () throws -> T) throws -> T? {
        do {
            return try work()
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func cachedImage(of distro: Distro, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await RestoreImages.downloadToCache(distro.url, subdirectory: "linux/\(distro.id)") { f, _, _ in progress(f) }
    }

    static func expectedDigest(for distro: Distro) async throws -> String {
        guard distro.checksums.scheme == "https" else {
            throw VitrineError.invalidConfig("checksum list must be fetched over HTTPS")
        }
        let (data, response) = try await URLSession.shared.data(from: distro.checksums)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let text = String(data: data, encoding: .utf8) else {
            throw VitrineError.backend("could not fetch \(distro.checksums.absoluteString)")
        }
        guard let digest = entry(in: text, for: distro.url.lastPathComponent, distro.checksum) else {
            throw VitrineError.backend("\(distro.checksums.absoluteString) lists no checksum for \(distro.url.lastPathComponent)")
        }
        return digest
    }

    /// The digest for `file` in a publisher's list: "<hex>  name" or "<hex> *name" (`sha256sum`), or
    /// "SHA256 (name) = <hex>". Other lines, a signature around the list included, are skipped.
    static func entry(in listing: String, for file: String, _ checksum: Checksum) -> String? {
        let tagged = "\(checksum.tag) (\(file)) = "
        for raw in listing.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            var digest: String
            if line.hasPrefix(tagged) {
                digest = String(line.dropFirst(tagged.count))
            } else {
                let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2 else { continue }
                var name = parts[1].trimmingCharacters(in: .whitespaces)
                if name.hasPrefix("*") { name.removeFirst() }
                guard name == file else { continue }
                digest = String(parts[0])
            }
            digest = digest.lowercased()
            // The length tells the algorithms apart where the line doesn't name one.
            guard digest.count == checksum.hexLength, digest.allSatisfy(\.isHexDigit) else { continue }
            return digest
        }
        return nil
    }

    static func digest(of file: URL, _ checksum: Checksum) throws -> String {
        switch checksum {
        case .sha256: return try digest(of: file, with: SHA256())
        case .sha512: return try digest(of: file, with: SHA512())
        }
    }

    private static func digest(of file: URL, with function: some HashFunction) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = function
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func makeSeedISO(at url: URL, options: Options, hostname: String, mac: String) throws {
        let dir = url.deletingLastPathComponent().appendingPathComponent(".seed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try userData(options, hostname: hostname).write(to: dir.appendingPathComponent("user-data"), atomically: true, encoding: .utf8)
        try "instance-id: \(UUID().uuidString)\nlocal-hostname: \(hostname)\n"
            .write(to: dir.appendingPathComponent("meta-data"), atomically: true, encoding: .utf8)
        // DHCP with the MAC as client identifier so the host can find the guest's lease by MAC.
        try """
        version: 2
        ethernets:
          primary:
            match: {name: "e*"}
            dhcp4: true
            dhcp-identifier: mac
        """.write(to: dir.appendingPathComponent("network-config"), atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "cidata", "-o", url.path, dir.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw VitrineError.io("hdiutil could not build the cloud-init seed") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) // contains the password
    }
}
