import AppKit
import SwiftUI

/// Within-window backdrop blur (frosted glass): it blurs only what is behind the view (the
/// wallpaper layer), so the terminal text drawn on top of it stays sharp. Used for the
/// background of inactive panes (the spec distinguishes focus by frosting).
struct VisualEffectBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .withinWindow
        view.material = .hudWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Hardware within-window Gaussian blur backdrop for overlay panels (agent picker, main menu,
/// keybinding cheat sheet, wallpaper picker, theme bar). Uses `NSVisualEffectView`'s compositor
/// backdrop so Metal terminal surfaces and WKWebViews behind the panel blur smoothly at native
/// frame rates, while adjusting the Gaussian blur radius to match `strength` (0–1 → 0–30pt).
final class OverlayBackdropNSView: NSVisualEffectView {
    static let maxBlurRadius: CGFloat = 30.0
    private static let tintLayerNames: Set<String> = ["fill", "tone", "Chameleon"]

    private(set) var blurStrength: Double = 0.2

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        blendingMode = .withinWindow
        material = .hudWindow
        state = .active
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Never intercept clicks, hover tracking, or scroll events intended for overlay rows.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        applyBlur()
    }

    override func updateLayer() {
        super.updateLayer()
        applyBlur()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyBlur()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBlur()
    }

    func updateBlur(strength: Double) {
        blurStrength = min(max(strength, 0), 1)
        applyBlur()
    }

    /// Reads back the current `gaussianBlur` input radius if exposed on the backdrop sublayer
    /// (used by unit tests to verify the radius mapping).
    func appliedGaussianBlurRadius() -> CGFloat? {
        guard let root = layer else { return nil }
        return Self.findGaussianBlurRadius(in: root)
    }

    private func applyBlur() {
        let clamped = min(max(blurStrength, 0), 1)
        let radius = OverlayBackdropBlur.blurRadius(forStrength: clamped)
        guard let root = layer else {
            alphaValue = CGFloat(clamped)
            return
        }
        if Self.applyGaussianBlurRadius(radius, in: root) {
            Self.hideTintSublayers(in: root)
            alphaValue = 1.0
        } else {
            // Graceful fallback if a future macOS renames internal visual-effect sublayers.
            alphaValue = CGFloat(clamped)
        }
    }

    @discardableResult
    private static func applyGaussianBlurRadius(_ radius: CGFloat, in layer: CALayer) -> Bool {
        var applied = false
        if let filters = layer.filters {
            for filter in filters where String(describing: filter).contains("gaussianBlur") {
                layer.setValue(radius, forKeyPath: "filters.gaussianBlur.inputRadius")
                applied = true
            }
        }
        for sub in layer.sublayers ?? [] {
            if applyGaussianBlurRadius(radius, in: sub) { applied = true }
        }
        return applied
    }

    private static func hideTintSublayers(in layer: CALayer) {
        for sub in layer.sublayers ?? [] {
            if let name = sub.name, tintLayerNames.contains(name) {
                sub.isHidden = true
            } else {
                hideTintSublayers(in: sub)
            }
        }
    }

    private static func findGaussianBlurRadius(in layer: CALayer) -> CGFloat? {
        if let filters = layer.filters {
            for filter in filters where String(describing: filter).contains("gaussianBlur") {
                if let number = layer.value(forKeyPath: "filters.gaussianBlur.inputRadius") as? NSNumber {
                    return CGFloat(number.doubleValue)
                }
            }
        }
        for sub in layer.sublayers ?? [] {
            if let found = findGaussianBlurRadius(in: sub) { return found }
        }
        return nil
    }
}

struct OverlayBackdropBlur: NSViewRepresentable {
    let strength: Double

    static func blurRadius(forStrength strength: Double) -> CGFloat {
        CGFloat(min(max(strength, 0), 1)) * OverlayBackdropNSView.maxBlurRadius
    }

    func makeNSView(context: Context) -> OverlayBackdropNSView {
        let view = OverlayBackdropNSView()
        view.updateBlur(strength: strength)
        return view
    }

    func updateNSView(_ nsView: OverlayBackdropNSView, context: Context) {
        nsView.updateBlur(strength: strength)
    }
}

/// Shared background for centered floating overlay panels: hardware Gaussian blur backdrop
/// (when `[appearance] overlay-blur > 0` and transparency is enabled) under a theme-tinted fill.
struct OverlayPanelBackground: View {
    @EnvironmentObject var theme: ThemeManager
    var baseOpacity: Double = 0.95

    var body: some View {
        ZStack {
            if theme.effectiveOverlayBlur > 0 {
                OverlayBackdropBlur(strength: theme.effectiveOverlayBlur)
            }
            theme.background.opacity(theme.overlayFillOpacity(base: baseOpacity))
        }
    }
}
