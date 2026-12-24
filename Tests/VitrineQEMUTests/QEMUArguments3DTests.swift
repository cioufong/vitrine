import XCTest
@testable import VitrineQEMU
@testable import VitrineCore

final class QEMUArguments3DTests: XCTestCase {
    let env = QEMUEnvironment(binDirectory: URL(fileURLWithPath: "/q/bin"), shareDirectory: URL(fileURLWithPath: "/q/share"))
    let bundle = VMBundle(url: URL(fileURLWithPath: "/vms/vm.vitrinevm"))
    let sockets = QEMUSockets(directory: URL(fileURLWithPath: "/tmp/s"))

    func config(_ os: VMConfig.GuestOS, installing: Bool = false, threeD: Bool = false) -> VMConfig {
        var c = VMConfig(name: "vm", guestOS: os, cpuCount: 4, memoryMiB: 8192)
        c.backend = .qemu; c.architecture = .aarch64; c.disks = [.init(path: "disk.img")]
        c.network.macAddress = "02:00:00:00:00:01"
        if installing { c.installMedia = "/isos/w.iso" }
        c.display.acceleration3D = threeD
        return c
    }

    func args(_ c: VMConfig) -> [String] {
        QEMUArguments.build(config: c, bundle: bundle, env: env, sockets: sockets,
                            options: .init(withTPM: c.guestOS == .windows))
    }

    /// The value following the first occurrence of `flag`.
    func value(_ a: [String], _ flag: String) -> String? {
        a.firstIndex(of: flag).flatMap { $0 + 1 < a.count ? a[$0 + 1] : nil }
    }
    func devices(_ a: [String]) -> [String] {
        a.indices.filter { a[$0] == "-device" && $0 + 1 < a.count }.map { a[$0 + 1] }
    }

    func testThreeDOffIsUnchanged() {
        XCTAssertEqual(args(config(.linux)), Self.golden_linux)
        XCTAssertEqual(args(config(.windows)), Self.golden_winInstalled)
        XCTAssertEqual(args(config(.windows, installing: true)), Self.golden_winInstalling)
    }

    func testLinux3D() {
        let c = config(.linux, threeD: true)
        let a = args(c)
        let j = a.joined(separator: " ")
        XCTAssertTrue(j.contains("-accel hvf,ipa-granule-size=0x1000"))
        XCTAssertTrue(devices(a).contains("virtio-gpu-gl-pci,id=gpu0,xres=\(c.display.widthPixels),yres=\(c.display.heightPixels),hostmem=8192M,blob=true,venus=true"))
        XCTAssertTrue(value(a, "-spice")?.contains("gl=core") == true)
        XCTAssertEqual(value(a, "-display"), "none")
        XCTAssertFalse(a.contains("-vnc"))
        XCTAssertFalse(j.contains("virtio-gpu-pci"))
        XCTAssertFalse(j.contains("ramfb"))
        XCTAssertEqual(a.filter { $0 == "-accel" }.count, 1)
    }

    func testWindows3D() {
        let c = config(.windows, threeD: true)
        let a = args(c)
        XCTAssertTrue(devices(a).contains("virtio-gpu-gl-pci,id=gpu0,xres=\(c.display.widthPixels),yres=\(c.display.heightPixels),hostmem=8192M,blob=true,venus=true,neptune=true"))
        let spice = value(a, "-spice") ?? ""
        XCTAssertTrue(spice.contains("gl=es"))
        XCTAssertFalse(spice.contains("gl=core"))
        XCTAssertTrue(devices(a).contains("tpm-tis-device,tpmdev=tpm0"))
        XCTAssertFalse(a.joined(separator: " ").contains("ppi"))
        XCTAssertFalse(a.contains("-vnc"))
    }

    /// validate() rejects 3D with Basic display, so the builder never sees both in practice; if it
    /// does, the 3D branch wins (validation is the guard).
    func test3DWinsOverBasicFramebuffer() {
        var c = config(.windows, threeD: true)
        c.display.basicFramebuffer = true
        let a = args(c)
        XCTAssertEqual(devices(a).filter { $0.hasPrefix("virtio-gpu") || $0 == "ramfb" }.count, 1)
        XCTAssertTrue(devices(a).contains { $0.hasPrefix("virtio-gpu-gl-pci") })
        XCTAssertFalse(a.joined(separator: " ").contains("ramfb"))
    }

    func testSpiceSocketPath() {
        let a = args(config(.linux, threeD: true))
        XCTAssertEqual(value(a, "-spice"),
                       "unix=on,addr=\(sockets.spice.path),disable-ticketing=on,image-compression=off,agent-mouse=off,gl=core")
        XCTAssertEqual(sockets.spice.lastPathComponent, "spice.sock")
    }

    /// SPICE monitors config (resize) reaches the guest only through a spice-vdagent port.
    func testVdagentPortWith3D() {
        for os in [VMConfig.GuestOS.linux, .windows] {
            let a = args(config(os, threeD: true))
            let d = devices(a)
            XCTAssertEqual(d.filter { $0 == "virtio-serial-pci" }.count, 1, "\(os)")
            let chardevs = a.indices.filter { a[$0] == "-chardev" }.map { a[$0 + 1] }
            XCTAssertTrue(chardevs.contains("spicevmc,id=vdagent,name=vdagent"), "\(os)")
            let bus = d.firstIndex(of: "virtio-serial-pci")
            let port = d.firstIndex(of: "virtserialport,chardev=vdagent,name=com.redhat.spice.0")
            XCTAssertNotNil(port, "\(os)")
            if let bus, let port { XCTAssertLessThan(bus, port, "port before its bus") }
        }
        XCTAssertFalse(args(config(.linux)).joined(separator: " ").contains("vdagent"))
    }

    /// The guest starts in the configured resolution (it follows the window only with spice-vdagent).
    func testConfiguredResolutionWith3D() {
        var c = config(.linux, threeD: true)
        c.display.widthPixels = 2560; c.display.heightPixels = 1440
        let gpu = devices(args(c)).first { $0.hasPrefix("virtio-gpu-gl-pci") } ?? ""
        XCTAssertTrue(gpu.contains(",xres=2560,yres=1440,"), gpu)
    }

    /// The pointer always takes the tested USB-tablet path, also with spice-vdagent in the guest.
    func testAgentMouseOffWith3D() {
        for os in [VMConfig.GuestOS.linux, .windows] {
            XCTAssertTrue(value(args(config(os, threeD: true)), "-spice")?.contains(",agent-mouse=off,") == true, "\(os)")
        }
    }

    func testHostMemory3D() {
        var c = config(.linux, threeD: true)
        XCTAssertEqual(QEMUArguments.hostMemory3D(config: c), "8192M")
        c.memoryMiB = 4096
        XCTAssertEqual(QEMUArguments.hostMemory3D(config: c), "4096M")
        c.memoryMiB = 16384
        XCTAssertEqual(QEMUArguments.hostMemory3D(config: c), "8192M")
        c.memoryMiB = 3072 // a power of two, or QEMU aborts
        XCTAssertEqual(QEMUArguments.hostMemory3D(config: c), "2048M")
        c.memoryMiB = 7680
        XCTAssertEqual(QEMUArguments.hostMemory3D(config: c), "4096M")
    }

    static let golden_linux: [String] = [
        "-name",
        "guest=vm",
        "-nodefaults",
        "-no-user-config",
        "-machine",
        "virt,highmem=on,gic-version=max",
        "-accel",
        "hvf",
        "-cpu",
        "host",
        "-smp",
        "4",
        "-m",
        "8192M",
        "-drive",
        "if=pflash,format=raw,unit=0,readonly=on,file=/q/share/edk2-aarch64-code.fd",
        "-drive",
        "if=pflash,format=raw,unit=1,file=/vms/vm.vitrinevm/efivars.fd",
        "-drive",
        "id=disk0,if=none,format=raw,cache=writeback,discard=unmap,file=/vms/vm.vitrinevm/disk.img",
        "-device",
        "nvme,serial=vitrine0,drive=disk0,bootindex=1",
        "-device",
        "qemu-xhci,id=xhci,p2=15,p3=15",
        "-device",
        "usb-kbd,bus=xhci.0",
        "-device",
        "usb-tablet,bus=xhci.0",
        "-device",
        "virtio-gpu-pci",
        "-display",
        "none",
        "-vnc",
        "unix:/tmp/s/vnc.sock",
        "-netdev",
        "user,id=net0",
        "-device",
        "virtio-net-pci,netdev=net0,mac=02:00:00:00:00:01",
        "-audiodev",
        "coreaudio,id=snd0,in.voices=0",
        "-device",
        "usb-audio,id=audio0,bus=xhci.0,audiodev=snd0",
        "-device",
        "virtio-serial-pci",
        "-chardev",
        "socket,id=agent,path=/tmp/s/agent.sock,server=on,wait=off",
        "-device",
        "virtserialport,chardev=agent,name=org.vitrine.agent.0",
        "-device",
        "virtio-rng-pci",
        "-chardev",
        "socket,id=ser0,path=/tmp/s/serial.sock,server=on,wait=off,logfile=/vms/vm.vitrinevm/console.log,logappend=on",
        "-serial",
        "chardev:ser0",
        "-qmp",
        "unix:/tmp/s/qmp.sock,server=on,wait=off",
        "-qmp",
        "unix:/tmp/s/qmp-tools.sock,server=on,wait=off",
        "-rtc",
        "base=utc"
    ]

    static let golden_winInstalled: [String] = [
        "-name",
        "guest=vm",
        "-nodefaults",
        "-no-user-config",
        "-machine",
        "virt,highmem=on,gic-version=max",
        "-accel",
        "hvf",
        "-cpu",
        "host",
        "-smp",
        "4",
        "-m",
        "8192M",
        "-drive",
        "if=pflash,format=raw,unit=0,readonly=on,file=/q/share/edk2-aarch64-code.fd",
        "-drive",
        "if=pflash,format=raw,unit=1,file=/vms/vm.vitrinevm/efivars.fd",
        "-drive",
        "id=disk0,if=none,format=raw,cache=writeback,discard=unmap,file=/vms/vm.vitrinevm/disk.img",
        "-device",
        "nvme,serial=vitrine0,drive=disk0,bootindex=1",
        "-device",
        "qemu-xhci,id=xhci,p2=15,p3=15",
        "-device",
        "usb-kbd,bus=xhci.0",
        "-device",
        "usb-tablet,bus=xhci.0",
        "-device",
        "virtio-gpu-pci,id=gpu0,xres=2560,yres=1600",
        "-display",
        "none",
        "-vnc",
        "unix:/tmp/s/vnc.sock",
        "-netdev",
        "user,id=net0",
        "-device",
        "virtio-net-pci,netdev=net0,mac=02:00:00:00:00:01",
        "-audiodev",
        "coreaudio,id=snd0,in.voices=0",
        "-device",
        "usb-audio,id=audio0,bus=xhci.0,audiodev=snd0",
        "-device",
        "virtio-serial-pci",
        "-chardev",
        "socket,id=agent,path=/tmp/s/agent.sock,server=on,wait=off",
        "-device",
        "virtserialport,chardev=agent,name=org.vitrine.agent.0",
        "-device",
        "virtio-rng-pci",
        "-chardev",
        "socket,id=chrtpm,path=/tmp/s/tpm.sock",
        "-tpmdev",
        "emulator,id=tpm0,chardev=chrtpm",
        "-device",
        "tpm-tis-device,tpmdev=tpm0,ppi=off",
        "-chardev",
        "socket,id=ser0,path=/tmp/s/serial.sock,server=on,wait=off,logfile=/vms/vm.vitrinevm/console.log,logappend=on",
        "-serial",
        "chardev:ser0",
        "-qmp",
        "unix:/tmp/s/qmp.sock,server=on,wait=off",
        "-qmp",
        "unix:/tmp/s/qmp-tools.sock,server=on,wait=off",
        "-rtc",
        "base=localtime"
    ]

    static let golden_winInstalling: [String] = [
        "-name",
        "guest=vm",
        "-nodefaults",
        "-no-user-config",
        "-machine",
        "virt,highmem=on,gic-version=max",
        "-accel",
        "hvf",
        "-cpu",
        "host",
        "-smp",
        "4",
        "-m",
        "8192M",
        "-drive",
        "if=pflash,format=raw,unit=0,readonly=on,file=/q/share/edk2-aarch64-code.fd",
        "-drive",
        "if=pflash,format=raw,unit=1,file=/vms/vm.vitrinevm/efivars.fd",
        "-drive",
        "id=disk0,if=none,format=raw,cache=writeback,discard=unmap,file=/vms/vm.vitrinevm/disk.img",
        "-device",
        "nvme,serial=vitrine0,drive=disk0,bootindex=1",
        "-device",
        "qemu-xhci,id=xhci,p2=15,p3=15",
        "-drive",
        "id=cd0,if=none,media=cdrom,format=raw,readonly=on,file=/isos/w.iso",
        "-device",
        "virtio-scsi-pci,id=scsi0",
        "-device",
        "scsi-cd,bus=scsi0.0,drive=cd0,bootindex=0",
        "-device",
        "usb-kbd,bus=xhci.0",
        "-device",
        "usb-tablet,bus=xhci.0",
        "-device",
        "ramfb",
        "-display",
        "none",
        "-vnc",
        "unix:/tmp/s/vnc.sock",
        "-netdev",
        "user,id=net0",
        "-device",
        "virtio-net-pci,netdev=net0,mac=02:00:00:00:00:01",
        "-audiodev",
        "coreaudio,id=snd0,in.voices=0",
        "-device",
        "usb-audio,id=audio0,bus=xhci.0,audiodev=snd0",
        "-device",
        "virtio-serial-pci",
        "-chardev",
        "socket,id=agent,path=/tmp/s/agent.sock,server=on,wait=off",
        "-device",
        "virtserialport,chardev=agent,name=org.vitrine.agent.0",
        "-device",
        "virtio-rng-pci",
        "-chardev",
        "socket,id=chrtpm,path=/tmp/s/tpm.sock",
        "-tpmdev",
        "emulator,id=tpm0,chardev=chrtpm",
        "-device",
        "tpm-tis-device,tpmdev=tpm0,ppi=off",
        "-chardev",
        "socket,id=ser0,path=/tmp/s/serial.sock,server=on,wait=off,logfile=/vms/vm.vitrinevm/console.log,logappend=on",
        "-serial",
        "chardev:ser0",
        "-qmp",
        "unix:/tmp/s/qmp.sock,server=on,wait=off",
        "-qmp",
        "unix:/tmp/s/qmp-tools.sock,server=on,wait=off",
        "-rtc",
        "base=localtime"
    ]
}
