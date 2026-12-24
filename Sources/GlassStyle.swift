import SwiftUI

/// Liquid Glass (iOS 26+) styling with a material fallback for
/// iOS 17–25 and for users who turn the effect off in Settings.
///
/// Every glass API in the app goes through this file so the
/// `#available(iOS 26, *)` checks live in exactly one place. The
/// deployment target stays iOS 17; building requires the iOS 26 SDK
/// (CI runs on the macos-26 runner with Xcode 26).
enum LiquidGlass {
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
/// fallback material shape on older systems.
enum GlassSurfaceShape {
    case roundedRect(cornerRadius: CGFloat)
    case capsule
    case circle

    var fallbackShape: AnyShape {
        switch self {
        case .roundedRect(let cornerRadius):
            return AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        case .capsule:
            return AnyShape(Capsule())
        case .circle:
            return AnyShape(Circle())
        }
    }
}

private struct GlassSurfaceModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var shape: GlassSurfaceShape
    var tint: Color?
    var interactive: Bool

    func body(content: Content) -> some View {
        if glassEnabled, #available(iOS 26, *) {
            content.glassEffect(glass, in: glassShape)
        } else {
            // iOS 17 fallback: solid fill + hairline stroke, no
            // shadow. A radius-8 shadow over the constantly
            // repainting WKWebView forces offscreen rendering for
            // every capsule/banner on every frame (sheet
            // presentation, account-bar scroll); the stroke keeps
            // the surface legible without it. The AnyShape is
            // built once, not once per layer.
            let fallback = shape.fallbackShape
            content
                .background {
                    ZStack {
                        fallback.fill(LegacySurface.fill)
                        if let tint {
                            fallback.fill(tint.opacity(0.16))
                        }
                    }
                }
                .overlay {
                    fallback.stroke(
                        Color.primary.opacity(0.08),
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

    /// The concrete shape handed to `glassEffect`. The three cases
    /// have different static types, so erase to `AnyShape` — the
    /// modifier accepts any `Shape`.
    private var glassShape: AnyShape {
        shape.fallbackShape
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

    /// Glass circle surface (icon buttons, badges).
    func glassCircle(
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(GlassSurfaceModifier(
            shape: .circle,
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

    var spacing: CGFloat?
    @ViewBuilder var content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if glassEnabled, #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

private struct GlassIDModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var id: String
    var namespace: Namespace.ID

    func body(content: Content) -> some View {
        if glassEnabled, #available(iOS 26, *) {
            content.glassEffectID(id, in: namespace)
        } else {
            content
        }
    }
}

extension View {
    /// Morph identity for a glass element inside a `GlassContainer`.
    /// Moving the same ID to another element animates the glass
    /// shape between the two positions. No-op on the fallback path
    /// (pair with `matchedGeometryEffect` there if needed).
    func glassID(_ id: String, in namespace: Namespace.ID) -> some View {
        modifier(GlassIDModifier(id: id, namespace: namespace))
    }
}

// MARK: - Selection pill

/// Selected-item pill for the account bar: tinted interactive glass
/// that morphs between items on iOS 26, tinted material capsule
/// with matched-geometry morphing on the fallback path.
private struct GlassSelectionPillModifier: ViewModifier {
    @Environment(\.liquidGlassEnabled) private var glassEnabled

    var isSelected: Bool
    var tint: Color
    var namespace: Namespace.ID

    func body(content: Content) -> some View {
        if glassEnabled, #available(iOS 26, *) {
            if isSelected {
                content
                    .glassEffect(
                        .regular.tint(tint.opacity(0.38)).interactive(),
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
                        .fill(tint.opacity(0.18))
                        .overlay {
                            Capsule().strokeBorder(tint.opacity(0.45), lineWidth: 1)
                        }
                        .matchedGeometryEffect(id: "accountSelection", in: namespace)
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

    var prominent: Bool

    func body(content: Content) -> some View {
        if glassEnabled, #available(iOS 26, *) {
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

    func body(content: Content) -> some View {
        if glassEnabled, #available(iOS 26, *) {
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

    /// Secondary action button: `.glass` on iOS 26,
    /// `.bordered` otherwise.
    func glassButton() -> some View {
        modifier(GlassButtonModifier(prominent: false))
    }

    /// Circular icon button for toolbars: glass circle on iOS 26,
    /// bordered circle otherwise.
    func glassIconButton() -> some View {
        modifier(GlassIconButtonModifier())
    }
}
