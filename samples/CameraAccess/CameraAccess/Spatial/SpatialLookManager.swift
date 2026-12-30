import CoreLocation
import CoreMotion
import Foundation
import MapKit

/// Combines CoreLocation (GPS + compass heading), CMHeadphoneMotionManager
/// (AirPods head yaw), and MapKit POI lookup to determine what landmark Nick is
/// looking at while the phone stays in his pocket.
@MainActor
final class SpatialLookManager: NSObject, ObservableObject {
  enum HeadTrackingSource: String, Equatable, Sendable {
    case airpods
    case deviceHeading = "device_heading"
    case none
  }

  struct SpatialContextSnapshot: Equatable, Sendable {
    let timestamp: TimeInterval
    let latitude: Double
    let longitude: Double
    let lookBearingDeg: Double
    let headSource: HeadTrackingSource
    let currentPOI: SpatialPOI?
    let possiblePOIs: [SpatialPOI]

    func jsonData(includeInstructions: String? = nil) -> Data? {
      var payload: [String: Any] = [
        "type": "spatial_look",
        "ts": timestamp,
        "lat": (latitude * 1_000_000).rounded() / 1_000_000,
        "lon": (longitude * 1_000_000).rounded() / 1_000_000,
        "heading": (lookBearingDeg * 10).rounded() / 10,
        "head_source": headSource.rawValue,
        "current": currentPOI?.wireDictionary() ?? NSNull(),
        "possible": Array(possiblePOIs.prefix(3)).map { $0.wireDictionary() },
      ]
      if let includeInstructions, !includeInstructions.isEmpty {
        payload["instructions"] = includeInstructions
      }
      return try? JSONSerialization.data(withJSONObject: payload)
    }
  }

  @Published private(set) var isRunning = false
  @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
  @Published private(set) var currentLocation: CLLocation?
  @Published private(set) var lookBearingDeg: Double = 0
  @Published private(set) var headTrackingSource: HeadTrackingSource = .none
  @Published private(set) var possiblePOIs: [SpatialPOI] = []
  @Published private(set) var currentPOI: SpatialPOI?
  @Published private(set) var lastUpdate: Date?

  /// Configurable raycast cone half-angle in degrees (default 30° -> 60° total cone).
  var fovHalfAngleDeg: Double = 30.0
  /// Configurable MapKit POI search radius in meters.
  var searchRadiusMeters: Double = 150.0

  /// Invoked whenever a new spatial snapshot is computed (throttling lives in LiveKitSession).
  var onSnapshot: ((SpatialContextSnapshot) -> Void)?

  private let locationManager = CLLocationManager()
  private let headphoneMotion = CMHeadphoneMotionManager()
  private let motionQueue: OperationQueue = {
    let q = OperationQueue()
    q.name = "com.visionclaw.spatial.headphoneMotion"
    q.maxConcurrentOperationCount = 1
    return q
  }()

  private var baseHeadingDeg: Double = 0
  private var hasBaseHeading = false
  private var referenceHeadYawRad: Double?
  private var headYawOffsetDeg: Double = 0

  private var cachedCandidates: [SpatialPOICandidate] = []
  private var lastPOISearchLocation: CLLocation?
  private var lastPOISearchTime: Date?
  private var activeSearch: MKLocalSearch?
  private var poiLock = CurrentPOILock()
  private var lastEvaluationTime: CFAbsoluteTime = 0

  private let poiRefreshDistanceMeters: Double = 20.0
  private let poiRefreshIntervalSeconds: TimeInterval = 15.0
  private let minEvaluationIntervalSeconds: CFAbsoluteTime = 0.2

  override init() {
    super.init()
    locationManager.delegate = self
    locationManager.desiredAccuracy = kCLLocationAccuracyBest
    locationManager.distanceFilter = 3.0
    locationManager.headingFilter = 2.0
    authorizationStatus = locationManager.authorizationStatus
  }

  func start() {
    guard !isRunning else { return }
    isRunning = true
    poiLock.reset()
    referenceHeadYawRad = nil
    headYawOffsetDeg = 0

    let status = locationManager.authorizationStatus
    authorizationStatus = status
    if status == .notDetermined {
      locationManager.requestWhenInUseAuthorization()
    } else if status == .authorizedWhenInUse || status == .authorizedAlways {
      beginLocationUpdates()
    }

    startHeadphoneMotionIfAvailable()
  }

  func stop() {
    guard isRunning else { return }
    isRunning = false
    locationManager.stopUpdatingLocation()
    locationManager.stopUpdatingHeading()
    if headphoneMotion.isDeviceMotionActive {
      headphoneMotion.stopDeviceMotionUpdates()
    }
    activeSearch?.cancel()
    activeSearch = nil
    referenceHeadYawRad = nil
    headYawOffsetDeg = 0
    headTrackingSource = .none
    possiblePOIs = []
    currentPOI = nil
    poiLock.reset()
  }

  /// Recenters the AirPods yaw reference to the user's current head pose.
  func recenterHeadYaw() {
    referenceHeadYawRad = nil
    headYawOffsetDeg = 0
  }

  private func beginLocationUpdates() {
    locationManager.startUpdatingLocation()
    if CLLocationManager.headingAvailable() {
      locationManager.startUpdatingHeading()
      if headTrackingSource == .none {
        headTrackingSource = .deviceHeading
      }
    }
  }

  private func startHeadphoneMotionIfAvailable() {
    guard headphoneMotion.isDeviceMotionAvailable else {
      headTrackingSource = CLLocationManager.headingAvailable() ? .deviceHeading : .none
      return
    }
    headTrackingSource = .airpods
    headphoneMotion.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, error in
      guard let motion, error == nil else { return }
      let yawRad = motion.attitude.yaw
      Task { @MainActor [weak self] in
        self?.handleHeadphoneYaw(yawRad)
      }
    }
  }

  private func handleHeadphoneYaw(_ yawRad: Double) {
    guard isRunning else { return }
    if referenceHeadYawRad == nil {
      referenceHeadYawRad = yawRad
    }
    let ref = referenceHeadYawRad ?? yawRad
    // CoreMotion yaw increases counter-clockwise (turning head left); compass
    // bearing increases clockwise (turning head right), so negate the delta.
    let deltaRad = yawRad - ref
    headYawOffsetDeg = -(deltaRad * 180.0 / .pi)
    headTrackingSource = .airpods
    evaluateLookConeIfReady()
  }

  private func refreshPOIsIfNeeded(for location: CLLocation) {
    let now = Date()
    let movedEnough: Bool = {
      guard let last = lastPOISearchLocation else { return true }
      return location.distance(from: last) >= poiRefreshDistanceMeters
    }()
    let staleEnough: Bool = {
      guard let lastTime = lastPOISearchTime else { return true }
      return now.timeIntervalSince(lastTime) >= poiRefreshIntervalSeconds
    }()

    guard movedEnough || staleEnough else { return }

    lastPOISearchLocation = location
    lastPOISearchTime = now
    activeSearch?.cancel()

    let request = MKLocalPointsOfInterestRequest(
      center: location.coordinate,
      radius: searchRadiusMeters
    )
    let search = MKLocalSearch(request: request)
    activeSearch = search

    search.start { [weak self] response, error in
      Task { @MainActor [weak self] in
        guard let self, self.isRunning else { return }
        if let error {
          NSLog("[SpatialLook] MapKit POI search failed: %@", error.localizedDescription)
          return
        }
        guard let items = response?.mapItems else { return }
        self.cachedCandidates = items.compactMap { item -> SpatialPOICandidate? in
          guard let name = item.name, !name.isEmpty else { return nil }
          let coord = item.placemark.coordinate
          let id = "\(name)|\(Int((coord.latitude * 100_000).rounded()))|\(Int((coord.longitude * 100_000).rounded()))"
          let category = item.pointOfInterestCategory?.rawValue
            .replacingOccurrences(of: "MKPOICategory", with: "")
          let addressParts = [
            item.placemark.subThoroughfare,
            item.placemark.thoroughfare,
            item.placemark.locality,
          ].compactMap { $0 }.filter { !$0.isEmpty }
          let address = addressParts.isEmpty ? nil : addressParts.joined(separator: " ")
          return SpatialPOICandidate(
            id: id,
            name: name,
            category: category,
            address: address,
            latitude: coord.latitude,
            longitude: coord.longitude
          )
        }
        self.evaluateLookConeIfReady(force: true)
      }
    }
  }

  private func evaluateLookConeIfReady(force: Bool = false) {
    guard isRunning, let location = currentLocation else { return }
    let now = CFAbsoluteTimeGetCurrent()
    if !force && now - lastEvaluationTime < minEvaluationIntervalSeconds {
      return
    }
    lastEvaluationTime = now

    let effectiveBearing = SpatialRaycastMath.normalizeDegrees(
      (hasBaseHeading ? baseHeadingDeg : max(0, location.course)) + headYawOffsetDeg
    )
    lookBearingDeg = effectiveBearing

    let ranked = SpatialRaycastMath.rankCandidates(
      cachedCandidates,
      userLocation: location.coordinate,
      lookBearingDeg: effectiveBearing,
      fovHalfAngleDeg: fovHalfAngleDeg,
      maxDistanceMeters: searchRadiusMeters
    )
    let locked = poiLock.update(
      rankedPOIs: ranked,
      allCandidates: cachedCandidates,
      userLocation: location.coordinate,
      lookBearingDeg: effectiveBearing,
      fovHalfAngleDeg: fovHalfAngleDeg,
      maxDistanceMeters: searchRadiusMeters
    )

    possiblePOIs = ranked
    currentPOI = locked
    let updateDate = Date()
    lastUpdate = updateDate

    let snapshot = SpatialContextSnapshot(
      timestamp: updateDate.timeIntervalSince1970,
      latitude: location.coordinate.latitude,
      longitude: location.coordinate.longitude,
      lookBearingDeg: effectiveBearing,
      headSource: headTrackingSource,
      currentPOI: locked,
      possiblePOIs: ranked
    )
    onSnapshot?(snapshot)
  }
}

extension SpatialLookManager: CLLocationManagerDelegate {
  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let status = manager.authorizationStatus
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.authorizationStatus = status
      if self.isRunning && (status == .authorizedWhenInUse || status == .authorizedAlways) {
        self.beginLocationUpdates()
      }
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    guard let latest = locations.last else { return }
    Task { @MainActor [weak self] in
      guard let self, self.isRunning else { return }
      self.currentLocation = latest
      if !self.hasBaseHeading && latest.course >= 0 {
        self.baseHeadingDeg = latest.course
      }
      self.refreshPOIsIfNeeded(for: latest)
      self.evaluateLookConeIfReady()
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
    guard newHeading.headingAccuracy >= 0 else { return }
    let headingDeg = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
    Task { @MainActor [weak self] in
      guard let self, self.isRunning else { return }
      self.baseHeadingDeg = headingDeg
      self.hasBaseHeading = true
      if !self.headphoneMotion.isDeviceMotionActive {
        self.headTrackingSource = .deviceHeading
      }
      self.evaluateLookConeIfReady()
    }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    NSLog("[SpatialLook] Location error: %@", error.localizedDescription)
  }
}
