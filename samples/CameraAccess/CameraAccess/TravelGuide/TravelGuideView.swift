import MapKit
import SwiftUI

/// System 1 screen: map with the head-direction cone, the place Nick faces, one Talk button.
struct TravelGuideView: View {
  @ObservedObject private var guide = TravelGuideController.shared
  @ObservedObject private var look = TravelGuideController.shared.look
  @ObservedObject private var voice = TravelGuideController.shared.voice
  @ObservedObject private var facing = FacingPlaceStore.shared
  @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
  let onBack: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button(action: onBack) {
          Label("Home", systemImage: "chevron.left")
        }
        Spacer()
        Text("Travel Guide").font(.headline)
        Spacer()
        Text(look.headTrackingSource == .airpods ? "AirPods" : "Compass")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      .padding()

      Map(position: $camera) {
        UserAnnotation()
        if let poi = look.currentPOI {
          Marker(poi.name, coordinate: poi.coordinate)
        }
      }
      .overlay {
        LookCone(halfAngleDeg: look.fovHalfAngleDeg)
          .allowsHitTesting(false)
      }
      .overlay(alignment: .top) {
        facingCard.padding(.top, 12)
      }

      VStack(spacing: 10) {
        Text(statusText)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        if !voice.lastReply.isEmpty {
          Text(voice.lastReply)
            .font(.callout)
            .lineLimit(4)
            .multilineTextAlignment(.center)
        }
        Button {
          Task { await guide.toggleTalk() }
        } label: {
          Text(voice.isActive ? "Stop" : "Talk")
            .font(.title2.bold())
            .frame(maxWidth: .infinity, minHeight: 64)
        }
        .buttonStyle(.borderedProminent)
        .tint(voice.isActive ? .red : .accentColor)
      }
      .padding()
    }
    .onAppear { guide.startTracking() }
    .onChange(of: facing.current) { newValue in
      voice.facingChanged(newValue)
    }
    .onDisappear {
      Task { await guide.stopVoice() }
    }
  }

  private var facingCard: some View {
    VStack(spacing: 4) {
      if let place = facing.current {
        Text(place.name).font(.title3.bold())
        Text([place.category, place.address, "\(Int(place.distanceMeters.rounded())) m"]
          .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        Text("Looking…").font(.headline).foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
  }

  private var statusText: String {
    switch voice.status {
    case .idle: return "Tap Talk and ask “what’s in front of me?”"
    case .connecting: return "Connecting to Gemini Live…"
    case .listening: return "Listening"
    case .speaking: return "Speaking"
    case .failed(let message): return message
    }
  }
}

/// Head-direction cone drawn from the user's dot (map is north-up, so 0° = up).
private struct LookCone: View {
  let halfAngleDeg: Double
  @ObservedObject private var look = TravelGuideController.shared.look

  var body: some View {
    GeometryReader { geo in
      let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
      let radius = min(geo.size.width, geo.size.height) * 0.38
      Path { path in
        path.move(to: center)
        path.addArc(
          center: center,
          radius: radius,
          startAngle: .degrees(look.lookBearingDeg - halfAngleDeg - 90),
          endAngle: .degrees(look.lookBearingDeg + halfAngleDeg - 90),
          clockwise: false)
        path.closeSubpath()
      }
      .fill(Color.accentColor.opacity(0.22))
    }
  }
}
