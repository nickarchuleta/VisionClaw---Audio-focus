import CoreLocation
import Foundation

/// A single nearby Point of Interest evaluated against the user's spatial look ray.
struct SpatialPOI: Identifiable, Equatable, Codable, Sendable {
  let id: String
  let name: String
  let category: String?
  let address: String?
  let latitude: Double
  let longitude: Double
  let distanceMeters: Double
  /// Compass bearing from user to POI in degrees [0, 360).
  let bearingDeg: Double
  /// Signed angular delta from look bearing to POI bearing in (-180, 180].
  let bearingDeltaDeg: Double
  /// Normalized confidence score in [0, 1] combining angular alignment and distance.
  let confidence: Double

  var coordinate: CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
  }

  /// Compact dictionary representation for LiveKit `vc.spatial` payloads.
  func wireDictionary() -> [String: Any] {
    var dict: [String: Any] = [
      "name": name,
      "distance_m": (distanceMeters * 10).rounded() / 10,
      "bearing_delta_deg": (bearingDeltaDeg * 10).rounded() / 10,
      "confidence": (confidence * 100).rounded() / 100,
    ]
    if let category, !category.isEmpty { dict["category"] = category }
    if let address, !address.isEmpty { dict["address"] = address }
    return dict
  }
}

/// Raw POI candidate prior to bearing/FOV evaluation.
struct SpatialPOICandidate: Equatable, Sendable {
  let id: String
  let name: String
  let category: String?
  let address: String?
  let latitude: Double
  let longitude: Double

  var coordinate: CLLocationCoordinate2D {
    CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
  }
}

/// Pure-Swift geometry, FOV-cone filtering, and scoring helpers for Spatial Look.
enum SpatialRaycastMath {
  private static let earthRadiusMeters = 6_371_000.0

  /// Normalizes any angle in degrees into [0, 360).
  static func normalizeDegrees(_ degrees: Double) -> Double {
    let mod = degrees.truncatingRemainder(dividingBy: 360.0)
    return mod < 0 ? mod + 360.0 : (mod == 360.0 ? 0.0 : mod)
  }

  /// Signed shortest angular difference `target - reference` in (-180, 180].
  /// Positive means target is clockwise (to the right) of reference.
  static func signedAngleDelta(from referenceDeg: Double, to targetDeg: Double) -> Double {
    var delta = normalizeDegrees(targetDeg) - normalizeDegrees(referenceDeg)
    if delta > 180.0 { delta -= 360.0 }
    if delta <= -180.0 { delta += 360.0 }
    return delta
  }

  /// Initial great-circle compass bearing from `origin` to `destination` in [0, 360).
  static func initialBearing(
    from origin: CLLocationCoordinate2D,
    to destination: CLLocationCoordinate2D
  ) -> Double {
    let lat1 = origin.latitude * .pi / 180.0
    let lat2 = destination.latitude * .pi / 180.0
    let dLon = (destination.longitude - origin.longitude) * .pi / 180.0

    let y = sin(dLon) * cos(lat2)
    let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
    if x == 0 && y == 0 { return 0.0 }
    let rad = atan2(y, x)
    return normalizeDegrees(rad * 180.0 / .pi)
  }

  /// Great-circle Haversine distance in meters.
  static func haversineDistance(
    from origin: CLLocationCoordinate2D,
    to destination: CLLocationCoordinate2D
  ) -> Double {
    let lat1 = origin.latitude * .pi / 180.0
    let lat2 = destination.latitude * .pi / 180.0
    let dLat = lat2 - lat1
    let dLon = (destination.longitude - origin.longitude) * .pi / 180.0

    let a = sin(dLat / 2.0) * sin(dLat / 2.0)
      + cos(lat1) * cos(lat2) * sin(dLon / 2.0) * sin(dLon / 2.0)
    let c = 2.0 * atan2(sqrt(a), sqrt(max(0.0, 1.0 - a)))
    return earthRadiusMeters * c
  }

  /// Returns true when `abs(deltaDeg) <= halfAngleDeg`.
  static func isInsideFOV(deltaDeg: Double, halfAngleDeg: Double) -> Bool {
    abs(deltaDeg) <= max(0.0, halfAngleDeg)
  }

  /// Computes a normalized confidence in [0, 1] favoring POIs near the center of
  /// the look ray and closer to the user.
  static func confidenceScore(
    bearingDeltaDeg: Double,
    distanceMeters: Double,
    fovHalfAngleDeg: Double,
    maxDistanceMeters: Double
  ) -> Double {
    let halfAngle = max(1.0, fovHalfAngleDeg)
    let maxDist = max(1.0, maxDistanceMeters)
    // Smooth Gaussian-like angular falloff across the FOV cone.
    let normAngle = abs(bearingDeltaDeg) / halfAngle
    let angularScore = exp(-1.5 * normAngle * normAngle)
    // Inverse distance decay, clamped at maxDistanceMeters.
    let clampedDist = min(max(0.0, distanceMeters), maxDist)
    let distanceScore = 1.0 / (1.0 + (clampedDist / (maxDist * 0.35)))
    let combined = 0.65 * angularScore + 0.35 * distanceScore
    return min(1.0, max(0.0, combined))
  }

  /// Evaluates raw candidates against user position + look bearing, filters to the
  /// FOV cone and search radius, and returns POIs sorted highest-confidence first.
  static func rankCandidates(
    _ candidates: [SpatialPOICandidate],
    userLocation: CLLocationCoordinate2D,
    lookBearingDeg: Double,
    fovHalfAngleDeg: Double = 30.0,
    maxDistanceMeters: Double = 150.0
  ) -> [SpatialPOI] {
    let normalizedLook = normalizeDegrees(lookBearingDeg)
    var evaluated: [SpatialPOI] = []
    evaluated.reserveCapacity(candidates.count)

    for candidate in candidates {
      let distance = haversineDistance(from: userLocation, to: candidate.coordinate)
      guard distance <= maxDistanceMeters else { continue }
      let bearing = initialBearing(from: userLocation, to: candidate.coordinate)
      let delta = signedAngleDelta(from: normalizedLook, to: bearing)
      guard isInsideFOV(deltaDeg: delta, halfAngleDeg: fovHalfAngleDeg) else { continue }

      let score = confidenceScore(
        bearingDeltaDeg: delta,
        distanceMeters: distance,
        fovHalfAngleDeg: fovHalfAngleDeg,
        maxDistanceMeters: maxDistanceMeters
      )
      evaluated.append(
        SpatialPOI(
          id: candidate.id,
          name: candidate.name,
          category: candidate.category,
          address: candidate.address,
          latitude: candidate.latitude,
          longitude: candidate.longitude,
          distanceMeters: distance,
          bearingDeg: bearing,
          bearingDeltaDeg: delta,
          confidence: score
        )
      )
    }

    return evaluated.sorted { lhs, rhs in
      if abs(lhs.confidence - rhs.confidence) > 1e-6 {
        return lhs.confidence > rhs.confidence
      }
      return lhs.distanceMeters < rhs.distanceMeters
    }
  }
}

/// Hysteresis state machine that turns noisy frame-by-frame ranked POIs into a
/// stable `current` locked landmark without flickering on head micro-movements.
struct CurrentPOILock: Sendable {
  struct Config: Equatable, Sendable {
    /// Consecutive frames a candidate must lead before locking in.
    var requiredConfirmations: Int = 3
    /// Extra degrees added to `fovHalfAngleDeg` before an already-locked POI is
    /// considered out of view.
    var retentionAngleMarginDeg: Double = 10.0
    /// Minimum score advantage a challenger needs over the locked POI to start
    /// counting toward a switch.
    var switchScoreMargin: Double = 0.15
    /// Consecutive misses outside the retention cone before releasing lock.
    var missesToClear: Int = 3
  }

  let config: Config
  private(set) var lockedPOI: SpatialPOI?
  private var pendingCandidateID: String?
  private var pendingConfirmations: Int = 0
  private var consecutiveMisses: Int = 0

  init(config: Config = Config()) {
    self.config = config
  }

  mutating func reset() {
    lockedPOI = nil
    pendingCandidateID = nil
    pendingConfirmations = 0
    consecutiveMisses = 0
  }

  /// Advances the lock state machine using the latest ranked `possible` POIs plus
  /// an optional extended-cone lookup for the currently locked POI (so hysteresis
  /// can retain it even if it drifted slightly outside the strict FOV cone).
  @discardableResult
  mutating func update(
    rankedPOIs: [SpatialPOI],
    allCandidates: [SpatialPOICandidate]? = nil,
    userLocation: CLLocationCoordinate2D? = nil,
    lookBearingDeg: Double? = nil,
    fovHalfAngleDeg: Double = 30.0,
    maxDistanceMeters: Double = 150.0
  ) -> SpatialPOI? {
    let topCandidate = rankedPOIs.first

    // Case 1: Nothing locked yet — require sustained leadership from topCandidate.
    guard let current = lockedPOI else {
      guard let candidate = topCandidate else {
        pendingCandidateID = nil
        pendingConfirmations = 0
        return nil
      }
      if pendingCandidateID == candidate.id {
        pendingConfirmations += 1
      } else {
        pendingCandidateID = candidate.id
        pendingConfirmations = 1
      }
      if pendingConfirmations >= max(1, config.requiredConfirmations) {
        lockedPOI = candidate
        pendingCandidateID = nil
        pendingConfirmations = 0
        consecutiveMisses = 0
      }
      return lockedPOI
    }

    // Case 2: Already locked — refresh the locked POI's live metrics if still within
    // the retention cone (fovHalfAngleDeg + retentionAngleMarginDeg).
    let refreshedLocked: SpatialPOI? = {
      if let inStrict = rankedPOIs.first(where: { $0.id == current.id }) {
        return inStrict
      }
      if let allCandidates, let userLocation, let lookBearingDeg,
         let raw = allCandidates.first(where: { $0.id == current.id }) {
        let distance = SpatialRaycastMath.haversineDistance(from: userLocation, to: raw.coordinate)
        let bearing = SpatialRaycastMath.initialBearing(from: userLocation, to: raw.coordinate)
        let delta = SpatialRaycastMath.signedAngleDelta(from: lookBearingDeg, to: bearing)
        let retentionCone = fovHalfAngleDeg + config.retentionAngleMarginDeg
        if distance <= maxDistanceMeters && SpatialRaycastMath.isInsideFOV(deltaDeg: delta, halfAngleDeg: retentionCone) {
          let score = SpatialRaycastMath.confidenceScore(
            bearingDeltaDeg: delta,
            distanceMeters: distance,
            fovHalfAngleDeg: fovHalfAngleDeg,
            maxDistanceMeters: maxDistanceMeters
          )
          return SpatialPOI(
            id: raw.id,
            name: raw.name,
            category: raw.category,
            address: raw.address,
            latitude: raw.latitude,
            longitude: raw.longitude,
            distanceMeters: distance,
            bearingDeg: bearing,
            bearingDeltaDeg: delta,
            confidence: score
          )
        }
      }
      return nil
    }()

    if let refreshedLocked {
      lockedPOI = refreshedLocked
      consecutiveMisses = 0

      // Consider switching only if a different top candidate beats the locked score
      // by at least `switchScoreMargin` for `requiredConfirmations` frames.
      if let challenger = topCandidate,
         challenger.id != refreshedLocked.id,
         challenger.confidence >= refreshedLocked.confidence + config.switchScoreMargin {
        if pendingCandidateID == challenger.id {
          pendingConfirmations += 1
        } else {
          pendingCandidateID = challenger.id
          pendingConfirmations = 1
        }
        if pendingConfirmations >= max(1, config.requiredConfirmations) {
          lockedPOI = challenger
          pendingCandidateID = nil
          pendingConfirmations = 0
        }
      } else {
        pendingCandidateID = nil
        pendingConfirmations = 0
      }
      return lockedPOI
    }

    // Locked POI left the retention cone — count misses before clearing.
    consecutiveMisses += 1
    if consecutiveMisses >= max(1, config.missesToClear) {
      lockedPOI = nil
      consecutiveMisses = 0
      pendingCandidateID = nil
      pendingConfirmations = 0
      // Seed pending with the new top candidate if present.
      if let candidate = topCandidate {
        pendingCandidateID = candidate.id
        pendingConfirmations = 1
        if config.requiredConfirmations <= 1 {
          lockedPOI = candidate
          pendingCandidateID = nil
          pendingConfirmations = 0
        }
      }
    }
    return lockedPOI
  }
}
