import SwiftUI
import VitrineCore
import VitrineVZ

/// USB devices of the Mac (check = attached to this VM), disk images attached as USB drives, and
/// "Attach Disk Image…"; for old Macs the disc drive and the images. Used in the Devices menu and the VM window toolbar.
struct USBMenuItems: View {
    @EnvironmentObject var model: AppModel
    let bundle: VMBundle
    @ObservedObject var controller: VirtualMachineController

    var body: some View {
        // An isolated VM gets none.
        let running = (controller.state == .running || controller.state == .paused) && !controller.config.features.isolated
        let attached = controller.usbAttachments
        let isOldMac = controller.config.guestOS == .oldMac
        let hostDevices = isOldMac ? [] : HostUSB.devices()
        if isOldMac {
            Section("Disc Drive") { DiscMenuItems(bundle: bundle, controller: controller) }
        } else {
            Section("USB Devices of This Mac") {
                if hostDevices.isEmpty { Text("No USB devices connected") }
                ForEach(hostDevices) { d in
                    let item = attached.first { $0.attachment == .host(d) }
                    Toggle(d.displayName, isOn: Binding(
                        get: { item != nil },
                        set: { on in
                            if on { model.attachUSB(bundle, .host(d)) } else if let item { model.detachUSB(bundle, id: item.id) }
                        }))
                    .disabled(!running)
                }
            }
        }
        Section("USB Drives") {
            ForEach(attached.filter { if case .image = $0.attachment { return true } else { return false } }) { a in
                Button("Eject \(a.attachment.localizedLabel)") { model.detachUSB(bundle, id: a.id) }
            }
            Button(UIName.attachUSBImage.text()) { model.attachUSBImage(bundle) }
                .disabled(!running)
        }
    }
}
