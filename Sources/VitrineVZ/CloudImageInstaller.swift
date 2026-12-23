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
        /// Commands that install `$packages` (`desktopPackages`). They become a script in the guest, which
        /// the user can run again when the first boot had no network. Empty: cloud-init installs the
        /// packages (Debian).
        public var desktopInstall: [String] = []
        public var displayManagerSetup: [String]
        /// The X11 session to log in to, as in /usr/share/xsessions.
        public var session = "xfce"
        /// Xfce's text size for a Retina display, where everything is drawn at 2× already: 96 is the normal
        /// size. Debian keeps the 192 it has always been installed with.
        public var retinaTextDPI = 96
    }

    public static let debian13 = Distro(
        id: "debian-13", name: "Debian 13 “Trixie” (Xfce)",
        url: URL(string: "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-generic-arm64.tar.xz")!,
        rawMember: "disk.raw",
        checksums: URL(string: "https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS")!,
        checksum: .sha512,
        desktopPackages: ["task-xfce-desktop", "lightdm", "spice-vdagent", "xserver-xorg-video-fbdev", "fonts-noto-cjk"],
        displayManagerSetup: ["systemctl set-default graphical.target", "systemctl enable lightdm"],
        retinaTextDPI: 192)

    public static let ubuntu2604 = Distro(
        id: "ubuntu-26.04", name: "Ubuntu 26.04 LTS (Xfce)",
        url: URL(string: "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img")!,
        checksums: URL(string: "https://cloud-images.ubuntu.com/releases/26.04/release/SHA256SUMS")!,
        checksum: .sha256,
        desktopPackages: ["xubuntu-desktop-minimal", "lightdm", "xorg", "spice-vdagent", "fonts-noto-cjk"],
        desktopInstall: [
            "export DEBIAN_FRONTEND=noninteractive",
            "apt() { apt-get -o DPkg::Lock::Timeout=600 -y \"$@\"; }",
            // After an install that was cut short: a package that was just being unpacked can't be
            // configured, only installed again, and apt does that only when told which.
            "dpkg --configure -a || true",
            "apt update",
            "broken=$(dpkg-query -W -f '${db:Status-Eflag} ${Package}\\n' | sed -n 's/^reinstreq //p')",
            "[ -z \"$broken\" ] || apt --fix-broken --reinstall install $broken",
            "apt --fix-broken install $packages",
            // The server image's network belongs to systemd-networkd, so the desktop would show none.
            "printf 'network:\\n  version: 2\\n  renderer: NetworkManager\\n' > /etc/netplan/90-vitrine.yaml",
            "chmod 600 /etc/netplan/90-vitrine.yaml",
            "netplan apply || true",
        ],
        displayManagerSetup: ["systemctl set-default graphical.target", "systemctl enable lightdm"])

    public static let fedora45 = Distro(
        id: "fedora-45", name: "Fedora 45 (Xfce)",
        url: URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2")!,
        checksums: URL(string: "https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-45-1.4-aarch64-CHECKSUM")!,
        checksum: .sha256,
        groups: ["wheel", "adm", "audio", "video", "input"],
        desktopPackages: ["@xfce-desktop", "@base-x", "lightdm", "spice-vdagent", "google-noto-sans-cjk-vf-fonts"],
        desktopInstall: [
            // After an install that was cut short: rpm counts packages as installed whose files never got to
            // the disk. So what came after this script did is installed again (on the first run, nothing).
            "since=$(stat -c %Y \(desktopInstaller))",
            "recent=$(rpm -qa --qf '%{INSTALLTIME} %{NAME}.%{ARCH}\\n' | awk -v since=$since '$1 >= since && !/ gpg-pubkey/ {print $2}')",
            // An older version may have left the mirror since then.
            "[ -z \"$recent\" ] || dnf -y upgrade $recent",
            "[ -z \"$recent\" ] || dnf -y reinstall --skip-unavailable $recent",
            // Without the first-run wizard, crash reports and reminders to update, which the group brings along.
            "dnf -y --exclude=initial-setup-gui,abrt-desktop,dnfdragora-updater install $packages",
        ],
        displayManagerSetup: ["systemctl set-default graphical.target", "systemctl enable --force lightdm"])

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
        guard o.username.range(of: #"^[A-Za-z_][A-Za-z0-9_.-]{0,31}\z"#, options: .regularExpression) != nil, o.username != "root" else {
            throw VitrineError.invalidConfig("the account name \(o.username.debugDescription) can't be used in Linux; use letters without accents, digits, '-', '_' and '.' (up to 32, starting with a letter or '_', not \"root\")")
        }
        guard !o.fullName.contains(":"), o.fullName.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw VitrineError.invalidConfig("the full name can't contain ':' or line breaks in Linux")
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

    /// cloud-init user-data (YAML). Values are JSON-encoded, which is valid YAML, to avoid quoting bugs.
    public static func userData(_ o: Options, hostname: String) -> String {
        func q(_ s: String) -> String {
            String(data: try! JSONEncoder().encode(s), encoding: .utf8)!
        }
        var packages = ["openssh-server", "curl", "ca-certificates"]
        var runcmd: [String] = []
        var files = ""
        // Shared folders: mount the "vitrine" virtiofs tag at boot (nofail so a VM without shares still boots).
        let mountShares = "mkdir -p /mnt/vitrine && grep -q virtiofs /etc/fstab || echo 'vitrine /mnt/vitrine virtiofs rw,nofail 0 0' >> /etc/fstab && mount -a || true"
        if o.desktop {
            // The user's systemd instance started (first SSH login) before apt installed
            // dbus-user-session, so it has no session bus; Xfce would come up without one.
            let startDesktop = ["systemctl try-restart user@$(id -u \(o.username)).service || true",
                                "systemctl restart lightdm || true"]
            if o.distro.desktopInstall.isEmpty {
                packages += o.distro.desktopPackages
                runcmd = o.distro.displayManagerSetup + desktopSettings(o) + startDesktop + [mountShares]
            } else {
                // The packages last: the rest is in place even when the mirror can't be reached.
                files = desktopInstallFiles(o.distro, then: startDesktop, quote: q)
                runcmd = desktopSettings(o) + [shutDownOnPowerButton(o), mountShares, desktopInstallCommand]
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

    /// Automatic login and the size of everything on a Retina display.
    private static func desktopSettings(_ o: Options) -> [String] {
        // Autologin into an X11 session (the Linux agent needs X11).
        var commands = [
            "mkdir -p /etc/lightdm/lightdm.conf.d && printf '[Seat:*]\\nautologin-user=\(o.username)\\nautologin-session=\(o.distro.session)\\n' > /etc/lightdm/lightdm.conf.d/50-vitrine.conf",
            "groupadd -f autologin && usermod -aG autologin \(o.username)",
        ]
        if o.display.pixelsPerInch >= 200 {
            // Retina host: run Xfce at 2× so text is crisp (the Vitrine agent reports scale 2).
            commands.append("mkdir -p /home/\(o.username)/.config/xfce4/xfconf/xfce-perchannel-xml && printf '%s\\n' '<?xml version=\"1.0\" encoding=\"UTF-8\"?>' '<channel name=\"xsettings\" version=\"1.0\">' '  <property name=\"Gdk\" type=\"empty\"><property name=\"WindowScalingFactor\" type=\"int\" value=\"2\"/></property>' '  <property name=\"Xft\" type=\"empty\"><property name=\"DPI\" type=\"int\" value=\"\(o.distro.retinaTextDPI)\"/></property>' '</channel>' > /home/\(o.username)/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml && chown -R \(o.username): /home/\(o.username)/.config")
        }
        return commands
    }

    /// Stopping a VM presses its power button. Xfce would ask what to do, where nobody may see it, and
    /// Vitrine would cut the power after half a minute.
    private static func shutDownOnPowerButton(_ o: Options) -> String {
        let folder = "/home/\(o.username)/.config/xfce4/xfconf/xfce-perchannel-xml"
        let lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<channel name="xfce4-power-manager" version="1.0">"#,
            #"  <property name="xfce4-power-manager" type="empty"><property name="power-button-action" type="uint" value="4"/></property>"#,
            "</channel>",
        ]
        let quoted = lines.map { "'\($0)'" }.joined(separator: " ")
        return "mkdir -p \(folder) && printf '%s\\n' \(quoted) > \(folder)/xfce4-power-manager.xml && chown -R \(o.username): /home/\(o.username)/.config"
    }

    static let desktopInstaller = "/usr/local/sbin/vitrine-install-desktop"

    /// cloud-init's messages push the login prompt off the screen. After a failure it is shown again, with
    /// the note above it, unless somebody has started to log in.
    private static let desktopInstallCommand = desktopInstaller
        + " || { systemd-run --no-block sh -c 'sleep 10; pgrep -t tty1 agetty && systemctl restart getty@tty1'; exit 1; }"

    /// cloud-init's `write_files` for a desktop the guest installs itself: the script, and a note on the
    /// text console and at login that stays until the script got to its end.
    private static func desktopInstallFiles(_ distro: Distro, then start: [String], quote: (String) -> String) -> String {
        let log = "/var/log/vitrine-install-desktop.log"
        let notes = ["/etc/issue.d/50-vitrine.issue", "/etc/profile.d/vitrine-install-desktop.sh"]
        var script = [
            "#!/bin/bash",
            "# Installs the desktop. Vitrine runs this on the first boot; run it again if that was cut short.",
            "[ $(id -u) = 0 ] || exec sudo \(desktopInstaller)",
            "exec > >(tee -a \(log)) 2>&1",
            "set -ex",
        ]
        script.append("packages='\(distro.desktopPackages.joined(separator: " "))'")
        script += distro.desktopInstall
        script += distro.displayManagerSetup
        script.append("rm -f " + notes.joined(separator: " "))
        script += start
        let text = [
            "The desktop is not installed yet. The first start does it and takes some minutes.",
            "If it does not appear, check the network and run: sudo vitrine-install-desktop",
            "What went wrong is in \(log)",
        ]
        let files = [
            (desktopInstaller, "0755", script.joined(separator: "\n") + "\n"),
            (notes[0], "0644", text.joined(separator: "\n") + "\n\n"),
            (notes[1], "0644", text.map { "echo '\($0)'\n" }.joined()),
        ]
        var yaml = "write_files:\n"
        for (path, mode, content) in files {
            yaml += "  - path: \(path)\n    permissions: \"\(mode)\"\n    content: \(quote(content))\n"
        }
        return yaml
    }

    // MARK: Image integrity

    /// Downloads (or reuses) the distro's image and checks it against the publisher's checksum list.
    /// A cached copy that no longer matches (a newer "latest", or a damaged file) is downloaded again
    /// once; a fresh download that does not match is deleted and the install fails.
    static func verifiedDownload(_ distro: Distro, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        for attempt in 0..<2 {
            // Fetched per attempt: "latest" may have moved on while the first copy was checked.
            let expected = try await expectedDigest(for: distro)
            let file = try await RestoreImages.downloadToCache(distro.url, subdirectory: "linux/\(distro.id)") { f, _, _ in
                progress(f)
            }
            if try digest(of: file, distro.checksum) == expected { return file }
            try FileManager.default.removeItem(at: file)
            if attempt == 1 {
                throw VitrineError.backend("\(distro.url.lastPathComponent) does not match its published \(distro.checksum.rawValue) checksum; the download was deleted")
            }
        }
        preconditionFailure("unreachable")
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
