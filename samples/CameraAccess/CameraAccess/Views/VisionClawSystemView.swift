import MWDATCore
import SwiftUI

/// System 2 wrapper: the existing VisionClaw stream screen plus a Home button.
/// Opening it stops Travel Guide voice (head tracking keeps running).
struct VisionClawSystemView: View {
  let wearables: WearablesInterface?
  let onBack: () -> Void

  var body: some View {
    Group {
      if let wearables {
        GlassesCapableSystemView(wearables: wearables)
      } else {
        StreamSessionView(wearables: nil, wearablesVM: nil)
      }
    }
    .overlay(alignment: .topLeading) {
      Button(action: onBack) {
        Label("Home", systemImage: "chevron.left")
          .padding(8)
          .background(.ultraThinMaterial, in: Capsule())
      }
      .padding(.leading, 12)
      .padding(.top, 4)
    }
    .task { await TravelGuideController.shared.stopVoice() }
  }
}

private struct GlassesCapableSystemView: View {
  let wearables: WearablesInterface
  @StateObject private var viewModel: WearablesViewModel

  init(wearables: WearablesInterface) {
    self.wearables = wearables
    self._viewModel = StateObject(wrappedValue: WearablesViewModel(wearables: wearables))
  }

  var body: some View {
    StreamSessionView(wearables: wearables, wearablesVM: viewModel)
  }
}
