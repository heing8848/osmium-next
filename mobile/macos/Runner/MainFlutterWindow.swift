import Cocoa
import CoreVideo
import FlutterMacOS
import UserNotifications

typealias OsmiumAppleFrameCallback = @convention(c) (UnsafeMutableRawPointer?, Unmanaged<CVPixelBuffer>?) -> Void

@_silgen_name("OsmiumApple_RegisterSurface")
func OsmiumApple_RegisterSurface(_ cb: OsmiumAppleFrameCallback, _ userData: UnsafeMutableRawPointer?) -> Int64

@_silgen_name("OsmiumApple_UnregisterSurface")
func OsmiumApple_UnregisterSurface(_ handleId: Int64)

@_silgen_name("OsmiumMobile_EmergencyDisconnectAll")
func OsmiumMobile_EmergencyDisconnectAll()

private final class OsmiumMacVideoTexture: NSObject, FlutterTexture {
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

private final class OsmiumMacStreamHandler: NSObject, FlutterStreamHandler {
  var sink: FlutterEventSink?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  func emit(_ value: Any) {
    DispatchQueue.main.async { [weak self] in
      self?.sink?(value)
    }
  }
}

private final class OsmiumMacPlatformBridge: NSObject {
  private let registrar: FlutterPluginRegistrar
  private weak var window: NSWindow?
  private let inputHandler = OsmiumMacStreamHandler()
  private let deepLinkHandler = OsmiumMacStreamHandler()
  private let sharedFilesHandler = OsmiumMacStreamHandler()
  private let clipboardHandler = OsmiumMacStreamHandler()
  private let lifecycleHandler = OsmiumMacStreamHandler()

  private var activeTexture: OsmiumMacVideoTexture?
  private var clipboardTimer: Timer?
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
  private var lastSelfClipboardWriteMs: Int64 = 0
  private var pointerCaptured = false

  init(registrar: FlutterPluginRegistrar, window: NSWindow) {
    self.registrar = registrar
    self.window = window
    super.init()
    setupChannels()
  }

  deinit {
    for obs in lifecycleObservers {
      NotificationCenter.default.removeObserver(obs)
    }
    lifecycleObservers.removeAll()
    clipboardTimer?.invalidate()
    setPointerCapture(false)
    destroySurface()
  }

  private func setupChannels() {
    let messenger = registrar.messenger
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

    let nc = NotificationCenter.default
    if let win = window {
      lifecycleObservers.append(
        nc.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
          self?.lifecycleHandler.emit("app_terminating")
          OsmiumMobile_EmergencyDisconnectAll()
        }
      )
    }
    lifecycleObservers.append(
      nc.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
        self?.lifecycleHandler.emit("app_terminating")
        OsmiumMobile_EmergencyDisconnectAll()
      }
    )

    clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
      guard let self = self else { return }
      let count = NSPasteboard.general.changeCount
      if count != self.lastPasteboardChangeCount {
        self.lastPasteboardChangeCount = count
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if nowMs - self.lastSelfClipboardWriteMs >= 750 {
          self.clipboardHandler.emit("changed")
        }
      }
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
      let dlBase = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads", isDirectory: true)
      let osmDl = dlBase.appendingPathComponent("Osmium", isDirectory: true)
      if !FileManager.default.fileExists(atPath: osmDl.path) {
        try? FileManager.default.createDirectory(at: osmDl, withIntermediateDirectories: true)
      }
      let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
      let hostName = (Host.current().localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      result([
        "os": "macOS",
        "idiom": "desktop",
        "platform": "macos",
        "model": "Mac",
        "deviceName": hostName.isEmpty ? "Mac" : hostName,
        "documentsDir": docs.path,
        "defaultDownloadDir": osmDl.path,
        "homeDir": NSHomeDirectory(),
      ])
    case "getInitialDeepLink":
      result(nil)
    case "getInitialSharedFiles":
      result([String]())
    case "markSelfClipboardWrite":
      lastSelfClipboardWriteMs = Int64(Date().timeIntervalSince1970 * 1000)
      lastPasteboardChangeCount = NSPasteboard.general.changeCount
      result(true)
    case "openExternalUrl":
      if let raw = args?["url"] as? String,
         let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
         (url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http") {
        result(NSWorkspace.shared.open(url))
      } else {
        result(false)
      }
    case "openLocalFile":
      if let path = args?["path"] as? String, !path.isEmpty {
        result(NSWorkspace.shared.open(URL(fileURLWithPath: path)))
      } else {
        result(false)
      }
    case "shareLocalFile", "revealInFiles":
      if let path = args?["path"] as? String, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        result(true)
      } else {
        result(false)
      }
    case "saveToPhotos":
      result(false)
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
      let enabled = args?["enabled"] as? Bool ?? false
      setPointerCapture(enabled)
      result(pointerCaptured)
    case "setImmersiveMode":
      result(true)
    case "setOrientationLock":
      result(true)
    case "compressAvatar":
      if let typed = args?["bytes"] as? FlutterStandardTypedData {
        result(compressAvatarToDataUri(typed.data))
      } else {
        result(nil)
      }
    case "readClipboardImage":
      if let img = NSImage(pasteboard: NSPasteboard.general),
         let tiff = img.tiffRepresentation,
         let rep = NSBitmapImageRep(data: tiff),
         let png = rep.representation(using: .png, properties: [:]) {
        result(FlutterStandardTypedData(bytes: png))
      } else {
        result(nil)
      }
    case "writeClipboardImage":
      if let typed = args?["bytes"] as? FlutterStandardTypedData, let img = NSImage(data: typed.data) {
        lastSelfClipboardWriteMs = Int64(Date().timeIntervalSince1970 * 1000)
        NSPasteboard.general.clearContents()
        let ok = NSPasteboard.general.writeObjects([img])
        lastPasteboardChangeCount = NSPasteboard.general.changeCount
        result(ok)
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
    case "showSessionStatusNotification", "cancelSessionStatusNotification":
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
    default:
      result(false)
    }
  }

  private func setPointerCapture(_ enabled: Bool) {
    if enabled == pointerCaptured { return }
    pointerCaptured = enabled
    if enabled {
      CGAssociateMouseAndMouseCursorPosition(0)
      NSCursor.hide()
    } else {
      CGAssociateMouseAndMouseCursorPosition(1)
      NSCursor.unhide()
    }
  }

  private func createSurface() -> [String: Int64] {
    destroySurface()
    let registry = registrar.textures
    let texture = OsmiumMacVideoTexture(registry: registry)
    let tid = registry.register(texture)
    texture.textureId = tid
    let opaqueSelf = Unmanaged.passUnretained(texture).toOpaque()
    let handleId = OsmiumApple_RegisterSurface({ userData, pbUnmanaged in
      guard let userData = userData, let pbUnmanaged = pbUnmanaged else { return }
      let tex = Unmanaged<OsmiumMacVideoTexture>.fromOpaque(userData).takeUnretainedValue()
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
      registrar.textures.unregisterTexture(tex.textureId)
      tex.textureId = -1
    }
    tex.clear()
  }

  private func compressAvatarToDataUri(_ data: Data) -> String? {
    guard let img = NSImage(data: data) else { return nil }
    let side = 128
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: side,
      pixelsHigh: side,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    ) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = max(CGFloat(side) / max(1, img.size.width), CGFloat(side) / max(1, img.size.height))
    let w = img.size.width * scale
    let h = img.size.height * scale
    img.draw(in: NSRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
    NSGraphicsContext.restoreGraphicsState()
    guard let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else { return nil }
    return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
  }
}

class MainFlutterWindow: NSWindow {
  private var osmiumBridge: OsmiumMacPlatformBridge?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.setContentSize(NSSize(width: 1200, height: 780))
    self.minSize = NSSize(width: 820, height: 560)
    self.title = "Osmium Next"
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    osmiumBridge = OsmiumMacPlatformBridge(
      registrar: flutterViewController.registrar(forPlugin: "OsmiumMacPlatformBridge"),
      window: self
    )

    super.awakeFromNib()
  }
}
