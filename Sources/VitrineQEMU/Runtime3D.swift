import Foundation
import VitrineCore

/// The separately downloaded 3D runtime (patched QEMU, virglrenderer, ANGLE, MoltenVK, DXMT).
/// It is GPL/third-party code kept outside the app bundle and always run as a child process.
public struct Runtime3D: Sendable, Equatable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public static let version = "0.1.1"
    /// SHA-256 of the release archive (from the build script's manifest).
    public static let archiveSHA256 = "92d136eb5755bdbda2fda7f747f7030e65af67aef1a3c3ceda0d60a0b5b980b6"
    public static let downloadURL = URL(string:
        "https://github.com/cioufong/vitrine/releases/download/runtime3d-\(version)/vitrine-runtime3d-\(version)-arm64.tar.gz")!

    /// Marker written after the archive is fully installed.
    public static let completeMarker = ".complete"

    public static func installDirectory(base: URL = defaultInstallBase) -> URL {
        base.appendingPathComponent(version)
    }

    public static var defaultInstallBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Vitrine/Runtime3D", isDirectory: true)
    }

    /// `VITRINE_QEMU3D_PREFIX` if set (a developer's build; no marker needed; invalid means `nil`), else the installed copy
    /// (which must carry the `.complete` marker). `nil` when neither holds a runnable QEMU.
    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              installBase: URL = defaultInstallBase) -> Runtime3D? {
        if let prefix = environment["VITRINE_QEMU3D_PREFIX"], !prefix.isEmpty {
            let r = Runtime3D(root: URL(fileURLWithPath: prefix, isDirectory: true))
            // A set override is a deliberate choice: never fall back to the installed copy.
            return r.hasQEMU ? r : nil
        }
        let dir = installDirectory(base: installBase)
        let r = Runtime3D(root: dir)
        let marker = dir.appendingPathComponent(completeMarker).path
        return r.hasQEMU && FileManager.default.fileExists(atPath: marker) ? r : nil
    }

    private var hasQEMU: Bool { FileManager.default.isExecutableFile(atPath: qemu.path) }

    public var qemu: URL { root.appendingPathComponent("bin/qemu-system-aarch64") }
    public var renderServer: URL { root.appendingPathComponent("bin/virgl_render_server") }
    public var frameworks: URL { root.appendingPathComponent("Frameworks") }
    public var moltenVKICD: URL { root.appendingPathComponent("share/vulkan/icd.d/MoltenVK_icd.json") }
    public var dxmtNative: URL {
        root.appendingPathComponent("Frameworks/dxmt-native.framework/Versions/A/dxmt-native")
    }

    /// `base` plus what the runtime needs; the NPT (DXMT) variables only for Windows guests.
    /// `logDirectory`: where DXMT writes its log (`_dxmt.log`); nil turns it off. Unset, DXMT would
    /// write it into the working directory.
    public func processEnvironment(guest: VMConfig.GuestOS, base: [String: String],
                                   logDirectory: URL? = nil) -> [String: String] {
        var env = base
        env["ANGLE_DEFAULT_PLATFORM"] = "metal"
        env["VK_DRIVER_FILES"] = moltenVKICD.path
        // The virglrenderer fork otherwise execs a render server at a path baked in at build time.
        env["RENDER_SERVER_EXEC_PATH"] = renderServer.path
        if guest == .windows {
            env["NPT_BACKEND"] = "dxmt"
            for k in ["NPT_D3D11_LIBRARY_PATH", "NPT_D3D12_LIBRARY_PATH", "NPT_DXGI_LIBRARY_PATH"] {
                env[k] = dxmtNative.path
            }
            // A folder, with the slash: DXMT appends `<exe>_dxmt.log` to it.
            env["DXMT_LOG_PATH"] = logDirectory.map { $0.path.hasSuffix("/") ? $0.path : $0.path + "/" } ?? "none"
        }
        return env
    }
}
