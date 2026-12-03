import Flutter
import AVFoundation
import Foundation
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, UIDocumentPickerDelegate {
  private let safeDiagnosticChannelName = "emby_my_client/safe_diagnostic_export"
  private let fullDiagnosticChannelName = "emby_my_client/full_diagnostic_export"
  private var previousAudioSession: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
  private var subtitlePickerResult: FlutterResult?
  private let safeDiagnosticExportGate = SafeDiagnosticExportResultGate()
  private let fullDiagnosticExportGate = SafeDiagnosticExportResultGate()
  private let safeDiagnosticTemporaryStore = SafeDiagnosticExportTemporaryStore()
  private let fullDiagnosticTemporaryStore = SafeDiagnosticExportTemporaryStore(
    rootURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
      .appendingPathComponent("emby-full-diagnostics-export", isDirectory: true)
  )
  private var safeDiagnosticPresentationCoordinator:
    SafeDiagnosticExportPresentationCoordinator?
  private var fullDiagnosticPresentationCoordinator:
    SafeDiagnosticExportPresentationCoordinator?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    safeDiagnosticTemporaryStore.cleanupStale()
    fullDiagnosticTemporaryStore.cleanupStale()
    GeneratedPluginRegistrant.register(with: self)
    let didFinishLaunching = super.application(
      application,
      didFinishLaunchingWithOptions: launchOptions
    )
    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: safeDiagnosticChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self else {
          result(Self.safeDiagnosticError(code: "DIAG-EXPORT-SHARE"))
          return
        }
        self.handleSafeDiagnosticCall(call, result: result)
      }
      let fullChannel = FlutterMethodChannel(
        name: fullDiagnosticChannelName,
        binaryMessenger: controller.binaryMessenger
      )
      fullChannel.setMethodCallHandler { [weak self] call, result in
        guard let self else {
          result(Self.fullDiagnosticError(code: "FULL-DIAG-SHARE"))
          return
        }
        self.handleFullDiagnosticCall(call, result: result)
      }
      let presentation = FlutterMethodChannel(
        name: "emby_my_client/player_presentation",
        binaryMessenger: controller.binaryMessenger
      )
      presentation.setMethodCallHandler { [weak self, weak controller] call, result in
        guard let self, let controller else {
          result(FlutterMethodNotImplemented)
          return
        }
        switch call.method {
        case "backgroundAudio":
          self.setBackgroundAudio(call.arguments as? Bool == true, result: result)
        case "pickSubtitle":
          self.pickSubtitle(from: controller, result: result)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
    return didFinishLaunching
  }

  private func setBackgroundAudio(_ enabled: Bool, result: FlutterResult) {
    let audio = AVAudioSession.sharedInstance()
    do {
      if enabled && previousAudioSession == nil {
        let previous = (audio.category, audio.mode, audio.categoryOptions)
        try audio.setCategory(.playback, mode: .moviePlayback)
        do {
          try audio.setActive(true)
          previousAudioSession = previous
        } catch {
          try? audio.setCategory(previous.0, mode: previous.1, options: previous.2)
          throw error
        }
      } else if !enabled, let previous = previousAudioSession {
        try audio.setCategory(previous.0, mode: previous.1, options: previous.2)
        previousAudioSession = nil
      }
      result(nil)
    } catch {
      result(FlutterError(code: "PLAYBACK_AUDIO", message: "Audio session is unavailable.", details: nil))
    }
  }

  private func pickSubtitle(from controller: UIViewController, result: @escaping FlutterResult) {
    guard subtitlePickerResult == nil, controller.presentedViewController == nil else {
      result(FlutterError(code: "SUBTITLE_BUSY", message: "A document picker is already open.", details: nil))
      return
    }
    let picker: UIDocumentPickerViewController
    if #available(iOS 14.0, *) {
      let types = [UTType(filenameExtension: "srt"), UTType(filenameExtension: "ass")].compactMap { $0 }
      picker = UIDocumentPickerViewController(forOpeningContentTypes: types + [.plainText], asCopy: true)
    } else {
      picker = UIDocumentPickerViewController(documentTypes: ["public.data"], in: .import)
    }
    subtitlePickerResult = result
    picker.delegate = self
    controller.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = subtitlePickerResult
    subtitlePickerResult = nil
    result?(nil)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let result = subtitlePickerResult
    subtitlePickerResult = nil
    guard let url = urls.first, ["srt", "ass"].contains(url.pathExtension.lowercased()) else {
      result?(FlutterError(code: "SUBTITLE_FORMAT", message: "Choose an SRT or ASS file.", details: nil))
      return
    }
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    do {
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size > 0 && size <= 10 * 1024 * 1024 else {
        result?(FlutterError(code: "SUBTITLE_SIZE", message: "The subtitle file size is unsupported.", details: nil))
        return
      }
      let target = FileManager.default.temporaryDirectory
        .appendingPathComponent("emby-subtitle-\(UUID().uuidString)")
        .appendingPathExtension(url.pathExtension.lowercased())
      try FileManager.default.copyItem(at: url, to: target)
      result?(target.path)
    } catch {
      result?(FlutterError(code: "SUBTITLE_READ", message: "The subtitle could not be opened.", details: nil))
    }
  }

  private func handleSafeDiagnosticCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "metadata":
      guard
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
        SafeDiagnosticExportValidator.isValidAppVersion(appVersion),
        SafeDiagnosticExportValidator.isValidBuildNumber(buildNumber)
      else {
        result(Self.safeDiagnosticError(code: "DIAG-EXPORT-UNSAFE"))
        return
      }
      result(["appVersion": appVersion, "buildNumber": buildNumber])

    case "share":
      handleSafeDiagnosticShare(call.arguments, result: result)

    default:
      result(Self.safeDiagnosticError(code: "DIAG-EXPORT-UNSAFE"))
    }
  }

  private func handleFullDiagnosticCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard call.method == "fullShare" else {
      result(Self.fullDiagnosticError(code: "FULL-DIAG-UNSAFE"))
      return
    }
    handleFullDiagnosticShare(call.arguments, result: result)
  }

  private func handleFullDiagnosticShare(
    _ argumentsValue: Any?,
    result: @escaping FlutterResult
  ) {
    guard fullDiagnosticExportGate.begin() else {
      result(Self.fullDiagnosticError(code: "FULL-DIAG-BUSY"))
      return
    }

    let completionGate = SafeDiagnosticExportCompletionGate()
    var sessionDirectory: URL?
    func finish(_ value: Any?) {
      completionGate.complete { [weak self] in
        self?.finishFullDiagnosticShare(
          value,
          sessionDirectory: sessionDirectory,
          result: result
        )
      }
    }

    fullDiagnosticTemporaryStore.cleanupStale()
    guard
      let arguments = argumentsValue as? [String: Any],
      Set(arguments.keys) == Set(["content", "x", "y", "width", "height"]),
      let content = arguments["content"] as? String,
      let data = content.data(using: .utf8),
      let appVersion = Bundle.main.object(
        forInfoDictionaryKey: "CFBundleShortVersionString"
      ) as? String,
      let buildNumber = Bundle.main.object(
        forInfoDictionaryKey: "CFBundleVersion"
      ) as? String
    else {
      finish(Self.fullDiagnosticError(code: "FULL-DIAG-UNSAFE"))
      return
    }

    let anchor: [String: Any] = [
      "x": arguments["x"] as Any,
      "y": arguments["y"] as Any,
      "width": arguments["width"] as Any,
      "height": arguments["height"] as Any,
    ]
    let exportDate = Date()
    let validated: FullDiagnosticExportValidatedReport
    do {
      validated = try FullDiagnosticExportValidator.validate(
        content: data,
        appVersion: appVersion,
        buildNumber: buildNumber,
        now: exportDate
      )
    } catch {
      finish(Self.fullDiagnosticError(code: "FULL-DIAG-UNSAFE"))
      return
    }

    do {
      let directory = try fullDiagnosticTemporaryStore.makeSessionDirectory()
      sessionDirectory = directory
      let fileURL = try fullDiagnosticTemporaryStore.writeAndVerify(
        data: validated.data,
        filename: validated.filename,
        in: directory
      )
      let reread = try Data(contentsOf: fileURL)
      guard reread == validated.data else {
        finish(Self.fullDiagnosticError(code: "FULL-DIAG-UNSAFE"))
        return
      }
      _ = try FullDiagnosticExportValidator.validate(
        content: reread,
        appVersion: appVersion,
        buildNumber: buildNumber,
        now: exportDate
      )
    } catch FullDiagnosticExportValidationError.unsafe {
      finish(Self.fullDiagnosticError(code: "FULL-DIAG-UNSAFE"))
      return
    } catch {
      finish(Self.fullDiagnosticError(code: "FULL-DIAG-WRITE"))
      return
    }

    presentFullDiagnosticShare(
      anchor: anchor,
      directory: sessionDirectory!,
      filename: validated.filename,
      completionGate: completionGate,
      finish: { [weak self] outcome in
        let value: Any?
        switch outcome {
        case .completed:
          value = "completed"
        case .cancelled:
          value = "cancelled"
        case .writeFailure:
          value = Self.fullDiagnosticError(code: "FULL-DIAG-WRITE")
        case .shareFailure:
          value = Self.fullDiagnosticError(code: "FULL-DIAG-SHARE")
        }
        self?.finishFullDiagnosticShare(
          value,
          sessionDirectory: sessionDirectory,
          result: result
        )
      }
    )
  }

  private func handleSafeDiagnosticShare(
    _ argumentsValue: Any?,
    result: @escaping FlutterResult
  ) {
    guard safeDiagnosticExportGate.begin() else {
      result(Self.safeDiagnosticError(code: "DIAG-EXPORT-BUSY"))
      return
    }

    let completionGate = SafeDiagnosticExportCompletionGate()
    var sessionDirectory: URL?
    func finish(_ value: Any?) {
      completionGate.complete { [weak self] in
        self?.finishSafeDiagnosticShare(
          value,
          sessionDirectory: sessionDirectory,
          result: result
        )
      }
    }

    safeDiagnosticTemporaryStore.cleanupStale()
    guard
      let arguments = argumentsValue as? [String: Any],
      Set(arguments.keys) == Set(["content", "x", "y", "width", "height"]),
      let content = arguments["content"] as? String,
      let data = content.data(using: .utf8),
      let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    else {
      finish(Self.safeDiagnosticError(code: "DIAG-EXPORT-UNSAFE"))
      return
    }

    let anchor: [String: Any] = [
      "x": arguments["x"] as Any,
      "y": arguments["y"] as Any,
      "width": arguments["width"] as Any,
      "height": arguments["height"] as Any,
    ]
    let exportDate = Date()
    let validated: SafeDiagnosticExportValidatedReport
    do {
      validated = try SafeDiagnosticExportValidator.validate(
        content: data,
        appVersion: appVersion,
        buildNumber: buildNumber,
        now: exportDate
      )
    } catch {
      finish(Self.safeDiagnosticError(code: "DIAG-EXPORT-UNSAFE"))
      return
    }

    do {
      let directory = try safeDiagnosticTemporaryStore.makeSessionDirectory()
      sessionDirectory = directory
      let fileURL = try safeDiagnosticTemporaryStore.writeAndVerify(
        data: validated.data,
        filename: validated.filename,
        in: directory
      )
      let reread = try Data(contentsOf: fileURL)
      guard reread == validated.data else {
        finish(Self.safeDiagnosticError(code: "DIAG-EXPORT-UNSAFE"))
        return
      }
      _ = try SafeDiagnosticExportValidator.validate(
        content: reread,
        appVersion: appVersion,
        buildNumber: buildNumber,
        now: exportDate
      )
    } catch SafeDiagnosticExportValidationError.unsafe {
      finish(Self.safeDiagnosticError(code: "DIAG-EXPORT-UNSAFE"))
      return
    } catch {
      finish(Self.safeDiagnosticError(code: "DIAG-EXPORT-WRITE"))
      return
    }

    presentSafeDiagnosticShare(
      anchor: anchor,
      directory: sessionDirectory!,
      filename: validated.filename,
      completionGate: completionGate,
      finish: { [weak self] outcome in
        let value: Any?
        switch outcome {
        case .completed:
          value = "completed"
        case .cancelled:
          value = "cancelled"
        case .writeFailure:
          value = Self.safeDiagnosticError(code: "DIAG-EXPORT-WRITE")
        case .shareFailure:
          value = Self.safeDiagnosticError(code: "DIAG-EXPORT-SHARE")
        }
        self?.finishSafeDiagnosticShare(
          value,
          sessionDirectory: sessionDirectory,
          result: result
        )
      }
    )
  }

  private func presentFullDiagnosticShare(
    anchor: [String: Any],
    directory: URL,
    filename: String,
    completionGate: SafeDiagnosticExportCompletionGate,
    finish: @escaping (SafeDiagnosticExportPresentationOutcome) -> Void
  ) {
    guard let rootViewController = window?.rootViewController else {
      completionGate.complete {
        finish(.shareFailure)
      }
      return
    }
    let presenter = topViewController(rootViewController)
    let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      completionGate.complete {
        finish(.writeFailure)
      }
      return
    }

    let activity = UIActivityViewController(
      activityItems: [fileURL],
      applicationActivities: nil
    )
    if let popover = activity.popoverPresentationController {
      popover.sourceView = presenter.view
      popover.sourceRect = SafeDiagnosticExportValidator.safePopoverRect(
        anchor: anchor,
        in: presenter.view.bounds
      )
      popover.permittedArrowDirections = []
    }
    let driver = SafeDiagnosticExportUIKitPresentationDriver(
      presenter: presenter,
      activity: activity
    )
    let coordinator = SafeDiagnosticExportPresentationCoordinator(
      driver: driver,
      completionGate: completionGate,
      onFinish: finish
    )
    fullDiagnosticPresentationCoordinator = coordinator
    coordinator.start()
  }

  private func presentSafeDiagnosticShare(
    anchor: [String: Any],
    directory: URL,
    filename: String,
    completionGate: SafeDiagnosticExportCompletionGate,
    finish: @escaping (SafeDiagnosticExportPresentationOutcome) -> Void
  ) {
    guard let rootViewController = window?.rootViewController else {
      completionGate.complete {
        finish(.shareFailure)
      }
      return
    }
    let presenter = topViewController(rootViewController)

    let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      completionGate.complete {
        finish(.writeFailure)
      }
      return
    }

    let activity = UIActivityViewController(
      activityItems: [fileURL],
      applicationActivities: nil
    )
    if let popover = activity.popoverPresentationController {
      popover.sourceView = presenter.view
      popover.sourceRect = SafeDiagnosticExportValidator.safePopoverRect(
        anchor: anchor,
        in: presenter.view.bounds
      )
      popover.permittedArrowDirections = []
    }
    let driver = SafeDiagnosticExportUIKitPresentationDriver(
      presenter: presenter,
      activity: activity
    )
    let coordinator = SafeDiagnosticExportPresentationCoordinator(
      driver: driver,
      completionGate: completionGate,
      onFinish: finish
    )
    safeDiagnosticPresentationCoordinator = coordinator
    coordinator.start()
  }

  private func finishSafeDiagnosticShare(
    _ value: Any?,
    sessionDirectory: URL?,
    result: @escaping FlutterResult
  ) {
    if let sessionDirectory {
      safeDiagnosticTemporaryStore.remove(sessionDirectory)
    }
    safeDiagnosticPresentationCoordinator = nil
    safeDiagnosticExportGate.finish()
    result(value)
  }

  private func finishFullDiagnosticShare(
    _ value: Any?,
    sessionDirectory: URL?,
    result: @escaping FlutterResult
  ) {
    if let sessionDirectory {
      fullDiagnosticTemporaryStore.remove(sessionDirectory)
    }
    fullDiagnosticPresentationCoordinator = nil
    fullDiagnosticExportGate.finish()
    result(value)
  }

  private func topViewController(_ viewController: UIViewController) -> UIViewController {
    if let presented = viewController.presentedViewController {
      return topViewController(presented)
    }
    if let navigation = viewController as? UINavigationController,
      let visible = navigation.visibleViewController
    {
      return topViewController(visible)
    }
    if let tab = viewController as? UITabBarController,
      let selected = tab.selectedViewController
    {
      return topViewController(selected)
    }
    return viewController
  }

  private static func safeDiagnosticError(code: String) -> FlutterError {
    FlutterError(code: code, message: nil, details: nil)
  }

  private static func fullDiagnosticError(code: String) -> FlutterError {
    FlutterError(code: code, message: nil, details: nil)
  }
}
