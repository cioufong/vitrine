import Foundation
import CryptoKit
import VitrineCore
import VitrineQEMU

/// Downloads and installs the separately distributed 3D runtime. A runtime becomes locatable only
/// when `.complete` exists, and that marker is written last, after the verified archive has been
/// extracted and renamed into place.
public enum Runtime3DInstaller {
    public static func ensureInstalled(from url: URL = Runtime3D.downloadURL,
                                       sha256: String = Runtime3D.archiveSHA256,
                                       into dir: URL = Runtime3D.installDirectory(),
                                       environment: [String: String] = ProcessInfo.processInfo.environment,
                                       progress: @escaping @Sendable (Double) -> Void) async throws -> Runtime3D {
        guard dir.lastPathComponent == Runtime3D.version else {
            throw VitrineError.io("the 3D runtime must be installed into a directory named \(Runtime3D.version)")
        }
        let base = dir.deletingLastPathComponent()
        if let found = Runtime3D.locate(environment: environment, installBase: base) { return found }
        if let prefix = environment["VITRINE_QEMU3D_PREFIX"], !prefix.isEmpty {
            // A deliberate override never falls back to (or replaces) the downloaded copy.
            throw VitrineError.io("VITRINE_QEMU3D_PREFIX points at \(prefix), which has no bin/qemu-system-aarch64; unset it to use the downloaded runtime")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try await InstallLock.acquire(in: base)
        defer { lock.release() }
        // Another caller may have finished while we waited.
        if let found = Runtime3D.locate(environment: environment, installBase: base) { return found }

        // Marked complete yet not runnable: refuse now, before downloading anything.
        if fm.fileExists(atPath: dir.appendingPathComponent(Runtime3D.completeMarker).path) {
            throw VitrineError.io("the installed 3D runtime is marked complete but bin/qemu-system-aarch64 is missing or not executable; remove \(dir.path) and try again")
        }

        let part = base.appendingPathComponent("\(Runtime3D.version).tar.gz.part")
        let want = sha256.lowercased()
        // A kill during hashing or extraction leaves a complete .part; a resumed request would get HTTP 416.
        var verified = fm.fileExists(atPath: part.path) && ((try? sha256Hex(of: part)) == want)
        if verified {
            progress(1)
        } else {
            do {
                if url.isFileURL {
                    // The resumable downloader speaks HTTP only; a local archive is simply copied
                    // (aside first, so a failed copy leaves an existing partial alone).
                    let aside = part.appendingPathExtension("copy")
                    try? fm.removeItem(at: aside)
                    try fm.copyItem(at: url, to: aside)
                    try? fm.removeItem(at: part)
                    try fm.moveItem(at: aside, to: part)
                    progress(1)
                } else {
                    try await ResumableDownloader(remote: url, partial: part, progress: { f, _, _ in progress(f) }).run()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch VitrineError.cancelled {
                throw VitrineError.cancelled
            } catch let e as URLError where e.code == .cancelled {
                throw e
            } catch {
                // The partial stays for the next attempt to resume.
                throw VitrineError.io("couldn't download the 3D runtime: \(error.localizedDescription); try again")
            }
        }
        // From here on the file is either installed or known bad: never keep it.
        defer {
            try? fm.removeItem(at: part)
            try? fm.removeItem(at: part.appendingPathExtension("http.json"))
        }
        if !verified { verified = try sha256Hex(of: part) == want }
        guard verified else {
            throw VitrineError.io("the 3D runtime download is damaged (checksum mismatch); try again")
        }

        let tmp = URL(fileURLWithPath: dir.path + ".tmp", isDirectory: true)
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        do {
            try extract(part, into: tmp)
            let q = tmp.appendingPathComponent("bin/qemu-system-aarch64").path
            guard fm.isExecutableFile(atPath: q) else {
                throw VitrineError.io("the 3D runtime archive is incomplete; try again")
            }
            // An earlier interrupted install (no marker) must not survive into the new directory.
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
            try fm.moveItem(at: tmp, to: dir)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        guard fm.createFile(atPath: dir.appendingPathComponent(Runtime3D.completeMarker).path, contents: Data()) else {
            throw VitrineError.io("cannot finish installing the 3D runtime")
        }

        // Only sibling directories of other versions; nothing else in the base is touched.
        let siblings = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for s in siblings where s.lastPathComponent != Runtime3D.version
            && isVersionName(s.lastPathComponent)
            && ((try? s.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) {
            try? fm.removeItem(at: s)
        }
        return Runtime3D(root: dir)
    }

    /// Digits and dots only (e.g. "0.0.9"): the names this installer itself creates.
    private static func isVersionName(_ name: String) -> Bool {
        !name.isEmpty && name.contains(where: \.isNumber) && name.allSatisfy { $0.isASCII && ($0.isNumber || $0 == ".") }
    }

    private static func sha256Hex(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func extract(_ archive: URL, into dir: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-xzf", archive.path, "-C", dir.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw VitrineError.io("the 3D runtime archive could not be extracted; try again")
        }
    }
}

/// An flock on a file in the install base: serializes installs across tasks and processes.
private final class InstallLock {
    private var fd: Int32
    private init(fd: Int32) { self.fd = fd }
    static func acquire(in base: URL) async throws -> InstallLock {
        let fd = open(base.appendingPathComponent(".runtime3d.lock").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw VitrineError.io("cannot open the 3D runtime install lock") }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { close(fd); throw VitrineError.io("cannot lock the 3D runtime install") }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { close(fd); throw error }
        }
        return InstallLock(fd: fd)
    }
    func release() { if fd >= 0 { close(fd); fd = -1 } }
    deinit { release() }
}
