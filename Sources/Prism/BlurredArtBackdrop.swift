#if canImport(AppKit)
import SwiftUI
import AppKit
import CoreImage
import QuartzCore

/// The cover art as a slowly drifting wash of colour behind locked-mode lyrics.
///
/// Built to stay out of the trap that cost the equalizer a quarter of the CPU:
///
/// * The blur is done **once per artwork**, on a 256px copy, and cached. A
///   full-screen `.blur` in SwiftUI would recompute a gaussian every frame.
/// * The drift is a `CABasicAnimation` on a plain layer, not a SwiftUI
///   animation. SwiftUI's `repeatForever` still ticks on the main thread every
///   frame; a Core Animation transform runs on the render server and costs the
///   app nothing once it has been added.
struct BlurredArtBackdrop: NSViewRepresentable {
    let url: String?
    /// Whether the wash drifts. Still while nothing plays.
    var moving = true

    func makeNSView(context: Context) -> DriftView { DriftView() }

    func updateNSView(_ view: DriftView, context: Context) {
        view.show(url)
        view.moving = moving
    }

    final class DriftView: NSView {
        private let image = CALayer()
        private var shown: String?
        private var loading: Task<Void, Never>?
        private var timer: Timer?
        private var occlusion: NSObjectProtocol?
        /// Where in its 52-second there-and-back the drift has got to.
        private var drifted = 0.0
        private var steppedAt: CFTimeInterval = 0

        var moving = true { didSet { if moving != oldValue { retime() } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
            image.contentsGravity = .resizeAspectFill
            image.opacity = 0
            image.actions = ["transform": NSNull()]
            layer?.addSublayer(image)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func layout() {
            super.layout()
            // Oversized so the drift never reveals an edge.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            image.transform = CATransform3DIdentity
            image.frame = bounds.insetBy(dx: -bounds.width * 0.18, dy: -bounds.height * 0.18)
            CATransaction.commit()
            step(advance: false)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
            occlusion = nil
            if let window {
                occlusion = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.retime() }
                }
            }
            retime()
        }

        func show(_ url: String?) {
            guard url != shown else { return }
            shown = url
            loading?.cancel()
            loading = Task { @MainActor [weak self] in
                let blurred = await BlurCache.shared.image(for: url)
                guard let self, !Task.isCancelled, self.shown == url else { return }
                self.present(blurred)
            }
        }

        private func present(_ cg: CGImage?) {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = image.presentation()?.opacity ?? image.opacity
            fade.toValue = cg == nil ? 0 : 1
            fade.duration = 0.9
            image.contents = cg
            image.opacity = cg == nil ? 0 : 1
            image.add(fade, forKey: "fade")
            retime()
        }

        /// The drift is stepped ten times a second rather than run as an
        /// animation. It moves about a point a second, so the steps cannot
        /// be seen — but an animation is drawn at the display's rate, and in
        /// a display-sized window that is sixty frames a second composited
        /// for a picture that has barely moved. Stopped while nothing plays,
        /// or with the window covered.
        private func retime() {
            let wanted = moving && image.contents != nil
                && window?.occlusionState.contains(.visible) == true
            guard wanted else {
                timer?.invalidate()
                timer = nil
                return
            }
            guard timer == nil else { return }
            steppedAt = CACurrentMediaTime()
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.step(advance: true) }
            }
            t.tolerance = 0.02
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        private func step(advance: Bool) {
            let now = CACurrentMediaTime()
            if advance { drifted += min(now - steppedAt, 0.5) }
            steppedAt = now
            // Out for 26 seconds and back for 26, easing at each end.
            let p = drifted.truncatingRemainder(dividingBy: 52) / 26
            let u = p <= 1 ? p : 2 - p
            let eased = u * u * (3 - 2 * u)
            let scale = 1 + 0.12 * eased
            let slide = (-0.04 + 0.08 * eased) * bounds.width
            image.transform = CATransform3DTranslate(CATransform3DMakeScale(scale, scale, 1),
                                                     slide / scale, 0, 0)
        }
    }
}

/// Blurred, darkened copies of artwork, made once each.
actor BlurCache {
    static let shared = BlurCache()

    private var store: [String: CGImage] = [:]
    private let context = CIContext(options: [.cacheIntermediates: false])

    func image(for url: String?) async -> CGImage? {
        guard let url, let parsed = URL(string: url) else { return nil }
        if let hit = store[url] { return hit }
        guard let (data, _) = try? await URLSession.shared.data(from: parsed),
              let source = CIImage(data: data) else { return nil }

        // Work on a small copy: at 256px a 22px blur already reads as pure
        // colour, and it is a small fraction of the cost of blurring full size.
        let scale = 256 / max(source.extent.width, source.extent.height, 1)
        let small = source.transformed(by: .init(scaleX: scale, y: scale))
        let blurred = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 22)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.35,
                kCIInputBrightnessKey: -0.18,
                kCIInputContrastKey: 1.05
            ])
            .cropped(to: small.extent)

        guard let made = context.createCGImage(blurred, from: blurred.extent) else { return nil }
        let cg = Self.darkenedForWhiteText(made) ?? made
        store[url] = cg
        return cg
    }

    /// Everything drawn over this is white — every lyric style, the clock,
    /// the song's title. A pale cover blurred to a pale wash took the words
    /// with it: measured on a white cover, white letters over a wash of
    /// about 0.8 grey. So a light wash is dimmed until white reads on it,
    /// judged both on average and on its brightest stretches, since a line
    /// of lyrics can land on either. A dark cover is left as it was.
    static func darkenedForWhiteText(_ image: CGImage) -> CGImage? {
        let (mean, bright) = luminance(of: image)
        let k = min(1, meanLimit / max(mean, 0.001), brightLimit / max(bright, 0.001))
        guard k < 0.98 else { return nil }
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let all = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.draw(image, in: all)
        // Black over it at 1 − k scales every pixel's value by k.
        ctx.setFillColor(CGColor(gray: 0, alpha: 1 - k))
        ctx.fill(all)
        return ctx.makeImage()
    }

    /// The most a wash may average, and the most its brightest tenth may
    /// reach, in sRGB luma. At 0.38 white text still has about 7:1 contrast.
    static let meanLimit = 0.30, brightLimit = 0.38

    /// Average luma, and the luma nine-tenths of the way up, of `image` as
    /// sRGB — measured on a 48px copy, which is plenty for a blur.
    static func luminance(of image: CGImage) -> (mean: Double, bright: Double) {
        let side = 48
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return (0, 0) }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let px = data.bindMemory(to: UInt8.self, capacity: side * side * 4)
        var lumas: [Double] = []
        lumas.reserveCapacity(side * side)
        for i in 0..<(side * side) {
            let r = Double(px[i * 4]), g = Double(px[i * 4 + 1]), b = Double(px[i * 4 + 2])
            lumas.append((0.2126 * r + 0.7152 * g + 0.0722 * b) / 255)
        }
        lumas.sort()
        let mean = lumas.reduce(0, +) / Double(lumas.count)
        return (mean, lumas[Int(Double(lumas.count - 1) * 0.9)])
    }
}
#endif
