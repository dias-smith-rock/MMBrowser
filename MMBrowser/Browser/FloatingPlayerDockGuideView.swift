import UIKit
import SnapKit

/// One-time animation the first time the floating player is on screen.
/// A copy slides to the left edge, then the right edge, to show both hide gestures.
final class FloatingPlayerDockGuideView: UIView {
    private enum Side { case leading, trailing }

    private weak var player: UIView?
    private let dimView = UIView()
    private let card = UIView()
    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let skipLabel = UILabel()
    private var ghost: UIView?
    private var edgeTab: UIView?
    private var hand: UIImageView?
    private var sourceFrame: CGRect = .zero
    private var generation = 0
    private var onFinish: (() -> Void)?

    /// Matches the floating player's dock handle.
    private static let tabSize = CGSize(width: 22, height: 56)
    private static let tabRadius: CGFloat = 11

    init(player: UIView) {
        self.player = player
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityViewIsModal = true
        accessibilityLabel = "Swipe left to hide the player on the left edge. Swipe right to hide it on the right edge."
        accessibilityHint = "Tap to skip"

        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        dimView.isUserInteractionEnabled = false
        addSubview(dimView)

        card.backgroundColor = BrowserTheme.card
        card.layer.cornerRadius = 16
        card.isUserInteractionEnabled = false
        addSubview(card)

        titleLabel.text = "Hide the player"
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = BrowserTheme.textPrimary
        titleLabel.numberOfLines = 0

        bodyLabel.font = .systemFont(ofSize: 15)
        bodyLabel.textColor = BrowserTheme.textPrimary
        bodyLabel.numberOfLines = 0

        skipLabel.text = "Tap to skip"
        skipLabel.font = .systemFont(ofSize: 13)
        skipLabel.textColor = BrowserTheme.textSecondary

        let stack = UIStackView(arrangedSubviews: [titleLabel, bodyLabel, skipLabel])
        stack.axis = .vertical
        stack.spacing = 6
        stack.alignment = .fill
        card.addSubview(stack)
        stack.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(16)
        }

        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(skipTapped)))
        alpha = 0
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        dimView.frame = bounds
        layoutCard()
    }

    func start(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
        guard let player, player.bounds.width > 40, player.bounds.height > 40 else {
            dismiss(animated: false)
            return
        }
        sourceFrame = player.convert(player.bounds, to: self)
        installGhost()
        setInstruction("Swipe left to hide it on the left edge", symbol: "arrow.left")
        layoutCard()
        UIAccessibility.post(notification: .announcement, argument: accessibilityLabel)
        let token = generation
        UIView.animate(withDuration: 0.25, animations: { self.alpha = 1 }) { [weak self] _ in
            guard let self, self.generation == token else { return }
            self.slide(to: .leading, outward: true) { [weak self] in
                self?.slide(to: .leading, outward: false) { [weak self] in
                    self?.setInstruction("Swipe right to hide it on the right edge", symbol: "arrow.right")
                    self?.slide(to: .trailing, outward: true) { [weak self] in
                        self?.slide(to: .trailing, outward: false) { [weak self] in
                            self?.dismiss(animated: true)
                        }
                    }
                }
            }
        }
    }

    func dismiss(animated: Bool) {
        guard superview != nil || onFinish != nil else { return }
        generation += 1
        let finish = { [weak self] in
            guard let self else { return }
            self.removeFromSuperview()
            let callback = self.onFinish
            self.onFinish = nil
            callback?()
        }
        guard animated, superview != nil else {
            finish()
            return
        }
        UIView.animate(withDuration: 0.2, animations: { self.alpha = 0 }) { _ in
            finish()
        }
    }

    @objc private func skipTapped() {
        dismiss(animated: true)
    }

    private func installGhost() {
        ghost?.removeFromSuperview()
        edgeTab?.removeFromSuperview()
        hand?.removeFromSuperview()

        let replica = UIView(frame: sourceFrame)
        replica.backgroundColor = UIColor(white: 0.08, alpha: 1)
        replica.layer.cornerRadius = 18
        replica.layer.borderWidth = 1.5
        replica.layer.borderColor = UIColor.white.withAlphaComponent(0.9).cgColor
        replica.clipsToBounds = true
        let mark = UIImageView(image: UIImage(
            systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .bold)
        ))
        mark.tintColor = .white
        mark.contentMode = .scaleAspectFit
        mark.bounds = CGRect(x: 0, y: 0, width: 28, height: 28)
        mark.center = CGPoint(x: sourceFrame.width / 2, y: sourceFrame.height / 2)
        mark.autoresizingMask = [.flexibleLeftMargin, .flexibleRightMargin, .flexibleTopMargin, .flexibleBottomMargin]
        replica.addSubview(mark)
        addSubview(replica)
        ghost = replica

        let tab = UIView(frame: sourceFrame)
        tab.backgroundColor = UIColor(white: 0.22, alpha: 1)
        tab.layer.cornerRadius = Self.tabRadius
        tab.alpha = 0
        addSubview(tab)
        edgeTab = tab

        let finger = UIImageView(image: UIImage(
            systemName: "hand.point.up.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 30, weight: .semibold)
        ))
        finger.tintColor = .white
        finger.bounds = CGRect(x: 0, y: 0, width: 36, height: 36)
        finger.center = CGPoint(x: sourceFrame.midX, y: sourceFrame.midY + 8)
        finger.layer.shadowColor = UIColor.black.cgColor
        finger.layer.shadowOpacity = 0.35
        finger.layer.shadowRadius = 4
        finger.layer.shadowOffset = CGSize(width: 0, height: 2)
        addSubview(finger)
        hand = finger
        bringSubviewToFront(card)
    }

    private func slide(to side: Side, outward: Bool, then: @escaping () -> Void) {
        let token = generation
        guard let ghost, let edgeTab, let hand, superview != nil else {
            dismiss(animated: false)
            return
        }
        let parked = tabFrame(side)
        let handParked = handCenter(for: side, tab: parked)
        let home = CGPoint(x: sourceFrame.midX, y: sourceFrame.midY + 8)
        edgeTab.layer.maskedCorners = side == .leading
            ? [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            : [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        if outward {
            edgeTab.frame = sourceFrame
            edgeTab.alpha = 0
        }

        UIView.animate(
            withDuration: outward ? 0.72 : 0.55,
            delay: 0,
            usingSpringWithDamping: outward ? 0.86 : 0.9,
            initialSpringVelocity: 0.35,
            options: [.curveEaseInOut, .allowUserInteraction]
        ) {
            if outward {
                ghost.frame = parked
                ghost.alpha = 0
                ghost.layer.cornerRadius = Self.tabRadius
                edgeTab.frame = parked
                edgeTab.alpha = 1
                hand.center = handParked
            } else {
                ghost.frame = self.sourceFrame
                ghost.alpha = 1
                ghost.layer.cornerRadius = 18
                edgeTab.frame = self.sourceFrame
                edgeTab.alpha = 0
                hand.center = home
            }
        } completion: { [weak self] _ in
            guard let self, self.generation == token else { return }
            let pause: TimeInterval = outward ? 0.55 : 0.2
            DispatchQueue.main.asyncAfter(deadline: .now() + pause) { [weak self] in
                guard let self, self.generation == token else { return }
                then()
            }
        }
    }

    private func tabFrame(_ side: Side) -> CGRect {
        var y = sourceFrame.midY - Self.tabSize.height / 2
        let top = safeAreaInsets.top + 8
        let bottomLimit = bounds.height - safeAreaInsets.bottom - 8 - Self.tabSize.height
        y = min(max(y, top), max(top, bottomLimit))
        let x: CGFloat = side == .leading ? 0 : max(0, bounds.width - Self.tabSize.width)
        return CGRect(origin: CGPoint(x: x, y: y), size: Self.tabSize)
    }

    private func handCenter(for side: Side, tab: CGRect) -> CGPoint {
        let x = side == .leading ? tab.maxX + 22 : tab.minX - 22
        return CGPoint(x: x, y: tab.midY + 6)
    }

    private func setInstruction(_ text: String, symbol: String) {
        let attachment = NSTextAttachment()
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        attachment.image = UIImage(systemName: symbol, withConfiguration: config)?
            .withTintColor(BrowserTheme.textPrimary, renderingMode: .alwaysOriginal)
        let line = NSMutableAttributedString(attachment: attachment)
        line.append(NSAttributedString(string: "  \(text)", attributes: [
            .font: UIFont.systemFont(ofSize: 15),
            .foregroundColor: BrowserTheme.textPrimary
        ]))
        bodyLabel.attributedText = line
    }

    private func layoutCard() {
        let width = min(bounds.width - 32, 340)
        guard width > 40 else { return }
        bodyLabel.preferredMaxLayoutWidth = width - 32
        titleLabel.preferredMaxLayoutWidth = width - 32
        let fitting = card.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        let height = ceil(fitting.height)
        let playerMidY = sourceFrame == .zero ? bounds.midY : sourceFrame.midY
        let bottomY = bounds.height - safeAreaInsets.bottom - 16 - height
        let topY = safeAreaInsets.top + 16
        let y = playerMidY > bounds.midY ? topY : bottomY
        card.frame = CGRect(x: (bounds.width - width) / 2, y: max(topY, y), width: width, height: height)
    }
}
