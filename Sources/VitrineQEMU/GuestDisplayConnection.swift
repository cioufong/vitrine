import Foundation
import IOSurface
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import VitrineCore
import VitrineAgentProtocol

/// What a QEMU guest display connection offers the view, the app and vitrinectl: the VNC client
/// (`RFBClient`) and the SPICE client (`SPICEClient`, 3D VMs) both conform.
/// Callbacks are delivered on the main queue.
public protocol GuestDisplayConnection: AnyObject, Sendable {
    /// The surface to display; it can be nil (not scanned out yet) or stale while a resize is in flight.
    var currentSurface: IOSurface? { get }
    var width: Int { get }
    var height: Int { get }
    /// The surface's row 0 is the bottom of the screen (an OpenGL scanout); the view flips it.
    var flipped: Bool { get }
    /// The guest display can follow the view's size (`requestDesktopSize`).
    var supportsResize: Bool { get }
    var onFrame: ((Rect) -> Void)? { get set }
    var onResize: ((Int, Int) -> Void)? { get set }
    var onSessionError: ((Error) -> Void)? { get set }
    func requestDesktopSize(width: Int, height: Int)
    /// Pointer in surface pixels with an RFB-style button mask (bits 0–2 left/middle/right, 3–6 wheel).
    func pointer(x: Int, y: Int, buttons: UInt8)
    func key(macKeyCode: UInt16, down: Bool, keysym: UInt32)
    /// Writes the current surface as PNG (top row first) and returns its size.
    func writePNG(to url: URL) throws -> (Int, Int)
    func close()
}

/// Encodes an IOSurface as PNG, top row first (`flipped` surfaces store the bottom row first).
/// 'BGRA' (QEMU's XRGB8888/ARGB8888 scanouts and the VNC client) or 'RGBA' (QEMU's gl=es scanouts);
/// the alpha byte is ignored.
func writeSurfacePNG(_ surface: IOSurface, flipped: Bool, to url: URL) throws -> (Int, Int) {
    let info: CGBitmapInfo
    switch surface.pixelFormat {
    case 0x4247_5241:   // 'BGRA'
        info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    case 0x5247_4241:   // 'RGBA'
        info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    case let f:
        throw VitrineError.unsupported("screenshot of a display surface in pixel format \(String(format: "0x%08x", f))")
    }
    guard surface.lock(options: .readOnly, seed: nil) == kIOReturnSuccess else {
        throw VitrineError.io("cannot read the display surface")
    }
    let w = surface.width, h = surface.height, bpr = surface.bytesPerRow
    guard w > 0, h > 0, bpr >= w * 4 else {
        surface.unlock(options: .readOnly, seed: nil)
        throw VitrineError.io("unexpected display surface layout (\(w)x\(h), \(bpr) bytes per row)")
    }
    var pixels = Data(count: w * h * 4)
    pixels.withUnsafeMutableBytes { dst in
        for row in 0..<h {
            memcpy(dst.baseAddress! + row * w * 4, surface.baseAddress + (flipped ? h - 1 - row : row) * bpr, w * 4)
        }
    }
    surface.unlock(options: .readOnly, seed: nil)
    guard let provider = CGDataProvider(data: pixels as CFData),
          let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info, provider: provider,
                              decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw VitrineError.io("cannot encode the screenshot")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw VitrineError.io("cannot write \(url.path)") }
    return (w, h)
}

extension RFBClient: GuestDisplayConnection {
    public var flipped: Bool { false }

    public func writePNG(to url: URL) throws -> (Int, Int) {
        guard let surface = currentSurface else { throw VitrineError.backend("the display has no surface yet") }
        return try writeSurfacePNG(surface, flipped: false, to: url)
    }
}

extension SPICEClient: GuestDisplayConnection {}
