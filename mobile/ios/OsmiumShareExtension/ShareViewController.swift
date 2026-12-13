import CoreGraphics
import Foundation
import ImageIO
import ObjectiveC.runtime
import UIKit
import UniformTypeIdentifiers

private struct ShareTargetDevice: Codable {
  let deviceId: String
  let deviceName: String
  let osVersion: String
  let isOnline: Bool
}

private struct StagedShareItem {
  let url: URL
  let fileName: String
  let sizeBytes: Int64
  let isImage: Bool
  let isVideo: Bool
  let thumbnail: UIImage?
}

@objc(OsmiumShareViewController)
public final class ShareViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
  private static let defaultAppGroupId = "group.com.osmium.osmiumMobile"
  private static let pasteboardPayloadKey = "com.osmium.shared.batch.v1"
  private static let maxPasteboardTotalBytes = 64 * 1024 * 1024

  private var loadedItems = false
  private var isImporting = true
  private var isSending = false
  private var cancelled = false
  private var stagedItems: [StagedShareItem] = []
  private var stagedBatchId: String = ""
  private var stagedInAppGroup: Bool = false
  private var activeAppGroupUrl: URL?
  private var activeStagingDir: URL?
  private var devices: [ShareTargetDevice] = []
  private var selectedDeviceId: String = "" // empty = choose inside Osmium Next

  // Native full-sheet UI elements (adaptive light/dark, iPhone & iPad, portrait & landscape)
  private let topBar = UIView()
  private let cancelButton = UIButton(type: .system)
  private let headerTitleLabel = UILabel()
  private let countBadgeLabel = UILabel()
  private let topDivider = UIView()

  private let summaryCard = UIView()
  private let previewThumbView = UIImageView()
  private let summaryTitleLabel = UILabel()
  private let summarySubtitleLabel = UILabel()
  private let loadingSpinner = UIActivityIndicatorView(style: .medium)

  private let deviceTableView = UITableView(frame: .zero, style: .insetGrouped)

  private let footerView = UIView()
  private let footerDivider = UIView()
  private let footerStack = UIStackView()
  private let statusBannerLabel = UILabel()
  private let sendButton = UIButton(type: .system)

  public override func viewDidLoad() {
    super.viewDidLoad()
    activeAppGroupUrl = Self.resolveAppGroupContainerUrl()
    setupUI()
    loadSavedDevices()
  }

  public override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !loadedItems else { return }
    loadedItems = true
    importExtensionAttachments()
  }

  // MARK: - Dynamic App Group Resolution (TrollStore + AltStore + SideStore + Sideloadly + Xcode)

  private static func resolveAppGroupContainerUrl() -> URL? {
    var candidates: [String] = []
    for g in parseEmbeddedProvisioningAppGroups() {
      if !candidates.contains(g) { candidates.append(g) }
    }
    if let extBundleId = Bundle.main.bundleIdentifier, !extBundleId.isEmpty {
      let hostBundleId: String
      if let dot = extBundleId.lastIndex(of: ".") {
        hostBundleId = String(extBundleId[..<dot])
      } else {
        hostBundleId = extBundleId
      }
      let derived = "group.\(hostBundleId)"
      if !candidates.contains(derived) { candidates.append(derived) }
    }
    if !candidates.contains(defaultAppGroupId) {
      candidates.append(defaultAppGroupId)
    }

    for groupId in candidates {
      if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
        let probeDir = url.appendingPathComponent("SharedIncoming", isDirectory: true)
        do {
          try FileManager.default.createDirectory(at: probeDir, withIntermediateDirectories: true)
          return url
        } catch {
          continue
        }
      }
    }
    return nil
  }

  private static func parseEmbeddedProvisioningAppGroups() -> [String] {
    guard let provUrl = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
          let raw = try? Data(contentsOf: provUrl),
          let text = String(data: raw, encoding: .isoLatin1),
          let startRange = text.range(of: "<?xml"),
          let endRange = text.range(of: "</plist>") else {
      return []
    }
    let plistString = String(text[startRange.lowerBound..<endRange.upperBound])
    guard let plistData = plistString.data(using: .utf8),
          let plist = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
          ) as? [String: Any],
          let entitlements = plist["Entitlements"] as? [String: Any],
          let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
      return []
    }
    return groups.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  // MARK: - Native Adaptive UI (Zero Constraint Conflicts on iPhone/iPad Portrait/Landscape)

  private func setupUI() {
    view.backgroundColor = .systemGroupedBackground

    // Top Navigation Bar
    topBar.backgroundColor = .secondarySystemGroupedBackground
    topBar.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(topBar)

    cancelButton.setTitle("取消", for: .normal)
    cancelButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .regular)
    cancelButton.addTarget(self, action: #selector(onCancelTapped), for: .touchUpInside)
    cancelButton.translatesAutoresizingMaskIntoConstraints = false
    topBar.addSubview(cancelButton)

    headerTitleLabel.text = "Osmium Next 发送"
    headerTitleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
    headerTitleLabel.textColor = .label
    headerTitleLabel.textAlignment = .center
    headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false
    topBar.addSubview(headerTitleLabel)

    countBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    countBadgeLabel.textColor = .systemBlue
    countBadgeLabel.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.14)
    countBadgeLabel.layer.cornerRadius = 10
    countBadgeLabel.clipsToBounds = true
    countBadgeLabel.textAlignment = .center
    countBadgeLabel.isHidden = true
    countBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
    topBar.addSubview(countBadgeLabel)

    topDivider.backgroundColor = .separator
    topDivider.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(topDivider)

    // Summary Preview Card
    summaryCard.backgroundColor = .secondarySystemGroupedBackground
    summaryCard.layer.cornerRadius = 14
    summaryCard.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(summaryCard)

    previewThumbView.contentMode = .center
    previewThumbView.clipsToBounds = true
    previewThumbView.layer.cornerRadius = 10
    previewThumbView.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.14)
    previewThumbView.tintColor = .systemBlue
    previewThumbView.image = UIImage(systemName: "doc.fill")
    previewThumbView.translatesAutoresizingMaskIntoConstraints = false
    summaryCard.addSubview(previewThumbView)

    summaryTitleLabel.text = "正在读取分享内容…"
    summaryTitleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
    summaryTitleLabel.textColor = .label
    summaryTitleLabel.numberOfLines = 1
    summaryTitleLabel.lineBreakMode = .byTruncatingMiddle
    summaryTitleLabel.translatesAutoresizingMaskIntoConstraints = false
    summaryCard.addSubview(summaryTitleLabel)

    summarySubtitleLabel.text = "请稍候，正在安全导入文件"
    summarySubtitleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
    summarySubtitleLabel.textColor = .secondaryLabel
    summarySubtitleLabel.numberOfLines = 2
    summarySubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
    summaryCard.addSubview(summarySubtitleLabel)

    loadingSpinner.startAnimating()
    loadingSpinner.hidesWhenStopped = true
    loadingSpinner.translatesAutoresizingMaskIntoConstraints = false
    summaryCard.addSubview(loadingSpinner)

    // Scrollable Target Device TableView
    deviceTableView.dataSource = self
    deviceTableView.delegate = self
    deviceTableView.backgroundColor = .clear
    deviceTableView.rowHeight = 56
    deviceTableView.sectionHeaderTopPadding = 6
    deviceTableView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(deviceTableView)

    // Pinned Bottom Footer with Collapsible Stack
    footerView.backgroundColor = .secondarySystemGroupedBackground
    footerView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(footerView)

    footerDivider.backgroundColor = .separator
    footerDivider.translatesAutoresizingMaskIntoConstraints = false
    footerView.addSubview(footerDivider)

    footerStack.axis = .vertical
    footerStack.spacing = 10
    footerStack.alignment = .fill
    footerStack.translatesAutoresizingMaskIntoConstraints = false
    footerView.addSubview(footerStack)

    statusBannerLabel.font = .systemFont(ofSize: 13, weight: .medium)
    statusBannerLabel.textColor = .systemGreen
    statusBannerLabel.textAlignment = .center
    statusBannerLabel.numberOfLines = 4
    statusBannerLabel.isHidden = true
    footerStack.addArrangedSubview(statusBannerLabel)

    sendButton.setTitle("正在准备…", for: .normal)
    sendButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
    sendButton.setTitleColor(.white, for: .normal)
    sendButton.backgroundColor = .systemBlue
    sendButton.layer.cornerRadius = 14
    sendButton.isEnabled = false
    sendButton.alpha = 0.55
    sendButton.addTarget(self, action: #selector(onSendTapped), for: .touchUpInside)
    sendButton.translatesAutoresizingMaskIntoConstraints = false
    sendButton.heightAnchor.constraint(equalToConstant: 48).isActive = true
    footerStack.addArrangedSubview(sendButton)

    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      topBar.topAnchor.constraint(equalTo: view.topAnchor),
      topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      topBar.bottomAnchor.constraint(equalTo: safe.topAnchor, constant: 52),

      cancelButton.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
      cancelButton.bottomAnchor.constraint(equalTo: topBar.bottomAnchor, constant: -10),

      headerTitleLabel.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
      headerTitleLabel.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),

      countBadgeLabel.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
      countBadgeLabel.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),
      countBadgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 36),
      countBadgeLabel.heightAnchor.constraint(equalToConstant: 22),

      topDivider.topAnchor.constraint(equalTo: topBar.bottomAnchor),
      topDivider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      topDivider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      topDivider.heightAnchor.constraint(equalToConstant: 0.5),

      summaryCard.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 12),
      summaryCard.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
      summaryCard.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),

      previewThumbView.leadingAnchor.constraint(equalTo: summaryCard.leadingAnchor, constant: 12),
      previewThumbView.topAnchor.constraint(equalTo: summaryCard.topAnchor, constant: 12),
      previewThumbView.bottomAnchor.constraint(lessThanOrEqualTo: summaryCard.bottomAnchor, constant: -12),
      previewThumbView.widthAnchor.constraint(equalToConstant: 50),
      previewThumbView.heightAnchor.constraint(equalToConstant: 50),

      summaryTitleLabel.topAnchor.constraint(equalTo: summaryCard.topAnchor, constant: 13),
      summaryTitleLabel.leadingAnchor.constraint(equalTo: previewThumbView.trailingAnchor, constant: 12),
      summaryTitleLabel.trailingAnchor.constraint(equalTo: loadingSpinner.leadingAnchor, constant: -8),

      summarySubtitleLabel.topAnchor.constraint(equalTo: summaryTitleLabel.bottomAnchor, constant: 4),
      summarySubtitleLabel.leadingAnchor.constraint(equalTo: previewThumbView.trailingAnchor, constant: 12),
      summarySubtitleLabel.trailingAnchor.constraint(equalTo: summaryCard.trailingAnchor, constant: -12),
      summarySubtitleLabel.bottomAnchor.constraint(lessThanOrEqualTo: summaryCard.bottomAnchor, constant: -12),

      summaryCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 74),

      loadingSpinner.centerYAnchor.constraint(equalTo: summaryCard.centerYAnchor),
      loadingSpinner.trailingAnchor.constraint(equalTo: summaryCard.trailingAnchor, constant: -14),

      deviceTableView.topAnchor.constraint(equalTo: summaryCard.bottomAnchor, constant: 4),
      deviceTableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      deviceTableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      deviceTableView.bottomAnchor.constraint(equalTo: footerView.topAnchor),

      footerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      footerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      footerView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      footerDivider.topAnchor.constraint(equalTo: footerView.topAnchor),
      footerDivider.leadingAnchor.constraint(equalTo: footerView.leadingAnchor),
      footerDivider.trailingAnchor.constraint(equalTo: footerView.trailingAnchor),
      footerDivider.heightAnchor.constraint(equalToConstant: 0.5),

      footerStack.topAnchor.constraint(equalTo: footerDivider.bottomAnchor, constant: 12),
      footerStack.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
      footerStack.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
      footerStack.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -12),
    ])
  }

  private func loadSavedDevices() {
    guard let groupUrl = activeAppGroupUrl else { return }
    let snapshotUrl = groupUrl.appendingPathComponent("devices_snapshot.json")
    guard let data = try? Data(contentsOf: snapshotUrl),
          let decoded = try? JSONDecoder().decode([ShareTargetDevice].self, from: data) else {
      return
    }
    devices = decoded
    if let firstOnline = decoded.first(where: { $0.isOnline }) {
      selectedDeviceId = firstOnline.deviceId
    } else if let first = decoded.first {
      selectedDeviceId = first.deviceId
    }
    deviceTableView.reloadData()
  }

  // MARK: - UITableViewDataSource / Delegate

  public func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    return "选择接收设备"
  }

  public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    return devices.count + 1
  }

  public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "dev")
      ?? UITableViewCell(style: .subtitle, reuseIdentifier: "dev")
    cell.backgroundColor = .secondarySystemGroupedBackground
    if indexPath.row < devices.count {
      let dev = devices[indexPath.row]
      let isSelected = selectedDeviceId == dev.deviceId
      cell.textLabel?.text = dev.deviceName
      cell.textLabel?.font = .systemFont(ofSize: 15, weight: .medium)
      cell.detailTextLabel?.text = (dev.isOnline ? "● 在线 · " : "离线 · ") + (dev.osVersion.isEmpty ? "电脑" : dev.osVersion)
      cell.detailTextLabel?.textColor = dev.isOnline ? .systemGreen : .secondaryLabel
      let lowerOs = dev.osVersion.lowercased()
      let iconName: String
      if lowerOs.contains("mac") {
        iconName = "laptopcomputer"
      } else if lowerOs.contains("ipad") {
        iconName = "ipad"
      } else if lowerOs.contains("ios") || lowerOs.contains("android") || lowerOs.contains("harmony") {
        iconName = "iphone"
      } else {
        iconName = "desktopcomputer"
      }
      cell.imageView?.image = UIImage(systemName: iconName)
      cell.imageView?.tintColor = isSelected ? .systemBlue : .secondaryLabel
      cell.accessoryType = isSelected ? .checkmark : .none
    } else {
      let isSelected = selectedDeviceId.isEmpty
      cell.textLabel?.text = "在 Osmium Next 中选择目标设备"
      cell.textLabel?.font = .systemFont(ofSize: 15, weight: .medium)
      cell.detailTextLabel?.text = devices.isEmpty ? "打开主程序后可选择任意在线设备" : "跳转后手动挑选接收设备"
      cell.detailTextLabel?.textColor = .secondaryLabel
      cell.imageView?.image = UIImage(systemName: "arrow.up.forward.app")
      cell.imageView?.tintColor = isSelected ? .systemBlue : .secondaryLabel
      cell.accessoryType = isSelected ? .checkmark : .none
    }
    return cell
  }

  public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    if indexPath.row < devices.count {
      selectedDeviceId = devices[indexPath.row].deviceId
    } else {
      selectedDeviceId = ""
    }
    tableView.reloadData()
    updateSendButtonTitle()
  }

  // MARK: - Two-Phase Atomic Attachment Import (Jetsam-Safe Bounded Concurrency)

  private func pruneStaleStagingDirs(in incomingRoot: URL) {
    let cutoff = Date().addingTimeInterval(-600)
    let stagingRoot = incomingRoot.appendingPathComponent(".staging", isDirectory: true)
    if let entries = try? FileManager.default.contentsOfDirectory(
      at: stagingRoot,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) {
      for entry in entries {
        if let mod = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           mod < cutoff {
          try? FileManager.default.removeItem(at: entry)
        }
      }
    }
    // Also prune stale extension tmp/OsmiumShare_* folders from earlier cancelled/killed runs.
    let tmpRoot = FileManager.default.temporaryDirectory
    if let tmpEntries = try? FileManager.default.contentsOfDirectory(
      at: tmpRoot,
      includingPropertiesForKeys: [.contentModificationDateKey],
      options: [.skipsHiddenFiles]
    ) {
      for entry in tmpEntries where entry.lastPathComponent.hasPrefix("OsmiumShare_") {
        if let mod = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           mod < cutoff {
          try? FileManager.default.removeItem(at: entry)
        }
      }
    }
  }

  private func importExtensionAttachments() {
    guard let items = extensionContext?.inputItems as? [NSExtensionItem], !items.isEmpty else {
      showImportError("未检测到可分享的文件或媒体")
      return
    }

    var providers: [NSItemProvider] = []
    for item in items {
      if let attachments = item.attachments {
        providers.append(contentsOf: attachments)
      }
    }
    guard !providers.isEmpty else {
      showImportError("未检测到可分享的文件附件")
      return
    }

    let totalCount = providers.count
    let batchId = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
    stagedBatchId = batchId

    let appGroupStagingDir: URL? = {
      guard let base = activeAppGroupUrl else { return nil }
      let incomingRoot = base.appendingPathComponent("SharedIncoming", isDirectory: true)
      pruneStaleStagingDirs(in: incomingRoot)
      let dir = incomingRoot
        .appendingPathComponent(".staging", isDirectory: true)
        .appendingPathComponent(batchId, isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
      } catch {
        return nil
      }
    }()

    stagedInAppGroup = (appGroupStagingDir != nil)
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("OsmiumShare_\(batchId)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let targetDir = appGroupStagingDir ?? tempDir
    activeStagingDir = targetDir

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard let self = self else { return }
      // Process at most 2 providers concurrently to stay well under iOS's 120 MB extension Jetsam limit.
      let concurrencyGate = DispatchSemaphore(value: 2)
      let group = DispatchGroup()
      let lock = NSLock()
      var collected: [(Int, StagedShareItem)] = []
      var completedCount = 0
      var generatedThumb = false

      for (index, provider) in providers.enumerated() {
        if self.cancelled { break }
        concurrencyGate.wait()
        if self.cancelled {
          concurrencyGate.signal()
          break
        }
        group.enter()
        let needThumb: Bool = {
          lock.lock()
          let want = !generatedThumb
          lock.unlock()
          return want
        }()
        self.extractProvider(provider, index: index, destinationDir: targetDir, wantThumbnail: needThumb) { staged in
          lock.lock()
          completedCount += 1
          let doneSoFar = completedCount
          if let item = staged {
            if item.thumbnail != nil { generatedThumb = true }
            collected.append((index, item))
          }
          lock.unlock()
          DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isImporting, !self.cancelled else { return }
            if totalCount > 1 {
              self.summarySubtitleLabel.text = "正在导入 \(doneSoFar) / \(totalCount) 项…"
            }
          }
          concurrencyGate.signal()
          group.leave()
        }
      }

      group.wait()
      DispatchQueue.main.async { [weak self] in
        guard let self = self, !self.cancelled else { return }
        self.isImporting = false
        self.loadingSpinner.stopAnimating()
        self.stagedItems = collected.sorted { $0.0 < $1.0 }.map { $0.1 }

        guard !self.stagedItems.isEmpty else {
          self.showImportError("无法读取所选内容，请重试或在 Osmium Next 内直接选择")
          return
        }

        self.renderStagedSummary()
        self.sendButton.isEnabled = true
        self.sendButton.alpha = 1.0
        self.updateSendButtonTitle()
      }
    }
  }

  private func showImportError(_ message: String) {
    isImporting = false
    loadingSpinner.stopAnimating()
    summaryTitleLabel.text = "导入失败"
    summarySubtitleLabel.text = message
    previewThumbView.contentMode = .center
    previewThumbView.image = UIImage(systemName: "exclamationmark.triangle.fill")
    previewThumbView.tintColor = .systemOrange
    sendButton.setTitle("关闭", for: .normal)
    sendButton.backgroundColor = .secondarySystemFill
    sendButton.setTitleColor(.label, for: .normal)
    sendButton.isEnabled = true
    sendButton.alpha = 1.0
  }

  private func renderStagedSummary() {
    let count = stagedItems.count
    let totalBytes = stagedItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
    let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)

    countBadgeLabel.text = " \(count) 项 "
    countBadgeLabel.isHidden = false

    let channelTag = stagedInAppGroup ? " · 共享容器直传" : ""
    if count == 1, let first = stagedItems.first {
      summaryTitleLabel.text = first.fileName
      summarySubtitleLabel.text = "1 个文件 · \(sizeText)\(channelTag)"
    } else if let first = stagedItems.first {
      summaryTitleLabel.text = "\(first.fileName) 等 \(count) 个项目"
      summarySubtitleLabel.text = "共 \(count) 项 · 总计 \(sizeText)\(channelTag)"
    }

    if let thumb = stagedItems.first(where: { $0.thumbnail != nil })?.thumbnail {
      previewThumbView.image = thumb
      previewThumbView.contentMode = .scaleAspectFill
    } else if stagedItems.first?.isVideo == true {
      previewThumbView.image = UIImage(systemName: "film.fill")
      previewThumbView.contentMode = .center
    } else {
      previewThumbView.image = UIImage(systemName: "doc.on.doc.fill")
      previewThumbView.contentMode = .center
    }
  }

  private func updateSendButtonTitle() {
    guard !stagedItems.isEmpty else { return }
    if let dev = devices.first(where: { $0.deviceId == selectedDeviceId }) {
      sendButton.setTitle("发送到「\(dev.deviceName)」", for: .normal)
    } else {
      sendButton.setTitle("打开 Osmium Next 并发送", for: .normal)
    }
  }

  // MARK: - Actions

  @objc private func onCancelTapped() {
    cancelled = true
    cleanupUncommittedStaging()
    finishExtension()
  }

  private func cleanupUncommittedStaging() {
    if let dir = activeStagingDir {
      try? FileManager.default.removeItem(at: dir)
      activeStagingDir = nil
    }
  }

  @objc private func onSendTapped() {
    guard !stagedItems.isEmpty else {
      finishExtension()
      return
    }
    guard !isSending else { return }
    isSending = true
    sendButton.isEnabled = false
    sendButton.setTitle("正在打开 Osmium Next…", for: .normal)

    let source: String
    if stagedInAppGroup {
      commitAppGroupBatch()
      source = "appgroup"
    } else {
      let ok = stageToPasteboard(items: stagedItems, batchId: stagedBatchId)
      if !ok {
        isSending = false
        sendButton.isEnabled = true
        sendButton.setTitle("关闭", for: .normal)
        statusBannerLabel.textColor = .systemOrange
        statusBannerLabel.text = "当前签名环境未开启共享容器且文件超过剪贴板上限（64 MB），请直接打开 Osmium Next → 文件传输 → 相册/文件 进行无上限传输。"
        statusBannerLabel.isHidden = false
        return
      }
      cleanupUncommittedStaging()
      source = "pasteboard"
    }

    var comps = URLComponents()
    comps.scheme = "osmium"
    comps.host = "shared-intake"
    var qItems = [
      URLQueryItem(name: "source", value: source),
      URLQueryItem(name: "batch", value: stagedBatchId),
    ]
    if !selectedDeviceId.isEmpty {
      qItems.append(URLQueryItem(name: "target", value: selectedDeviceId))
    }
    comps.queryItems = qItems

    guard let url = comps.url else {
      showManualSwitchPrompt()
      return
    }

    openHostApp(url) { [weak self] opened in
      DispatchQueue.main.async {
        guard let self = self else { return }
        if opened {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.finishExtension()
          }
        } else {
          // NEVER silently vanish when iOS blocks automatic app switch!
          self.showManualSwitchPrompt()
        }
      }
    }
  }

  private func showManualSwitchPrompt() {
    isSending = false
    sendButton.isEnabled = true
    sendButton.backgroundColor = .systemGreen
    sendButton.setTitle("重新尝试打开 Osmium Next", for: .normal)
    statusBannerLabel.textColor = .systemGreen
    statusBannerLabel.text = "文件已就绪（共 \(stagedItems.count) 项）！如系统未自动跳转，请手动切换至 Osmium Next，程序会自动弹出传输窗口。"
    statusBannerLabel.isHidden = false
  }

  /// Atomically promotes `.staging/<batchId>` -> `ready/<batchId>` and writes `pending_batch.json`
  /// ONLY after the user explicitly taps Send, preventing premature partial reads by the host app.
  private func commitAppGroupBatch() {
    guard let groupBase = activeAppGroupUrl else { return }
    let incomingRoot = groupBase.appendingPathComponent("SharedIncoming", isDirectory: true)
    let readyRoot = incomingRoot.appendingPathComponent("ready", isDirectory: true)
    try? FileManager.default.createDirectory(at: readyRoot, withIntermediateDirectories: true)

    let readyBatchDir = readyRoot.appendingPathComponent(stagedBatchId, isDirectory: true)
    if let stagingDir = activeStagingDir,
       FileManager.default.fileExists(atPath: stagingDir.path),
       !FileManager.default.fileExists(atPath: readyBatchDir.path) {
      do {
        try FileManager.default.moveItem(at: stagingDir, to: readyBatchDir)
        activeStagingDir = nil
      } catch {
        // Fallback if cross-volume move failed
        try? FileManager.default.copyItem(at: stagingDir, to: readyBatchDir)
        try? FileManager.default.removeItem(at: stagingDir)
        activeStagingDir = nil
      }
    }

    let meta: [String: Any] = [
      "batch": stagedBatchId,
      "targetDeviceId": selectedDeviceId,
      "ts": Int64(Date().timeIntervalSince1970 * 1000),
      "count": stagedItems.count,
    ]
    let manifestUrl = readyRoot.appendingPathComponent("pending_batch.json")
    if let data = try? JSONSerialization.data(withJSONObject: meta, options: []) {
      try? data.write(to: manifestUrl, options: .atomic)
    }
  }

  // MARK: - Universal Provider Extraction (Photos, Files, WeChat, Telegram, Safari URLs, Text)

  private func extractProvider(
    _ provider: NSItemProvider,
    index: Int,
    destinationDir: URL,
    wantThumbnail: Bool,
    completion: @escaping (StagedShareItem?) -> Void
  ) {
    // 1. Photos & Videos (Apple Photos / iCloud / Camera Roll): prefer loadFileRepresentation
    let mediaTypes: [UTType] = [.movie, .video, .image]
    if let mediaType = mediaTypes.first(where: {
      provider.hasItemConformingToTypeIdentifier($0.identifier)
    }) {
      provider.loadFileRepresentation(forTypeIdentifier: mediaType.identifier) { url, _ in
        if let srcUrl = url,
           let copied = self.copyFile(srcUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
          completion(self.buildStagedItem(url: copied, type: mediaType, wantThumbnail: wantThumbnail))
          return
        }
        self.loadFallbackItem(provider, type: mediaType, index: index, into: destinationDir, wantThumbnail: wantThumbnail, completion: completion)
      }
      return
    }

    // 2. Concrete Files (Apple Files / WeChat / Telegram / WPS / Mail): try fileURL loadItem FIRST
    if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        if let fileUrl = item as? URL, fileUrl.isFileURL,
           let copied = self.copyFile(fileUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
          let inferred = UTType(filenameExtension: copied.pathExtension) ?? .data
          completion(self.buildStagedItem(url: copied, type: inferred, wantThumbnail: wantThumbnail))
          return
        }
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, _ in
          if let srcUrl = url,
             let copied = self.copyFile(srcUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
            let inferred = UTType(filenameExtension: copied.pathExtension) ?? .data
            completion(self.buildStagedItem(url: copied, type: inferred, wantThumbnail: wantThumbnail))
            return
          }
          self.extractGenericOrWebOrText(provider, index: index, destinationDir: destinationDir, wantThumbnail: wantThumbnail, completion: completion)
        }
      }
      return
    }

    extractGenericOrWebOrText(provider, index: index, destinationDir: destinationDir, wantThumbnail: wantThumbnail, completion: completion)
  }

  private func extractGenericOrWebOrText(
    _ provider: NSItemProvider,
    index: Int,
    destinationDir: URL,
    wantThumbnail: Bool,
    completion: @escaping (StagedShareItem?) -> Void
  ) {
    // 3. Any concrete binary/document UTType (PDF, ZIP, IPA, audio, Office docs, etc.)
    if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
      let preferredId = provider.registeredTypeIdentifiers.first(where: { id in
        guard let ut = UTType(id) else { return false }
        return ut.conforms(to: .data) && !ut.conforms(to: .url) && !ut.conforms(to: .plainText)
      }) ?? UTType.data.identifier
      let resolvedType = UTType(preferredId) ?? .data
      provider.loadFileRepresentation(forTypeIdentifier: preferredId) { url, _ in
        if let srcUrl = url,
           let copied = self.copyFile(srcUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
          completion(self.buildStagedItem(url: copied, type: resolvedType, wantThumbnail: wantThumbnail))
          return
        }
        self.loadFallbackItem(provider, type: resolvedType, index: index, into: destinationDir, wantThumbnail: wantThumbnail, completion: completion)
      }
      return
    }

    // 4. Web URLs (Safari / Chrome / Share Link)
    if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
        if let url = item as? URL {
          if url.isFileURL,
             let copied = self.copyFile(url, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
            let inferred = UTType(filenameExtension: copied.pathExtension) ?? .data
            completion(self.buildStagedItem(url: copied, type: inferred, wantThumbnail: wantThumbnail))
            return
          }
          let base = self.sanitizeFileName(provider.suggestedName ?? "shared_link_\(index + 1)")
          let name = base.lowercased().hasSuffix(".txt") ? base : "\(base).txt"
          let out = self.uniqueDestination(named: name, in: destinationDir)
          if let data = url.absoluteString.data(using: .utf8),
             (try? data.write(to: out, options: .atomic)) != nil {
            completion(self.buildStagedItem(url: out, type: .plainText, wantThumbnail: false))
            return
          }
        }
        completion(nil)
      }
      return
    }

    // 5. Plain Text (Notes / Selected Text)
    if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
        if let text = item as? String, let data = text.data(using: .utf8) {
          let out = self.uniqueDestination(named: "shared_text_\(index + 1).txt", in: destinationDir)
          try? data.write(to: out, options: .atomic)
          if FileManager.default.fileExists(atPath: out.path) {
            completion(self.buildStagedItem(url: out, type: .plainText, wantThumbnail: false))
            return
          }
        }
        completion(nil)
      }
      return
    }

    // 6. Catch-all UTType.item fallback
    if provider.hasItemConformingToTypeIdentifier(UTType.item.identifier) {
      provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { url, _ in
        if let srcUrl = url,
           let copied = self.copyFile(srcUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
          completion(self.buildStagedItem(url: copied, type: .item, wantThumbnail: wantThumbnail))
          return
        }
        self.loadFallbackItem(provider, type: .item, index: index, into: destinationDir, wantThumbnail: wantThumbnail, completion: completion)
      }
      return
    }

    completion(nil)
  }

  private func loadFallbackItem(
    _ provider: NSItemProvider,
    type: UTType,
    index: Int,
    into destinationDir: URL,
    wantThumbnail: Bool,
    completion: @escaping (StagedShareItem?) -> Void
  ) {
    provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
      if let fileUrl = item as? URL {
        if fileUrl.isFileURL,
           let copied = self.copyFile(fileUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir) {
          completion(self.buildStagedItem(url: copied, type: type, wantThumbnail: wantThumbnail))
          return
        }
        if let data = fileUrl.absoluteString.data(using: .utf8) {
          let out = self.uniqueDestination(named: "shared_link_\(index + 1).txt", in: destinationDir)
          try? data.write(to: out, options: .atomic)
          completion(self.buildStagedItem(url: out, type: .plainText, wantThumbnail: false))
          return
        }
      }
      if let image = item as? UIImage, let jpeg = image.jpegData(compressionQuality: 0.92) {
        let base = self.sanitizeFileName(provider.suggestedName ?? "photo_\(index + 1)")
        let name = base.lowercased().hasSuffix(".jpg") || base.lowercased().hasSuffix(".jpeg")
          ? base : "\(base).jpg"
        let out = self.uniqueDestination(named: name, in: destinationDir)
        try? jpeg.write(to: out, options: .atomic)
        if FileManager.default.fileExists(atPath: out.path) {
          completion(self.buildStagedItem(url: out, type: .image, wantThumbnail: wantThumbnail))
          return
        }
      }
      if let data = item as? Data, !data.isEmpty {
        let ext = type.preferredFilenameExtension ?? "bin"
        let base = self.sanitizeFileName(provider.suggestedName ?? "shared_\(index + 1)")
        let name = base.contains(".") ? base : "\(base).\(ext)"
        let out = self.uniqueDestination(named: name, in: destinationDir)
        try? data.write(to: out, options: .atomic)
        if FileManager.default.fileExists(atPath: out.path) {
          completion(self.buildStagedItem(url: out, type: type, wantThumbnail: wantThumbnail))
          return
        }
      }
      completion(nil)
    }
  }

  /// Downsamples images directly via ImageIO (< 100 KB RAM even for 48 MP ProRAW/HEIC photos!)
  /// so iOS's strict 120 MB Share Extension Jetsam limit is NEVER tripped.
  private func decodeSafeThumbnail(at url: URL, maxPixelSize: Int = 160) -> UIImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
      return nil
    }
    return UIImage(cgImage: cgImg)
  }

  private func buildStagedItem(url: URL, type: UTType, wantThumbnail: Bool) -> StagedShareItem {
    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    let ext = url.pathExtension.lowercased()
    let isImg = type.conforms(to: .image) || ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp"].contains(ext)
    let isVid = type.conforms(to: .movie) || type.conforms(to: .video) || ["mp4", "mov", "m4v", "mkv", "avi", "webm"].contains(ext)
    let thumb: UIImage? = (wantThumbnail && isImg && size > 0) ? decodeSafeThumbnail(at: url) : nil
    return StagedShareItem(
      url: url,
      fileName: url.lastPathComponent,
      sizeBytes: size,
      isImage: isImg,
      isVideo: isVid,
      thumbnail: thumb
    )
  }

  /// Zero-RAM streaming fallback copy (256 KB buffer) if FileManager.copyItem fails on virtual providers.
  private func streamCopyFile(from srcUrl: URL, to destUrl: URL) -> Bool {
    guard let input = InputStream(url: srcUrl),
          let output = OutputStream(url: destUrl, append: false) else {
      return false
    }
    input.open()
    output.open()
    defer {
      input.close()
      output.close()
    }
    let bufSize = 256 * 1024
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
    defer { buffer.deallocate() }
    while input.hasBytesAvailable {
      let readCount = input.read(buffer, maxLength: bufSize)
      if readCount < 0 {
        try? FileManager.default.removeItem(at: destUrl)
        return false
      }
      if readCount == 0 { break }
      var writtenTotal = 0
      while writtenTotal < readCount {
        let w = output.write(buffer.advanced(by: writtenTotal), maxLength: readCount - writtenTotal)
        if w <= 0 {
          try? FileManager.default.removeItem(at: destUrl)
          return false
        }
        writtenTotal += w
      }
    }
    return FileManager.default.fileExists(atPath: destUrl.path)
  }

  private func copyFile(_ srcUrl: URL, suggestedName: String?, index: Int, into destinationDir: URL) -> URL? {
    let accessed = srcUrl.startAccessingSecurityScopedResource()
    defer {
      if accessed { srcUrl.stopAccessingSecurityScopedResource() }
    }
    var fileName = srcUrl.lastPathComponent
    if fileName.isEmpty || fileName == "/" {
      let ext = srcUrl.pathExtension.isEmpty ? "bin" : srcUrl.pathExtension
      let base = sanitizeFileName(suggestedName ?? "shared_\(index + 1)")
      fileName = base.contains(".") ? base : "\(base).\(ext)"
    } else if let suggested = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !suggested.isEmpty,
              fileName.hasPrefix("version=1") || fileName.count > 96 {
      let ext = srcUrl.pathExtension
      let safe = sanitizeFileName(suggested)
      fileName = (!ext.isEmpty && !safe.lowercased().hasSuffix(".\(ext.lowercased())"))
        ? "\(safe).\(ext)" : safe
    }
    let dest = uniqueDestination(named: sanitizeFileName(fileName), in: destinationDir)
    do {
      try FileManager.default.copyItem(at: srcUrl, to: dest)
      return dest
    } catch {
      return streamCopyFile(from: srcUrl, to: dest) ? dest : nil
    }
  }

  private func sanitizeFileName(_ raw: String) -> String {
    let cleaned = raw
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? "shared_item" : cleaned
  }

  private func uniqueDestination(named name: String, in dir: URL) -> URL {
    var candidate = dir.appendingPathComponent(name)
    if !FileManager.default.fileExists(atPath: candidate.path) {
      return candidate
    }
    let stem = candidate.deletingPathExtension().lastPathComponent
    let ext = candidate.pathExtension
    for idx in 1...999 {
      let nextName = ext.isEmpty ? "\(stem)_\(idx)" : "\(stem)_\(idx).\(ext)"
      candidate = dir.appendingPathComponent(nextName)
      if !FileManager.default.fileExists(atPath: candidate.path) {
        return candidate
      }
    }
    return dir.appendingPathComponent("\(UUID().uuidString)_\(name)")
  }

  private func stageToPasteboard(items: [StagedShareItem], batchId: String) -> Bool {
    var entries: [[String: Any]] = []
    var totalBytes: Int64 = 0
    for item in items {
      if item.sizeBytes <= 0 || totalBytes + item.sizeBytes > Int64(Self.maxPasteboardTotalBytes) {
        return false
      }
      guard let data = try? Data(contentsOf: item.url, options: .mappedIfSafe) else { continue }
      totalBytes += Int64(data.count)
      entries.append([
        "name": item.fileName,
        "data": data,
      ])
    }
    guard !entries.isEmpty else { return false }
    let payload: [String: Any] = [
      "batch": batchId,
      "targetDeviceId": selectedDeviceId,
      "ts": Int64(Date().timeIntervalSince1970 * 1000),
      "files": entries,
    ]
    if let archived = try? PropertyListSerialization.data(
      fromPropertyList: payload,
      format: .binary,
      options: 0
    ) {
      UIPasteboard.general.setItems(
        [[Self.pasteboardPayloadKey: archived]],
        options: [.expirationDate: Date().addingTimeInterval(300)]
      )
      return true
    }
    return false
  }

  // MARK: - iOS 18-Compatible Multi-Path Host App Opener (Thread-Safe)

  private func openHostApp(_ url: URL, completion: @escaping (Bool) -> Void) {
    let openWithOptionsSel = NSSelectorFromString("openURL:options:completionHandler:")

    // Path 1: UIApplication in responder chain -> open(_:options:completionHandler:)
    var responder: UIResponder? = self
    var foundScene: UIScene?
    var foundApp: UIResponder?
    while let current = responder {
      if foundScene == nil, let scene = current as? UIScene {
        foundScene = scene
      }
      if current is UIApplication {
        foundApp = current
        break
      }
      responder = current.next
    }

    let invokeOpenWithOptions: (AnyObject, NSDictionary?, @escaping (Bool) -> Void) -> Bool = { target, options, cbDone in
      guard target.responds(to: openWithOptionsSel),
            let method = class_getInstanceMethod(type(of: target), openWithOptionsSel) else {
        return false
      }
      typealias OpenFn = @convention(c) (
        AnyObject,
        Selector,
        NSURL,
        NSDictionary?,
        (@convention(block) (Bool) -> Void)?
      ) -> Void
      let fn = unsafeBitCast(method_getImplementation(method), to: OpenFn.self)
      var settled = false
      let settleOnMain: (Bool) -> Void = { ok in
        DispatchQueue.main.async {
          guard !settled else { return }
          settled = true
          cbDone(ok)
        }
      }
      let block: @convention(block) (Bool) -> Void = { ok in
        settleOnMain(ok)
      }
      fn(target, openWithOptionsSel, url as NSURL, options, block)
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
        settleOnMain(false)
      }
      return true
    }

    let tryExtensionContext: () -> Void = { [weak self] in
      if let extCtx = self?.extensionContext {
        extCtx.open(url) { ok in
          DispatchQueue.main.async { completion(ok) }
        }
      } else {
        DispatchQueue.main.async { completion(false) }
      }
    }

    let trySceneThenContext: () -> Void = {
      if let scene = foundScene {
        let dispatched = invokeOpenWithOptions(scene, nil) { ok in
          if ok {
            completion(true)
          } else {
            tryExtensionContext()
          }
        }
        if dispatched { return }
      }
      tryExtensionContext()
    }

    if let app = foundApp {
      let dispatched = invokeOpenWithOptions(app, NSDictionary()) { ok in
        if ok {
          completion(true)
        } else {
          trySceneThenContext()
        }
      }
      if dispatched { return }
    }

    trySceneThenContext()
  }

  private func finishExtension() {
    extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
  }
}
