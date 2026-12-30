import CoreLocation
import XCTest

@testable import CameraAccess

final class SpatialLookTests: XCTestCase {
  // MARK: - Bearing & Angle Wrap-Around

  func testNormalizeDegrees() {
    XCTAssertEqual(SpatialRaycastMath.normalizeDegrees(0), 0, accuracy: 1e-6)
    XCTAssertEqual(SpatialRaycastMath.normalizeDegrees(360), 0, accuracy: 1e-6)
    XCTAssertEqual(SpatialRaycastMath.normalizeDegrees(-10), 350, accuracy: 1e-6)
    XCTAssertEqual(SpatialRaycastMath.normalizeDegrees(725), 5, accuracy: 1e-6)
  }

  func testSignedAngleDeltaWrapAround() {
    // 359° -> 1° is +2° clockwise
    XCTAssertEqual(SpatialRaycastMath.signedAngleDelta(from: 359, to: 1), 2, accuracy: 1e-6)
    // 1° -> 359° is -2° counter-clockwise
    XCTAssertEqual(SpatialRaycastMath.signedAngleDelta(from: 1, to: 359), -2, accuracy: 1e-6)
    // Opposite direction normalizes to +180°
    XCTAssertEqual(SpatialRaycastMath.signedAngleDelta(from: 0, to: 180), 180, accuracy: 1e-6)
    XCTAssertEqual(SpatialRaycastMath.signedAngleDelta(from: 90, to: 270), 180, accuracy: 1e-6)
  }

  func testInitialBearingCardinals() {
    let origin = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194)
    let north = CLLocationCoordinate2D(latitude: 37.7759, longitude: -122.4194)
    let east = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4184)
    let south = CLLocationCoordinate2D(latitude: 37.7739, longitude: -122.4194)
    let west = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4204)

    XCTAssertEqual(SpatialRaycastMath.initialBearing(from: origin, to: north), 0, accuracy: 0.5)
    XCTAssertEqual(SpatialRaycastMath.initialBearing(from: origin, to: east), 90, accuracy: 0.5)
    XCTAssertEqual(SpatialRaycastMath.initialBearing(from: origin, to: south), 180, accuracy: 0.5)
    XCTAssertEqual(SpatialRaycastMath.initialBearing(from: origin, to: west), 270, accuracy: 0.5)
  }

  // MARK: - FOV Cone & Distance Scoring

  func testFOVInclusionAtEdges() {
    XCTAssertTrue(SpatialRaycastMath.isInsideFOV(deltaDeg: 0, halfAngleDeg: 30))
    XCTAssertTrue(SpatialRaycastMath.isInsideFOV(deltaDeg: 30, halfAngleDeg: 30))
    XCTAssertTrue(SpatialRaycastMath.isInsideFOV(deltaDeg: -30, halfAngleDeg: 30))
    XCTAssertFalse(SpatialRaycastMath.isInsideFOV(deltaDeg: 30.1, halfAngleDeg: 30))
    XCTAssertFalse(SpatialRaycastMath.isInsideFOV(deltaDeg: -30.1, halfAngleDeg: 30))
  }

  func testDistanceScoringAndRankingOrder() {
    let user = CLLocationCoordinate2D(latitude: 37.7749, longitude: -122.4194)
    // Two POIs directly north (0°): one ~22m away, one ~111m away
    let closeNorth = SpatialPOICandidate(
      id: "close",
      name: "Close Cafe",
      category: "Cafe",
      address: "100 Main St",
      latitude: 37.7751,
      longitude: -122.4194
    )
    let farNorth = SpatialPOICandidate(
      id: "far",
      name: "Far Museum",
      category: "Museum",
      address: "200 Main St",
      latitude: 37.7759,
      longitude: -122.4194
    )
    // One POI directly south (180°), outside the 30° cone around north
    let behindSouth = SpatialPOICandidate(
      id: "behind",
      name: "Behind Bakery",
      category: "Bakery",
      address: "50 South St",
      latitude: 37.7745,
      longitude: -122.4194
    )

    let ranked = SpatialRaycastMath.rankCandidates(
      [farNorth, behindSouth, closeNorth],
      userLocation: user,
      lookBearingDeg: 359.5, // tests wrap-around near north
      fovHalfAngleDeg: 30,
      maxDistanceMeters: 150
    )

    XCTAssertEqual(ranked.map(\.id), ["close", "far"])
    XCTAssertGreaterThan(ranked[0].confidence, ranked[1].confidence)
  }

  // MARK: - Current POI Lock Hysteresis

  func testCurrentPOILockHysteresis() {
    var lock = CurrentPOILock(
      config: .init(
        requiredConfirmations: 3,
        retentionAngleMarginDeg: 10,
        switchScoreMargin: 0.15,
        missesToClear: 2
      )
    )

    func makePOI(id: String, confidence: Double, delta: Double = 0) -> SpatialPOI {
      SpatialPOI(
        id: id,
        name: id,
        category: nil,
        address: nil,
        latitude: 37.775,
        longitude: -122.419,
        distanceMeters: 25,
        bearingDeg: 0,
        bearingDeltaDeg: delta,
        confidence: confidence
      )
    }

    let poiA = makePOI(id: "cafe-a", confidence: 0.72)
    // Needs 3 consecutive frames to lock
    XCTAssertNil(lock.update(rankedPOIs: [poiA]))
    XCTAssertNil(lock.update(rankedPOIs: [poiA]))
    XCTAssertEqual(lock.update(rankedPOIs: [poiA])?.id, "cafe-a")

    // Slightly better challenger (+0.05 < 0.15 switchScoreMargin) must NOT steal lock
    let weakChallenger = makePOI(id: "shop-b", confidence: 0.77)
    for _ in 0..<5 {
      XCTAssertEqual(lock.update(rankedPOIs: [weakChallenger, poiA])?.id, "cafe-a")
    }

    // Strong challenger (+0.20 >= 0.15) takes over after 3 sustained frames
    let strongChallenger = makePOI(id: "shop-b", confidence: 0.92)
    XCTAssertEqual(lock.update(rankedPOIs: [strongChallenger, poiA])?.id, "cafe-a")
    XCTAssertEqual(lock.update(rankedPOIs: [strongChallenger, poiA])?.id, "cafe-a")
    XCTAssertEqual(lock.update(rankedPOIs: [strongChallenger, poiA])?.id, "shop-b")

    // Leaving the cone clears after missesToClear (2) consecutive misses
    XCTAssertEqual(lock.update(rankedPOIs: [])?.id, "shop-b")
    XCTAssertNil(lock.update(rankedPOIs: []))
  }
}
