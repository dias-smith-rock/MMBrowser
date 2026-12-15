import UIKit
import PhotosUI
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
        tableView.register(MySongTrackCell.self, forCellReuseIdentifier: MySongTrackCell.reuseID)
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
        let playerList = mode == .songs
        tableView.backgroundColor = playerList ? .black : BrowserTheme.background
        tableView.separatorStyle = playerList ? .none : .singleLine
        tableView.separatorColor = BrowserTheme.textSecondary.withAlphaComponent(0.18)
        tableView.indicatorStyle = playerList ? .white : .default
        emptyLabel.textColor = playerList ? UIColor.white.withAlphaComponent(0.55) : BrowserTheme.textSecondary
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

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        mode == .songs ? 84 : UITableView.automaticDimension
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if mode == .songs {
            let cell = tableView.dequeueReusableCell(withIdentifier: MySongTrackCell.reuseID, for: indexPath) as! MySongTrackCell
            let item = songs[indexPath.row]
            let artist = item.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            cell.configure(title: item.title, artist: artist, thumbnailURL: item.thumbnailURL)
            cell.onMenu = { [weak self, weak cell] in
                guard let self, let cell else { return }
                self.presentSongMenu(for: item, source: cell.menuButton)
            }
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: MySongsRowCell.reuseID, for: indexPath) as! MySongsRowCell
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
        return cell
    }

    private func presentSongMenu(for item: MySongItem, source: UIView) {
        let menu = MySongActionsViewController(songTitle: item.title)
        menu.onEdit = { [weak self] in
            self?.dismiss(animated: true) {
                self?.openEditor(for: item.id)
            }
        }
        menu.onMoveTop = { [weak self] in
            self?.dismiss(animated: true) {
                MySongsStore.shared.moveToFront(id: item.id)
                self?.reloadAndRefresh()
            }
        }
        menu.onMoveBottom = { [weak self] in
            self?.dismiss(animated: true) {
                MySongsStore.shared.moveToBack(id: item.id)
                self?.reloadAndRefresh()
            }
        }
        menu.onDelete = { [weak self] in
            self?.dismiss(animated: true) {
                MySongsStore.shared.remove(id: item.id)
                self?.reloadAndRefresh()
            }
        }
        if let sheet = menu.sheetPresentationController {
            sheet.detents = [.medium()]
            sheet.prefersGrabberVisible = true
        }
        if let popover = menu.popoverPresentationController {
            popover.sourceView = source
            popover.sourceRect = source.bounds
        }
        present(menu, animated: true)
    }

    private func openEditor(for id: UUID) {
        guard let item = MySongsStore.shared.items(containerID: containerID).first(where: { $0.id == id }) else { return }
        let editor = MySongEditViewController(item: item)
        editor.onSaved = { [weak self] in
            self?.reloadAndRefresh()
        }
        navigationController?.pushViewController(editor, animated: true)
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

private final class MySongTrackCell: UITableViewCell {
    static let reuseID = "MySongTrackCell"
    var onMenu: (() -> Void)?
    let menuButton = UIButton(type: .system)

    private let thumbView = UIImageView()
    private let nameLabel = UILabel()
    private let authorLabel = UILabel()
    private var thumbnailURL: URL?
    private static let imageCache = NSCache<NSURL, UIImage>()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .black
        contentView.backgroundColor = .black
        selectionStyle = .none

        thumbView.contentMode = .scaleAspectFill
        thumbView.clipsToBounds = true
        thumbView.layer.cornerRadius = 6
        thumbView.backgroundColor = UIColor(white: 0.15, alpha: 1)
        contentView.addSubview(thumbView)

        nameLabel.textColor = .white
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.numberOfLines = 2
        contentView.addSubview(nameLabel)

        authorLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        authorLabel.font = .systemFont(ofSize: 13, weight: .regular)
        authorLabel.numberOfLines = 1
        contentView.addSubview(authorLabel)

        menuButton.tintColor = UIColor.white.withAlphaComponent(0.7)
        menuButton.accessibilityLabel = "Song actions"
        menuButton.setImage(
            UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        menuButton.addTarget(self, action: #selector(menuTapped), for: .touchUpInside)
        contentView.addSubview(menuButton)

        thumbView.snp.makeConstraints { make in
            make.leading.equalToSuperview().inset(16)
            make.centerY.equalToSuperview()
            make.width.equalTo(112)
            make.height.equalTo(64)
        }
        menuButton.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(8)
            make.centerY.equalToSuperview()
            make.width.height.equalTo(36)
        }
        nameLabel.snp.makeConstraints { make in
            make.leading.equalTo(thumbView.snp.trailing).offset(12)
            make.trailing.equalTo(menuButton.snp.leading).offset(-4)
            make.top.equalTo(thumbView).offset(2)
        }
        authorLabel.snp.makeConstraints { make in
            make.leading.trailing.equalTo(nameLabel)
            make.top.equalTo(nameLabel.snp.bottom).offset(3)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailURL = nil
        thumbView.image = nil
        onMenu = nil
    }

    func configure(title: String, artist: String, thumbnailURL: URL?) {
        nameLabel.text = title
        authorLabel.text = artist
        authorLabel.isHidden = artist.isEmpty
        loadThumbnail(thumbnailURL)
    }

    private func loadThumbnail(_ url: URL?) {
        thumbnailURL = url
        thumbView.image = nil
        guard let url else { return }
        if let cached = Self.imageCache.object(forKey: url as NSURL) {
            thumbView.image = cached
            return
        }
        if url.isFileURL, let image = UIImage(contentsOfFile: url.path) {
            Self.imageCache.setObject(image, forKey: url as NSURL)
            thumbView.image = image
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = UIImage(data: data) else { return }
            Self.imageCache.setObject(image, forKey: url as NSURL)
            DispatchQueue.main.async {
                guard self?.thumbnailURL == url else { return }
                self?.thumbView.image = image
            }
        }.resume()
    }

    @objc private func menuTapped() {
        onMenu?()
    }
}

private final class MySongActionsViewController: UIViewController {
    var onEdit: (() -> Void)?
    var onMoveTop: (() -> Void)?
    var onMoveBottom: (() -> Void)?
    var onDelete: (() -> Void)?

    private let songTitle: String

    init(songTitle: String) {
        self.songTitle = songTitle
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BrowserTheme.background
        overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle

        let titleLabel = UILabel()
        titleLabel.text = songTitle
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = BrowserTheme.textPrimary
        titleLabel.numberOfLines = 2

        let card = UIView()
        card.backgroundColor = BrowserTheme.elevated
        card.layer.cornerRadius = 16
        card.clipsToBounds = true

        let rows = UIStackView(arrangedSubviews: [
            actionRow("Edit", symbol: "pencil", destructive: false, action: #selector(editTapped)),
            actionRow("Move to Top", symbol: "arrow.up.to.line", destructive: false, action: #selector(topTapped)),
            actionRow("Move to Bottom", symbol: "arrow.down.to.line", destructive: false, action: #selector(bottomTapped)),
            actionRow("Delete", symbol: "trash", destructive: true, action: #selector(deleteTapped))
        ])
        rows.axis = .vertical
        rows.spacing = 0
        card.addSubview(rows)
        rows.snp.makeConstraints { $0.edges.equalToSuperview() }

        view.addSubview(titleLabel)
        view.addSubview(card)
        titleLabel.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(20)
            make.leading.trailing.equalToSuperview().inset(20)
        }
        card.snp.makeConstraints { make in
            make.top.equalTo(titleLabel.snp.bottom).offset(16)
            make.leading.trailing.equalToSuperview().inset(16)
        }
    }

    private func actionRow(_ title: String, symbol: String, destructive: Bool, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        button.contentHorizontalAlignment = .leading
        button.addTarget(self, action: action, for: .touchUpInside)
        let color = destructive ? UIColor.systemRed : BrowserTheme.textPrimary
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 16)
        label.textColor = color
        button.addSubview(icon)
        button.addSubview(label)
        icon.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(16)
            make.centerY.equalToSuperview()
            make.size.equalTo(22)
        }
        label.snp.makeConstraints { make in
            make.leading.equalTo(icon.snp.trailing).offset(14)
            make.trailing.equalToSuperview().offset(-16)
            make.centerY.equalToSuperview()
        }
        button.snp.makeConstraints { make in
            make.height.equalTo(52)
        }
        return button
    }

    @objc private func editTapped() { onEdit?() }
    @objc private func topTapped() { onMoveTop?() }
    @objc private func bottomTapped() { onMoveBottom?() }
    @objc private func deleteTapped() { onDelete?() }
}

private final class MySongEditViewController: UIViewController, PHPickerViewControllerDelegate {
    var onSaved: (() -> Void)?

    private let item: MySongItem
    private let coverView = UIImageView()
    private let titleField = UITextField()
    private let artistField = UITextField()
    private var pickedImage: UIImage?

    init(item: MySongItem) {
        self.item = item
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BrowserTheme.background
        overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        title = "Edit Song"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Save",
            style: .done,
            target: self,
            action: #selector(saveTapped)
        )

        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = 8
        coverView.backgroundColor = UIColor(white: 0.15, alpha: 1)
        loadCover(item.thumbnailURL)

        let choose = UIButton(type: .system)
        choose.setTitle("Choose Photo", for: .normal)
        choose.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        choose.addTarget(self, action: #selector(choosePhoto), for: .touchUpInside)

        configure(titleField, placeholder: "Title", text: item.title)
        configure(artistField, placeholder: "Artist", text: item.artist ?? "")
        titleField.returnKeyType = .next
        artistField.returnKeyType = .done
        titleField.delegate = self
        artistField.delegate = self

        let stack = UIStackView(arrangedSubviews: [coverView, choose, fieldBlock("Title", titleField), fieldBlock("Artist", artistField)])
        stack.axis = .vertical
        stack.spacing = 16
        stack.setCustomSpacing(8, after: coverView)
        view.addSubview(stack)
        coverView.snp.makeConstraints { make in
            make.height.equalTo(120)
        }
        stack.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(20)
            make.leading.trailing.equalToSuperview().inset(20)
        }
    }

    private func fieldBlock(_ title: String, _ field: UITextField) -> UIView {
        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = BrowserTheme.textSecondary
        let stack = UIStackView(arrangedSubviews: [label, field])
        stack.axis = .vertical
        stack.spacing = 6
        return stack
    }

    private func configure(_ field: UITextField, placeholder: String, text: String) {
        field.text = text
        field.placeholder = placeholder
        field.font = .systemFont(ofSize: 16)
        field.textColor = BrowserTheme.textPrimary
        field.backgroundColor = BrowserTheme.elevated
        field.layer.cornerRadius = 10
        field.autocorrectionType = .no
        field.clearButtonMode = .whileEditing
        field.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 44))
        field.leftViewMode = .always
        field.snp.makeConstraints { make in
            make.height.equalTo(44)
        }
    }

    private func loadCover(_ url: URL?) {
        guard let url else { return }
        if url.isFileURL {
            coverView.image = UIImage(contentsOfFile: url.path)
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = UIImage(data: data) else { return }
            DispatchQueue.main.async { self?.coverView.image = image }
        }.resume()
    }

    @objc private func choosePhoto() {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .compatible
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let provider = results.first?.itemProvider, provider.canLoadObject(ofClass: UIImage.self) else { return }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            DispatchQueue.main.async {
                guard let self, let image = object as? UIImage else { return }
                self.pickedImage = image
                self.coverView.image = image
            }
        }
    }

    @objc private func saveTapped() {
        view.endEditing(true)
        MySongsStore.shared.update(
            id: item.id,
            title: titleField.text ?? "",
            artist: artistField.text ?? "",
            coverImage: pickedImage
        )
        onSaved?()
        navigationController?.popViewController(animated: true)
    }
}

extension MySongEditViewController: UITextFieldDelegate {
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if textField === titleField {
            artistField.becomeFirstResponder()
        } else {
            textField.resignFirstResponder()
        }
        return true
    }
}
