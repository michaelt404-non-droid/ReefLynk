import AVFoundation
import Flutter
import UIKit

// UIScene lifecycle (required on iOS 27 for apps built with the current SDK).
// The scene itself is FlutterSceneDelegate (Info.plist UIApplicationSceneManifest);
// plugins are registered once the scene's Flutter engine exists.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SceneLinkForwarder") {
      registrar.addSceneDelegate(SceneLinkForwarder.shared)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "TankCamVideoWriter") {
      let channel = FlutterMethodChannel(name: "reeflynk/video_writer", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in TankCamVideoWriter.shared.handle(call, result: result) }
    }
  }
}

// With scenes, iOS delivers opened links (reeflynk://...) to the scene, not to
// application(_:open:options:). app_links 6.x only listens on the app delegate, so pass
// each link on to it; supabase_flutter then finishes the password-reset sign-in.
final class SceneLinkForwarder: NSObject, FlutterSceneLifeCycleDelegate {
  static let shared = SceneLinkForwarder()
  private var lastURL: URL?
  private var lastTime = Date.distantPast

  private func forward(_ contexts: Set<UIOpenURLContext>) -> Bool {
    guard let app = UIApplication.shared.delegate else { return false }
    var handled = false
    for ctx in contexts {
      // a cold start can deliver the same link twice; a reset code only works once
      if ctx.url == lastURL && Date().timeIntervalSince(lastTime) < 5 { continue }
      lastURL = ctx.url
      lastTime = Date()
      print("SceneLinkForwarder: \(ctx.url.scheme ?? "")://\(ctx.url.host ?? "")")
      handled = app.application?(UIApplication.shared, open: ctx.url, options: [:]) ?? false || handled
    }
    return handled
  }

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
             options connectionOptions: UIScene.ConnectionOptions?) -> Bool {
    // cold start from a link: the URL arrives with the connection options
    if let contexts = connectionOptions?.urlContexts, !contexts.isEmpty {
      _ = forward(contexts)
    }
    return false   // let Flutter finish connecting the scene normally
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    return forward(URLContexts)
  }
}

// Records the tank camera's live MJPEG frames (JPEG bytes from Dart) into an H.264 MP4.
// Frames arrive irregularly (~5-10 fps over WiFi), so each one is stamped with real elapsed time.
final class TankCamVideoWriter {
  static let shared = TankCamVideoWriter()
  private let queue = DispatchQueue(label: "reeflynk.tankcam.videowriter")
  private var writer: AVAssetWriter?
  private var input: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var url: URL?
  private var startTime: CFTimeInterval = 0
  private var lastPts = CMTime.invalid
  private var width = 0, height = 0

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    queue.async {
      let reply: (Any?) -> Void = { value in DispatchQueue.main.async { result(value) } }
      switch call.method {
      case "start":
        guard let a = call.arguments as? [String: Any], let path = a["path"] as? String,
              let w = a["width"] as? Int, let h = a["height"] as? Int else {
          return reply(FlutterError(code: "args", message: "path, width, height needed", details: nil))
        }
        do { try self.start(path: path, width: w, height: h); reply(nil) }
        catch { reply(FlutterError(code: "start", message: error.localizedDescription, details: nil)) }
      case "frame":
        guard let data = call.arguments as? FlutterStandardTypedData else { return reply(nil) }
        self.append(jpeg: data.data)
        reply(nil)
      case "finish":
        self.finish { path, err in
          if let path = path { reply(path) }
          else { reply(FlutterError(code: "finish", message: err ?? "no video", details: nil)) }
        }
      case "cancel":
        self.cancel()
        reply(nil)
      default:
        reply(FlutterMethodNotImplemented)
      }
    }
  }

  private func start(path: String, width w: Int, height h: Int) throws {
    cancel()
    width = w - (w % 2)    // H.264 wants even sizes
    height = h - (h % 2)
    let url = URL(fileURLWithPath: path)
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: width,
      AVVideoHeightKey: height,
    ])
    input.expectsMediaDataInRealTime = true
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
    guard writer.canAdd(input) else { throw NSError(domain: "TankCam", code: 1, userInfo: [NSLocalizedDescriptionKey: "can't add video input"]) }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? NSError(domain: "TankCam", code: 2) }
    writer.startSession(atSourceTime: .zero)
    self.writer = writer
    self.input = input
    self.adaptor = adaptor
    self.url = url
    startTime = CACurrentMediaTime()
    lastPts = .invalid
  }

  private func append(jpeg: Data) {
    guard let input = input, let adaptor = adaptor, input.isReadyForMoreMediaData,
          let pool = adaptor.pixelBufferPool,
          let image = UIImage(data: jpeg)?.cgImage else { return }
    var pb: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buffer = pb else { return }
    CVPixelBufferLockBaseAddress(buffer, [])
    if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                           bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                           space: CGColorSpaceCreateDeviceRGB(),
                           bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    var pts = CMTime(seconds: CACurrentMediaTime() - startTime, preferredTimescale: 600)
    if lastPts.isValid && pts <= lastPts { pts = lastPts + CMTime(value: 1, timescale: 600) }
    if adaptor.append(buffer, withPresentationTime: pts) { lastPts = pts }
  }

  private func finish(_ done: @escaping (String?, String?) -> Void) {
    guard let writer = writer, let input = input, let url = url, lastPts.isValid else {
      cancel()
      return done(nil, "no frames recorded")
    }
    input.markAsFinished()
    writer.endSession(atSourceTime: lastPts + CMTime(value: 1, timescale: 10))
    writer.finishWriting {
      let ok = writer.status == .completed
      self.queue.async {
        self.writer = nil; self.input = nil; self.adaptor = nil; self.url = nil
        done(ok ? url.path : nil, ok ? nil : (writer.error?.localizedDescription ?? "writing failed"))
      }
    }
  }

  private func cancel() {
    writer?.cancelWriting()
    if let url = url { try? FileManager.default.removeItem(at: url) }
    writer = nil; input = nil; adaptor = nil; url = nil
  }
}
