import UIKit
import SnapKit

/// My songs and built-in playback history for one Space.
final class MySongsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    enum Mode: Int {
        case songs = 0
        case history = 1
    }

    var onSelectURL: ((URL) -> Void)?

    private var mode: Mode
    private let containerID: UUID
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let segment = UISegmentedControl(items: ["My songs", "Play history"])
    private let emptyLabel = UILabel()

    private var songs: [MySongItem] = []
    private var historyDays: [(day: Date, items: [PlaybackHistoryItem])] = []

    private lazy var dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private lazy var timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    init(containerID: UUID) {
        self.mode = .songs
        self.containerID = ContainerScope.resolveContainerID(containerID)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BrowserTheme.background
        overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        title = "My songs"

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "xmark"),
            style: .plain,
            target: self,
            action: #selector(close)
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "trash"),
            style: .plain,
            target: self,
            action: #selector(clearAll)
        )
        if let navigationBar = navigationController?.navigationBar {
            BrowserTheme.applyNavigationBar(to: navigationBar)
        }

        segment.selectedSegmentIndex = mode.rawValue
        segment.addTarget(self, action: #selector(segmentChanged), for: .valueChanged)
        segment.selectedSegmentTintColor = BrowserTheme.secondaryCard
        tableView.tableHeaderView = makeSegmentHeader()

        tableView.dataSource = self
        tableView.delegate = self
        tableView.backgroundColor = BrowserTheme.background
        tableView.separatorColor = BrowserTheme.textSecondary.withAlphaComponent(0.18)
        tableView.register(MySongsRowCell.self, forCellReuseIdentifier: MySongsRowCell.reuseID)
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        view.addSubview(tableView)
        tableView.snp.makeConstraints { $0.edges.equalToSuperview() }

        emptyLabel.font = .systemFont(ofSize: 15, weight: .regular)
        emptyLabel.textColor = BrowserTheme.textSecondary
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        tableView.backgroundView = emptyLabel

        reloadData()
        updateChrome()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadData()
        tableView.reloadData()
        updateChrome()
    }

    private func makeSegmentHeader() -> UIView {
        let wrap = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 52))
        wrap.backgroundColor = BrowserTheme.background
        wrap.addSubview(segment)
        segment.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(16)
            make.centerY.equalToSuperview()
            make.height.equalTo(36)
        }
        return wrap
    }

    private func reloadData() {
        songs = MySongsStore.shared.items(containerID: containerID)
        historyDays = PlaybackHistoryStore.shared.sectionsByDay(containerID: containerID)
    }

    private func updateChrome() {
        title = mode == .songs ? "My songs" : "Play history"
        segment.selectedSegmentIndex = mode.rawValue
        let hasData = mode == .songs ? !songs.isEmpty : !historyDays.isEmpty
        navigationItem.rightBarButtonItem?.isEnabled = hasData
        emptyLabel.text = mode == .songs
            ? "Songs you save with the heart on the player show up here."
            : "Videos and songs played in the built-in player show up here, newest first."
        emptyLabel.isHidden = hasData
    }

    @objc private func close() {
        dismiss(animated: true)
    }

    @objc private func segmentChanged() {
        mode = Mode(rawValue: segment.selectedSegmentIndex) ?? .songs
        updateChrome()
        tableView.reloadData()
    }

    @objc private func clearAll() {
        let title = mode == .songs ? "Clear My songs?" : "Clear Play history?"
        let message = mode == .songs
            ? "Every saved song will be removed."
            : "Every played video and song will be removed."
        let alert = UIAlertController(title: title, message: message, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Clear All", style: .destructive) { [weak self] _ in
            guard let self else { return }
            if self.mode == .songs {
                MySongsStore.shared.clear(containerID: self.containerID)
            } else {
                PlaybackHistoryStore.shared.clear(containerID: self.containerID)
            }
            self.reloadData()
            self.tableView.reloadData()
            self.updateChrome()
        })
        alert.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel))
        if let popover = alert.popoverPresentationController {
            popover.barButtonItem = navigationItem.rightBarButtonItem
        }
        present(alert, animated: true)
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        mode == .songs ? (songs.isEmpty ? 0 : 1) : historyDays.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        mode == .songs ? songs.count : historyDays[section].items.count
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard mode == .history, historyDays.indices.contains(section) else { return nil }
        return dayFormatter.string(from: historyDays[section].day)
    }

    func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        BrowserTheme.styleSectionHeaderFooter(view)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: MySongsRowCell.reuseID, for: indexPath) as! MySongsRowCell
        if mode == .songs {
            let item = songs[indexPath.row]
            cell.configure(title: item.title, subtitle: item.subtitle, timeText: nil, seed: item.videoId)
            cell.onDelete = { [weak self] in
                MySongsStore.shared.remove(id: item.id)
                self?.reloadAndRefresh()
            }
        } else {
            let item = historyDays[indexPath.section].items[indexPath.row]
            cell.configure(
                title: item.title,
                subtitle: item.subtitle,
                timeText: timeFormatter.string(from: item.date),
                seed: item.videoId ?? item.urlString
            )
            cell.onDelete = { [weak self] in
                PlaybackHistoryStore.shared.remove(id: item.id)
                self?.reloadAndRefresh()
            }
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let url: URL?
        if mode == .songs {
            url = songs[indexPath.row].url
        } else {
            url = historyDays[indexPath.section].items[indexPath.row].url
        }
        if let url { onSelectURL?(url) }
    }

    private func reloadAndRefresh() {
        reloadData()
        tableView.reloadData()
        updateChrome()
    }
}

private final class MySongsRowCell: UITableViewCell {
    static let reuseID = "MySongsRowCell"
    var onDelete: (() -> Void)?

    private let avatar = LetterAvatarView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let timeLabel = UILabel()
    private let deleteButton = UIButton(type: .system)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = BrowserTheme.background
        contentView.backgroundColor = BrowserTheme.background

        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = BrowserTheme.textPrimary
        titleLabel.numberOfLines = 2

        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = BrowserTheme.textSecondary
        subtitleLabel.lineBreakMode = .byTruncatingMiddle

        timeLabel.font = .systemFont(ofSize: 12)
        timeLabel.textColor = BrowserTheme.textSecondary
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        deleteButton.setImage(UIImage(systemName: "xmark"), for: .normal)
        deleteButton.tintColor = BrowserTheme.textSecondary
        deleteButton.addTarget(self, action: #selector(deleteTapped), for: .touchUpInside)

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        contentView.addSubview(avatar)
        contentView.addSubview(textStack)
        contentView.addSubview(timeLabel)
        contentView.addSubview(deleteButton)

        avatar.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(16)
            make.centerY.equalToSuperview()
            make.size.equalTo(28)
        }
        deleteButton.snp.makeConstraints { make in
            make.trailing.equalToSuperview().offset(-10)
            make.centerY.equalToSuperview()
            make.size.equalTo(36)
        }
        timeLabel.snp.makeConstraints { make in
            make.trailing.equalTo(deleteButton.snp.leading).offset(-4)
            make.centerY.equalToSuperview()
        }
        textStack.snp.makeConstraints { make in
            make.leading.equalTo(avatar.snp.trailing).offset(12)
            make.trailing.lessThanOrEqualTo(timeLabel.snp.leading).offset(-8)
            make.top.bottom.equalToSuperview().inset(10)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        onDelete = nil
    }

    func configure(title: String, subtitle: String, timeText: String?, seed: String) {
        avatar.configure(title: title, colorSeed: seed)
        titleLabel.text = title
        subtitleLabel.text = subtitle
        subtitleLabel.isHidden = subtitle.isEmpty
        timeLabel.text = timeText
        timeLabel.isHidden = timeText == nil
    }

    @objc private func deleteTapped() { onDelete?() }
}
