import AVFoundation
import CoreGraphics
import CoreVideo
import Flutter
import Network
import Photos
import PhotosUI
import QuickLook
import Speech
import UIKit
import UniformTypeIdentifiers
import UserNotifications

typealias OsmiumAppleFrameCallback = @convention(c) (UnsafeMutableRawPointer?, Unmanaged<CVPixelBuffer>?) -> Void

@_silgen_name("OsmiumApple_RegisterSurface")
func OsmiumApple_RegisterSurface(_ cb: OsmiumAppleFrameCallback, _ userData: UnsafeMutableRawPointer?) -> Int64

@_silgen_name("OsmiumApple_UnregisterSurface")
func OsmiumApple_UnregisterSurface(_ handleId: Int64)

@_silgen_name("OsmiumMobile_EmergencyDisconnectAll")
func OsmiumMobile_EmergencyDisconnectAll()

private final class OsmiumIosVideoTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var latestPixelBuffer: CVPixelBuffer?
  private weak var registry: FlutterTextureRegistry?
  var textureId: Int64 = -1
  var surfaceHandleId: Int64 = 0

  init(registry: FlutterTextureRegistry) {
    self.registry = registry
    super.init()
  }

  func updatePixelBuffer(_ buffer: CVPixelBuffer) {
    lock.lock()
    latestPixelBuffer = buffer
    let tid = textureId
    lock.unlock()
    if tid >= 0 {
      registry?.textureFrameAvailable(tid)
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let pb = latestPixelBuffer else { return nil }
    return Unmanaged.passRetained(pb)
  }

  func clear() {
    lock.lock()
    latestPixelBuffer = nil
    lock.unlock()
  }
}

private final class OsmiumSimpleStreamHandler: NSObject, FlutterStreamHandler {
  var sink: FlutterEventSink?
  var onListenCallback: ((FlutterEventSink?) -> Void)?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    onListenCallback?(events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    onListenCallback?(nil)
    return nil
  }

  func emit(_ value: Any) {
    DispatchQueue.main.async { [weak self] in
      self?.sink?(value)
    }
  }
}

private final class OsmiumQuickLookSource: NSObject, QLPreviewControllerDataSource {
  let fileUrl: URL
  init(fileUrl: URL) {
    self.fileUrl = fileUrl
    super.init()
  }
  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    return fileUrl as NSURL
  }
}

private final class OsmiumPhotoPickerCoordinator: NSObject,
  PHPickerViewControllerDelegate,
  UIAdaptivePresentationControllerDelegate
{
  private let stagingDir: URL
  private var onComplete: (([String]) -> Void)?

  init(stagingDir: URL, onComplete: @escaping ([String]) -> Void) {
    self.stagingDir = stagingDir
    self.onComplete = onComplete
    super.init()
  }

  private func finish(_ paths: [String]) {
    let cb = onComplete
    onComplete = nil
    DispatchQueue.main.async {
      cb?(paths)
    }
  }

  func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    finish([])
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard !results.isEmpty else {
      finish([])
      return
    }
    try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    let group = DispatchGroup()
    let lock = NSLock()
    var indexedPaths: [(Int, String)] = []

    for (idx, item) in results.enumerated() {
      let provider = item.itemProvider
      let typeIds = [
        UTType.movie.identifier,
        UTType.video.identifier,
        UTType.image.identifier,
        UTType.item.identifier,
      ]
      guard let matchedType = typeIds.first(where: { provider.hasItemConformingToTypeIdentifier($0) }) else {
        continue
      }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: matchedType) { [weak self] url, _ in
        defer { group.leave() }
        guard let self = self, let srcUrl = url else { return }
        let ext = srcUrl.pathExtension.isEmpty
          ? (matchedType == UTType.movie.identifier || matchedType == UTType.video.identifier ? "mov" : "jpg")
          : srcUrl.pathExtension
        let rawBase = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let safeBase = (rawBase.isEmpty ? "photo_\(idx + 1)" : rawBase)
          .replacingOccurrences(of: "/", with: "_")
          .replacingOccurrences(of: ":", with: "_")
        let finalName = safeBase.lowercased().hasSuffix(".\(ext.lowercased())")
          ? safeBase : "\(safeBase).\(ext)"
        var dest = self.stagingDir.appendingPathComponent(finalName)
        if FileManager.default.fileExists(atPath: dest.path) {
          let stem = dest.deletingPathExtension().lastPathComponent
          dest = self.stagingDir.appendingPathComponent("\(stem)_\(idx + 1).\(ext)")
        }
        do {
          try FileManager.default.copyItem(at: srcUrl, to: dest)
          lock.lock()
          indexedPaths.append((idx, dest.path))
          lock.unlock()
        } catch {
          if let data = try? Data(contentsOf: srcUrl) {
            try? data.write(to: dest, options: .atomic)
            if FileManager.default.fileExists(atPath: dest.path) {
              lock.lock()
              indexedPaths.append((idx, dest.path))
              lock.unlock()
            }
          }
        }
      }
    }

    group.notify(queue: .main) { [weak self] in
      let ordered = indexedPaths.sorted { $0.0 < $1.0 }.map { $0.1 }
      self?.finish(ordered)
    }
  }
}

private final class OsmiumIosPlatformBridge: NSObject {
  private let registrar: FlutterPluginRegistrar
  private let inputHandler = OsmiumSimpleStreamHandler()
  private let deepLinkHandler = OsmiumSimpleStreamHandler()
  private let sharedFilesHandler = OsmiumSimpleStreamHandler()
  private let clipboardHandler = OsmiumSimpleStreamHandler()
  private let lifecycleHandler = OsmiumSimpleStreamHandler()
  private let networkHandler = OsmiumSimpleStreamHandler()
  private let voiceHandler = OsmiumSimpleStreamHandler()

  private var pathMonitor: NWPathMonitor?
  private let pathMonitorQueue = DispatchQueue(label: "com.osmium.mobile.netmonitor")
  private var lastPathSignature: String?
  private var pendingNetworkWorkItem: DispatchWorkItem?

  private var audioEngine: AVAudioEngine?
  private var speechRecognizer: SFSpeechRecognizer?
  private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
  private var speechTask: SFSpeechRecognitionTask?
  private var lastVoiceTranscript: String = ""
  private var voiceFinalEmitted: Bool = false
  private var voiceSessionGen: Int = 0

  private static let defaultAppGroupId = "group.com.osmium.osmiumMobile"
  private static let pasteboardPayloadKey = "com.osmium.shared.batch.v1"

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

  private static func resolveAppGroupContainerUrl() -> URL? {
    var candidates: [String] = []
    for g in parseEmbeddedProvisioningAppGroups() {
      if !candidates.contains(g) { candidates.append(g) }
    }
    if let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty {
      let derived = "group.\(bundleId)"
      if !candidates.contains(derived) { candidates.append(derived) }
    }
    if !candidates.contains(defaultAppGroupId) {
      candidates.append(defaultAppGroupId)
    }
    for groupId in candidates {
      if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
        return url
      }
    }
    return nil
  }

  private var activeTexture: OsmiumIosVideoTexture?
  private var lastSelfClipboardWriteMs: Int64 = 0
  private var initialDeepLink: String?
  private var pendingSharedFiles: [String] = []
  private var pendingShareTargetDeviceId: String?
  private let sharedFilesLock = NSLock()
  private var clipboardObserver: NSObjectProtocol?
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var activeQuickLookSource: OsmiumQuickLookSource?
  private var activePhotoPicker: OsmiumPhotoPickerCoordinator?

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    super.init()
    setupChannels()
  }

  deinit {
    pendingNetworkWorkItem?.cancel()
    pathMonitor?.cancel()
    pathMonitor = nil
    stopVoiceRecognition(cancel: true)
    endBackgroundGraceTask()
    destroySurface()
    if let obs = clipboardObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    for obs in lifecycleObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    lifecycleObservers.removeAll()
  }

  private func beginBackgroundGraceTask() {
    endBackgroundGraceTask()
    backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "OsmiumSessionGrace") { [weak self] in
      // OS is about to suspend/freeze the app: notify Dart & immediately burst C++ Disconnect
      // so the Windows host releases cleanly BEFORE sockets are frozen by iOS!
      self?.lifecycleHandler.emit("background_expiring")
      OsmiumMobile_EmergencyDisconnectAll()
      self?.endBackgroundGraceTask()
    }
  }

  private func endBackgroundGraceTask() {
    if backgroundTaskId != .invalid {
      let id = backgroundTaskId
      backgroundTaskId = .invalid
      UIApplication.shared.endBackgroundTask(id)
    }
  }

  private func ensureSharedIncomingDir() -> URL {
    // Stage shared/picked uploads under tmp/ instead of Documents/ so they never
    // bloat the Apple Files "Osmium Next" folder, never sync to iCloud, and can be
    // reclaimed automatically after upload or by iOS under storage pressure.
    let incoming = FileManager.default.temporaryDirectory
      .appendingPathComponent("OsmiumShareStaging", isDirectory: true)
    if !FileManager.default.fileExists(atPath: incoming.path) {
      try? FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
    }
    return incoming
  }

  private func getStorageLocations() -> [String: String] {
    let dirs = ensureVisibleDownloadDirectory()
    let legacyStaging = dirs.docs.appendingPathComponent("OsmiumSharedIncoming", isDirectory: true)
    let inboxDir = dirs.docs.appendingPathComponent("Inbox", isDirectory: true)
    let tempRoot = FileManager.default.temporaryDirectory
    let tempStaging = tempRoot.appendingPathComponent("OsmiumShareStaging", isDirectory: true)
    let appGroupIncoming = Self.resolveAppGroupContainerUrl()?
      .appendingPathComponent("SharedIncoming", isDirectory: true).path ?? ""
    return [
      "documentsDir": dirs.docs.path,
      "receivedDir": dirs.received.path,
      "legacyStagingDir": legacyStaging.path,
      "inboxDir": inboxDir.path,
      "tempStagingDir": tempStaging.path,
      "tempDir": tempRoot.path,
      "appGroupIncomingDir": appGroupIncoming,
    ]
  }

  private func measureEntrySize(_ url: URL) -> Int64 {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
    if !isDir.boolValue {
      let attrs = try? fm.attributesOfItem(atPath: url.path)
      return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }
    var total: Int64 = 0
    if let enumerator = fm.enumerator(
      at: url,
      includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
      options: []
    ) {
      for case let fileUrl as URL in enumerator {
        if let vals = try? fileUrl.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
           vals.isRegularFile == true {
          total += Int64(vals.fileSize ?? 0)
        }
      }
    }
    return total
  }

  private func cleanupNativeStorageAsync(
    mode: String,
    minAgeSeconds: Int,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .utility).async { [weak self] in
      guard let self = self else {
        DispatchQueue.main.async { result(["freedBytes": Int64(0), "deletedCount": 0]) }
        return
      }
      let fm = FileManager.default
      let cutoff = minAgeSeconds > 0 ? Date().addingTimeInterval(-Double(minAgeSeconds)) : nil
      var freed: Int64 = 0
      var deleted = 0

      func shouldDelete(_ url: URL) -> Bool {
        guard let cutoff = cutoff else { return true }
        let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
          ?? (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        guard let modDate = mod else { return true }
        return modDate < cutoff
      }

      func removeChildren(of dir: URL, removeSelfIfEmpty: Bool = false) {
        guard fm.fileExists(atPath: dir.path),
              let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
          return
        }
        for child in children {
          guard shouldDelete(child) else { continue }
          let sz = self.measureEntrySize(child)
          if (try? fm.removeItem(at: child)) != nil {
            freed += sz
            deleted += 1
          }
        }
        if removeSelfIfEmpty {
          let remaining = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
          if remaining.isEmpty {
            try? fm.removeItem(at: dir)
          }
        }
      }

      let dirs = self.ensureVisibleDownloadDirectory()

      // 1. Legacy Documents/OsmiumSharedIncoming (major leak in <= next-2.26!)
      removeChildren(
        of: dirs.docs.appendingPathComponent("OsmiumSharedIncoming", isDirectory: true),
        removeSelfIfEmpty: true
      )

      // 2. Documents/Inbox (system "Open in Osmium Next" copies)
      removeChildren(
        of: dirs.docs.appendingPathComponent("Inbox", isDirectory: true),
        removeSelfIfEmpty: false
      )

      // 3. tmp/OsmiumShareStaging + tmp/OsmiumShare_* + file_picker temp copies
      let tempRoot = fm.temporaryDirectory
      removeChildren(
        of: tempRoot.appendingPathComponent("OsmiumShareStaging", isDirectory: true),
        removeSelfIfEmpty: false
      )
      if let tempEntries = try? fm.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: [.contentModificationDateKey]) {
        for entry in tempEntries {
          let name = entry.lastPathComponent
          if name == "OsmiumShareStaging" { continue }
          let isManagedTemp =
            name.hasPrefix("OsmiumShare_") ||
            name.hasPrefix("OsmiumDownloads") ||
            name.lowercased().contains("file_picker") ||
            mode == "cache" ||
            mode == "all"
          if isManagedTemp && shouldDelete(entry) {
            let sz = self.measureEntrySize(entry)
            if (try? fm.removeItem(at: entry)) != nil {
              freed += sz
              deleted += 1
            }
          }
        }
      }

      // 4. App Group SharedIncoming (.staging always; ready/legacy if old or explicit clean)
      if let groupBase = Self.resolveAppGroupContainerUrl() {
        let incomingRoot = groupBase.appendingPathComponent("SharedIncoming", isDirectory: true)
        removeChildren(of: incomingRoot.appendingPathComponent(".staging", isDirectory: true))
        if mode == "all" || cutoff != nil {
          removeChildren(of: incomingRoot.appendingPathComponent("ready", isDirectory: true))
        }
        if let rootEntries = try? fm.contentsOfDirectory(at: incomingRoot, includingPropertiesForKeys: [.contentModificationDateKey]) {
          for entry in rootEntries {
            let name = entry.lastPathComponent
            if name == ".staging" || name == "ready" { continue }
            if shouldDelete(entry) {
              let sz = self.measureEntrySize(entry)
              if (try? fm.removeItem(at: entry)) != nil {
                freed += sz
                deleted += 1
              }
            }
          }
        }
      }

      // 5. Orphaned pre-allocated .osmium.part download fragments inside Documents/OsmiumReceived
      if let enumerator = fm.enumerator(
        at: dirs.received,
        includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
        options: []
      ) {
        var partUrls: [URL] = []
        for case let fileUrl as URL in enumerator {
          if fileUrl.lastPathComponent.hasSuffix(".osmium.part") && shouldDelete(fileUrl) {
            partUrls.append(fileUrl)
          }
        }
        for p in partUrls {
          let sz = self.measureEntrySize(p)
          if (try? fm.removeItem(at: p)) != nil {
            freed += sz
            deleted += 1
          }
        }
      }

      // 6. Full "清空并删除" mode: also remove all user received files inside Documents/OsmiumReceived
      if mode == "all" {
        removeChildren(of: dirs.received, removeSelfIfEmpty: false)
      }

      DispatchQueue.main.async {
        result([
          "freedBytes": freed,
          "deletedCount": deleted,
        ])
      }
    }
  }

  private func uniqueDestUrl(named rawName: String, in dir: URL) -> URL {
    let clean = rawName
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let fileName = clean.isEmpty ? "shared_item" : clean
    var candidate = dir.appendingPathComponent(fileName)
    if !FileManager.default.fileExists(atPath: candidate.path) {
      return candidate
    }
    let stem = candidate.deletingPathExtension().lastPathComponent
    let ext = candidate.pathExtension
    for idx in 1...999 {
      let next = ext.isEmpty ? "\(stem)_\(idx)" : "\(stem)_\(idx).\(ext)"
      candidate = dir.appendingPathComponent(next)
      if !FileManager.default.fileExists(atPath: candidate.path) {
        return candidate
      }
    }
    return dir.appendingPathComponent("\(UUID().uuidString)_\(fileName)")
  }

  private func deliverSharedFiles(_ paths: [String]) {
    let valid = paths.filter { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) }
    guard !valid.isEmpty else { return }
    if sharedFilesHandler.sink != nil {
      sharedFilesHandler.emit(valid)
    } else {
      sharedFilesLock.lock()
      pendingSharedFiles.append(contentsOf: valid)
      sharedFilesLock.unlock()
    }
  }

  private func drainPendingSharedFiles() -> [String] {
    sharedFilesLock.lock()
    let copy = pendingSharedFiles
    pendingSharedFiles.removeAll()
    sharedFilesLock.unlock()
    return copy
  }

  private func setPendingShareTargetDeviceId(_ raw: String?) {
    let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    sharedFilesLock.lock()
    pendingShareTargetDeviceId = trimmed
    sharedFilesLock.unlock()
  }

  private func consumePendingShareTargetDeviceId() -> String? {
    sharedFilesLock.lock()
    let target = pendingShareTargetDeviceId
    pendingShareTargetDeviceId = nil
    sharedFilesLock.unlock()
    return target
  }

  private func syncShareExtensionDevices(_ devices: [[String: Any]]) -> Bool {
    guard let groupBase = Self.resolveAppGroupContainerUrl() else {
      return false
    }
    let snapshotUrl = groupBase.appendingPathComponent("devices_snapshot.json")
    guard let data = try? JSONSerialization.data(withJSONObject: devices, options: []) else {
      return false
    }
    do {
      try data.write(to: snapshotUrl, options: .atomic)
      return true
    } catch {
      return false
    }
  }

  private func checkAppGroupAndPasteboardInbox() {
    var imported: [String] = []
    var targetDeviceId: String?

    if let groupBase = Self.resolveAppGroupContainerUrl() {
      let incomingRoot = groupBase.appendingPathComponent("SharedIncoming", isDirectory: true)
      let readyRoot = incomingRoot.appendingPathComponent("ready", isDirectory: true)
      let manifestUrl = readyRoot.appendingPathComponent("pending_batch.json")
      let legacyManifestUrl = incomingRoot.appendingPathComponent("pending_batch.json")

      var manifestBatch: String = ""
      for mUrl in [manifestUrl, legacyManifestUrl] {
        if let data = try? Data(contentsOf: mUrl),
           let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
          let b = (obj["batch"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          if manifestBatch.isEmpty && !b.isEmpty { manifestBatch = b }
          let tid = (obj["targetDeviceId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          if (targetDeviceId ?? "").isEmpty && !tid.isEmpty { targetDeviceId = tid }
          try? FileManager.default.removeItem(at: mUrl)
        }
      }

      var candidateDirs: [URL] = []
      if !manifestBatch.isEmpty {
        let readyDir = readyRoot.appendingPathComponent(manifestBatch, isDirectory: true)
        if FileManager.default.fileExists(atPath: readyDir.path) {
          candidateDirs.append(readyDir)
        }
        let legacyDir = incomingRoot.appendingPathComponent(manifestBatch, isDirectory: true)
        if FileManager.default.fileExists(atPath: legacyDir.path) && !candidateDirs.contains(legacyDir) {
          candidateDirs.append(legacyDir)
        }
      }
      // Only scan committed `ready/` subdirectories (never touch `.staging/` in-progress imports!)
      if let entries = try? FileManager.default.contentsOfDirectory(
        at: readyRoot,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      ) {
        for entry in entries {
          let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
          if isDir && !candidateDirs.contains(entry) {
            candidateDirs.append(entry)
          }
        }
      }

      for batchDir in candidateDirs {
        let batchName = batchDir.lastPathComponent
        let destRoot = ensureSharedIncomingDir().appendingPathComponent(
          batchName.isEmpty ? UUID().uuidString : batchName,
          isDirectory: true
        )
        try? FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        if let children = try? FileManager.default.contentsOfDirectory(
          at: batchDir,
          includingPropertiesForKeys: nil
        ) {
          for child in children {
            let dest = uniqueDestUrl(named: child.lastPathComponent, in: destRoot)
            if (try? FileManager.default.copyItem(at: child, to: dest)) != nil {
              imported.append(dest.path)
            }
          }
        }
        try? FileManager.default.removeItem(at: batchDir)
      }
    }

    if imported.isEmpty,
       let rawData = UIPasteboard.general.data(forPasteboardType: Self.pasteboardPayloadKey),
       let plist = try? PropertyListSerialization.propertyList(
         from: rawData,
         options: [],
         format: nil
       ) as? [String: Any],
       let files = plist["files"] as? [[String: Any]] {
      let batch = (plist["batch"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let tid = (plist["targetDeviceId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      if !tid.isEmpty { targetDeviceId = tid }
      let destRoot = ensureSharedIncomingDir().appendingPathComponent(
        batch.isEmpty ? UUID().uuidString : batch,
        isDirectory: true
      )
      try? FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
      for entry in files {
        guard let name = entry["name"] as? String,
              let data = entry["data"] as? Data else { continue }
        let dest = uniqueDestUrl(named: name, in: destRoot)
        if (try? data.write(to: dest, options: .atomic)) != nil {
          imported.append(dest.path)
        }
      }
      UIPasteboard.general.items = UIPasteboard.general.items.filter {
        $0[Self.pasteboardPayloadKey] == nil
      }
    }

    if let tid = targetDeviceId, !tid.isEmpty {
      setPendingShareTargetDeviceId(tid)
    }
    if !imported.isEmpty {
      deliverSharedFiles(imported)
    }
  }

  private func importSharedIntakeUrl(_ url: URL) {
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let source = components?.queryItems?.first(where: { $0.name == "source" })?.value ?? ""
    let batch = components?.queryItems?.first(where: { $0.name == "batch" })?.value ?? ""
    let target = components?.queryItems?.first(where: { $0.name == "target" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !target.isEmpty {
      setPendingShareTargetDeviceId(target)
    }

    let destRoot = ensureSharedIncomingDir().appendingPathComponent(
      batch.isEmpty ? UUID().uuidString : batch,
      isDirectory: true
    )
    try? FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

    var imported: [String] = []
    if source == "appgroup" || !batch.isEmpty,
       let groupBase = Self.resolveAppGroupContainerUrl() {
      let incomingRoot = groupBase.appendingPathComponent("SharedIncoming", isDirectory: true)
      let readyRoot = incomingRoot.appendingPathComponent("ready", isDirectory: true)
      for mUrl in [
        readyRoot.appendingPathComponent("pending_batch.json"),
        incomingRoot.appendingPathComponent("pending_batch.json"),
      ] {
        if target.isEmpty,
           let data = try? Data(contentsOf: mUrl),
           let obj = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
           let tid = obj["targetDeviceId"] as? String, !tid.isEmpty {
          setPendingShareTargetDeviceId(tid)
        }
        try? FileManager.default.removeItem(at: mUrl)
      }

      let candidateBatchDirs = [
        readyRoot.appendingPathComponent(batch, isDirectory: true),
        incomingRoot.appendingPathComponent(batch, isDirectory: true),
      ]
      for batchDir in candidateBatchDirs where FileManager.default.fileExists(atPath: batchDir.path) {
        if let children = try? FileManager.default.contentsOfDirectory(
          at: batchDir,
          includingPropertiesForKeys: nil
        ) {
          for child in children {
            let dest = uniqueDestUrl(named: child.lastPathComponent, in: destRoot)
            if (try? FileManager.default.copyItem(at: child, to: dest)) != nil {
              imported.append(dest.path)
            }
          }
          try? FileManager.default.removeItem(at: batchDir)
        }
      }
    }

    if imported.isEmpty,
       let rawData = UIPasteboard.general.data(forPasteboardType: Self.pasteboardPayloadKey),
       let plist = try? PropertyListSerialization.propertyList(
         from: rawData,
         options: [],
         format: nil
       ) as? [String: Any],
       let files = plist["files"] as? [[String: Any]] {
      if target.isEmpty, let tid = plist["targetDeviceId"] as? String, !tid.isEmpty {
        setPendingShareTargetDeviceId(tid)
      }
      for entry in files {
        guard let name = entry["name"] as? String,
              let data = entry["data"] as? Data else { continue }
        let dest = uniqueDestUrl(named: name, in: destRoot)
        if (try? data.write(to: dest, options: .atomic)) != nil {
          imported.append(dest.path)
        }
      }
      // Clear transient share payload from pasteboard once consumed.
      UIPasteboard.general.items = UIPasteboard.general.items.filter {
        $0[Self.pasteboardPayloadKey] == nil
      }
    }

    if !imported.isEmpty {
      deliverSharedFiles(imported)
    } else {
      checkAppGroupAndPasteboardInbox()
    }
  }

  func handleIncomingUrl(_ url: URL) {
    if url.isFileURL {
      let accessed = url.startAccessingSecurityScopedResource()
      defer {
        if accessed { url.stopAccessingSecurityScopedResource() }
      }
      let destDir = ensureSharedIncomingDir()
      let dest = uniqueDestUrl(named: url.lastPathComponent, in: destDir)
      if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
        deliverSharedFiles([dest.path])
      } else if let data = try? Data(contentsOf: url),
                (try? data.write(to: dest, options: .atomic)) != nil {
        deliverSharedFiles([dest.path])
      }
      return
    }
    guard url.scheme?.lowercased() == "osmium" else { return }
    if url.host?.lowercased() == "shared-intake" {
      importSharedIntakeUrl(url)
      return
    }
    let str = url.absoluteString
    if deepLinkHandler.sink != nil {
      deepLinkHandler.emit(str)
    } else {
      initialDeepLink = str
    }
  }

  private func setupChannels() {
    let messenger = registrar.messenger()
    FlutterEventChannel(name: "com.osmium.mobile/input_events", binaryMessenger: messenger)
      .setStreamHandler(inputHandler)
    FlutterEventChannel(name: "com.osmium.mobile/deep_links", binaryMessenger: messenger)
      .setStreamHandler(deepLinkHandler)
    FlutterEventChannel(name: "com.osmium.mobile/shared_files", binaryMessenger: messenger)
      .setStreamHandler(sharedFilesHandler)
    FlutterEventChannel(name: "com.osmium.mobile/clipboard", binaryMessenger: messenger)
      .setStreamHandler(clipboardHandler)
    FlutterEventChannel(name: "com.osmium.mobile/lifecycle_events", binaryMessenger: messenger)
      .setStreamHandler(lifecycleHandler)
    FlutterEventChannel(name: "com.osmium.mobile/network_events", binaryMessenger: messenger)
      .setStreamHandler(networkHandler)
    FlutterEventChannel(name: "com.osmium.mobile/voice_events", binaryMessenger: messenger)
      .setStreamHandler(voiceHandler)
    startNetworkPathMonitor()

    let nc = NotificationCenter.default
    lifecycleObservers.append(
      nc.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.beginBackgroundGraceTask()
        self?.lifecycleHandler.emit("app_backgrounded")
      }
    )
    lifecycleObservers.append(
      nc.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.endBackgroundGraceTask()
        self?.lifecycleHandler.emit("app_foregrounded")
        self?.checkAppGroupAndPasteboardInbox()
      }
    )
    lifecycleObservers.append(
      nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.checkAppGroupAndPasteboardInbox()
      }
    )
    lifecycleObservers.append(
      nc.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] _ in
        self?.lifecycleHandler.emit("app_terminating")
        OsmiumMobile_EmergencyDisconnectAll()
        self?.endBackgroundGraceTask()
      }
    )
    lifecycleObservers.append(
      nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
        self?.lifecycleHandler.emit("app_terminating")
        OsmiumMobile_EmergencyDisconnectAll()
        self?.endBackgroundGraceTask()
      }
    )

    clipboardObserver = NotificationCenter.default.addObserver(
      forName: UIPasteboard.changedNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self = self else { return }
      let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
      if nowMs - self.lastSelfClipboardWriteMs < 750 { return }
      self.clipboardHandler.emit("changed")
    }

    let methodChannel = FlutterMethodChannel(name: "com.osmium.mobile/native", binaryMessenger: messenger)
    methodChannel.setMethodCallHandler { [weak self] call, result in
      self?.handleMethodCall(call, result: result)
    }
  }

  private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "getAppVersionCode":
      let raw = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
      result(Int(raw) ?? 1)
    case "getDeviceProfile":
      result(buildDeviceProfile())
    case "getInitialDeepLink":
      let link = initialDeepLink
      initialDeepLink = nil
      result(link)
    case "getInitialSharedFiles":
      checkAppGroupAndPasteboardInbox()
      result(drainPendingSharedFiles())
    case "getPendingShareTargetDeviceId":
      result(consumePendingShareTargetDeviceId())
    case "syncShareExtensionDevices":
      let devices = args?["devices"] as? [[String: Any]] ?? []
      result(syncShareExtensionDevices(devices))
    case "getStorageLocations":
      result(getStorageLocations())
    case "cleanupNativeStorage":
      let mode = (args?["mode"] as? String ?? "cache").trimmingCharacters(in: .whitespacesAndNewlines)
      let minAgeSeconds = (args?["minAgeSeconds"] as? Int) ?? 0
      cleanupNativeStorageAsync(mode: mode, minAgeSeconds: minAgeSeconds, result: result)
    case "pickPhotosMedia":
      pickPhotosMediaOnMain(result: result)
    case "markSelfClipboardWrite":
      lastSelfClipboardWriteMs = Int64(Date().timeIntervalSince1970 * 1000)
      result(true)
    case "openExternalUrl":
      if let raw = args?["url"] as? String, let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
         (url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http") {
        DispatchQueue.main.async {
          UIApplication.shared.open(url, options: [:]) { ok in
            result(ok)
          }
        }
      } else {
        result(false)
      }
    case "openLocalFile":
      let path = (args?["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      openLocalFileOnMain(path, result: result)
    case "shareLocalFile":
      let path = (args?["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      shareLocalFileOnMain(path, result: result)
    case "revealInFiles":
      let path = (args?["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      revealInFilesOnMain(path, result: result)
    case "saveToPhotos":
      let path = (args?["path"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      saveToPhotosAsync(path, result: result)
    case "createSurface":
      result(createSurface())
    case "resizeSurface":
      result(true)
    case "rebindSurface":
      result(activeTexture?.surfaceHandleId ?? 0)
    case "destroySurface":
      destroySurface()
      result(true)
    case "setPointerCapture":
      result(false)
    case "setImmersiveMode":
      result(true)
    case "setOrientationLock":
      let mode = args?["mode"] as? Int ?? 0
      applyOrientationLock(mode)
      result(true)
    case "compressAvatar":
      if let typed = args?["bytes"] as? FlutterStandardTypedData {
        result(compressAvatarToDataUri(typed.data))
      } else {
        result(nil)
      }
    case "readClipboardImage":
      if let image = UIPasteboard.general.image, let png = image.pngData() {
        result(FlutterStandardTypedData(bytes: png))
      } else {
        result(nil)
      }
    case "writeClipboardImage":
      if let typed = args?["bytes"] as? FlutterStandardTypedData, let img = UIImage(data: typed.data) {
        lastSelfClipboardWriteMs = Int64(Date().timeIntervalSince1970 * 1000)
        UIPasteboard.general.image = img
        result(true)
      } else {
        result(false)
      }
    case "showMirroredNotification":
      let title = (args?["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let body = (args?["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let appName = (args?["appName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let fromDevice = (args?["fromDevice"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let content = UNMutableNotificationContent()
      content.title = title.isEmpty ? (appName.isEmpty ? "Osmium Next" : appName) : title
      content.subtitle = fromDevice
      content.body = body
      content.sound = .default
      let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
      UNUserNotificationCenter.current().add(req) { err in
        result(err == nil)
      }
    case "showSessionStatusNotification":
      let title = (args?["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let body = (args?["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let content = UNMutableNotificationContent()
      content.title = title.isEmpty ? "Osmium Next" : title
      content.body = body
      let req = UNNotificationRequest(identifier: "osmium_session_status", content: content, trigger: nil)
      UNUserNotificationCenter.current().add(req) { err in
        result(err == nil)
      }
    case "cancelSessionStatusNotification":
      UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["osmium_session_status"])
      UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["osmium_session_status"])
      result(true)
    case "requestPostNotificationsPermission":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
        DispatchQueue.main.async { result(granted) }
      }
    case "isPostNotificationsGranted":
      UNUserNotificationCenter.current().getNotificationSettings { settings in
        let ok = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        DispatchQueue.main.async { result(ok) }
      }
    case "startVoiceInput":
      let locale = (args?["locale"] as? String ?? "zh-CN").trimmingCharacters(in: .whitespacesAndNewlines)
      startVoiceRecognition(localeId: locale.isEmpty ? "zh-CN" : locale, result: result)
    case "stopVoiceInput":
      let cancel = (args?["cancel"] as? Bool) ?? false
      stopVoiceRecognition(cancel: cancel)
      result(true)
    default:
      result(false)
    }
  }

  private func startVoiceRecognition(localeId: String, result: @escaping FlutterResult) {
    SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
      guard let self = self else { return }
      guard authStatus == .authorized else {
        DispatchQueue.main.async {
          self.voiceHandler.emit(["type": "error", "code": "permission_denied"])
          result(false)
        }
        return
      }
      AVAudioSession.sharedInstance().requestRecordPermission { [weak self] micGranted in
        guard let self = self else { return }
        DispatchQueue.main.async {
          guard micGranted else {
            self.voiceHandler.emit(["type": "error", "code": "mic_denied"])
            result(false)
            return
          }
          self.beginSpeechSessionOnMain(localeId: localeId, result: result)
        }
      }
    }
  }

  private func beginSpeechSessionOnMain(localeId: String, result: @escaping FlutterResult) {
    stopVoiceRecognition(cancel: true)

    let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId))
      ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
      ?? SFSpeechRecognizer()
    guard let rec = recognizer, rec.isAvailable else {
      voiceHandler.emit(["type": "error", "code": "unavailable"])
      result(false)
      return
    }

    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
      try session.setActive(true, options: .notifyOthersOnDeactivation)

      let engine = AVAudioEngine()
      let req = SFSpeechAudioBufferRecognitionRequest()
      req.shouldReportPartialResults = true
      if #available(iOS 16.0, *) {
        req.addsPunctuation = true
      }

      let inputNode = engine.inputNode
      let rawFormat = inputNode.outputFormat(forBus: 0)
      let tapFormat: AVAudioFormat? =
        (rawFormat.sampleRate > 0 && rawFormat.channelCount > 0) ? rawFormat : nil
      inputNode.removeTap(onBus: 0)
      inputNode.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { buffer, _ in
        req.append(buffer)
      }

      engine.prepare()
      try engine.start()

      self.voiceSessionGen += 1
      let sessionGen = self.voiceSessionGen
      self.audioEngine = engine
      self.speechRecognizer = rec
      self.speechRequest = req
      self.lastVoiceTranscript = ""
      self.voiceFinalEmitted = false

      self.speechTask = rec.recognitionTask(with: req) { [weak self] speechRes, err in
        DispatchQueue.main.async {
          guard let self = self, self.voiceSessionGen == sessionGen else { return }
          if let r = speechRes {
            let text = r.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
              self.lastVoiceTranscript = text
            }
            if r.isFinal {
              if !self.voiceFinalEmitted {
                self.voiceFinalEmitted = true
                self.voiceHandler.emit(["type": "final", "text": self.lastVoiceTranscript])
              }
              self.cleanupSpeechResourcesOnMain()
            } else if !text.isEmpty {
              self.voiceHandler.emit(["type": "partial", "text": text])
            }
          }
          if err != nil {
            if !self.voiceFinalEmitted {
              self.voiceFinalEmitted = true
              if !self.lastVoiceTranscript.isEmpty {
                self.voiceHandler.emit(["type": "final", "text": self.lastVoiceTranscript])
              } else {
                self.voiceHandler.emit(["type": "error", "code": "recognition_error"])
              }
            }
            self.cleanupSpeechResourcesOnMain()
          }
        }
      }

      voiceHandler.emit(["type": "ready"])
      result(true)
    } catch {
      cleanupSpeechResourcesOnMain()
      voiceHandler.emit(["type": "error", "code": "audio_error"])
      result(false)
    }
  }

  private func stopVoiceRecognition(cancel: Bool) {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in
        self?.stopVoiceRecognition(cancel: cancel)
      }
      return
    }
    audioEngine?.stop()
    audioEngine?.inputNode.removeTap(onBus: 0)
    speechRequest?.endAudio()
    if cancel {
      voiceSessionGen += 1
      voiceFinalEmitted = true
      speechTask?.cancel()
      cleanupSpeechResourcesOnMain()
    } else {
      // Allow Apple SFSpeechRecognizer a brief moment to emit isFinal; if still pending, commit latest transcript.
      let expectedGen = voiceSessionGen
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
        guard let self = self, self.voiceSessionGen == expectedGen else { return }
        if !self.voiceFinalEmitted {
          self.voiceFinalEmitted = true
          self.voiceHandler.emit(["type": "final", "text": self.lastVoiceTranscript])
          self.cleanupSpeechResourcesOnMain()
        }
      }
    }
  }

  private func cleanupSpeechResourcesOnMain() {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in
        self?.cleanupSpeechResourcesOnMain()
      }
      return
    }
    audioEngine?.stop()
    audioEngine?.inputNode.removeTap(onBus: 0)
    audioEngine = nil
    speechRequest = nil
    speechTask = nil
    speechRecognizer = nil
  }

  private func createSurface() -> [String: Int64] {
    destroySurface()
    let registry = registrar.textures()
    let texture = OsmiumIosVideoTexture(registry: registry)
    let tid = registry.register(texture)
    texture.textureId = tid
    let opaqueSelf = Unmanaged.passUnretained(texture).toOpaque()
    let handleId = OsmiumApple_RegisterSurface({ userData, pbUnmanaged in
      guard let userData = userData, let pbUnmanaged = pbUnmanaged else { return }
      let tex = Unmanaged<OsmiumIosVideoTexture>.fromOpaque(userData).takeUnretainedValue()
      tex.updatePixelBuffer(pbUnmanaged.takeUnretainedValue())
    }, opaqueSelf)
    texture.surfaceHandleId = handleId
    activeTexture = texture
    inputHandler.emit(["kind": "surface_changed", "surfaceHandleId": handleId])
    return ["textureId": tid, "surfaceHandleId": handleId]
  }

  private func destroySurface() {
    guard let tex = activeTexture else { return }
    activeTexture = nil
    if tex.surfaceHandleId > 0 {
      OsmiumApple_UnregisterSurface(tex.surfaceHandleId)
      tex.surfaceHandleId = 0
    }
    if tex.textureId >= 0 {
      registrar.textures().unregisterTexture(tex.textureId)
      tex.textureId = -1
    }
    tex.clear()
  }

  private func ensureVisibleDownloadDirectory() -> (docs: URL, received: URL) {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
    let received = docs.appendingPathComponent("OsmiumReceived", isDirectory: true)
    if !FileManager.default.fileExists(atPath: received.path) {
      try? FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
    }
    return (docs, received)
  }

  private func buildDeviceProfile() -> [String: Any] {
    let isPad = UIDevice.current.userInterfaceIdiom == .pad
    let dirs = ensureVisibleDownloadDirectory()
    let rawName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
    let fallbackName = isPad ? "iPad" : "iPhone"
    let deviceName = rawName.isEmpty ? fallbackName : rawName
    return [
      "os": isPad ? "iPadOS" : "iOS",
      "idiom": isPad ? "tablet" : "phone",
      "platform": isPad ? "ipados" : "ios",
      "model": isPad ? "iPad" : "iPhone",
      "deviceName": deviceName,
      "documentsDir": dirs.docs.path,
      "defaultDownloadDir": dirs.received.path,
    ]
  }

  private func topMostViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let keyWindow = scenes
      .flatMap { $0.windows }
      .first(where: { $0.isKeyWindow })
      ?? scenes.flatMap { $0.windows }.first
    var top = keyWindow?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }

  private func configurePopoverIfNeeded(_ vc: UIViewController, host: UIViewController) {
    if let popover = vc.popoverPresentationController {
      popover.sourceView = host.view
      popover.sourceRect = CGRect(
        x: host.view.bounds.midX,
        y: host.view.bounds.midY,
        width: 1,
        height: 1
      )
      popover.permittedArrowDirections = []
    }
  }

  private func openLocalFileOnMain(_ path: String, result: @escaping FlutterResult) {
    guard !path.isEmpty else {
      result(false)
      return
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
      result(false)
      return
    }
    if isDir.boolValue {
      revealInFilesOnMain(path, result: result)
      return
    }
    let fileUrl = URL(fileURLWithPath: path)
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let host = self.topMostViewController() else {
        result(false)
        return
      }
      if QLPreviewController.canPreview(fileUrl as NSURL) {
        let source = OsmiumQuickLookSource(fileUrl: fileUrl)
        self.activeQuickLookSource = source
        let ql = QLPreviewController()
        ql.dataSource = source
        ql.modalPresentationStyle = .fullScreen
        host.present(ql, animated: true) {
          result(true)
        }
      } else {
        // Unsupported Quick Look format (e.g. .exe/.apk/.gguf): present native Share / Open-In sheet
        let activity = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
        self.configurePopoverIfNeeded(activity, host: host)
        host.present(activity, animated: true) {
          result(true)
        }
      }
    }
  }

  private func shareLocalFileOnMain(_ path: String, result: @escaping FlutterResult) {
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
      result(false)
      return
    }
    let fileUrl = URL(fileURLWithPath: path)
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let host = self.topMostViewController() else {
        result(false)
        return
      }
      let activity = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
      self.configurePopoverIfNeeded(activity, host: host)
      host.present(activity, animated: true) {
        result(true)
      }
    }
  }

  private func revealInFilesOnMain(_ path: String, result: @escaping FlutterResult) {
    let dirs = ensureVisibleDownloadDirectory()
    var targetDir = dirs.received
    if !path.isEmpty {
      var isDir: ObjCBool = false
      if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
        let u = URL(fileURLWithPath: path)
        targetDir = isDir.boolValue ? u : u.deletingLastPathComponent()
      }
    }
    let fileSchemeUrl = targetDir.absoluteString
    let filesAppUrlString = fileSchemeUrl.replacingOccurrences(of: "file://", with: "shareddocuments://")
    guard let filesUrl = URL(string: filesAppUrlString) else {
      result(false)
      return
    }
    DispatchQueue.main.async {
      UIApplication.shared.open(filesUrl, options: [:]) { ok in
        result(ok)
      }
    }
  }

  private func pickPhotosMediaOnMain(result: @escaping FlutterResult) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let host = self.topMostViewController() else {
        result([String]())
        return
      }
      var config = PHPickerConfiguration(photoLibrary: .shared())
      config.selectionLimit = 0
      config.filter = .any(of: [.images, .videos])
      config.preferredAssetRepresentationMode = .current

      let stamp = Int64(Date().timeIntervalSince1970 * 1000)
      let stagingDir = self.ensureSharedIncomingDir()
        .appendingPathComponent("photos_\(stamp)", isDirectory: true)
      let coordinator = OsmiumPhotoPickerCoordinator(stagingDir: stagingDir) { [weak self] paths in
        self?.activePhotoPicker = nil
        result(paths)
      }
      self.activePhotoPicker = coordinator

      let picker = PHPickerViewController(configuration: config)
      picker.delegate = coordinator
      picker.presentationController?.delegate = coordinator
      host.present(picker, animated: true)
    }
  }

  private func saveToPhotosAsync(_ path: String, result: @escaping FlutterResult) {
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
      result(false)
      return
    }
    let url = URL(fileURLWithPath: path)
    let ext = url.pathExtension.lowercased()
    let isVideo = ["mp4", "mov", "m4v", "avi", "mkv", "webm", "3gp"].contains(ext)
    let isImage = ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"].contains(ext)
    guard isImage || isVideo else {
      result(false)
      return
    }
    let performSave = {
      PHPhotoLibrary.shared().performChanges({
        if isVideo {
          PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        } else {
          PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
        }
      }) { success, _ in
        DispatchQueue.main.async { result(success) }
      }
    }
    if #available(iOS 14, *) {
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        if status == .authorized || status == .limited {
          performSave()
        } else {
          DispatchQueue.main.async { result(false) }
        }
      }
    } else {
      PHPhotoLibrary.requestAuthorization { status in
        if status == .authorized {
          performSave()
        } else {
          DispatchQueue.main.async { result(false) }
        }
      }
    }
  }

  private func startNetworkPathMonitor() {
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { [weak self] path in
      guard let self = self else { return }
      let ifaces = path.availableInterfaces.map { "\($0.name):\($0.type)" }.sorted().joined(separator: ",")
      let sig = "\(path.status)|\(ifaces)|\(path.isExpensive)|\(path.isConstrained)"
      if self.lastPathSignature == nil {
        self.lastPathSignature = sig
        return
      }
      if self.lastPathSignature == sig { return }
      self.lastPathSignature = sig
      DispatchQueue.main.async { [weak self] in
        guard let self = self else { return }
        self.pendingNetworkWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
          self?.networkHandler.emit("network_changed")
        }
        self.pendingNetworkWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: item)
      }
    }
    monitor.start(queue: pathMonitorQueue)
    pathMonitor = monitor
  }

  private func applyOrientationLock(_ mode: Int) {
    let isPad = UIDevice.current.userInterfaceIdiom == .pad
    AppDelegate.orientationMask = switch mode {
    case 1: .portrait
    case 2: .landscape
    default: isPad ? .all : .allButUpsideDown
    }
    if #available(iOS 16.0, *) {
      DispatchQueue.main.async {
        for scene in UIApplication.shared.connectedScenes {
          if let ws = scene as? UIWindowScene {
            ws.requestGeometryUpdate(.iOS(interfaceOrientations: AppDelegate.orientationMask))
          }
        }
      }
    }
  }

  private func compressAvatarToDataUri(_ data: Data) -> String? {
    guard let img = UIImage(data: data) else { return nil }
    let side: CGFloat = 128
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side))
    let scaled = renderer.image { _ in
      let scale = max(side / img.size.width, side / img.size.height)
      let w = img.size.width * scale
      let h = img.size.height * scale
      img.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
    }
    var best: Data?
    for q in [CGFloat(0.78), 0.65, 0.50, 0.35] {
      if let jpeg = scaled.jpegData(compressionQuality: q) {
        best = jpeg
        if jpeg.count <= 48 * 1024 { break }
      }
    }
    guard let finalJpeg = best else { return nil }
    return "data:image/jpeg;base64,\(finalJpeg.base64EncodedString())"
  }
}

private final class OsmiumNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound, .badge])
    } else {
      completionHandler([.alert, .sound, .badge])
    }
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  static weak var shared: AppDelegate?
  static var orientationMask: UIInterfaceOrientationMask = .allButUpsideDown
  private let notificationDelegate = OsmiumNotificationDelegate()
  private var osmiumBridge: OsmiumIosPlatformBridge?
  private var pendingSceneUrls: [URL] = []

  func handleSceneIncomingUrl(_ url: URL) {
    if let bridge = osmiumBridge {
      bridge.handleIncomingUrl(url)
    } else {
      pendingSceneUrls.append(url)
    }
  }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    AppDelegate.shared = self
    AppDelegate.orientationMask =
      UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    UNUserNotificationCenter.current().delegate = notificationDelegate
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ application: UIApplication,
    supportedInterfaceOrientationsFor window: UIWindow?
  ) -> UIInterfaceOrientationMask {
    return AppDelegate.orientationMask
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    handleSceneIncomingUrl(url)
    return super.application(app, open: url, options: options)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OsmiumIosPlatformBridge") {
      let bridge = OsmiumIosPlatformBridge(registrar: registrar)
      osmiumBridge = bridge
      if !pendingSceneUrls.isEmpty {
        let urls = pendingSceneUrls
        pendingSceneUrls.removeAll()
        for url in urls {
          bridge.handleIncomingUrl(url)
        }
      }
    }
  }
}
