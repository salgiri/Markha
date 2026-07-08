import SwiftUI

/// Liquid Glass that degrades to a solid material when the user turns on Reduce
/// Transparency. Every custom glass surface in Markha goes through this, so the
/// whole app stays usable (and legible) with accessibility settings on.
struct MarkhaGlass<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color?
    var interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduce

    func body(content: Content) -> some View {
        Group {
            if reduce {
                content
                    .background(.regularMaterial, in: shape)
                    .overlay(shape.stroke(Color.secondary.opacity(0.25)))
            } else {
                content.glassEffect(glass, in: shape)
            }
        }
    }

    private var glass: Glass {
        var g: Glass = .regular
        if let tint { g = g.tint(tint) }
        if interactive { g = g.interactive() }
        return g
    }
}

extension View {
    func markhaGlass<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(MarkhaGlass(shape: shape, tint: tint, interactive: interactive))
    }
}
