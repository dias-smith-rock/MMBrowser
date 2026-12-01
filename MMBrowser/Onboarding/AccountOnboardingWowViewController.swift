import UIKit
import SnapKit

/// First-run guided demo: compare two spaces on the same site (WhatsApp / Facebook / Instagram).
final class AccountOnboardingWowViewController: UIViewController {
    var onFinished: (() -> Void)?
    /// Called after the user starts Split View (sheet can dismiss underneath).
    var onStartedSplitDemo: (() -> Void)?

    private enum DemoPlatform: Int, CaseIterable {
        case whatsapp, facebook, instagram

        var title: String {
            switch self {
            case .whatsapp: return "WhatsApp"
            case .facebook: return "Facebook"
            case .instagram: return "Instagram"
            }
        }

        var url: URL? {
            switch self {
            case .whatsapp: return URL(string: "https://web.whatsapp.com")
            case .facebook: return URL(string: "https://www.facebook.com")
            case .instagram: return URL(string: "https://www.instagram.com")
            }
        }

        var headline: String {
            "Two \(title) sessions, zero mixing"
        }

        var body: String {
            switch self {
            case .whatsapp:
                return "We’ll open WhatsApp Web in two spaces side by side (or stacked on a narrow phone). Scan or sign in on one side only — the other stays separate."
            case .facebook:
                return "We’ll open Facebook in two spaces side by side (or stacked on a narrow phone). Sign in on one side only — the other Space stays a clean second login."
            case .instagram:
                return "We’ll open Instagram in two spaces side by side (or stacked on a narrow phone). Sign in on one side only — cookies never mix."
            }
        }

        var tryTitle: String {
            "Try \(title) Split View"
        }

        var accessibilityLabel: String {
            "Split View with two \(title) sessions"
        }
    }

    private let tabManager: TabManager
    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let imageView = UIImageView()
    private let tryButton = UIButton(type: .system)
    private let platformControl = UISegmentedControl(items: DemoPlatform.allCases.map(\.title))
    private var selectedPlatform: DemoPlatform = .facebook

    init(tabManager: TabManager) {
        self.tabManager = tabManager
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BrowserTheme.background
        modalPresentationStyle = .formSheet

        platformControl.selectedSegmentIndex = DemoPlatform.facebook.rawValue
        platformControl.addTarget(self, action: #selector(platformChanged), for: .valueChanged)
        platformControl.selectedSegmentTintColor = BrowserTheme.chromeBlue

        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = BrowserTheme.textPrimary
        titleLabel.numberOfLines = 0
        titleLabel.textAlignment = .center

        bodyLabel.font = .systemFont(ofSize: 16)
        bodyLabel.textColor = BrowserTheme.textSecondary
        bodyLabel.numberOfLines = 0
        bodyLabel.textAlignment = .center

        let imageCard = UIView()
        imageCard.backgroundColor = UIColor.white.withAlphaComponent(0.04)
        imageCard.layer.cornerRadius = 22
        imageCard.clipsToBounds = true

        imageView.image = UIImage(named: "onboarding_split")
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        imageCard.addSubview(imageView)
        imageView.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(8)
        }

        tryButton.backgroundColor = BrowserTheme.chromeBlue
        tryButton.setTitleColor(.white, for: .normal)
        tryButton.layer.cornerRadius = 12
        tryButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        tryButton.addTarget(self, action: #selector(tryTapped), for: .touchUpInside)

        let later = UIButton(type: .system)
        later.setTitle("Maybe Later", for: .normal)
        later.addTarget(self, action: #selector(laterTapped), for: .touchUpInside)

        let textStack = UIStackView(arrangedSubviews: [platformControl, titleLabel, bodyLabel])
        textStack.axis = .vertical
        textStack.spacing = 10

        let content = UIStackView(arrangedSubviews: [textStack, imageCard])
        content.axis = .vertical
        content.spacing = 16
        content.alignment = .fill

        view.addSubview(content)
        view.addSubview(tryButton)
        view.addSubview(later)

        later.snp.makeConstraints { make in
            make.centerX.equalToSuperview()
            make.bottom.equalTo(view.safeAreaLayoutGuide).offset(-16)
        }
        tryButton.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(24)
            make.bottom.equalTo(later.snp.top).offset(-12)
            make.height.equalTo(48)
        }
        content.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(20)
            make.leading.trailing.equalToSuperview().inset(24)
            make.bottom.lessThanOrEqualTo(tryButton.snp.top).offset(-16)
        }
        imageCard.snp.makeConstraints { make in
            make.height.greaterThanOrEqualTo(180)
            make.height.equalTo(imageCard.snp.width).multipliedBy(0.92).priority(.high)
        }

        applyPlatformCopy()
    }

    @objc private func platformChanged() {
        let index = platformControl.selectedSegmentIndex
        selectedPlatform = DemoPlatform(rawValue: index) ?? .facebook
        applyPlatformCopy()
    }

    private func applyPlatformCopy() {
        titleLabel.text = selectedPlatform.headline
        bodyLabel.text = selectedPlatform.body
        tryButton.setTitle(selectedPlatform.tryTitle, for: .normal)
        imageView.accessibilityLabel = selectedPlatform.accessibilityLabel
    }

    @objc private func tryTapped() {
        UserDefaults.standard.set(true, forKey: ContainerScope.didShowAccountWowKey)
        UserDefaults.standard.set(false, forKey: ContainerScope.needsAccountChipTipKey)
        let containers = tabManager.sortedContainers
        guard containers.count >= 2, let url = selectedPlatform.url else {
            dismiss(animated: true) { self.onFinished?() }
            return
        }
        onStartedSplitDemo?()
        let compare = DualAccountCompareViewController(
            tabManager: tabManager,
            leftContainer: containers[0],
            rightContainer: containers[1],
            url: url
        )
        compare.modalPresentationStyle = .fullScreen
        present(compare, animated: true)
    }

    @objc private func laterTapped() {
        UserDefaults.standard.set(true, forKey: ContainerScope.didShowAccountWowKey)
        UserDefaults.standard.set(true, forKey: ContainerScope.needsAccountChipTipKey)
        dismiss(animated: true) { self.onFinished?() }
    }
}
