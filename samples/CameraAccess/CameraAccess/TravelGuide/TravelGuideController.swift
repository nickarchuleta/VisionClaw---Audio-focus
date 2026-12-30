import Combine
import Foundation

/// System 1 owner: AirPods head tracking + location + MapKit (SpatialLookManager),
/// publishing the facing place, plus Gemini Live audio-only voice.
/// Independent of VisionClaw, LiveKit and Meta. VisionClaw only reads
/// FacingPlaceStore and calls stopVoice() so only one system talks at a time.
@MainActor
final class TravelGuideController: ObservableObject {
  static let shared = TravelGuideController()

  let look = SpatialLookManager()
  let voice = TravelGuideGeminiLive()
  let audioRouteGuard = AudioRouteGuard()

  private var cancellables: Set<AnyCancellable> = []

  private init() {
    look.$currentPOI
      .receive(on: DispatchQueue.main)
      .sink { poi in FacingPlaceStore.shared.update(from: poi) }
      .store(in: &cancellables)
  }

  /// Head tracking keeps running for the whole app session once started.
  func startTracking() {
    look.start()
  }

  func toggleTalk() async {
    if voice.isActive {
      await voice.stop()
    } else {
      audioRouteGuard.refreshRoute(pinIfNeeded: true)
      await voice.start(facing: FacingPlaceStore.shared.current)
    }
  }

  /// Stops Travel Guide voice only; head tracking keeps running.
  func stopVoice() async {
    if voice.isActive { await voice.stop() }
  }
}
