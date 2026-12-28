import Foundation

/// Where this build keeps its helper executables and packaged files: inside Vitrine.app, or in a
/// development checkout next to the binary SwiftPM built (`.build/<config>/`) and in `dist/`.
public enum BuildLayout {
    /// A helper executable: an auxiliary executable of the app bundle, the running binary itself,
    /// or (development builds) a binary next to it.
    public static func executable(named name: String) -> URL? {
        let fm = FileManager.default
        if let url = Bundle.main.url(forAuxiliaryExecutable: name), fm.isExecutableFile(atPath: url.path) { return url }
        guard let exe = Bundle.main.executableURL else { return nil }
        if exe.lastPathComponent == name { return exe }
        let sibling = exe.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent(name)
        return fm.isExecutableFile(atPath: sibling.path) ? sibling : nil
    }

    /// Where packaged guest agents are looked for, in order: the app's Resources, the running
    /// binary's directory, then `dist` in that directory and its parents (a development checkout:
    /// <repo>/dist relative to .build/…/debug/vitrinectl).
    public static func distRoots() -> [URL] {
        distRoots(executable: Bundle.main.executableURL, resources: Bundle.main.resourceURL)
    }

    /// `executable` may be a symlink to the app's binary (Homebrew links vitrinectl into its `bin`).
    /// `Bundle.main` isn't the app then, so its Resources are found from the file the link points to.
    /// Never from `argv[0]`: for a command found in PATH that is a bare name, which would resolve
    /// in the current directory.
    static func distRoots(executable: URL?, resources: URL?) -> [URL] {
        var roots: [URL] = []
        if let resources { roots.append(resources) }
        guard let executable else { return roots }
        let exeDir = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = exeDir.deletingLastPathComponent()
        if exeDir.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents" {
            roots.append(contents.appendingPathComponent("Resources"))
        }
        roots.append(exeDir)
        var dir = exeDir
        for _ in 0..<6 { roots.append(dir.appendingPathComponent("dist")); dir = dir.deletingLastPathComponent() }
        return roots
    }

    /// The first `relativePath` under `distRoots()` that `isValid` accepts (by default: that exists).
    public static func distItem(_ relativePath: String,
                                where isValid: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL? {
        distRoots().map { $0.appendingPathComponent(relativePath) }.first(where: isValid)
    }
}
