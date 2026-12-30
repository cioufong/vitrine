import Foundation
import VitrineCore

/// The command line of an old Mac: a Power Mac G4 as QEMU emulates it. It shares almost nothing with the
/// UEFI machines of `build`.
extension QEMUArguments {
    /// QMP id of the disc drive, which is there without a disc too.
    static let discDrive = "cdrom0"

    /// The bus USB devices are plugged into.
    /// Whether this start is from the disc: asked for, or because nothing is installed yet. Never when resuming.
    static func oldMacStartsFromDisc(_ config: VMConfig, bundle: VMBundle, resume: Bool, requested: Bool) -> Bool {
        !resume && config.oldMacDisc(in: bundle) != nil && (requested || config.oldMacNeedsDisc(in: bundle))
    }

    static func usbBus(_ config: VMConfig) -> String { config.guestOS == .oldMac ? "ohci.0" : "xhci.0" }

    /// `disc` is what is in the drive (nil: nothing); `fromDisc` starts from it once.
    public static func buildOldMac(config: VMConfig, bundle: VMBundle, sockets: QEMUSockets, options: Options,
                                   disc: URL?, fromDisc: Bool) -> [String] {
        var a: [String] = ["-name", "guest=\(qemuEscape(config.name))", "-nodefaults", "-no-user-config"]
        // via=pmu: the machine these systems shut down and restart properly on. Its own USB controller has too few ports.
        a += ["-machine", "mac99,via=pmu,usb=off", "-accel", "tcg,tb-size=512", "-m", "\(config.memoryMiB)M"]
        a += ["-g", "\(config.display.widthPixels)x\(config.display.heightPixels)x32", "-device", "VGA,vgamem_mb=64",
              "-display", "none", "-vnc", "unix:\(sockets.vnc.path)"]

        // After the restart that ends an installation, `once` is over and the disk is next.
        a += ["-boot", fromDisc ? "order=c,once=d" : "order=c"]
        // format=raw throughout: with probing, a guest could write a qcow2 header that names a file of the Mac.
        for (i, disk) in config.disks.prefix(2).enumerated() {
            let ro = disk.readOnly ? ",readonly=on" : ""
            a += ["-drive", "id=disk\(i),if=none,format=raw,cache=writeback,discard=unmap,file=\(qemuEscape(bundle.resolve(disk.path).path))\(ro)",
                  "-device", "ide-hd,bus=ide.0,unit=\(i),drive=disk\(i)"]
        }
        if let disc {
            a += ["-drive", "id=cd0,if=none,media=cdrom,format=raw,readonly=on,file=\(qemuEscape(disc.path))"]
        }
        a += ["-device", "ide-cd,id=\(discDrive),bus=ide.1,unit=0\(disc == nil ? "" : ",drive=cd0")"]

        // Enough ports that QEMU never adds a hub, which would break suspending.
        let usb = usbBus(config)
        a += ["-device", "pci-ohci,id=ohci,num-ports=8", "-device", "usb-kbd,bus=\(usb)", "-device", "usb-tablet,bus=\(usb)"]

        let mac = VMConfig.NetworkConfig.isMACAddress(config.network.macAddress) ? ",mac=\(config.network.macAddress)" : ""
        if let netdev = networkBackend(config: config, options: options) {
            a += ["-netdev", netdev, "-device", "sungem,netdev=net0\(mac)"]
        }

        a += hostChannels(config: config, bundle: bundle, sockets: sockets)
        // Mac OS 9 keeps the clock in local time.
        a += ["-rtc", config.oldMacSystem == .os9 ? "base=localtime" : "base=utc"]
        if let state = options.incomingState { a += ["-incoming", "file:\(state.path)"] }
        return a
    }
}
