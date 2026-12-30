import AVFoundation
import CoreMotion
import Foundation

/// Guardrail for running AirPods (head tracking + voice I/O) alongside Meta Ray-Bans
/// (camera via DAT SDK) without iOS Bluetooth HFP fights.
///
/// Key rule (matching `LiveKitSession.swift`): never call `setPreferredInput`
/// repeatedly or mid-call when the target port is already active, and never mutate
/// `AVAudioSession` category/mode (LiveKit's `AudioManager` owns those).
@MainActor
final class AudioRouteGuard: ObservableObject {
  enum AudioRouteState: Equatable {
    /// Both AirPods and Meta Ray-Bans are connected: voice I/O + head tracking
    /// pinned to AirPods; Ray-Bans stay camera-only over DAT.
    case airpodsWithGlasses
    case airpodsOnly
    /// AirPods absent; voice I/O falls back to Meta Ray-Bans HFP.
    case glassesOnly
    case builtIn
    case other(String)

    var shortLabel: String {
      switch self {
      case .airpodsWithGlasses: return "AirPods + Glasses Cam"
      case .airpodsOnly: return "AirPods"
      case .glassesOnly: return "Ray-Ban Audio"
      case .builtIn: return "iPhone"
      case .other(let name): return name
      }
    }

    var systemImageName: String {
      switch self {
      case .airpodsWithGlasses, .airpodsOnly: return "airpodspro"
      case .glassesOnly: return "eyeglasses"
      case .builtIn: return "iphone"
      case .other: return "speaker.wave.2"
      }
    }
  }

  @Published private(set) var routeState: AudioRouteState = .builtIn
  @Published private(set) var airPodsConnected: Bool = false
  @Published private(set) var glassesAudioConnected: Bool = false

  private let motionProbe = CMHeadphoneMotionManager()
  private var routeObserver: NSObjectProtocol?
  private var lastPinnedPortUID: String?

  init() {
    refreshRoute(pinIfNeeded: false)
    routeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance(),
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refreshRoute(pinIfNeeded: true)
      }
    }
  }

  deinit {
    if let routeObserver {
      NotificationCenter.default.removeObserver(routeObserver)
    }
  }

  /// Evaluates connected audio ports and updates `routeState`. When `pinIfNeeded`
  /// is true and AirPods are present alongside glasses, pins `preferredInput` to
  /// AirPods once (skipping if AirPods are already the active route input).
  func refreshRoute(pinIfNeeded: Bool = true) {
    let session = AVAudioSession.sharedInstance()
    let inputs = session.availableInputs ?? []
    let currentInputs = session.currentRoute.inputs
    let currentOutputs = session.currentRoute.outputs

    let airPodsInput = inputs.first(where: Self.isAirPodsPort)
    let airPodsOutput = currentOutputs.first(where: Self.isAirPodsPort)
    let hasHeadphoneMotion = motionProbe.isDeviceMotionAvailable

    let glassesInput = inputs.first(where: Self.isGlassesBluetoothPort)
    let glassesOutput = currentOutputs.first(where: Self.isGlassesBluetoothPort)

    let hasAirPods = airPodsInput != nil || airPodsOutput != nil || hasHeadphoneMotion
    let hasGlasses = glassesInput != nil || glassesOutput != nil

    airPodsConnected = hasAirPods
    glassesAudioConnected = hasGlasses

    if hasAirPods && hasGlasses {
      routeState = .airpodsWithGlasses
    } else if hasAirPods {
      routeState = .airpodsOnly
    } else if hasGlasses {
      routeState = .glassesOnly
    } else if let output = currentOutputs.first {
      switch output.portType {
      case .builtInReceiver, .builtInSpeaker:
        routeState = .builtIn
      default:
        routeState = .other(output.portName)
      }
    } else {
      routeState = .builtIn
    }

    guard pinIfNeeded else { return }

    if let airPodsInput, hasAirPods {
      let alreadyOnAirPods = currentInputs.contains(where: { $0.uid == airPodsInput.uid })
      if !alreadyOnAirPods && lastPinnedPortUID != airPodsInput.uid {
        do {
          try session.setPreferredInput(airPodsInput)
          lastPinnedPortUID = airPodsInput.uid
          NSLog("[AudioRouteGuard] Pinned voice I/O to AirPods (%@); Ray-Bans remain camera-only",
                airPodsInput.portName)
        } catch {
          NSLog("[AudioRouteGuard] Failed to pin AirPods input: %@", error.localizedDescription)
        }
      }
    } else {
      // AirPods removed: clear our pin memo so the default glasses HFP path works.
      lastPinnedPortUID = nil
    }
  }

  /// Returns true when AirPods should own voice I/O (so LiveKitSession skips
  /// forcing Meta Ray-Ban HFP as the preferred input).
  var shouldPreferAirPodsOverGlasses: Bool {
    airPodsConnected
  }

  static func isAirPodsPort(_ port: AVAudioSessionPortDescription) -> Bool {
    let lower = port.portName.lowercased()
    return lower.contains("airpods") || lower.contains("beats")
  }

  static func isGlassesBluetoothPort(_ port: AVAudioSessionPortDescription) -> Bool {
    guard !isAirPodsPort(port) else { return false }
    let btTypes: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE]
    return btTypes.contains(port.portType)
  }
}
