import Foundation
import ObjectiveC.runtime
import UIKit
import UniformTypeIdentifiers

@objc(OsmiumShareViewController)
public final class ShareViewController: UIViewController {
  private static let appGroupId = "group.com.osmium.osmiumMobile"
  private static let pasteboardPayloadKey = "com.osmium.shared.batch.v1"
  private static let maxPasteboardTotalBytes = 48 * 1024 * 1024

  private var started = false
  private let statusLabel = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)

  public override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = UIColor.black.withAlphaComponent(0.45)

    let card = UIView()
    card.backgroundColor = UIColor.secondarySystemBackground
    card.layer.cornerRadius = 18
    card.translatesAutoresizingMaskIntoConstraints = false

    spinner.startAnimating()
    spinner.translatesAutoresizingMaskIntoConstraints = false

    statusLabel.text = "正在导入到 Osmium Next…"
    statusLabel.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
    statusLabel.textColor = .label
    statusLabel.textAlignment = .center
    statusLabel.numberOfLines = 2
    statusLabel.translatesAutoresizingMaskIntoConstraints = false

    let stack = UIStackView(arrangedSubviews: [spinner, statusLabel])
    stack.axis = .vertical
    stack.alignment = .center
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false

    card.addSubview(stack)
    view.addSubview(card)

    NSLayoutConstraint.activate([
      card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
      card.widthAnchor.constraint(greaterThanOrEqualToConstant: 220),
      card.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
      stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
      stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -22),
      stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
      stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
    ])
  }

  public override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !started else { return }
    started = true
    processIncomingItems()
  }

  private func processIncomingItems() {
    guard let items = extensionContext?.inputItems as? [NSExtensionItem], !items.isEmpty else {
      finishExtension()
      return
    }

    var providers: [NSItemProvider] = []
    for item in items {
      if let attachments = item.attachments {
        providers.append(contentsOf: attachments)
      }
    }
    guard !providers.isEmpty else {
      finishExtension()
      return
    }

    let batchId = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
    let appGroupDir: URL? = {
      guard let base = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: Self.appGroupId
      ) else {
        return nil
      }
      let dir = base
        .appendingPathComponent("SharedIncoming", isDirectory: true)
        .appendingPathComponent(String(batchId), isDirectory: true)
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
      } catch {
        return nil
      }
    }()

    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("OsmiumShare_\(batchId)", isDirectory: true)
    try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    let targetDir = appGroupDir ?? tempDir

    let group = DispatchGroup()
    let lock = NSLock()
    var stagedUrls: [URL] = []

    for (index, provider) in providers.enumerated() {
      group.enter()
      extractProvider(provider, index: index, destinationDir: targetDir) { fileUrl in
        if let url = fileUrl {
          lock.lock()
          stagedUrls.append(url)
          lock.unlock()
        }
        group.leave()
      }
    }

    group.notify(queue: .main) { [weak self] in
      guard let self = self else { return }
      guard !stagedUrls.isEmpty else {
        self.finishExtension()
        return
      }

      let source: String
      if appGroupDir != nil {
        source = "appgroup"
      } else {
        // Fallback when App Group is unavailable (e.g., ad-hoc / free sideloading):
        // package staged files into general pasteboard custom item so Runner.app can
        // immediately pull them upon foreground launch.
        self.stageToPasteboard(urls: stagedUrls, batchId: String(batchId))
        source = "pasteboard"
      }

      let encodedBatch = String(batchId)
      if let url = URL(string: "osmium://shared-intake?source=\(source)&batch=\(encodedBatch)") {
        self.openHostApp(url)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        self.finishExtension()
      }
    }
  }

  private func extractProvider(
    _ provider: NSItemProvider,
    index: Int,
    destinationDir: URL,
    completion: @escaping (URL?) -> Void
  ) {
    let preferredTypes: [UTType] = [
      .movie,
      .video,
      .image,
      .fileURL,
      .data,
      .item,
    ]
    if let matchedType = preferredTypes.first(where: {
      provider.hasItemConformingToTypeIdentifier($0.identifier)
    }) {
      provider.loadFileRepresentation(forTypeIdentifier: matchedType.identifier) { url, _ in
        if let srcUrl = url {
          let copied = self.copyFile(srcUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir)
          completion(copied)
          return
        }
        // Fallback: load in-memory Data/UIImage/URL
        self.loadFallbackItem(provider, type: matchedType, index: index, into: destinationDir, completion: completion)
      }
      return
    }

    if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
        if let text = item as? String, let data = text.data(using: .utf8) {
          let out = destinationDir.appendingPathComponent("shared_text_\(index + 1).txt")
          try? data.write(to: out, options: .atomic)
          completion(FileManager.default.fileExists(atPath: out.path) ? out : nil)
        } else {
          completion(nil)
        }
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
    completion: @escaping (URL?) -> Void
  ) {
    provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
      if let fileUrl = item as? URL {
        if fileUrl.isFileURL {
          completion(self.copyFile(fileUrl, suggestedName: provider.suggestedName, index: index, into: destinationDir))
          return
        }
        if let data = fileUrl.absoluteString.data(using: .utf8) {
          let out = destinationDir.appendingPathComponent("shared_link_\(index + 1).txt")
          try? data.write(to: out, options: .atomic)
          completion(out)
          return
        }
      }
      if let image = item as? UIImage, let jpeg = image.jpegData(compressionQuality: 0.92) {
        let base = self.sanitizeFileName(provider.suggestedName ?? "photo_\(index + 1)")
        let name = base.lowercased().hasSuffix(".jpg") || base.lowercased().hasSuffix(".jpeg")
          ? base : "\(base).jpg"
        let out = self.uniqueDestination(named: name, in: destinationDir)
        try? jpeg.write(to: out, options: .atomic)
        completion(FileManager.default.fileExists(atPath: out.path) ? out : nil)
        return
      }
      if let data = item as? Data, !data.isEmpty {
        let ext = type.preferredFilenameExtension ?? "bin"
        let base = self.sanitizeFileName(provider.suggestedName ?? "shared_\(index + 1)")
        let name = base.contains(".") ? base : "\(base).\(ext)"
        let out = self.uniqueDestination(named: name, in: destinationDir)
        try? data.write(to: out, options: .atomic)
        completion(FileManager.default.fileExists(atPath: out.path) ? out : nil)
        return
      }
      completion(nil)
    }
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
      if let data = try? Data(contentsOf: srcUrl) {
        try? data.write(to: dest, options: .atomic)
        if FileManager.default.fileExists(atPath: dest.path) {
          return dest
        }
      }
      return nil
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

  private func stageToPasteboard(urls: [URL], batchId: String) {
    var entries: [[String: Any]] = []
    var totalBytes = 0
    for url in urls {
      guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
      if totalBytes + data.count > Self.maxPasteboardTotalBytes { break }
      totalBytes += data.count
      entries.append([
        "name": url.lastPathComponent,
        "data": data,
      ])
    }
    guard !entries.isEmpty else { return }
    let payload: [String: Any] = [
      "batch": batchId,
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
        options: [.expirationDate: Date().addingTimeInterval(180)]
      )
    }
  }

  private func openHostApp(_ url: URL) {
    var responder: UIResponder? = self
    let openWithOptionsSel = NSSelectorFromString("openURL:options:completionHandler:")
    let legacyOpenSel = NSSelectorFromString("openURL:")
    while let current = responder {
      if current.responds(to: openWithOptionsSel),
         let method = class_getInstanceMethod(type(of: current), openWithOptionsSel) {
        typealias OpenFn = @convention(c) (
          AnyObject,
          Selector,
          NSURL,
          NSDictionary,
          (@convention(block) (Bool) -> Void)?
        ) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: OpenFn.self)
        fn(current, openWithOptionsSel, url as NSURL, NSDictionary(), nil)
        return
      }
      if current.responds(to: legacyOpenSel) {
        _ = current.perform(legacyOpenSel, with: url)
        return
      }
      responder = current.next
    }
  }

  private func finishExtension() {
    extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
  }
}
