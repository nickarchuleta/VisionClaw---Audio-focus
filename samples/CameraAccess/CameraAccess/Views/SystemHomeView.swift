import MWDATCore
import SwiftUI

/// App home: two big choices, one per system.
struct SystemHomeView: View {
  enum Choice { case travelGuide, visionClaw }
  let onChoose: (Choice) -> Void
  @State private var showSettings = false

  var body: some View {
    VStack(spacing: 24) {
      HStack {
        Spacer()
        Button { showSettings = true } label: {
          Image(systemName: "gearshape").font(.title2)
        }
        .accessibilityLabel("Settings")
      }
      Spacer()
      bigButton(
        title: "Travel Guide",
        subtitle: "AirPods + location. Ask what's in front of you.",
        icon: "figure.walk",
        color: .teal
      ) { onChoose(.travelGuide) }
      bigButton(
        title: "VisionClaw",
        subtitle: "Ray-Ban glasses + GPT-Live.",
        icon: "eyeglasses",
        color: .indigo
      ) { onChoose(.visionClaw) }
      Spacer()
    }
    .padding(24)
    .sheet(isPresented: $showSettings) { SettingsView() }
    .task { TravelGuideController.shared.startTracking() }
  }

  private func bigButton(
    title: String, subtitle: String, icon: String, color: Color, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      VStack(spacing: 10) {
        Image(systemName: icon).font(.system(size: 44))
        Text(title).font(.largeTitle.bold())
        Text(subtitle).font(.subheadline).opacity(0.85)
      }
      .frame(maxWidth: .infinity, minHeight: 200)
      .foregroundStyle(.white)
      .background(color, in: RoundedRectangle(cornerRadius: 24))
    }
  }
}

/// Switches between the home screen and the two systems.
struct TwoSystemsRootView: View {
  let wearables: WearablesInterface?
  @State private var choice: SystemHomeView.Choice?

  var body: some View {
    switch choice {
    case .none:
      SystemHomeView { choice = $0 }
    case .travelGuide:
      TravelGuideView(onBack: { choice = nil })
    case .visionClaw:
      VisionClawSystemView(wearables: wearables, onBack: { choice = nil })
    }
  }
}

