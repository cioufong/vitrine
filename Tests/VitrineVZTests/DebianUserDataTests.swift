import XCTest
@testable import VitrineVZ
@testable import VitrineCore

/// Debian's user-data as Vitrine has written it since 0.4: changes made for other distributions must
/// not reach it. Only the password's hash differs between two seeds.
final class DebianUserDataTests: XCTestCase {
    private func userData(pixelsPerInch: Int = 110, desktop: Bool = true) -> String {
        var o = CloudImageInstaller.Options(name: "My VM", fullName: "Test \"Quote\" User", username: "tester", password: "x")
        o.display = VMConfig.DisplayConfig(widthPixels: 1920, heightPixels: 1200, pixelsPerInch: pixelsPerInch)
        o.desktop = desktop
        return CloudImageInstaller.userData(o, hostname: "my-vm")
            .replacingOccurrences(of: #"passwd: "\$6\$[^"]*""#, with: #"passwd: "HASH""#, options: .regularExpression)
    }

    func testDesktop() {
        XCTAssertEqual(userData(), Self.desktop)
    }

    /// A Retina display adds one line, before the user's systemd instance restarts.
    func testRetinaDesktop() {
        let next = #"  - "systemctl try-restart user@"#
        XCTAssertEqual(userData(pixelsPerInch: 254), Self.desktop.replacingOccurrences(of: next, with: Self.retinaLine + "\n" + next))
    }

    func testHeadless() {
        XCTAssertEqual(userData(desktop: false), Self.headless)
    }

    private static let retinaLine = #"  - "mkdir -p \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml && printf '%s\\n' '<?xml version=\"1.0\" encoding=\"UTF-8\"?>' '<channel name=\"xsettings\" version=\"1.0\">' '  <property name=\"Gdk\" type=\"empty\"><property name=\"WindowScalingFactor\" type=\"int\" value=\"2\"\/><\/property>' '  <property name=\"Xft\" type=\"empty\"><property name=\"DPI\" type=\"int\" value=\"192\"\/><\/property>' '<\/channel>' > \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml\/xsettings.xml && chown -R tester: \/home\/tester\/.config""#

    private static let desktop = #"""
    #cloud-config
    hostname: "my-vm"
    users:
      - name: "tester"
        gecos: "Test \"Quote\" User"
        groups: [sudo, adm, audio, video, input]
        shell: /bin/bash
        sudo: "ALL=(ALL) NOPASSWD:ALL"
        lock_passwd: false
        passwd: "HASH"
    ssh_pwauth: true
    package_update: true
    packages: ["openssh-server", "curl", "ca-certificates", "task-xfce-desktop", "lightdm", "spice-vdagent", "xserver-xorg-video-fbdev", "fonts-noto-cjk"]
    growpart: {mode: auto, devices: ["/"]}
    runcmd:
      - "systemctl set-default graphical.target"
      - "systemctl enable lightdm"
      - "mkdir -p \/etc\/lightdm\/lightdm.conf.d && printf '[Seat:*]\\nautologin-user=tester\\nautologin-session=xfce\\n' > \/etc\/lightdm\/lightdm.conf.d\/50-vitrine.conf"
      - "groupadd -f autologin && usermod -aG autologin tester"
      - "systemctl try-restart user@$(id -u tester).service || true"
      - "systemctl restart lightdm || true"
      - "mkdir -p \/mnt\/vitrine && grep -q virtiofs \/etc\/fstab || echo 'vitrine \/mnt\/vitrine virtiofs rw,nofail 0 0' >> \/etc\/fstab && mount -a || true"
    final_message: "vitrine: cloud-init finished"

    """#

    private static let headless = #"""
    #cloud-config
    hostname: "my-vm"
    users:
      - name: "tester"
        gecos: "Test \"Quote\" User"
        groups: [sudo, adm, audio, video, input]
        shell: /bin/bash
        sudo: "ALL=(ALL) NOPASSWD:ALL"
        lock_passwd: false
        passwd: "HASH"
    ssh_pwauth: true
    package_update: true
    packages: ["openssh-server", "curl", "ca-certificates"]
    growpart: {mode: auto, devices: ["/"]}
    runcmd:
      - "mkdir -p \/mnt\/vitrine && grep -q virtiofs \/etc\/fstab || echo 'vitrine \/mnt\/vitrine virtiofs rw,nofail 0 0' >> \/etc\/fstab && mount -a || true"
    final_message: "vitrine: cloud-init finished"

    """#
}
