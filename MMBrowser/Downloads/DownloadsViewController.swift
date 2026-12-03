import UIKit
import QuickLook

final class DownloadsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, QLPreviewControllerDataSource {
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var items: [DownloadItem] = []
    private var changeObserver: NSObjectProtocol?
    private var previewURL: URL?
    private let emptyLabel: UILabel = {
        let label = UILabel()
        label.text = "No downloads yet"
        label.textColor = BrowserTheme.textSecondary
        label.font = .systemFont(ofSize: 16, weight: .medium)
        label.textAlignment = .center
        label.isHidden = true
        return label
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        AppAnalytics.logScreen("downloads")
        title = "Downloads".l10n
        BrowserTheme.applyScreenChrome(to: self, tableView: tableView)
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Close".l10n, style: .plain, target: self, action: #selector(close))
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 64
        tableView.allowsSelectionDuringEditing = true
        view.addSubview(tableView)
        view.addSubview(emptyLabel)
        tableView.frame = view.bounds
        tableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
        changeObserver = NotificationCenter.default.addObserver(
            forName: DownloadManager.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reloadItems()
        }
        reloadItems()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadItems()
    }

    deinit {
        if let changeObserver {
            NotificationCenter.default.removeObserver(changeObserver)
        }
    }

    private func reloadItems() {
        items = DownloadManager.shared.items
        tableView.reloadData()
        emptyLabel.isHidden = !items.isEmpty
        tableView.isHidden = items.isEmpty
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "c")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "c")
        let item = items[indexPath.row]
        cell.textLabel?.text = item.fileName
        cell.textLabel?.lineBreakMode = .byTruncatingMiddle
        cell.textLabel?.numberOfLines = 1
        cell.detailTextLabel?.numberOfLines = 2
        cell.detailTextLabel?.lineBreakMode = .byTruncatingMiddle
        cell.detailTextLabel?.text = statusText(for: item)
        cell.textLabel?.textColor = BrowserTheme.textPrimary
        cell.detailTextLabel?.textColor = BrowserTheme.textSecondary
        cell.backgroundColor = BrowserTheme.background
        cell.accessoryType = item.status == .completed ? .disclosureIndicator : .none

        if item.status == .downloading {
            let wrap: UIView
            let progress: UIProgressView
            if let existing = cell.accessoryView, let bar = existing.subviews.first as? UIProgressView {
                wrap = existing
                progress = bar
            } else {
                wrap = UIView(frame: CGRect(x: 0, y: 0, width: 88, height: 14))
                progress = UIProgressView(progressViewStyle: .default)
                progress.frame = wrap.bounds
                progress.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                progress.trackTintColor = BrowserTheme.textSecondary.withAlphaComponent(0.25)
                wrap.addSubview(progress)
                cell.accessoryView = wrap
            }
            if item.totalBytes > 0 {
                progress.setProgress(Float(item.progress), animated: false)
                progress.alpha = 1
            } else {
                // Total unknown — keep bar empty so the subtitle size text is the source of truth.
                progress.setProgress(0, animated: false)
                progress.alpha = 0.45
            }
        } else {
            cell.accessoryView = nil
        }
        return cell
    }

    private func statusText(for item: DownloadItem) -> String {
        switch item.status {
        case .downloading:
            return DownloadItem.downloadingStatusText(
                bytesWritten: item.bytesWritten,
                totalBytes: item.totalBytes
            )
        case .completed:
            let size = resolvedFileSize(for: item)
            let sizeText = size > 0 ? DownloadItem.formatBytes(size) : "Unknown size"
            return "\(sizeText)\n\(item.sourceURL)"
        case .failed:
            return "Failed · \(item.errorMessage ?? "Unknown error")"
        case .cancelled:
            return "Cancelled"
        }
    }

    private func resolvedFileSize(for item: DownloadItem) -> Int64 {
        if item.totalBytes > 0 { return item.totalBytes }
        if item.bytesWritten > 0 { return item.bytesWritten }
        let attrs = try? FileManager.default.attributesOfItem(atPath: item.fileURL.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = items[indexPath.row]
        switch item.status {
        case .completed:
            previewOrShare(item)
        case .failed, .cancelled:
            presentActions(for: item)
        case .downloading:
            presentActions(for: item)
        }
    }

    func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        let item = items[indexPath.row]
        var actions: [UIContextualAction] = []

        if item.status == .downloading {
            let cancel = UIContextualAction(style: .destructive, title: "Cancel".l10n) { _, _, done in
                DownloadManager.shared.cancel(id: item.id)
                done(true)
            }
            actions.append(cancel)
        } else if item.status == .failed || item.status == .cancelled {
            let retry = UIContextualAction(style: .normal, title: "Retry") { _, _, done in
                DownloadManager.shared.retry(id: item.id)
                done(true)
            }
            retry.backgroundColor = BrowserTheme.chromeBlue
            actions.append(retry)
        }

        let delete = UIContextualAction(style: .destructive, title: "Delete".l10n) { _, _, done in
            DownloadManager.shared.remove(id: item.id)
            done(true)
        }
        actions.append(delete)
        return UISwipeActionsConfiguration(actions: actions)
    }

    private func presentActions(for item: DownloadItem) {
        let sheet = UIAlertController(title: item.fileName, message: nil, preferredStyle: .actionSheet)
        if item.status == .downloading {
            sheet.addAction(UIAlertAction(title: "Cancel Download", style: .destructive) { _ in
                DownloadManager.shared.cancel(id: item.id)
            })
        }
        if item.status == .failed || item.status == .cancelled {
            sheet.addAction(UIAlertAction(title: "Retry", style: .default) { _ in
                DownloadManager.shared.retry(id: item.id)
            })
        }
        if item.status == .completed {
            sheet.addAction(UIAlertAction(title: "Preview", style: .default) { [weak self] _ in
                self?.preview(item)
            })
            sheet.addAction(UIAlertAction(title: "Share".l10n, style: .default) { [weak self] _ in
                self?.share(item)
            })
        }
        sheet.addAction(UIAlertAction(title: "Delete".l10n, style: .destructive) { _ in
            DownloadManager.shared.remove(id: item.id)
        })
        sheet.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel))
        PlatformSupport.configurePopover(sheet, sourceView: view)
        present(sheet, animated: true)
    }

    private func previewOrShare(_ item: DownloadItem) {
        var fields = PageMediaProbe.fileProbeSummary(at: item.fileURL)
        fields["file"] = item.fileName
        fields["mime"] = item.mimeType ?? ""
        let canQL = Self.canQuickLook(item.fileURL)
        fields["canQL"] = canQL
        PageMediaProbe.log("downloads.open", fields)
        if canQL {
            preview(item)
        } else {
            PageMediaProbe.log("downloads.open.fallbackShare", ["file": item.fileName])
            share(item)
        }
    }

    /// `QLPreviewController.canPreview` is unavailable on Mac Catalyst.
    private static func canQuickLook(_ url: URL) -> Bool {
        #if targetEnvironment(macCatalyst)
        return FileManager.default.fileExists(atPath: url.path)
        #else
        return QLPreviewController.canPreview(url as QLPreviewItem)
        #endif
    }

    private func preview(_ item: DownloadItem) {
        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            PageMediaProbe.log("downloads.open.fail", ["why": "missing", "file": item.fileName])
            Toast.show("File missing", from: self)
            return
        }
        previewURL = item.fileURL
        let ql = QLPreviewController()
        ql.dataSource = self
        present(ql, animated: true)
    }

    private func share(_ item: DownloadItem) {
        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            Toast.show("File missing", from: self)
            return
        }
        let activity = UIActivityViewController(activityItems: [item.fileURL], applicationActivities: nil)
        PlatformSupport.configurePopover(activity, sourceView: view)
        present(activity, animated: true)
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewURL == nil ? 0 : 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        (previewURL ?? URL(fileURLWithPath: "/")) as QLPreviewItem
    }

    @objc private func close() { dismiss(animated: true) }
}
