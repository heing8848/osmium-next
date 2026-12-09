import CoreGraphics
import CoreVideo
import Flutter
import UIKit
import UserNotifications

typealias OsmiumAppleFrameCallback = @convention(c) (UnsafeMutableRawPointer?, Unmanaged<CVPixelBuffer>?) -> Void

@_silgen_name("OsmiumApple_RegisterSurface")
func OsmiumApple_RegisterSurface(_ cb: OsmiumAppleFrameCallback, _ userData: UnsafeMutableRawPointer?) -> Int64

@_silgen_name("OsmiumApple_UnregisterSurface")
func OsmiumApple_UnregisterSurface(_ handleId: Int64)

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

private final class OsmiumIosPlatformBridge: NSObject {
  private let registrar: FlutterPluginRegistrar
  private let inputHandler = OsmiumSimpleStreamHandler()
  private let deepLinkHandler = OsmiumSimpleStreamHandler()
  private let sharedFilesHandler = OsmiumSimpleStreamHandler()
  private let clipboardHandler = OsmiumSimpleStreamHandler()

  private var activeTexture: OsmiumIosVideoTexture?
  private var lastSelfClipboardWriteMs: Int64 = 0
  private var initialDeepLink: String?
  private var clipboardObserver: NSObjectProtocol?

  init(registrar: FlutterPluginRegistrar) {
    self.registrar = registrar
    super.init()
    setupChannels()
  }

  deinit {
    destroySurface()
    if let obs = clipboardObserver {
      NotificationCenter.default.removeObserver(obs)
    }
  }

  func handleIncomingUrl(_ url: URL) {
    guard url.scheme?.lowercased() == "osmium" else { return }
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
    case "getInitialDeepLink":
      let link = initialDeepLink
      initialDeepLink = nil
      result(link)
    case "getInitialSharedFiles":
      result([String]())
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

  private func applyOrientationLock(_ mode: Int) {
    let isPad = UIDevice.current.userInterfaceIdiom == .pad
    AppDelegate.orientationMask = switch mode {
    case 1: isPad ? .all : .portrait
    case 2: isPad ? .landscape : .landscape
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
    guard let jpeg = scaled.jpegData(compressionQuality: 0.78) else { return nil }
    return "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  static var orientationMask: UIInterfaceOrientationMask = .allButUpsideDown
  private var osmiumBridge: OsmiumIosPlatformBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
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
    osmiumBridge?.handleIncomingUrl(url)
    return super.application(app, open: url, options: options)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OsmiumIosPlatformBridge") {
      osmiumBridge = OsmiumIosPlatformBridge(registrar: registrar)
    }
  }
}
