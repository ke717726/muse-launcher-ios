import SwiftUI

/// Liquid Glass (iOS 26+) styling with a material fallback for
/// iOS 17–25 and for users who turn the effect off in Settings.
///
/// Every glass API in the app goes through this file so the
/// `#available(iOS 26, *)` checks live in exactly one place.
/// The system Reduce Transparency accessibility setting always
/// wins over the in-app preference and forces the solid
/// fallback. The
/// deployment target stays iOS 17; building requires the iOS 26 SDK
/// (CI runs on the macos-26 runner with Xcode 26).
enum LiquidGlass {
    /// Clamps a caller-supplied glass metric (corner radius,
    /// container spacing) to a finite, renderable range: a
    /// NaN/infinite/huge value from a computed layout must not
    /// reach `glassEffect` or the fallback shape, where it can
    /// trap or force pathological offscreen rendering.
    static func clampedMetric(
        _ value: CGFloat, fallback: CGFloat = 16
    ) -> CGFloat {
        value.isFinite ? min(max(value, 0), 512) : fallback
    }

    /// Clamps an opacity to 0...1 (non-finite -> fallback).
    static func clampedOpacity(
        _ value: Double, fallback: Double = 0.16
    ) -> Double {
        value.isFinite ? min(max(value, 0), 1) : fallback
    }

    /// Whether this OS provides the Liquid Glass APIs at all.
    static var isSupported: Bool {
        if #available(iOS 26, *) {
            return true
        }
        return false
    }
}

private struct LiquidGlassEnabledKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// User preference from Settings (default on). Only takes effect
    /// on iOS 26+; older systems always render the material fallback.
    var liquidGlassEnabled: Bool {
        get { self[LiquidGlassEnabledKey.self] }
        set { self[LiquidGlassEnabledKey.self] = newValue }
    }
}

// MARK: - Surfaces

/// Shape variants for glass surfaces, mapped to the matching
/// fallback material shape on older systems. Each case is
/// rendered with its concrete shape type (see
/// GlassSurfaceModifier): no `AnyShape` type erasure on
/// either path, so the iOS 17 fallback never goes through
/// the erased-shape layout/render path.
enum GlassSurfaceShape {
    case roundedRect(cornerRadius: CGFloat)
    case capsule
    case circle
}

private struct GlassSurfaceModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var shape: GlassSurfaceShape
    var tint: Color?
    var interactive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        // Concrete shape per case on both paths: the iOS 17
        // fallback in particular must not route through
        // AnyShape, whose erased layout path is one of the
        // suspected launch/render crash surfaces on 17.x.
        switch shape {
        case .roundedRect(let cornerRadius):
            surface(
                content,
                shape: RoundedRectangle(
                    cornerRadius: LiquidGlass.clampedMetric(cornerRadius),
                    style: .continuous
                )
            )
        case .capsule:
            surface(content, shape: Capsule())
        case .circle:
            surface(content, shape: Circle())
        }
    }

    @ViewBuilder
    private func surface<S: Shape>(
        _ content: Content, shape: S
    ) -> some View {
        if glassEnabled, !reduceTransparency, #available(iOS 26, *) {
            content.glassEffect(glass, in: shape)
        } else {
            // iOS 17 fallback: solid fill + hairline stroke, no
            // shadow. A radius-8 shadow over the constantly
            // repainting WKWebView forces offscreen rendering for
            // every capsule/banner on every frame (sheet
            // presentation, account-bar scroll); the stroke keeps
            // the surface legible without it.
            content
                .background {
                    ZStack {
                        shape.fill(LegacySurface.fill)
                        if let tint {
                            shape.fill(tint.opacity(LiquidGlass.clampedOpacity(0.16)))
                        }
                    }
                }
                .overlay {
                    shape.stroke(
                        Color.primary.opacity(LiquidGlass.clampedOpacity(0.08)),
                        lineWidth: 0.5
                    )
                }
        }
    }

    @available(iOS 26, *)
    private var glass: Glass {
        var glass = Glass.regular
        if let tint {
            glass = glass.tint(tint)
        }
        if interactive {
            glass = glass.interactive()
        }
        return glass
    }
}

extension View {
    /// Glass card surface (rounded rectangle), material on fallback.
    func glassSurface(
        cornerRadius: CGFloat = 16,
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(GlassSurfaceModifier(
            shape: .roundedRect(cornerRadius: cornerRadius),
            tint: tint,
            interactive: interactive
        ))
    }

    /// Glass capsule surface (bars, banners, pills).
    func glassCapsule(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(GlassSurfaceModifier(
            shape: .capsule,
            tint: tint,
            interactive: interactive
        ))
    }

}

// MARK: - Container + morph identity

/// Wraps a group of glass elements so nearby shapes blend and
/// morph into each other (iOS 26 `GlassEffectContainer`). On the
/// fallback path it is a transparent pass-through.
struct GlassContainer<Content: View>: View {
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var spacing: CGFloat?
    @ViewBuilder var content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if glassEnabled, !reduceTransparency, #available(iOS 26, *) {
            GlassEffectContainer(
                spacing: spacing.flatMap {
                    $0.isFinite
                        ? LiquidGlass.clampedMetric($0) : nil
                }
            ) {
                content
            }
        } else {
            content
        }
    }
}

// MARK: - Selection pill

/// Selected-item pill for the account bar: tinted interactive glass
/// that morphs between items on iOS 26; on the fallback path a
/// plain tinted capsule with no matched-geometry morphing (that
/// animation path is a suspected iOS 17 crash/hitch surface in
/// the scrolling account bar, and the bar's scroll ease already
/// animates the selection change).
private struct GlassSelectionPillModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var isSelected: Bool
    var tint: Color
    var namespace: Namespace.ID

    func body(content: Content) -> some View {
        if glassEnabled, !reduceTransparency, #available(iOS 26, *) {
            if isSelected {
                content
                    .glassEffect(
                        .regular.tint(tint.opacity(LiquidGlass.clampedOpacity(0.38))).interactive(),
                        in: Capsule()
                    )
                    .glassEffectID("accountSelection", in: namespace)
            } else {
                content
            }
        } else {
            content.background {
                if isSelected {
                    Capsule()
                        .fill(tint.opacity(LiquidGlass.clampedOpacity(0.18)))
                        .overlay {
                            Capsule().strokeBorder(tint.opacity(LiquidGlass.clampedOpacity(0.45)), lineWidth: 1)
                        }
                        .transition(.opacity)
                }
            }
        }
    }
}

extension View {
    func glassSelectionPill(
        isSelected: Bool,
        tint: Color,
        in namespace: Namespace.ID
    ) -> some View {
        modifier(GlassSelectionPillModifier(
            isSelected: isSelected,
            tint: tint,
            namespace: namespace
        ))
    }
}

// MARK: - Button styles

private struct GlassButtonModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var prominent: Bool

    func body(content: Content) -> some View {
        if glassEnabled, !reduceTransparency, #available(iOS 26, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else if prominent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

private struct GlassIconButtonModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if glassEnabled, !reduceTransparency, #available(iOS 26, *) {
            content.buttonStyle(.glass)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
        }
    }
}

extension View {
    /// Primary action button: `.glassProminent` on iOS 26,
    /// `.borderedProminent` otherwise.
    func glassProminentButton() -> some View {
        modifier(GlassButtonModifier(prominent: true))
    }


    /// Circular icon button for toolbars: glass circle on iOS 26,
    /// bordered circle otherwise.
    func glassIconButton() -> some View {
        modifier(GlassIconButtonModifier())
    }
}
