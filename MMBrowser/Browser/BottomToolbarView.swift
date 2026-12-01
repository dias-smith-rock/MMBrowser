import UIKit
import SnapKit

protocol BottomToolbarViewDelegate: AnyObject {
    func toolbarDidTapBack()
    /// Long-press Back — show navigable back-history URLs above the address bar.
    func toolbarDidLongPressBack()
    func toolbarDidTapForward()
    func toolbarDidTapHome()
    func toolbarDidTapNewTab()
    func toolbarDidTapTabs()
    func toolbarDidTapMenu()
    func toolbarDidTapPictureInPicture()
    func toolbarDidTapAccount()
    func toolbarDidLongPressAccount()
}

/// Icon row under the address field — sits on the shared chrome card surface.
final class BottomToolbarView: UIView {
    weak var delegate: BottomToolbarViewDelegate?

    private let backButton = UIButton(type: .system)
    /// Shows Home normally; swaps to Forward when the page can go forward.
    private let homeOrForwardButton = UIButton(type: .system)
    private let menuButton = UIButton(type: .system)
    private let pipButton = UIButton(type: .system)
    private let tabsButton = UIButton(type: .system)
    private let tabsGlyph = UIView()
    private let tabsCountLabel = UILabel()
    private let iconStack = UIStackView()
    private var isPrivateMode = false
    private var canGoBack = false
    private var canGoForward = false
    /// Back is tappable for web history, or to leave a page for Home (synthetic back).
    private var backActionable = false
    private var tabCount = 1
    private var spaceTintColor: UIColor?

    private static let iconPointSize: CGFloat = 20
    private static let iconConfig = UIImage.SymbolConfiguration(pointSize: iconPointSize, weight: .regular)

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: BrowserTheme.toolbarHeight)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        configure(backButton, action: #selector(backTapped), label: "Back".l10n)
        configure(homeOrForwardButton, action: #selector(homeOrForwardTapped), label: "Home".l10n)
        configure(menuButton, action: #selector(menuTapped), label: "Menu".l10n)
        configure(pipButton, action: #selector(pipTapped), label: "Picture in Picture".l10n)
        configure(tabsButton, action: #selector(tabsTapped), label: "Tabs".l10n)

        let backLongPress = UILongPressGestureRecognizer(target: self, action: #selector(backLongPressed(_:)))
        backLongPress.minimumPressDuration = 0.35
        backButton.addGestureRecognizer(backLongPress)

        tabsGlyph.isUserInteractionEnabled = false
        tabsGlyph.layer.borderWidth = 1.6
        tabsGlyph.layer.cornerRadius = 5
        tabsGlyph.layer.cornerCurve = .continuous
        tabsCountLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        tabsCountLabel.textAlignment = .center
        tabsCountLabel.isUserInteractionEnabled = false
        tabsButton.addSubview(tabsGlyph)
        tabsGlyph.addSubview(tabsCountLabel)
        tabsGlyph.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.width.equalTo(22)
            make.height.equalTo(20)
        }
        tabsCountLabel.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        iconStack.axis = .horizontal
        iconStack.distribution = .fillEqually
        iconStack.alignment = .center
        [backButton, homeOrForwardButton, menuButton, pipButton, tabsButton].forEach {
            iconStack.addArrangedSubview($0)
        }
        addSubview(iconStack)
        iconStack.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(4)
            make.top.bottom.equalToSuperview()
        }

        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(applyTheme), name: .themeDidChange, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    required init?(coder: NSCoder) { fatalError() }

    func update(
        canGoBack: Bool,
        canGoForward: Bool,
        tabCount: Int,
        isPrivate: Bool = false,
        hidesNavigationButtons: Bool = false,
        backActionable: Bool? = nil
    ) {
        _ = hidesNavigationButtons
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        // Default: tappable when web can go back, or when Forward is hidden (Home slot) on a page.
        self.backActionable = backActionable ?? (canGoBack || !canGoForward)
        self.tabCount = max(tabCount, 1)
        tabsCountLabel.text = "\(min(self.tabCount, 99))"
        setPrivateMode(isPrivate)
        applyHomeOrForwardAppearance()
        applyNavigationEnabledState()
    }

    func setPrivateMode(_ isPrivate: Bool) {
        isPrivateMode = isPrivate
        applyTheme()
    }

    func setSpaceChrome(_ color: UIColor?) {
        spaceTintColor = color
        applyTheme()
    }

    func setAccount(name: String, color: UIColor, visible: Bool) {
        _ = name
        _ = visible
        spaceTintColor = isPrivateMode ? nil : color
        applyTheme()
    }

    func pulseAccountChip() {}

    @objc private func applyTheme() {
        backgroundColor = .clear
        let tint = isPrivateMode ? BrowserTheme.privateAccent : BrowserTheme.textPrimary
        let config = Self.iconConfig
        let size = Self.iconPointSize

        backButton.setImage(ThemeManager.shared.image(for: .toolbarBack, configuration: config, pointSize: size), for: .normal)
        menuButton.setImage(UIImage(systemName: "line.3.horizontal", withConfiguration: config), for: .normal)
        pipButton.setImage(UIImage(systemName: "pip.enter", withConfiguration: config), for: .normal)
        tabsButton.setImage(nil, for: .normal)

        [backButton, homeOrForwardButton, menuButton, pipButton, tabsButton].forEach { button in
            button.tintColor = tint
            button.imageView?.contentMode = .scaleAspectFit
            button.setPreferredSymbolConfiguration(config, forImageIn: .normal)
        }

        tabsGlyph.layer.borderColor = tint.cgColor
        tabsCountLabel.textColor = tint
        applyHomeOrForwardAppearance()
        applyNavigationEnabledState()
    }

    private func applyHomeOrForwardAppearance() {
        let config = Self.iconConfig
        let size = Self.iconPointSize
        // Forward when web (or synthetic home-return) can go forward; otherwise Home.
        if canGoForward {
            homeOrForwardButton.setImage(
                ThemeManager.shared.image(for: .toolbarForward, configuration: config, pointSize: size),
                for: .normal
            )
            homeOrForwardButton.accessibilityLabel = "Forward".l10n
        } else {
            homeOrForwardButton.setImage(UIImage(systemName: "house", withConfiguration: config), for: .normal)
            homeOrForwardButton.accessibilityLabel = "Home".l10n
        }
    }

    private func applyNavigationEnabledState() {
        backButton.isUserInteractionEnabled = backActionable
        backButton.accessibilityLabel = "Back".l10n
        let disabledAlpha: CGFloat = ThemeManager.shared.current.isLight ? 0.4 : 0.35
        // Dim when there is no web history (synthetic back-to-home still uses the dimmed control).
        backButton.alpha = canGoBack ? 1 : disabledAlpha
        if !backActionable {
            backButton.alpha = disabledAlpha
        }
    }

    private func configure(_ button: UIButton, action: Selector, label: String) {
        button.tintColor = BrowserTheme.textPrimary
        button.accessibilityLabel = label
        button.setPreferredSymbolConfiguration(Self.iconConfig, forImageIn: .normal)
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    @objc private func backTapped() {
        delegate?.toolbarDidTapBack()
    }

    @objc private func backLongPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        guard canGoBack else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        delegate?.toolbarDidLongPressBack()
    }

    @objc private func homeOrForwardTapped() {
        if canGoForward {
            delegate?.toolbarDidTapForward()
        } else {
            delegate?.toolbarDidTapHome()
        }
    }
    @objc private func menuTapped() { delegate?.toolbarDidTapMenu() }
    @objc private func pipTapped() { delegate?.toolbarDidTapPictureInPicture() }
    @objc private func tabsTapped() { delegate?.toolbarDidTapTabs() }
}
