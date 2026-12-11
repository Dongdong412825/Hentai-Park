import Flutter
import UIKit
import UserNotifications
import AVFoundation
import MediaPlayer
import BackgroundTasks
import Network
import WebKit
import CoreText

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  static var authenticating = false
  private var platform: ParkPlatform?
  private var worker: FlutterEngine?
  private var workerPlatform: ParkPlatform?
  private var workerChannel: FlutterMethodChannel?
  private var refreshTask: BGAppRefreshTask?
  private var claims: [FlutterResult] = []
  private var refreshDeadline: DispatchWorkItem?
  private let refreshIdentifier = "com.hentaipark.subscriptions"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshIdentifier, using: .main) {
      [weak self] task in
      guard let self = self, let task = task as? BGAppRefreshTask else { return }
      self.refresh(task)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ParkPlatform")!
    platform = ParkPlatform(messenger: registrar.messenger(), delegate: self,
                            viewController: { registrar.viewController })
  }

  func scheduleSubscriptions(_ hours: Int) throws {
    UserDefaults.standard.set(hours, forKey: "parkSubscriptionHours")
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: refreshIdentifier)
    guard hours > 0 else { return }
    let request = BGAppRefreshTaskRequest(identifier: refreshIdentifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: Double(hours) * 3600)
    try BGTaskScheduler.shared.submit(request)
  }

  func claimSourceEngine(_ result: @escaping FlutterResult) {
    guard worker != nil else { result(nil); return }
    // 前台初始化数据库和配置之前，必须等后台完成取消及持久化。
    claims.append(result)
    cancelWorker()
  }

  private func refresh(_ task: BGAppRefreshTask) {
    let hours = UserDefaults.standard.integer(forKey: "parkSubscriptionHours")
    try? scheduleSubscriptions(hours)
    guard hours > 0, refreshTask == nil else {
      task.setTaskCompleted(success: false)
      return
    }
    // 已存在主引擎时复用它；禁止两个引擎同时改写源配置、会话和订阅。
    if let platform = platform {
      refreshTask = task
      task.expirationHandler = { [weak self, weak task] in
        DispatchQueue.main.async {
          guard let self = self, self.refreshTask === task else { return }
          self.platform?.cancelRefresh()
          self.refreshTask?.setTaskCompleted(success: false)
          self.refreshTask = nil
        }
      }
      platform.refreshSubscriptions { [weak self, weak task] value in
        guard let self = self, self.refreshTask === task else { return }
        self.refreshTask?.setTaskCompleted(success: value as? Bool ?? false)
        self.refreshTask = nil
      }
      return
    }
    guard worker == nil,
          UIApplication.shared.applicationState == .background else {
      task.setTaskCompleted(success: false)
      return
    }
    refreshTask = task
    let engine = FlutterEngine(name: "park-subscriptions", project: nil, allowHeadlessExecution: true)
    worker = engine
    guard engine.run(withEntrypoint: "subscriptionBackgroundMain") else {
      finishRefresh(success: false)
      return
    }
    GeneratedPluginRegistrant.register(with: engine)
    workerPlatform = ParkPlatform(messenger: engine.binaryMessenger, delegate: self,
                                  viewController: { [weak engine] in engine?.viewController })
    // 同一主线程内完成注册，Dart 首次平台消息随后处理。
    let channel = FlutterMethodChannel(name: "hentai_park/subscription_background",
                                       binaryMessenger: engine.binaryMessenger)
    workerChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "finished" else { result(FlutterMethodNotImplemented); return }
      result(nil)
      DispatchQueue.main.async { self?.finishRefresh() }
    }
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async {
        self?.cancelWorker()
      }
    }
  }

  private func cancelWorker() {
    workerChannel?.invokeMethod("cancel", arguments: nil)
    guard refreshDeadline == nil else { return }
    let deadline = DispatchWorkItem { [weak self] in self?.finishRefresh(success: false) }
    refreshDeadline = deadline
    DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: deadline)
  }

  private func finishRefresh(success: Bool = true) {
    refreshDeadline?.cancel()
    refreshDeadline = nil
    refreshTask?.setTaskCompleted(success: success)
    refreshTask = nil
    workerChannel?.setMethodCallHandler(nil)
    workerChannel = nil
    workerPlatform = nil
    worker?.destroyContext()
    worker = nil
    let waiting = claims
    claims.removeAll()
    waiting.forEach { $0(nil) }
  }
}

/// 只实现公开 iOS API；不模拟系统触摸、不关闭 TLS 校验。
private final class ParkPlatform: NSObject {
  private let channel: FlutterMethodChannel
  private let downloads: FlutterMethodChannel
  private weak var delegate: AppDelegate?
  private let viewController: () -> UIViewController?
  /// Flutter 视图所在窗口场景的屏幕；可折叠设备与多显示器下随窗口变化。
  private var screen: UIScreen? { viewController()?.viewIfLoaded?.window?.windowScene?.screen }
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var activeDownloads = 0
  private var originalBrightness: CGFloat?
  private weak var brightnessScreen: UIScreen?
  private var sessionBrightness: CGFloat?
  private var subscriptionReady = false
  private var pendingRefreshes: [FlutterResult] = []
  private let volumeView: MPVolumeView = {
    let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    view.alpha = 0.01
    view.clipsToBounds = true
    view.isUserInteractionEnabled = false
    return view
  }()
  private var volumeObserver: NSKeyValueObservation?
  private var barView: BarRegionView?
  private var voiceID: String?
  private var remoteTargets: [(MPRemoteCommand, Any)] = []

  init(messenger: FlutterBinaryMessenger, delegate: AppDelegate,
       viewController: @escaping () -> UIViewController?) {
    self.delegate = delegate
    self.viewController = viewController
    channel = FlutterMethodChannel(name: "hentai_park/platform", binaryMessenger: messenger)
    downloads = FlutterMethodChannel(name: "hentai_park/downloads", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    downloads.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "update":
        let arguments = call.arguments as? [String: Any]
        self.updateDownloads(arguments?["count"] as? Int ?? 0)
        result(nil)
      case "progress": result(nil) // iOS 没有 Android 的常驻进度通知。
      default: result(FlutterMethodNotImplemented)
      }
    }
    NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
                                           name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(enteredForeground),
                                           name: UIApplication.willEnterForegroundNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(willResignActive),
                                           name: UIApplication.willResignActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive),
                                           name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    remoteTargets.forEach { $0.0.removeTarget($0.1) }
    volumeView.removeFromSuperview()
    if let brightness = originalBrightness { brightnessScreen?.brightness = brightness }
    if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
  }

  func refreshSubscriptions(_ result: @escaping FlutterResult) {
    if subscriptionReady {
      channel.invokeMethod("subscriptionRefresh", arguments: nil, result: result)
    } else {
      pendingRefreshes.append(result)
    }
  }

  func cancelRefresh() {
    let waiting = pendingRefreshes
    pendingRefreshes.removeAll()
    waiting.forEach { $0(false) }
    channel.invokeMethod("cancelSubscriptionRefresh", arguments: nil)
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "claimSourceEngine": delegate?.claimSourceEngine(result)
    case "subscriptionEngineReady":
      subscriptionReady = true
      let waiting = pendingRefreshes
      pendingRefreshes.removeAll()
      for pending in waiting {
        channel.invokeMethod("subscriptionRefresh", arguments: nil, result: pending)
      }
      result(nil)
    case "scheduleSubscriptions":
      do {
        try delegate?.scheduleSubscriptions(call.arguments as? Int ?? 0)
        result(nil)
      } catch { result(FlutterError(code: "BACKGROUND", message: "Background scheduling unavailable", details: nil)) }
    case "setSecure":
      // iOS 不支持通用防截屏；应用锁仅遮盖切后台时的任务快照。
      UserDefaults.standard.set(call.arguments as? Bool ?? false, forKey: "parkPrivateSnapshot")
      result(nil)
    case "setAuthenticating":
      AppDelegate.authenticating = call.arguments as? Bool ?? false
      result(nil)
    case "excludeFromBackup":
      let paths: [String]
      if let list = call.arguments as? [String] {
        paths = list
      } else if let single = call.arguments as? String {
        paths = [single]
      } else {
        paths = []
      }
      var allSucceeded = true
      for path in paths {
        var url = URL(fileURLWithPath: path, isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
          try url.setResourceValues(values)
        } catch {
          allSucceeded = false
        }
      }
      result(allSucceeded)
    case "setWebViewProxy":
      if #available(iOS 17.0, *) {
        let args = call.arguments as? [String: Any]
        let host = (args?["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if host.isEmpty {
          WKWebsiteDataStore.default().proxyConfigurations = []
          result(true)
          return
        }
        guard let portNum = args?["port"] as? Int,
              portNum > 0, portNum <= 65535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(portNum)) else {
          result(false)
          return
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let config = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        if let username = args?["username"] as? String, !username.isEmpty {
          config.applyCredential(username: username, password: args?["password"] as? String ?? "")
        }
        WKWebsiteDataStore.default().proxyConfigurations = [config]
        result(true)
      } else {
        result(false)
      }
    case "watchBarRegion":
      DispatchQueue.main.async { result(self.attachBarRegion()) }
    case "videoLevels":
      installVolumeControl()
      result(["brightness": Double(screen?.brightness ?? 0.5),
              "volume": Double(AVAudioSession.sharedInstance().outputVolume)])
    case "setVideoBrightness":
      let target = CGFloat(min(1, max(0, (call.arguments as? NSNumber)?.doubleValue ?? 0.5)))
      sessionBrightness = target
      applyBrightness(target)
      result(nil)
    case "resetVideoBrightness":
      sessionBrightness = nil
      restoreBrightness()
      result(nil)
    case "setVideoVolume":
      installVolumeControl()
      let value = min(1, max(0, (call.arguments as? NSNumber)?.floatValue ?? 1))
      if let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first {
        slider.setValue(value, animated: false)
        slider.sendActions(for: .valueChanged)
      }
      result(nil)
    case "activateNovelSerif":
      guard let script = call.arguments as? String, ["SC", "TC"].contains(script) else {
        result(false)
        return
      }
      activateNovelSerif(script, result: result)
    case "startVoicePlayback":
      let args = call.arguments as? [String: Any] ?? [:]
      guard let id = args["id"] as? String else { result(false); return }
      do {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .default)
        try audio.setActive(true)
        voiceID = id
        installRemoteControls()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
          MPMediaItemPropertyTitle: args["text"] as? String ?? "HentaiPark",
          MPNowPlayingInfoPropertyPlaybackRate: 0.0,
        ]
        result(true)
      } catch { result(false) }
    case "updateVoicePlayback":
      let args = call.arguments as? [String: Any] ?? [:]
      guard args["id"] as? String == voiceID else { result(nil); return }
      let available = args["available"] as? Bool ?? false
      let playing = available && (args["playing"] as? Bool ?? false)
      remoteTargets.forEach { $0.0.isEnabled = available }
      MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
      result(nil)
    case "stopVoicePlayback":
      if call.arguments as? String == voiceID {
        voiceID = nil
        remoteTargets.forEach { $0.0.removeTarget($0.1) }
        remoteTargets.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
      result(nil)
    case "zhSubtitleSetEnabled":
      let args = call.arguments as? [String: Any] ?? [:]
      let enabled = args["enabled"] as? Bool ?? false
      let fullscreen = args["fullscreen"] as? Bool ?? false
      DispatchQueue.main.async {
        result(ZhSubtitleController.shared.setEnabled(enabled, fullscreen: fullscreen))
      }
    case "zhSubtitleSetFullscreen":
      ZhSubtitleController.shared.setFullscreen(call.arguments as? Bool ?? false)
      result(nil)
    case "zhSubtitleExternalActive":
      ZhSubtitleController.shared.setExternalActive(call.arguments as? Bool ?? false)
      result(nil)
    case "zhSubtitleTranslate":
      let text = call.arguments as? String ?? ""
      DispatchQueue.main.async {
        ZhSubtitleController.shared.translate(text) { translated in
          result(translated)
        }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }

  /// 首次查询时挂上观察视图，之后布局变化（折叠、旋转、分屏）主动推送。
  @MainActor private func attachBarRegion() -> [String: Double]? {
    guard let view = viewController()?.viewIfLoaded else { return nil }
    if barView?.superview !== view {
      barView?.removeFromSuperview()
      let observer = BarRegionView(frame: view.bounds)
      if #available(iOS 27.1, *) {
        observer.registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
          (view: BarRegionView, _: UITraitCollection) in view.setNeedsLayout()
        }
      }
      observer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      observer.isUserInteractionEnabled = false
      observer.accessibilityElementsHidden = true
      observer.onChange = { [weak self] region in
        self?.channel.invokeMethod("barRegion", arguments: region)
      }
      view.addSubview(observer)
      barView = observer
    }
    return barView?.region
  }

  private func installVolumeControl() {
    if volumeView.superview == nil {
      viewController()?.viewIfLoaded?.window?.addSubview(volumeView)
    }
    if volumeObserver == nil {
      volumeObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) {
        [weak self] session, _ in
        DispatchQueue.main.async { self?.channel.invokeMethod("mediaVolume", arguments: Double(session.outputVolume)) }
      }
    }
  }

  private func installRemoteControls() {
    guard remoteTargets.isEmpty else { return }
    let center = MPRemoteCommandCenter.shared()
    for (command, action) in [(center.playCommand, "play"), (center.pauseCommand, "pause"), (center.stopCommand, "stop")] {
      let target = command.addTarget { [weak self] _ in
        guard let self = self, let id = self.voiceID else { return .noSuchContent }
        DispatchQueue.main.async { self.channel.invokeMethod("voiceControl", arguments: ["id": id, "action": action]) }
        return .success
      }
      remoteTargets.append((command, target))
    }
  }

  private func activateNovelSerif(_ script: String, result: @escaping FlutterResult) {
    let faces = ["STSongti-\(script)-Regular", "STSongti-\(script)-Bold"]
    func installed() -> Bool {
      faces.allSatisfy { UIFont(name: $0, size: 16)?.fontName == $0 }
    }
    if installed() { result(true); return }
    let descriptors = faces.map {
      CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: $0] as CFDictionary)
    } as CFArray
    // CoreText 可以从后台回调；完成、失败与同步拒绝统一在主队列交付一次。
    var pending: FlutterResult? = result
    func finish() {
      DispatchQueue.main.async {
        guard let reply = pending else { return }
        pending = nil
        reply(installed())
      }
    }
    let started = CTFontDescriptorMatchFontDescriptorsWithProgressHandler(descriptors, nil) { state, _ in
      if state == .didFinish || state == .didFailWithError { finish() }
      return true
    }
    if !started { finish() }
  }

  private func updateDownloads(_ count: Int) {
    activeDownloads = count
    if count == 0 { endBackgroundTime() }
    else if UIApplication.shared.applicationState == .background { beginBackgroundTime() }
  }

  @objc private func enteredBackground() {
    if activeDownloads > 0 { beginBackgroundTime() }
  }

  @objc private func enteredForeground() { endBackgroundTime() }

  private func restoreBrightness() {
    if let value = originalBrightness { brightnessScreen?.brightness = value }
    originalBrightness = nil
    brightnessScreen = nil
  }

  private func applyBrightness(_ value: CGFloat) {
    guard let current = screen else { return }
    if brightnessScreen !== current {
      restoreBrightness()
      brightnessScreen = current
      originalBrightness = current.brightness
    }
    current.brightness = value
  }

  @objc private func willResignActive() { restoreBrightness() }

  @objc private func didBecomeActive() {
    if let target = sessionBrightness { applyBrightness(target) }
  }

  private func beginBackgroundTime() {
    guard backgroundTask == .invalid else { return }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Park transfers") { [weak self] in
      self?.downloads.invokeMethod("interrupted", arguments: nil)
      self?.endBackgroundTime()
    }
    if backgroundTask == .invalid { downloads.invokeMethod("interrupted", arguments: nil) }
  }

  private func endBackgroundTime() {
    guard backgroundTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }
}

/// 系统决定竖栏所在边，栏区负责避开摄像头、状态区及窗口边缘。
private final class BarRegionView: UIView {
  var onChange: (([String: Double]?) -> Void)?
  private var last: [String: Double]?

  var region: [String: Double]? {
    guard #available(iOS 27.1, *), window != nil else { return nil }
    let left: Bool
    switch traitCollection.verticalBarEdge {
    case .leading: left = effectiveUserInterfaceLayoutDirection == .leftToRight
    case .trailing: left = effectiveUserInterfaceLayoutDirection == .rightToLeft
    default: return nil
    }
    let edge: UIRectEdge = left ? .left : .right
    let insets: UIEdgeInsets
    if #available(iOS 27.2, *) {
      insets = edgeInsets(for: .bar(onEdge: edge))
    } else {
      insets = edgeInsets(for: .bar(onEdge: edge, extent: 48))
    }
    let rect = bounds.inset(by: insets).intersection(bounds)
    guard rect.width >= 44, rect.height >= 44 else { return nil }
    return ["left": Double(rect.minX), "top": Double(rect.minY),
            "right": Double(rect.maxX), "bottom": Double(rect.maxY),
            "width": Double(bounds.width), "height": Double(bounds.height),
            "leftEdge": left ? 1 : 0]
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let current = region
    if current != last {
      last = current
      onChange?(current)
    }
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }
}

// MARK: - 中文字幕翻译（OCR 烧录字幕 / 外挂字幕文本 -> 苹果离线翻译）
// 不联网、不跑 AI。iOS 18+ Translation 框架离线译简体中文；低于 18 明确提示。
import SwiftUI
import Vision
import NaturalLanguage
#if canImport(Translation)
import Translation
#endif

final class ZhSubtitleController: ObservableObject {
  static let shared = ZhSubtitleController()
  @Published var pending: (id: Int, text: String, source: String)?
  private var queue: [(id: Int, text: String, source: String)] = []
  private var completions: [Int: [(String?) -> Void]] = [:]
  private var cache: [String: String] = [:]
  private var cacheOrder: [String] = []
  private var nextID = 0
  private(set) var enabled = false
  private var fullscreen = false
  private var externalActive = false
  private var timer: Timer?
  private var ocrBusy = false
  private var lastCandidate = ""
  private var lastSeen = Date.distantPast
  private var lastFailure = Date.distantPast
  private var overlay: UILabel?
  private var host: UIViewController?

  static var supported: Bool {
    if #available(iOS 18.0, *) { return true }
    return false
  }

  func setEnabled(_ on: Bool, fullscreen: Bool) -> Bool {
    self.fullscreen = fullscreen
    guard ZhSubtitleController.supported else {
      if on { showStatus("中文字幕翻译需要 iOS 18 以上系统（苹果离线翻译）") }
      return false
    }
    enabled = on
    if on {
      installHostIfNeeded()
      showStatus("中文字幕已开，首次使用请确认下载离线语言包")
      prepareLanguages(["ja", "en"])
      startTimer()
    } else {
      stopTimer()
      hideOverlay()
      clearQueue()
    }
    return true
  }

  func setFullscreen(_ value: Bool) { fullscreen = value }
  func setExternalActive(_ value: Bool) {
    externalActive = value
    if value { hideOverlay() }
  }

  func disableForPageExit() {
    enabled = false
    stopTimer()
    hideOverlay()
    clearQueue()
  }

  // MARK: 翻译队列（OCR 与外挂字幕共用）
  func translate(_ text: String, completion: @escaping (String?) -> Void) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { completion(nil); return }
    if ZhSubtitleController.isMostlyChinese(trimmed) { completion(trimmed); return }
    guard ZhSubtitleController.supported else { completion(nil); return }
    installHostIfNeeded()
    let key = ZhSubtitleController.normalize(trimmed)
    if let cached = cache[key] { completion(cached); return }
    if let existing = queue.first(where: { ZhSubtitleController.normalize($0.text) == key }) {
      completions[existing.id, default: []].append(completion)
      return
    }
    nextID += 1
    let request = (id: nextID, text: trimmed, source: detectSource(trimmed))
    completions[request.id] = [completion]
    queue.append(request)
    if pending == nil { pending = request }
  }

  private func prepareLanguages(_ codes: [String]) {
    let samples = ["ja": "こんにちは", "en": "Hello"]
    for code in codes {
      nextID += 1
      let request = (id: nextID, text: samples[code] ?? "Hello", source: code)
      completions[request.id] = [{ _ in }]
      queue.append(request)
      if pending == nil { pending = request }
    }
  }

  func complete(id: Int, text: String) {
    guard let current = pending, current.id == id else { return }
    let key = ZhSubtitleController.normalize(current.text)
    if cache[key] == nil {
      cacheOrder.append(key)
      if cacheOrder.count > 300 { cache.removeValue(forKey: cacheOrder.removeFirst()) }
    }
    cache[key] = text
    let callbacks = completions.removeValue(forKey: id) ?? []
    advance()
    callbacks.forEach { $0(text) }
  }

  func fail(id: Int) {
    guard let current = pending, current.id == id else { return }
    lastFailure = Date()
    let callbacks = completions.removeValue(forKey: id) ?? []
    advance()
    callbacks.forEach { $0(nil) }
  }

  private func advance() {
    if !queue.isEmpty { queue.removeFirst() }
    pending = queue.first
  }

  private func clearQueue() {
    queue.removeAll()
    completions.removeAll()
    pending = nil
  }

  private func detectSource(_ text: String) -> String {
    // 假名出现即日文；否则用语言识别，兜底英文。
    if text.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) {
      return "ja"
    }
    let recognizer = NLLanguageRecognizer()
    recognizer.processString(text)
    let code = recognizer.dominantLanguage?.rawValue ?? "en"
    let supported: Set<String> = ["en", "ja", "ko", "de", "fr", "es", "it", "pt",
                                  "ru", "uk", "ar", "hi", "id", "nl", "pl", "th", "tr", "vi"]
    return supported.contains(code) ? code : "en"
  }

  static func isMostlyChinese(_ text: String) -> Bool {
    var han = 0, kana = 0, latin = 0
    for scalar in text.unicodeScalars {
      switch scalar.value {
      case 0x4E00...0x9FFF: han += 1
      case 0x3040...0x30FF: kana += 1
      case 0x41...0x5A, 0x61...0x7A: latin += 1
      default: break
      }
    }
    return han > 0 && kana == 0 && han >= latin
  }

  static func normalize(_ text: String) -> String {
    text.lowercased().unicodeScalars.filter {
      CharacterSet.alphanumerics.contains($0)
    }.map(String.init).joined()
  }

  // MARK: OCR 截帧
  private func startTimer() {
    guard timer == nil else { return }
    timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
      self?.tick()
    }
  }

  private func stopTimer() {
    timer?.invalidate()
    timer = nil
  }

  private func keyWindow() -> UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
  }

  private func tick() {
    guard enabled, !externalActive, !ocrBusy,
          UIApplication.shared.applicationState == .active,
          let window = keyWindow() else { return }
    if Date().timeIntervalSince(lastSeen) > 5, overlay?.text != nil,
       !(overlay?.text?.hasPrefix("中文字幕") ?? false) {
      hideOverlay()
      lastCandidate = ""
    }
    ocrBusy = true
    let wasHidden = overlay?.isHidden ?? true
    overlay?.isHidden = true
    let renderer = UIGraphicsImageRenderer(size: window.bounds.size)
    let image = renderer.image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
    }
    overlay?.isHidden = wasHidden
    guard let cg = image.cgImage else { ocrBusy = false; return }
    let landscape = window.bounds.width > window.bounds.height
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let candidate = ZhSubtitleController.recognize(cg, landscape: landscape)
      DispatchQueue.main.async {
        guard let self = self else { return }
        self.ocrBusy = false
        guard self.enabled, let candidate = candidate else { return }
        self.handle(candidate)
      }
    }
  }

  private func handle(_ candidate: String) {
    if ZhSubtitleController.normalize(candidate) == ZhSubtitleController.normalize(lastCandidate) {
      lastSeen = Date()
      return
    }
    lastCandidate = candidate
    lastSeen = Date()
    if ZhSubtitleController.isMostlyChinese(candidate) {
      showOverlay(candidate)
      return
    }
    // 先显示原文，译文回来再替换，不闪空白。
    showOverlay(candidate)
    if Date().timeIntervalSince(lastFailure) < 30 { return }
    translate(candidate) { [weak self] text in
      guard let self = self, self.enabled else { return }
      guard ZhSubtitleController.normalize(self.lastCandidate)
              == ZhSubtitleController.normalize(candidate) else { return }
      if let text = text {
        self.showOverlay(text)
        self.lastSeen = Date()
      }
    }
  }

  static func recognize(_ frame: CGImage, landscape: Bool) -> String? {
    let width = frame.width, height = frame.height
    guard width > 0, height > 0 else { return nil }
    // 横屏全屏：字幕在画面底部 45%；竖屏内嵌：视频在上部，取 10%~48%。
    let crop: CGRect
    if landscape {
      crop = CGRect(x: 0, y: Double(height) * 0.55,
                    width: Double(width), height: Double(height) * 0.45)
    } else {
      crop = CGRect(x: 0, y: Double(height) * 0.10,
                    width: Double(width), height: Double(height) * 0.38)
    }
    guard let cropped = frame.cropping(to: crop) else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    let desired = ["ja-JP", "en-US", "ko-KR", "zh-Hans"]
    if let supported = try? request.supportedRecognitionLanguages() {
      let usable = desired.filter { supported.contains($0) }
      if !usable.isEmpty { request.recognitionLanguages = usable }
    } else {
      request.recognitionLanguages = desired
    }
    let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
    do { try handler.perform([request]) } catch { return nil }
    let lines = (request.results ?? [])
      .filter { $0.confidence >= 0.4 && $0.boundingBox.height >= 0.025 }
      .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
      .compactMap { $0.topCandidates(1).first?.string }
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { line in
        let letters = line.unicodeScalars.filter {
          CharacterSet.letters.contains($0)
        }.count
        guard letters >= 3, line.count <= 120 else { return false }
        // 排除时间码/纯数字行
        if line.range(of: #"^[\d:./\s-]+$"#, options: .regularExpression) != nil {
          return false
        }
        return true
      }
    guard !lines.isEmpty else { return nil }
    // 字幕通常是靠下的一簇；取最后两行拼成一句。
    return lines.suffix(2).joined(separator: " ")
  }

  // MARK: 叠加显示
  private func ensureOverlay() -> UILabel? {
    guard let window = keyWindow() else { return nil }
    if let overlay = overlay, overlay.superview === window { return overlay }
    overlay?.removeFromSuperview()
    let label = UILabel()
    label.numberOfLines = 3
    label.textAlignment = .center
    label.font = .systemFont(ofSize: 19, weight: .semibold)
    label.textColor = .white
    label.backgroundColor = UIColor.black.withAlphaComponent(0.65)
    label.layer.cornerRadius = 8
    label.layer.masksToBounds = true
    label.isUserInteractionEnabled = false
    window.addSubview(label)
    overlay = label
    return label
  }

  private func layoutOverlay(_ label: UILabel) {
    guard let window = keyWindow() else { return }
    let bounds = window.bounds
    let landscape = bounds.width > bounds.height
    let maxWidth = min(bounds.width - 32, 760)
    let size = label.sizeThatFits(CGSize(width: maxWidth - 24, height: 120))
    let width = min(maxWidth, size.width + 24)
    let height = size.height + 14
    let y = landscape
      ? bounds.height - height - 76
      : bounds.height * 0.42
    label.frame = CGRect(x: (bounds.width - width) / 2, y: y,
                         width: width, height: height)
    window.bringSubviewToFront(label)
  }

  private func showOverlay(_ text: String) {
    guard let label = ensureOverlay() else { return }
    label.text = text
    label.isHidden = false
    layoutOverlay(label)
  }

  private func showStatus(_ text: String) {
    showOverlay(text)
    lastSeen = Date()
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
      guard let self = self, self.overlay?.text == text else { return }
      self.hideOverlay()
    }
  }

  private func hideOverlay() {
    overlay?.isHidden = true
    overlay?.text = nil
  }

  private func installHostIfNeeded() {
    guard host == nil, ZhSubtitleController.supported else { return }
    if #available(iOS 18.0, *) {
      let controller = UIHostingController(rootView: ZhSubtitleHost(controller: self))
      controller.view.backgroundColor = .clear
      controller.view.isUserInteractionEnabled = false
      controller.view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
      host = controller
      // 挂到根视图控制器上，translationTask 才能工作并弹语言包下载确认。
      DispatchQueue.main.async { [weak self] in
        guard let self = self, let host = self.host,
              let window = self.keyWindow(),
              let root = window.rootViewController,
              host.parent == nil else { return }
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
      }
    }
  }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct ZhSubtitleHost: View {
  @ObservedObject var controller: ZhSubtitleController
  @State private var configuration: TranslationSession.Configuration?
  @State private var lastSource: String?

  var body: some View {
    Color.clear
      .frame(width: 1, height: 1)
      .translationTask(configuration) { session in
        guard let pending = controller.pending else { return }
        do {
          try await session.prepareTranslation()
          let response = try await session.translate(pending.text)
          await MainActor.run {
            controller.complete(id: pending.id, text: response.targetText)
          }
        } catch {
          await MainActor.run { controller.fail(id: pending.id) }
        }
      }
      .onAppear { syncConfiguration() }
      .onChange(of: controller.pending?.id) { _ in syncConfiguration() }
  }

  private func syncConfiguration() {

        guard let pending = controller.pending else { return }
        if configuration == nil || lastSource != pending.source {
          lastSource = pending.source
          configuration = TranslationSession.Configuration(
            source: Locale.Language(identifier: pending.source),
            target: Locale.Language(identifier: "zh-Hans"))
        } else {
          configuration?.invalidate()
        }
  }
}
#endif
