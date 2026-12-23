import XCTest
@testable import VitrineVZ
@testable import VitrineCore

/// Debian's whole user-data: changes made for other distributions must not reach it. As in 0.4, but for the
/// size of text on a Retina display and the power button, which are now as in the others. Only the password's hash differs between two seeds.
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

    /// A Retina display adds one line, before the one for the power button.
    func testRetinaDesktop() {
        let expected: String = Self.desktop.replacingOccurrences(of: Self.powerLine, with: Self.retinaLine + "\n" + Self.powerLine)
        XCTAssertNotEqual(expected, Self.desktop)
        XCTAssertEqual(userData(pixelsPerInch: 254), expected)
    }

    func testHeadless() {
        XCTAssertEqual(userData(desktop: false), Self.headless)
    }

    private static let retinaLine = #"  - "mkdir -p \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml && printf '%s\\n' '<?xml version=\"1.0\" encoding=\"UTF-8\"?>' '<channel name=\"xsettings\" version=\"1.0\">' '  <property name=\"Gdk\" type=\"empty\"><property name=\"WindowScalingFactor\" type=\"int\" value=\"2\"\/><\/property>' '  <property name=\"Xft\" type=\"empty\"><property name=\"DPI\" type=\"int\" value=\"96\"\/><\/property>' '<\/channel>' > \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml\/xsettings.xml && chown -R tester: \/home\/tester\/.config""#

    private static let powerLine = #"  - "mkdir -p \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml && printf '%s\\n' '<?xml version=\"1.0\" encoding=\"UTF-8\"?>' '<channel name=\"xfce4-power-manager\" version=\"1.0\">' '  <property name=\"xfce4-power-manager\" type=\"empty\">' '    <property name=\"power-button-action\" type=\"uint\" value=\"4\"\/>' '    <property name=\"logind-handle-power-key\" type=\"bool\" value=\"true\"\/>' '  <\/property>' '<\/channel>' > \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml\/xfce4-power-manager.xml && chown -R tester: \/home\/tester\/.config""#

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
      - "mkdir -p \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml && printf '%s\\n' '<?xml version=\"1.0\" encoding=\"UTF-8\"?>' '<channel name=\"xfce4-power-manager\" version=\"1.0\">' '  <property name=\"xfce4-power-manager\" type=\"empty\">' '    <property name=\"power-button-action\" type=\"uint\" value=\"4\"\/>' '    <property name=\"logind-handle-power-key\" type=\"bool\" value=\"true\"\/>' '  <\/property>' '<\/channel>' > \/home\/tester\/.config\/xfce4\/xfconf\/xfce-perchannel-xml\/xfce4-power-manager.xml && chown -R tester: \/home\/tester\/.config"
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
