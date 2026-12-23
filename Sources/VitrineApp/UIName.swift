import Foundation

/// Names in the interface that other texts send the user to ("Configuration ▸ Options"). The tabs and panes of the
/// Configuration window have theirs in `ConfigTab` and `HardwareItem`. The tests compare both with those texts.
enum UIName {
    case configuration, devicesMenu, shareClipboard, startWithVitrine, attachUSBImage, basicDisplay, acceleration3D

    func text(bundle: Bundle = .main) -> String {
        switch self {
        case .configuration: return String(localized: "Configuration", bundle: bundle)
        case .devicesMenu: return String(localized: "Devices", bundle: bundle)
        case .shareClipboard: return String(localized: "Share clipboard", bundle: bundle)
        case .startWithVitrine: return String(localized: "Start when Vitrine opens", bundle: bundle)
        case .attachUSBImage: return String(localized: "Attach Disk Image as USB Drive…", bundle: bundle)
        case .basicDisplay: return String(localized: "Basic display", bundle: bundle)
        case .acceleration3D: return String(localized: "3D acceleration", bundle: bundle)
        }
    }
}
