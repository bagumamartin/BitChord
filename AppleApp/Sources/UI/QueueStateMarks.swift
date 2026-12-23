import SwiftUI

/// The queue modes that are on, down the trailing side of a Queue button:
/// shuffle, repeat, AutoPlay and AutoMix, one small mark each. A mode that is
/// off has no mark, and with none on there is nothing.
struct QueueStateMarks: ViewModifier {
    var size: CGFloat = 9
    /// How far the column stands out past the button.
    var outset: CGFloat = 0
    /// False while the queue itself is open, where the modes are in full view.
    var shown = true

    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Mark: Hashable { case shuffle, repeating(one: Bool), autoplay, automix }

    private var marks: [Mark] {
        guard shown else { return [] }
        var marks: [Mark] = []
        if controller.shuffleEnabled { marks.append(.shuffle) }
        if controller.repeatMode != .off { marks.append(.repeating(one: controller.repeatMode == .one)) }
        if controller.autoplayEnabled { marks.append(.autoplay) }
        if controller.automixEnabled { marks.append(.automix) }
        return marks
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .trailing) {
                VStack(spacing: 1) {
                    ForEach(marks, id: \.self) { mark in
                        disc(mark)
                            .transition(.scale(scale: 0.4).combined(with: .opacity))
                    }
                }
                .fixedSize()
                .offset(x: outset)
                .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: marks)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .accessibilityValue(marks.map(name).joined(separator: ", "))
    }

    private func disc(_ mark: Mark) -> some View {
        Group {
            switch mark {
            case .shuffle: Image(systemName: "shuffle")
            case .repeating(let one): Image(systemName: one ? "repeat.1" : "repeat")
            case .autoplay: Image(systemName: "infinity")
            case .automix: AutomixGlyph(size: size * 0.86)
            }
        }
        .font(.system(size: size * 0.56, weight: .bold))
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(Theme.accent, in: Circle())
    }

    private func name(_ mark: Mark) -> String {
        switch mark {
        case .shuffle: String(localized: "Shuffle on")
        case .repeating(let one): one ? String(localized: "Repeat one") : String(localized: "Repeat all")
        case .autoplay: String(localized: "AutoPlay on")
        case .automix: String(localized: "AutoMix on")
        }
    }
}
