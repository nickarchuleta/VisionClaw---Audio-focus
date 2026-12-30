import Combine
import Foundation

/// The ONE value shared between the two systems: what Nick is facing right now.
/// Travel Guide publishes it; VisionClaw reads it when a GPT-Live call starts and
/// forwards changes during the call. Nothing else crosses between the systems.
struct FacingPlace: Equatable {
  let name: String
  let category: String?
  let address: String?
  let distanceMeters: Double

  /// Short plain-text line, well under the 500-token limit for session.thinking.append.
  var contextLine: String {
    var bits = [name]
    if let category, !category.isEmpty { bits.append("category: \(category)") }
    if let address, !address.isEmpty { bits.append("address: \(address)") }
    bits.append("about \(Int(distanceMeters.rounded())) m away")
    return "Nick is facing: " + bits.joined(separator: "; ") + "."
  }
}

@MainActor
final class FacingPlaceStore: ObservableObject {
  static let shared = FacingPlaceStore()
  @Published private(set) var current: FacingPlace?

  private init() {}

  func update(from poi: SpatialPOI?) {
    let next = poi.map {
      FacingPlace(name: $0.name, category: $0.category, address: $0.address, distanceMeters: $0.distanceMeters)
    }
    if next != current { current = next }
  }
}
