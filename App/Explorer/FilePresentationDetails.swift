import SwiftUI
import UIKit

/// The same explicit share action in the player, a floating picture and a
/// document preview. Display/album names never replace the real file URL.
struct ShareOpenedFileButton: View {
    @EnvironmentObject private var model: AppModel
    let entry: ExplorerEntry
    var body: some View {
        if !entry.inTrash, !entry.folder, entry.vaultID != nil || entry.publicPath?.isEmpty == false {
            let scope = ExplorerPresentationScope.current(model)
            Button(entry.vaultID == nil ? "Share File…" : "Share Decrypted Copy…", systemImage: "square.and.arrow.up") {
                model.shareOpenedFile(entry, scope: scope)
            }.accessibilityIdentifier("viewer.shareFile")
        }
    }
}

/// Use one label/one compositor animation, not a display link or a timer
/// redrawing the player. The replica follows one exact text-width plus gap.
struct FileDescriptionLine: UIViewRepresentable {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var phase

    func makeUIView(context: Context) -> DescriptionMarqueeView { DescriptionMarqueeView() }
    func updateUIView(_ view: DescriptionMarqueeView, context: Context) {
        view.configure(text: text, allowsMotion: phase == .active && !reduceMotion && !voiceOver)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DescriptionMarqueeView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
        return CGSize(width: width ?? min(260, uiView.textWidth), height: uiView.intrinsicContentSize.height)
    }
}

final class DescriptionMarqueeView: UIView {
    override class var layerClass: AnyClass { CAReplicatorLayer.self }
    private var track: CAReplicatorLayer { layer as! CAReplicatorLayer }
    private let label = UILabel()
    private var input: String?
    private var allowsMotion = false
    private(set) var textWidth: CGFloat = 0
    private var activeTravel: CGFloat?
    private static let animationKey = "reading"

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityIdentifier = "file.description.reading"
        label.numberOfLines = 1
        label.font = .preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        label.textColor = .secondaryLabel
        label.isAccessibilityElement = false
        addSubview(label)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: DescriptionMarqueeView, _: UITraitCollection) in
            view.label.font = .preferredFont(forTextStyle: .caption1, compatibleWith: view.traitCollection)
            view.measure()
        }
    }
    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: ceil(label.font.lineHeight)) }

    func configure(text: String, allowsMotion: Bool) {
        if input != text {
            input = text
            accessibilityLabel = text
            label.text = text.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
            measure()
        }
        if self.allowsMotion != allowsMotion {
            self.allowsMotion = allowsMotion
            if !allowsMotion { stop() }
            setNeedsLayout()
        }
    }
    private func measure() {
        textWidth = ceil(label.intrinsicContentSize.width)
        stop(); invalidateIntrinsicContentSize(); setNeedsLayout()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() }
        setNeedsLayout()
    }
    private func stop() {
        guard activeTravel != nil else { return }
        activeTravel = nil
        label.layer.removeAnimation(forKey: Self.animationKey)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.instanceCount = 1
        CATransaction.commit()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard allowsMotion, window != nil, width > 0, textWidth > width + 0.5 else {
            stop(); label.lineBreakMode = .byTruncatingTail; label.frame = bounds; return
        }
        let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let gap = max(28, ceil(label.font.lineHeight * 2))
        let travel = (textWidth + gap) * (rightToLeft ? -1 : 1)
        label.lineBreakMode = .byClipping
        label.frame = CGRect(x: rightToLeft ? width - textWidth : 0, y: 0, width: textWidth, height: bounds.height)
        guard activeTravel != travel else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.instanceTransform = CATransform3DMakeTranslation(travel, 0, 0)
        track.instanceCount = 2
        CATransaction.commit()
        let scroll = CABasicAnimation(keyPath: "transform.translation.x")
        scroll.fromValue = 0; scroll.toValue = -travel
        scroll.duration = Double(abs(travel) / max(26, label.font.pointSize * 2.3))
        scroll.timingFunction = CAMediaTimingFunction(name: .linear)
        scroll.repeatCount = .infinity
        label.layer.add(scroll, forKey: Self.animationKey)
        activeTravel = travel
    }
}
