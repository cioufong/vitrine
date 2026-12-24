import Foundation

/// The account names one of the one-click Linux systems can have. The app, the CLI and the MCP server all
/// ask here. The name is also written into command lines, shell commands in the guest and logs: the
/// characters allowed mean nothing there, and none starts with '-'.
public struct LinuxAccountNames: Sendable, Hashable {
    /// The system's name, for messages.
    public var system: String
    /// Whether sudo takes a user name in capitals for an alias, which leaves that user without rights.
    var sudoReadsCapitalsAsAlias = false
    /// Users and groups of the image and the desktop, separated by spaces. An account can't have their
    /// names: useradd or the desktop's packages would fail.
    var taken: String

    /// Linux can't have the names refused here: useradd would refuse them on the first boot, where nobody
    /// sees it, and leave a VM without any account.
    public func check(_ name: String) throws {
        let shown = "the account name \(name.debugDescription)"
        let allowed = name.range(of: #"^[A-Za-z0-9_.][A-Za-z0-9_.-]{0,31}\z"#, options: .regularExpression) != nil
        // Only digits would be taken for a user's number.
        let number = name.range(of: #"^[0-9]+\z"#, options: .regularExpression) != nil
        guard allowed, !number, name != ".", name != ".." else {
            throw VitrineError.invalidConfig("\(shown) can't be used in Linux; use letters without accents, digits, '-', '_' and '.' (up to 32, not starting with '-' and not only digits)")
        }
        // "ALL" in sudo's settings is everybody.
        var used: Set<String> = ["ALL"]
        for word in taken.split(separator: " ") { used.insert(String(word)) }
        guard !used.contains(name) else {
            throw VitrineError.invalidConfig("\(shown) can't be used: \(system) has a user or group of that name itself")
        }
        let capitals = name.range(of: #"^[A-Z][A-Z0-9_]*\z"#, options: .regularExpression) != nil
        guard !(capitals && sudoReadsCapitalsAsAlias) else {
            throw VitrineError.invalidConfig("\(shown) can't be used: in \(system) a name only in capitals can't become an administrator; add a small letter")
        }
    }

    public static let debian13 = LinuxAccountNames(
        system: "Debian 13 “Trixie” (Xfce)",
        taken: """
            root daemon bin sys sync games man lp mail news uucp proxy www-data backup list irc _apt nobody systemd-network \
            systemd-timesync dhcpcd uuidd messagebus tcpdump systemd-resolve sshd polkitd adm tty disk kmem dialout fax voice \
            cdrom floppy tape sudo audio dip operator src shadow utmp video sasl plugdev staff users nogroup systemd-journal \
            input sgx clock kvm render _ssh lightdm autologin crontab Debian-exim avahi colord cups-pk-helper dnsmasq lpadmin \
            netdev pulse pulse-access rtkit saned scanner speech-dispatcher ssl-cert usbmux
            """)

    public static let ubuntu2604 = LinuxAccountNames(
        system: "Ubuntu 26.04 LTS (Xfce)", sudoReadsCapitalsAsAlias: true,
        taken: """
            root daemon bin sys sync games man lp mail news uucp proxy www-data backup list irc _apt nobody systemd-network \
            dhcpcd messagebus syslog systemd-resolve _chrony uuidd sshd tcpdump landscape fwupd-refresh polkitd adm tty disk \
            kmem dialout fax voice cdrom floppy tape sudo audio dip operator src shadow utmp video sasl plugdev staff users \
            nogroup systemd-journal crontab input sgx clock kvm render lxd _ssh rdma admin netdev lightdm \
            rtkit dnsmasq avahi usbmux saned scanner pipewire cups-browsed colord hplip ssl-cert bluetooth lpadmin autologin
            """)

    public static let fedora45 = LinuxAccountNames(
        system: "Fedora 45 (Xfce)",
        taken: """
            root bin daemon adm lp sync shutdown halt mail operator games ftp nobody dbus tss systemd-oom systemd-coredump \
            systemd-timesync systemd-network systemd-resolve unbound sssd dhcpcd sshd chrony sys tty disk mem kmem wheel cdrom \
            man dialout floppy utmp tape kvm video lock audio users clock input render sgx empower systemd-journal printadmin polkitd rtkit \
            openvpn nm-openvpn nm-openconnect pcscd wsdd geoclue pipewire usbmuxd rdma dip utempter lightdm autologin
            """)
}
