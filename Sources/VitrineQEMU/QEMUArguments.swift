import Foundation
import VitrineCore

/// Runtime socket paths for one QEMU instance.
public struct QEMUSockets: Sendable, Equatable {
    public var qmp: URL
    /// Second QMP monitor for external tools (QEMU allows one client per monitor socket).
    public var qmpTools: URL
    public var vnc: URL
    /// SPICE display socket, used instead of VNC when 3D acceleration is on.
    public var spice: URL
    /// The last IOSurface ID read from QEMU's scanout pipe, for a SPICE client attaching later
    /// (spice-server re-sends its already-read pipe, which then carries no ID).
    public var spiceSurfaceIDFile: URL
    public var agent: URL
    public var tpm: URL
    /// Text file holding the forwarded SSH port while the VM runs.
    public var sshPortFile: URL
    /// Loopback port forwarded to the Windows agent, for other processes (vitrinectl agent probe).
    public var agentPortFile: URL
    /// The guest's first serial port (`vitrinectl console`); also logged to the bundle's console.log.
    public var serial: URL
    /// "<pid> <start time>" of the running QEMU, so a later start can find one orphaned by a crash.
    public var pidFile: URL

    public init(directory: URL) {
        qmp = directory.appendingPathComponent("qmp.sock")
        qmpTools = directory.appendingPathComponent("qmp-tools.sock")
        vnc = directory.appendingPathComponent("vnc.sock")
        spice = directory.appendingPathComponent("spice.sock")
        spiceSurfaceIDFile = directory.appendingPathComponent("spice-surface-id")
        agent = directory.appendingPathComponent("agent.sock")
        tpm = directory.appendingPathComponent("tpm.sock")
        sshPortFile = directory.appendingPathComponent("ssh.port")
        agentPortFile = directory.appendingPathComponent("agent.port")
        serial = directory.appendingPathComponent("serial.sock")
        pidFile = directory.appendingPathComponent("qemu.pid")
    }
}

/// Builds the qemu-system command line for a VMConfig. Pure function — unit tested.
public enum QEMUArguments {
    public static let agentPortName = "org.vitrine.agent.0"
    /// Port the Windows agent listens on inside the guest.
    public static let agentGuestTCPPort: UInt16 = 0x5153

    public struct Options: Sendable {
        public var withTPM: Bool
        /// Resume from a saved state file (`-incoming`).
        public var incomingState: URL?
        /// Host loopback port forwarded to the guest agent's TCP port 5153: the fallback for Windows
        /// agents in guests without the vioser driver (agents prefer the virtio-serial port).
        public var agentTCPPort: UInt16?
        /// Host loopback port forwarded to the guest's SSH server (QEMU guests have no host-visible IP).
        public var sshPort: UInt16?
        /// Command serving SMB to the guest at \\10.0.2.4 (Windows shared folders, see SambaServer).
        public var smbCommand: String?
        /// Secret the TCP agent requires in the host's Hello, handed to the guest as an SMBIOS OEM string.
        public var agentToken: String?
        /// A `-netdev` backend replacing user-mode networking (vmnet and bridged networks), without
        /// `id`. Forwards, the SSH and agent ports and Samba ride on user networking and are left out.
        public var netdev: String?
        /// Old Macs: the disc in the drive, and whether this start is from it.
        public var disc: URL?
        public var startsFromDisc = false
        public init(withTPM: Bool, incomingState: URL? = nil, agentTCPPort: UInt16? = nil, sshPort: UInt16? = nil,
                    smbCommand: String? = nil) {
            self.withTPM = withTPM; self.incomingState = incomingState; self.agentTCPPort = agentTCPPort; self.sshPort = sshPort
            self.smbCommand = smbCommand
        }
    }

    public enum AudioModel { case intelHDA, virtioSound, usbAudio }
    public static let usbAudioDevice = "usb-audio,id=audio0,bus=xhci.0,audiodev=snd0"

    public static func audioModel(_ config: VMConfig) -> AudioModel {
        // virtio-sound isn't migratable in QEMU 11 either and PCI devices on the virt root bus can't be
        // hot-unplugged, so aarch64 guests get USB audio (hot-unpluggable around suspend).
        return config.effectiveArchitecture == .x86_64 ? .intelHDA : .usbAudio
    }

    /// Size of the virtio-gpu host-visible memory window for 3D (blob resources). 8 GiB is what the
    /// spike tested; smaller guests get a window no bigger than their RAM.
    /// QEMU aborts unless it is a power of two.
    public static func hostMemory3D(config: VMConfig) -> String {
        let most = max(1, min(config.memoryMiB, 8192))
        return "\(UInt64(1) << (63 - most.leadingZeroBitCount))M"
    }

    public static func build(config: VMConfig, bundle: VMBundle, env: QEMUEnvironment, sockets: QEMUSockets,
                             options: Options) -> [String] {
        let arch = config.effectiveArchitecture
        if arch == .ppc {
            return buildOldMac(config: config, bundle: bundle, sockets: sockets, options: options,
                               disc: options.disc, fromDisc: options.startsFromDisc)
        }
        let windows = config.guestOS == .windows
        let threeD = config.display.acceleration3D
        // `-name` is a QemuOpts list: name the key and double commas so "Work, 2" stays one value.
        var a: [String] = ["-name", "guest=\(qemuEscape(config.name))", "-nodefaults", "-no-user-config"]
        if let token = options.agentToken {
            // OEM strings (SMBIOS type 11) are readable inside the guest without a driver.
            a += ["-smbios", "type=11,value=vitrine.token=\(token)"]
        }

        // Machine & acceleration: HVF for native aarch64; multithreaded TCG to emulate x86_64.
        switch arch {
        case .aarch64:
            a += ["-machine", "virt,highmem=on,gic-version=max", "-accel", threeD ? "hvf,ipa-granule-size=0x1000" : "hvf", "-cpu", "host"]
        case .ppc: preconditionFailure("buildOldMac makes this command line")
        case .x86_64:
            // x86-64-v2 without AVX: Windows 11 under TCG crashed with AVX exposed (`max`: bugcheck 0x3B
            // in OOBE; Skylake: AppXSvc fail-fast inside ucrtbase's vectorised routines, so OOBE never
            // finished). TCG's SSE emulation is the mature path; Westmere adds AES-NI/PCLMUL.
            // Hyper-V enlightenments for Windows: no busy-waiting spinlocks or APIC EOI traps, and a
            // paravirtual clock instead of emulated timer reads. Measured on Windows 11 under TCG:
            // 7-Zip +10% (1 thread) / +18% (4 threads), and far less host CPU while the guest idles.
            let hv = windows ? ",hv-relaxed,hv-vapic,hv-spinlocks=0x1fff,hv-vpindex,hv-time" : ""
            a += ["-machine", "q35,smm=on", "-accel", "tcg,thread=multi,tb-size=1024", "-cpu", "Westmere-v2\(hv)"]
            a += ["-global", "driver=cfi.pflash01,property=secure,value=on"]
            // No guest S3/S4: an idle Windows (even mid-OOBE) would put the VM to sleep and look hung.
            // Suspending a VM is the host's job (saved state).
            a += ["-global", "ICH9-LPC.disable_s3=1", "-global", "ICH9-LPC.disable_s4=1"]
        }
        a += ["-smp", "\(config.cpuCount)", "-m", "\(config.memoryMiB)M"]

        // UEFI: read-only code + per-VM writable variable store.
        a += ["-drive", "if=pflash,format=raw,unit=0,readonly=on,file=\(qemuEscape(env.firmwareCode(arch).path))"]
        a += ["-drive", "if=pflash,format=raw,unit=1,file=\(qemuEscape(bundle.efiVarsURL.path))"]

        // A Linux guest installed on Virtualization.framework (`virtualizationHardware`) keeps the names
        // it knows its hardware by. Its adapter goes here, before QEMU hands out the slots.
        let likeVZ = config.virtualizationHardware == true && arch == .aarch64 && !windows
        let firstDevice = a.count

        // Disks on NVMe: Windows (both architectures) and Linux have inbox NVMe drivers. A Linux from
        // Virtualization.framework may only have the drivers of the interface it was installed on.
        var usbDisks: [String] = [] // after their controller
        for (i, d) in config.disks.enumerated() {
            let file = bundle.resolve(d.path).path
            let ro = d.readOnly ? ",readonly=on" : ""
            a += ["-drive", "id=disk\(i),if=none,format=raw,cache=writeback,discard=unmap,file=\(qemuEscape(file))\(ro)"]
            let model = switch likeVZ ? d.interface : .nvme {
            case .nvme: "nvme"
            case .virtio: "virtio-blk-pci"
            case .usb: "usb-storage,bus=xhci.0"
            }
            let device = ["-device", "\(model),serial=vitrine\(i),drive=disk\(i)\(i == 0 ? ",bootindex=1" : "")"]
            if model.hasPrefix("usb") { usbDisks += device } else { a += device }
        }
        // Direct kernel boot: QEMU hands the kernel to the UEFI firmware through fw_cfg.
        if case .kernel(let kernel, let initrd, let commandLine)? = config.boot {
            a += ["-kernel", bundle.resolve(kernel).path, "-append", commandLine]
            if let initrd { a += ["-initrd", bundle.resolve(initrd).path] }
        }
        // Installer ISO: virtio-scsi on aarch64 Windows (USB mass storage reads at ~3 MB/s, which made
        // an install take over an hour; AArch64 EDK2 boots virtio-scsi but has no AHCI driver, and
        // WinPE gets vioscsi from the seed disc, which stays on USB), USB for other aarch64 guests,
        // AHCI CD-ROM on x86.
        // Plenty of ports so QEMU never auto-inserts a USB hub (that would break suspend/resume when
        // the audio device is hot-unplugged around migration).
        a += ["-device", "qemu-xhci,id=xhci,p2=15,p3=15"] + usbDisks
        // A VM from Virtualization.framework may still have the installer it no longer started from.
        if let media = config.installMedia {
            let iso = bundle.resolve(media).path
            // format=raw: probing would let an "ISO" that is really a qcow2/VMDK pull in a host file
            // (backing file, extent) for the guest to read.
            a += ["-drive", "id=cd0,if=none,media=cdrom,format=raw,readonly=on,file=\(qemuEscape(iso))"]
            if arch == .aarch64 && windows {
                a += ["-device", "virtio-scsi-pci,id=scsi0", "-device", "scsi-cd,bus=scsi0.0,drive=cd0,bootindex=0"]
            } else if arch == .aarch64 {
                a += ["-device", "usb-storage,bus=xhci.0,drive=cd0,removable=on,bootindex=\(likeVZ ? 2 : 0)"]
            } else {
                a += ["-device", "ide-cd,drive=cd0,bus=ide.0,bootindex=0"] // q35 AHCI: one device per bus
            }
        }

        for (i, media) in (config.extraMedia ?? []).enumerated() {
            let iso = bundle.resolve(media).path
            a += ["-drive", "id=cdx\(i),if=none,media=cdrom,format=raw,readonly=on,file=\(qemuEscape(iso))"]
            a += arch == .aarch64 ? ["-device", "usb-storage,bus=xhci.0,drive=cdx\(i),removable=on"]
                                  : ["-device", "ide-cd,drive=cdx\(i),bus=ide.\(i + 1)"]
        }

        // Driver disc: a plain data disc on a bus the guest has inbox drivers for. The last AHCI port
        // on x86, out of the way of the installer and seed discs.
        if let media = config.driverMedia {
            let iso = bundle.resolve(media).path
            a += ["-drive", "id=cddrv,if=none,media=cdrom,format=raw,readonly=on,file=\(qemuEscape(iso))"]
            a += arch == .aarch64 ? ["-device", "usb-storage,bus=xhci.0,drive=cddrv,removable=on"]
                                  : ["-device", "ide-cd,drive=cddrv,bus=ide.5"]
        }

        // Shared folders for Linux (and other non-Windows) guests: one virtio-9p export per folder,
        // mounted in the guest by its tag. Windows gets them over SMB instead (SambaServer).
        // `security_model=none` keeps files on the Mac ordinary files owned by the Mac user.
        // While a 9p export is mounted QEMU refuses to migrate, so such a VM shuts down rather than
        // suspends (QEMUMachine reports the migration blocker).
        if !windows {
            for (i, share) in config.forRun.shares.enumerated() {
                let ro = share.readOnly ? ",readonly=on" : ""
                a += ["-fsdev", "local,id=fs\(i),path=\(qemuEscape(bundle.resolve(share.hostPath).path)),security_model=none\(ro)",
                      "-device", "virtio-9p-pci,fsdev=fs\(i),mount_tag=\(share.mountTag)"]
            }
        }

        // Input: absolute tablet so the host pointer maps 1:1.
        a += ["-device", "usb-kbd,bus=xhci.0", "-device", "usb-tablet,bus=xhci.0"]

        // Display. Windows on Arm boots and installs on ramfb (a linear framebuffer its basic display
        // driver can use); once the viogpudo driver from the seed disc loads, the desktop moves to
        // virtio-gpu, which supports real resolutions and resizing. Each output gets its own VNC
        // server and the host shows whichever is live. A Windows guest that never had that driver
        // (an imported one) stays on the plain framebuffer for as long as its config asks for it:
        // on virtio-gpu alone the firmware has no output to hand Windows and the screen stays black.
        let plainFramebuffer = config.hasInstallMedia || config.display.basicFramebuffer
        if threeD {
            // virgl/Venus GPU with a SPICE GL display (the host composites the shared texture): replaces
            // every VNC output, and ramfb/plain virtio-gpu, so there is exactly one display device.
            // Windows additionally needs the neptune flag and GLES; Linux uses desktop GL core.
            // xres/yres: the mode the guest starts in (the configured resolution); it follows the
            // window only once spice-vdagent runs in the guest.
            // agent-mouse=off: the pointer always goes through the USB tablet, also when the guest
            // runs spice-vdagent (which would otherwise take it over: a path never tried).
            let neptune = windows ? ",neptune=true" : ""
            let size = "xres=\(config.display.widthPixels),yres=\(config.display.heightPixels)"
            a += ["-device", "virtio-gpu-gl-pci,id=gpu0,\(size),hostmem=\(hostMemory3D(config: config)),blob=true,venus=true\(neptune)",
                  "-spice", "unix=on,addr=\(sockets.spice.path),disable-ticketing=on,image-compression=off,agent-mouse=off,gl=\(windows ? "es" : "core")",
                  "-display", "none"]
        } else {
        switch (arch, windows) {
        case (.aarch64, true):
            let gpu = "virtio-gpu-pci,id=gpu0,xres=\(config.display.widthPixels),yres=\(config.display.heightPixels)"
            if plainFramebuffer {
                // Installing: ramfb only. viogpudo is staged in the driver store by the first-logon
                // script; once setup finishes (media ejected) the guest boots with virtio-gpu alone
                // and Windows binds the staged driver. Having both outputs during setup made Windows
                // switch to virtio-gpu mid-install (DriverPaths) and treat them as two monitors.
                a += ["-device", "ramfb", "-display", "none", "-vnc", "unix:\(sockets.vnc.path)"]
            } else {
                a += ["-device", gpu, "-display", "none", "-vnc", "unix:\(sockets.vnc.path)"]
            }
        case (.aarch64, false):
            a += ["-device", "virtio-gpu-pci", "-display", "none", "-vnc", "unix:\(sockets.vnc.path)"]
        case (.x86_64, _), (.ppc, _):
            // Windows Setup needs a linear framebuffer, which OVMF only provides on standard VGA (on
            // virtio-vga it drives the virtio-gpu side and Setup runs on a black screen). After setup
            // the guest moves to virtio-vga, where the viogpudo driver gives it real resolutions.
            let display = windows && plainFramebuffer ? "VGA,vgamem_mb=64" : "virtio-vga"
            a += ["-device", display, "-display", "none", "-vnc", "unix:\(sockets.vnc.path)"]
        }
        }

        // Network: user-mode NAT. Windows x86 has an inbox e1000e driver; Windows on Arm gets virtio-net
        // with the NetKVM driver from the unattended-setup seed disc (an imported guest gets it from the
        // driver disc: no adapter QEMU emulates has an inbox driver there; e1000e and usb-net were tried). Host-only is the same network
        // with `restrict=on`: no route out, while forwarded ports and the Samba share keep working.
        let nic = (windows && arch == .x86_64) ? "e1000e" : "virtio-net-pci"
        // validate() rejects malformed MACs; never splice an unchecked one into -device (a comma would
        // add device properties). Without one QEMU assigns its own.
        let mac = VMConfig.NetworkConfig.isMACAddress(config.network.macAddress) ? ",mac=\(config.network.macAddress)" : ""
        let slot = likeVZ ? ",addr=0x1" : ""
        if let netdev = networkBackend(config: config, options: options) {
            a.insert(contentsOf: ["-netdev", netdev, "-device", "\(nic),netdev=net0\(mac)\(slot)"],
                     at: likeVZ ? firstDevice : a.count)
        }

        // Sound. intel-hda and virtio-sound are migratable; usb-audio (the only Windows-on-Arm option)
        // isn't, so it is hot-unplugged before suspend and re-plugged after resume (see QEMUMachine).
        if config.features.sound {
            // Without the microphone feature the backend opens no input stream at all, so macOS never
            // asks for (or uses) microphone access.
            let mic = config.forRun.features.microphone
            a += ["-audiodev", "coreaudio,id=snd0" + (mic ? "" : ",in.voices=0")]
            switch audioModel(config) {
            case .intelHDA: a += ["-device", "intel-hda", "-device", "\(mic ? "hda-duplex" : "hda-output"),audiodev=snd0"]
            case .virtioSound: a += ["-device", "virtio-sound-pci,id=audio0,audiodev=snd0"]
            case .usbAudio:
                if options.incomingState == nil { a += ["-device", usbAudioDevice] }
            }
        }

        // Guest agent channel (virtio-serial port, same wire protocol as vsock on VZ) + entropy.
        a += ["-device", "virtio-serial-pci",
              "-chardev", "socket,id=agent,path=\(sockets.agent.path),server=on,wait=off",
              "-device", "virtserialport,chardev=agent,name=\(agentPortName)"]
        if threeD {
            // SPICE vdagent port on the same bus: spice-server forwards the client's monitors
            // config (display resize) only to a guest spice-vdagent attached here.
            a += ["-chardev", "spicevmc,id=vdagent,name=vdagent",
                  "-device", "virtserialport,chardev=vdagent,name=com.redhat.spice.0"]
        }
        a += ["-device", "virtio-rng-pci"]

        // TPM 2.0 (Windows 11 requirement) via swtpm.
        if options.withTPM {
            a += ["-chardev", "socket,id=chrtpm,path=\(sockets.tpm.path)",
                  "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
                  // ppi=off on Arm: the PPI RAM region is smaller than a 16K host page, which HVF refuses to map.
                  // With 3D there is no ppi option to pass: the runtime's QEMU has no `ppi` property on
                  // tpm-tis-device (it would refuse to start), so the option is left out.
                  "-device", arch == .aarch64 ? (threeD ? "tpm-tis-device,tpmdev=tpm0" : "tpm-tis-device,tpmdev=tpm0,ppi=off")
                                              : "tpm-tis,tpmdev=tpm0"]
        }

        a += hostChannels(config: config, bundle: bundle, sockets: sockets)
        // Windows keeps the RTC in local time, everything else in UTC.
        a += ["-rtc", windows ? "base=localtime" : "base=utc"]
        if let state = options.incomingState {
            a += ["-incoming", "file:\(state.path)"]
        }
        return a
    }

    /// The `-netdev` value for the adapter `net0`, or nil without a network.
    static func networkBackend(config: VMConfig, options: Options) -> String? {
        guard config.network.isConnected else { return nil }
        if let netdev = options.netdev { return "\(netdev),id=net0" }
        guard config.network.mode != .gateway else { return nil } // never QEMU's network instead of a gateway
        var fwd = config.network.mode == .hostOnly ? ",restrict=on" : ""
        fwd += options.agentTCPPort.map { ",hostfwd=tcp:127.0.0.1:\($0)-:\(agentGuestTCPPort)" } ?? ""
        // validate() rejects these; never splice an unchecked address into the option string.
        for f in config.network.portForwards where VMConfig.PortForward.isListenAddress(f.hostAddress) {
            fwd += ",hostfwd=\(f.proto.rawValue):\(f.hostAddress):\(f.hostPort)-:\(f.guestPort)"
        }
        fwd += options.sshPort.map { ",hostfwd=tcp:127.0.0.1:\($0)-:22" } ?? ""
        // QEMU option values escape commas by doubling them.
        fwd += options.smbCommand.map {
            ",guestfwd=tcp:\(SambaServer.guestAddress):445-cmd:\($0.replacingOccurrences(of: ",", with: ",,"))"
        } ?? ""
        return "user,id=net0\(fwd)"
    }

    /// Serial console, GDB stub and control sockets: the same on every machine.
    static func hostChannels(config: VMConfig, bundle: VMBundle, sockets: QEMUSockets) -> [String] {
        // The first UART (PL011 on aarch64 virt, COM1 on q35, the modem port on mac99), on a socket for
        // `vitrinectl console` and copied to console.log.
        var a = ["-chardev", "socket,id=ser0,path=\(sockets.serial.path),server=on,wait=off,logfile=\(qemuEscape(bundle.consoleLogURL.path)),logappend=on",
                 "-serial", "chardev:ser0"]
        // GDB remote stub for kernel debugging, on loopback only.
        if let port = config.features.gdbPort { a += ["-gdb", "tcp:127.0.0.1:\(port)"] }
        // Control plane.
        a += ["-qmp", "unix:\(sockets.qmp.path),server=on,wait=off"]
        a += ["-qmp", "unix:\(sockets.qmpTools.path),server=on,wait=off"]
        return a
    }
}

/// Escapes a value for QEMU's comma-separated option syntax (a literal comma is written twice).
func qemuEscape(_ value: String) -> String { value.replacingOccurrences(of: ",", with: ",,") }
