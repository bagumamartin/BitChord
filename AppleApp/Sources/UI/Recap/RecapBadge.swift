import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// `Recap'26 ▶`, just before the tool group at the top right of Home, while a
/// new Recap is out. `RecapStore.freshRecap` decides when that is.
///
/// Every letter rolls into the pill on its own, odd ones from above and even
/// ones from below, then the play mark pops; now and then it does so again.
/// The letters are Core Animation layers: a roll is handed to the system once
/// and costs neither a SwiftUI update nor a new toolbar layout.
struct RecapBadgeButton: View {
    let entry: RecapEntry
    let page: RecapPage
    var height: CGFloat = 26

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var storyEntry: RecapEntry?

    private var text: String {
        let year = entry.year ?? Calendar(identifier: .gregorian).component(.year, from: Date())
        return String(format: "Recap'%02d", year % 100)
    }

    private var label: String {
        entry.year.map { String(localized: "Open your \(String($0)) Recap") } ?? String(localized: "Open your Recap")
    }

    var body: some View {
        Button { storyEntry = entry } label: {
            RecapBadgeLetters(text: text, height: height, moving: !reduceMotion && scenePhase == .active)
                .frame(width: RecapBadgeLayers.width(of: text, height: height), height: height)
                .background(Theme.accent)
                .clipShape(Capsule())
                .contentShape(Capsule())
                // The word and its year read one way in every language.
                .environment(\.layoutDirection, .leftToRight)
        }
        .buttonStyle(RecapBadgePress())
        .accessibilityLabel(label)
        .accessibilityIdentifier("home.recapBadge")
        .help(label)
        .modifier(RecapStoryPresentation(storyEntry: $storyEntry, page: page))
    }
}

/// The badge as a toolbar item, without the glass the system would put round it.
struct RecapBadgeToolbarItem: ToolbarContent {
    let entry: RecapEntry
    let page: RecapPage

    #if os(iOS)
    private let placement = ToolbarItemPlacement.topBarTrailing
    private let height: CGFloat = 26
    #else
    private let placement = ToolbarItemPlacement.primaryAction
    private let height: CGFloat = 24
    #endif

    var body: some ToolbarContent {
        if #available(iOS 26.0, macOS 26.0, *) {
            ToolbarItem(placement: placement) { RecapBadgeButton(entry: entry, page: page, height: height) }
                .sharedBackgroundVisibility(.hidden)
            ToolbarSpacer(.fixed, placement: placement)
        } else {
            ToolbarItem(placement: placement) { RecapBadgeButton(entry: entry, page: page, height: height) }
        }
    }
}

private struct RecapBadgePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Letters

#if os(iOS)
private typealias RecapBadgeRepresentable = UIViewRepresentable
private typealias RecapBadgeBase = UIView
private typealias RecapBadgeFont = UIFont
#else
private typealias RecapBadgeRepresentable = NSViewRepresentable
private typealias RecapBadgeBase = NSView
private typealias RecapBadgeFont = NSFont
#endif

private struct RecapBadgeLetters: RecapBadgeRepresentable {
    let text: String
    let height: CGFloat
    let moving: Bool

    #if os(iOS)
    func makeUIView(context: Context) -> RecapBadgeLayers { RecapBadgeLayers() }
    func updateUIView(_ view: RecapBadgeLayers, context: Context) { view.configure(text: text, height: height, moving: moving) }
    #else
    func makeNSView(context: Context) -> RecapBadgeLayers { RecapBadgeLayers() }
    func updateNSView(_ view: RecapBadgeLayers, context: Context) { view.configure(text: text, height: height, moving: moving) }
    #endif
}

private final class RecapBadgeLayers: RecapBadgeBase {
    private static let rest: TimeInterval = 9

    private var letters: [CATextLayer] = []
    private let mark = CAShapeLayer()
    private var text = ""
    private var height: CGFloat = 0
    private var moving = false
    private var timer: Timer?

    init() {
        super.init(frame: .zero)
        #if os(iOS)
        isUserInteractionEnabled = false
        #else
        wantsLayer = true
        #endif
        mark.fillColor = CGColor(gray: 1, alpha: 1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if os(macOS)
    override var isFlipped: Bool { true }
    /// The button behind takes the click.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); restart() }
    #else
    override func didMoveToWindow() { super.didMoveToWindow(); restart() }
    #endif

    private static func font(_ height: CGFloat) -> RecapBadgeFont { .systemFont(ofSize: height * 0.5, weight: .black) }

    private static func advance(_ text: String, _ height: CGFloat) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font(height)]).width
    }

    static func width(of text: String, height: CGFloat) -> CGFloat {
        (advance(text, height) + height * (0.42 + 0.2 + 0.3 + 0.38)).rounded(.up)
    }

    func configure(text: String, height: CGFloat, moving: Bool) {
        if text != self.text || height != self.height {
            self.text = text
            self.height = height
            build()
        }
        guard moving != self.moving else { return }
        self.moving = moving
        restart()
    }

    private func build() {
        #if os(iOS)
        let host = layer
        let scale = max(2, traitCollection.displayScale)
        #else
        guard let host = layer else { return }
        let scale = window?.backingScaleFactor ?? 2
        #endif
        letters.forEach { $0.removeFromSuperlayer() }
        let font = Self.font(height)
        let line = font.ascender - font.descender
        letters = text.indices.map { index in
            let letter = CATextLayer()
            letter.contentsScale = scale
            letter.string = NSAttributedString(string: String(text[index]), attributes: [
                .font: font, .foregroundColor: RecapBadgeColor.white,
            ])
            // Placed by the words' own spacing, kerning included.
            let start = Self.advance(String(text[..<index]), height)
            letter.frame = CGRect(x: height * 0.42 + start, y: (height - line) / 2,
                                  width: Self.advance(String(text[index]), height) + 2, height: line + 2)
            host.addSublayer(letter)
            return letter
        }
        let side = height * 0.3
        let path = CGMutablePath()
        path.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: side, y: side * 0.55), CGPoint(x: 0, y: side * 1.1)])
        path.closeSubpath()
        mark.path = path
        mark.lineJoin = .round
        mark.lineWidth = 1.5
        mark.strokeColor = CGColor(gray: 1, alpha: 1)
        mark.frame = CGRect(x: height * 0.42 + Self.advance(text, height) + height * 0.2,
                            y: (height - side * 1.1) / 2, width: side, height: side * 1.1)
        if mark.superlayer == nil { host.addSublayer(mark) }
    }

    private func restart() {
        timer?.invalidate()
        timer = nil
        guard moving, window != nil else {
            (letters as [CALayer] + [mark]).forEach { $0.removeAllAnimations() }
            return
        }
        roll()
        let timer = Timer(timeInterval: Self.rest, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.roll() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func roll() {
        let now = CACurrentMediaTime()
        for (index, letter) in letters.enumerated() {
            let roll = CASpringAnimation(keyPath: "transform.translation.y")
            roll.fromValue = index.isMultiple(of: 2) ? -height : height
            roll.toValue = 0
            roll.damping = 16
            roll.stiffness = 260
            roll.duration = roll.settlingDuration
            roll.beginTime = now + Double(index) * 0.045
            roll.fillMode = .backwards
            letter.add(roll, forKey: "roll")
        }
        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0
        pop.toValue = 1
        pop.damping = 11
        pop.stiffness = 260
        pop.duration = pop.settlingDuration
        pop.beginTime = now + Double(letters.count) * 0.045 + 0.19
        pop.fillMode = .backwards
        mark.add(pop, forKey: "roll")
    }
}

#if os(iOS)
private typealias RecapBadgeColor = UIColor
#else
private typealias RecapBadgeColor = NSColor
#endif
