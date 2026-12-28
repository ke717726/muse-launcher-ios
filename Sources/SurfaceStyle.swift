import SwiftUI

/// Plain material surfaces for bars, banners, cards and pills.
///
/// 1.5.7 (60): the former iOS 26-only effect layer was removed
/// outright (feature, Settings toggle, persisted flag and its
/// environment key). What remains is exactly the rendering every
/// iOS 17–25 device already used -- solid fill + hairline stroke,
/// no shadow: a radius-8 shadow over the constantly repainting
/// WKWebView forces offscreen rendering for every capsule/banner
/// on every frame (sheet presentation, account-bar scroll); the
/// stroke keeps the surface legible without it. One modifier,
/// shape-erased once, so call sites stay one-liners.

private struct SurfaceModifier: ViewModifier {
    var shape: AnyShape
    var tint: Color?

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    shape.fill(LegacySurface.fill)
                    if let tint {
                        shape.fill(tint.opacity(0.16))
                    }
                }
            }
            .overlay {
                shape.stroke(
                    Color.primary.opacity(0.08),
                    lineWidth: 0.5
                )
            }
    }
}

extension View {
    /// Card surface (rounded rectangle).
    func surfaceCard(
        cornerRadius: CGFloat = 16,
        tint: Color? = nil
    ) -> some View {
        modifier(SurfaceModifier(
            shape: AnyShape(RoundedRectangle(
                cornerRadius: cornerRadius, style: .continuous
            )),
            tint: tint
        ))
    }

    /// Capsule surface (bars, banners, pills).
    func surfaceCapsule(tint: Color? = nil) -> some View {
        modifier(SurfaceModifier(
            shape: AnyShape(Capsule()),
            tint: tint
        ))
    }

    /// Selected-item pill for the account bar.
    ///
    /// Deliberately NO matched-geometry morph: the pill used to
    /// be one shared-geometry shape interpolated between capsules
    /// while the bar also animated scrollTo and each capsule
    /// animated its label width -- three animations on the same
    /// frames, and inside a LazyHStack the source capsule could
    /// be recycled mid-flight, leaving a stretched ghost pill
    /// overlapping both names on rapid switches (真机录屏).
    /// Each capsule now owns its pill background and only its
    /// fill/stroke opacity animates with its own selected flag,
    /// so a rapid re-switch is deterministic: every capsule's
    /// end state depends only on whether it is selected.
    func selectionPill(
        isSelected: Bool,
        tint: Color
    ) -> some View {
        background {
            Capsule()
                .fill(tint.opacity(isSelected ? 0.18 : 0))
                .overlay {
                    Capsule().strokeBorder(
                        tint.opacity(isSelected ? 0.45 : 0),
                        lineWidth: 1
                    )
                }
        }
    }

    /// Primary action button.
    func prominentButton() -> some View {
        buttonStyle(.borderedProminent)
    }

    /// Circular toolbar icon button with a DETERMINISTIC size.
    ///
    /// The old bordered-circle style sized itself from the glyph
    /// plus system padding, so nine-plus buttons overflowed the
    /// iPhone width and the strip had to scroll with the last
    /// icon half-cut (真机录屏). A fixed 36pt circle lets the
    /// whole toolbar fit one row at 393pt with no scrolling:
    /// 9 x 36 + 8 x 5 spacing + divider + padding <= 393.
    func toolbarIconButton() -> some View {
        buttonStyle(ToolbarIconButtonStyle())
    }
}

private struct ToolbarIconButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 36, height: 36)
            .background(
                Color(uiColor: .secondarySystemFill),
                in: Circle()
            )
            .opacity(
                !isEnabled ? 0.35
                    : (configuration.isPressed ? 0.55 : 1)
            )
            .contentShape(Circle())
    }
}
