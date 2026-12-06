import CoreLocation
import MapKit
import SwiftUI

// Live turn-by-turn navigation & moving vector map for Huawei Watch Fit 4 (408x480).
// - Accepts Google Maps shared links/coordinates or direct place search (MKLocalSearch)
// - Tracks GPS in background (iPhone locked) via CoreLocation
// - Streams compact <1 KB JSON frames (projected heading-up route polyline + maneuver + distance + ETA)
//   over Wear Engine P2P (0x34) to the unified Fit4 Companion watch app
@MainActor
final class NavigationFeature: NSObject, WatchFeature, ObservableObject, CLLocationManagerDelegate {
    static let defaultWatchPackage = "com.aliymukhtar.fit4companion"

    private weak var host: WatchFeatureHost?
    private let locationManager = CLLocationManager()

    var watchPackages: [String] { [Self.defaultWatchPackage] }

    @Published var queryText: String = ""
    @Published private(set) var authStatus: CLAuthorizationStatus
    @Published private(set) var currentLocation: CLLocation?
    @Published private(set) var destinationName: String = ""
    @Published private(set) var isNavigating: Bool = false
    @Published private(set) var statusText: String = "Idle"
    @Published private(set) var nextInstruction: String = ""
    @Published private(set) var nextStepDistance: String = ""
    @Published private(set) var remainingDistance: String = ""
    @Published private(set) var etaText: String = ""
    enum TravelMode: String, CaseIterable, Hashable {
        case drive = "Drive"
        case walk = "Walk"

        var mkTransportType: MKDirectionsTransportType {
            switch self {
            case .drive: return .automobile
            case .walk: return .walking
            }
        }
    }

    @Published private(set) var zoomMeters: Double = 300
    @Published var travelMode: TravelMode = .drive

    private let zoomLevels: [Double] = [150, 300, 600, 1200]
    private var activeRoute: MKRoute?
    private var routeCoords: [CLLocationCoordinate2D] = []
    private var lastPushDate: Date = .distantPast
    private var activeWatchPackage: String = NavigationFeature.defaultWatchPackage

    override init() {
        authStatus = locationManager.authorizationStatus
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.activityType = .automotiveNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    func attach(to host: WatchFeatureHost) {
        self.host = host
    }

    func watchPaired() {
        if isNavigating {
            pushNavFrame(force: true)
        }
    }

    func connectionLost() {}

    // Handle P2P messages from Fit4 Companion watch app
    func handle(_ message: [String: Any], from package: String) async -> Bool {
        guard let type = message["t"] as? String, type.hasPrefix("nav_") else { return false }
        activeWatchPackage = package
        switch type {
        case "nav_sync":
            pushNavFrame(force: true)
            return true
        case "nav_zoom":
            let dir = message["dir"] as? Int ?? 0
            adjustZoom(by: dir)
            return true
        case "nav_stop":
            stopNavigation()
            return true
        default:
            return false
        }
    }

    func requestLocationPermission() {
        locationManager.requestAlwaysAuthorization()
    }

    func startLocationUpdates() {
        if authStatus == .notDetermined {
            locationManager.requestAlwaysAuthorization()
        }
        if authStatus == .authorizedAlways {
            locationManager.allowsBackgroundLocationUpdates = true
        }
        locationManager.startUpdatingLocation()
    }

    func startNavigationFromInput() {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        startLocationUpdates()
        statusText = "Resolving destination..."

        if let coord = parseGoogleMapsCoordinate(from: trimmed) {
            destinationName = String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
            calculateRoute(to: coord, name: destinationName)
            return
        }

        // Resolve Google Maps short link or search place/address via MKLocalSearch
        Task { @MainActor in
            if let url = URL(string: trimmed), let host = url.host, host.contains("goo.gl") || host.contains("google.") {
                if let resolved = await resolveRedirectURL(url), let coord = parseGoogleMapsCoordinate(from: resolved.absoluteString) {
                    self.destinationName = "Google Maps Pin"
                    self.calculateRoute(to: coord, name: self.destinationName)
                    return
                }
            }
            await searchAndRoute(query: trimmed)
        }
    }

    func stopNavigation() {
        isNavigating = false
        activeRoute = nil
        routeCoords = []
        statusText = "Stopped"
        nextInstruction = ""
        nextStepDistance = ""
        remainingDistance = ""
        etaText = ""
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.stopUpdatingLocation()
        sendToWatch(["t": "nav_off"])
    }

    func adjustZoom(by delta: Int) {
        let idx = zoomLevels.firstIndex(of: zoomMeters) ?? 1
        let nextIdx = max(0, min(zoomLevels.count - 1, idx + delta))
        zoomMeters = zoomLevels[nextIdx]
        pushNavFrame(force: true)
    }

    // MARK: - Routing

    private func searchAndRoute(query: String) async {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let loc = currentLocation {
            request.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 25_000, longitudinalMeters: 25_000)
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            guard let item = response.mapItems.first else {
                statusText = "Destination not found"
                return
            }
            let name = item.name ?? query
            destinationName = name
            calculateRoute(to: item.placemark.coordinate, name: name)
        } catch {
            statusText = "Search error: \(error.localizedDescription)"
        }
    }

    private func calculateRoute(to destination: CLLocationCoordinate2D, name: String) {
        statusText = "Calculating route to \(name)..."
        let req = MKDirections.Request()
        if let loc = currentLocation {
            req.source = MKMapItem(placemark: MKPlacemark(coordinate: loc.coordinate))
        } else {
            req.source = MKMapItem.forCurrentLocation()
        }
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: destination))
        req.transportType = travelMode.mkTransportType

        Task { @MainActor in
            do {
                let response = try await MKDirections(request: req).calculate()
                guard let route = response.routes.first else {
                    self.statusText = "No route found"
                    return
                }
                self.activeRoute = route
                self.routeCoords = Self.extractCoordinates(from: route.polyline)
                self.isNavigating = true
                self.statusText = "Navigating to \(name)"
                self.host?.log(.success, "Navigation started: \(name) (\(Self.formatDistance(route.distance)))")
                self.updateMetricsAndPush(force: true)
            } catch {
                self.statusText = "Route failed: \(error.localizedDescription)"
                self.host?.log(.error, "Navigation route failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authStatus = status
            if status == .authorizedAlways && self.isNavigating {
                self.locationManager.allowsBackgroundLocationUpdates = true
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor in
            self.currentLocation = latest
            if self.isNavigating {
                self.updateMetricsAndPush(force: false)
            }
        }
    }

    // MARK: - Projection & P2P Streaming

    private func updateMetricsAndPush(force: Bool) {
        guard let route = activeRoute else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastPushDate) < 1.5 { return }
        lastPushDate = now

        let userLoc = currentLocation ?? routeCoords.first.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        guard let userLoc else { return }

        // Find nearest upcoming step
        var chosenStep: MKRoute.Step?
        var distToStep: CLLocationDistance = route.distance
        for step in route.steps where !step.instructions.isEmpty {
            let pts = Self.extractCoordinates(from: step.polyline)
            guard let target = pts.first else { continue }
            let d = userLoc.distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
            if d < distToStep {
                distToStep = d
                chosenStep = step
            }
        }

        let instruction = chosenStep?.instructions.isEmpty == false ? chosenStep!.instructions : "Continue on route"
        nextInstruction = instruction
        nextStepDistance = Self.formatDistance(distToStep)

        // Approximate remaining distance along polyline from closest vertex
        let closestIdx = closestVertexIndex(to: userLoc.coordinate)
        let remMeters = remainingDistanceMeters(from: closestIdx)
        remainingDistance = Self.formatDistance(remMeters)

        let speedMps = max(userLoc.speed, travelMode == .walk ? 1.3 : 8.3)
        let etaSec = remMeters / speedMps
        etaText = Date().addingTimeInterval(etaSec).formatted(date: .omitted, time: .shortened)

        pushNavFrame(force: true)
    }

    private func pushNavFrame(force: Bool) {
        guard isNavigating, let userLoc = currentLocation ?? routeCoords.first.map({ CLLocation(latitude: $0.latitude, longitude: $0.longitude) }) else {
            if force { sendToWatch(["t": "nav_off"]) }
            return
        }
        let headingDeg = userLoc.course >= 0 ? userLoc.course : 0
        let pts = projectLocalRoute(center: userLoc.coordinate, headingDeg: headingDeg, radiusMeters: zoomMeters)
        let payload: [String: Any] = [
            "t": "nav",
            "m": Self.maneuverCode(for: nextInstruction),
            "d": nextStepDistance,
            "i": String(nextInstruction.prefix(44)),
            "rem": remainingDistance,
            "eta": etaText,
            "z": Int(zoomMeters),
            "pts": pts
        ]
        sendToWatch(payload)
    }

    private func sendToWatch(_ message: [String: Any]) {
        guard let host, host.isPaired else { return }
        host.bridge(for: activeWatchPackage)?.send(message)
    }

    // Projects nearby route points into 408x250 watch map canvas coordinates (heading-up, center at 204, 155)
    private func projectLocalRoute(center: CLLocationCoordinate2D, headingDeg: Double, radiusMeters: Double) -> [[Int]] {
        guard !routeCoords.isEmpty else { return [] }
        let startIdx = max(0, closestVertexIndex(to: center) - 2)
        let cosLat = cos(center.latitude * .pi / 180.0)
        let rad = headingDeg * .pi / 180.0
        let cosH = cos(rad)
        let sinH = sin(rad)
        let cx = 204.0
        let cy = 155.0
        let scale = 120.0 / radiusMeters

        var result: [[Int]] = []
        var lastX = Int.min
        var lastY = Int.min

        for idx in startIdx..<routeCoords.count {
            let c = routeCoords[idx]
            let dy = (c.latitude - center.latitude) * 111_320.0
            let dx = (c.longitude - center.longitude) * 111_320.0 * cosLat
            // Rotate into heading-up frame
            let rx = dx * cosH - dy * sinH
            let ry = dx * sinH + dy * cosH
            let px = Int((cx + rx * scale).rounded())
            let py = Int((cy - ry * scale).rounded())

            if abs(px - lastX) < 6 && abs(py - lastY) < 6 { continue }
            if px >= -40 && px <= 448 && py >= -40 && py <= 290 {
                result.append([px, py])
                lastX = px
                lastY = py
                if result.count >= 20 { break }
            } else if !result.isEmpty {
                break
            }
        }
        return result
    }

    private func closestVertexIndex(to coord: CLLocationCoordinate2D) -> Int {
        guard !routeCoords.isEmpty else { return 0 }
        let target = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (i, c) in routeCoords.enumerated() {
            let d = target.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return bestIdx
    }

    private func remainingDistanceMeters(from startIdx: Int) -> CLLocationDistance {
        guard startIdx < routeCoords.count - 1 else { return 0 }
        var total: CLLocationDistance = 0
        for i in startIdx..<(routeCoords.count - 1) {
            let a = CLLocation(latitude: routeCoords[i].latitude, longitude: routeCoords[i].longitude)
            let b = CLLocation(latitude: routeCoords[i + 1].latitude, longitude: routeCoords[i + 1].longitude)
            total += a.distance(from: b)
        }
        return total
    }

    private static func extractCoordinates(from polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: polyline.pointCount))
        return coords
    }

    private static func formatDistance(_ meters: CLLocationDistance) -> String {
        if meters < 1000 {
            return "\(Int((meters / 10).rounded() * 10)) m"
        }
        return String(format: "%.1f km", meters / 1000.0)
    }

    private static func maneuverCode(for instruction: String) -> String {
        let low = instruction.lowercased()
        if low.contains("u-turn") { return "U" }
        if low.contains("slight left") || low.contains("keep left") { return "SL" }
        if low.contains("slight right") || low.contains("keep right") { return "SR" }
        if low.contains("left") { return "L" }
        if low.contains("right") { return "R" }
        if low.contains("arrive") || low.contains("destination") { return "ARR" }
        return "S"
    }

    private func parseGoogleMapsCoordinate(from text: String) -> CLLocationCoordinate2D? {
        let patterns = [
            #"@(-?\d+\.\d+),(-?\d+\.\d+)"#,
            #"!3d(-?\d+\.\d+)!4d(-?\d+\.\d+)"#,
            #"[?&]q=(-?\d+\.\d+),(-?\d+\.\d+)"#,
            #"^\s*(-?\d+\.\d+)\s*,\s*(-?\d+\.\d+)\s*$"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
               match.numberOfRanges == 3,
               let r1 = Range(match.range(at: 1), in: text),
               let r2 = Range(match.range(at: 2), in: text),
               let lat = Double(text[r1]),
               let lon = Double(text[r2]),
               abs(lat) <= 90, abs(lon) <= 180 {
                return CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
        }
        return nil
    }

    private func resolveRedirectURL(_ url: URL) async -> URL? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 8
        guard let (_, resp) = try? await URLSession.shared.data(for: req) else { return nil }
        return resp.url
    }

    func sections() -> AnyView {
        AnyView(NavigationSectionView(feature: self))
    }
}

private struct NavigationSectionView: View {
    @ObservedObject var feature: NavigationFeature

    var body: some View {
        Section("Navigation (Watch Fit 4)") {
            TextField("Paste Google Maps link or destination", text: $feature.queryText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()

            HStack {
                Picker("Mode", selection: $feature.travelMode) {
                    Text("Drive").tag(NavigationFeature.TravelMode.drive)
                    Text("Walk").tag(NavigationFeature.TravelMode.walk)
                }
                .pickerStyle(.segmented)
            }

            HStack {
                Button(feature.isNavigating ? "Recalculate" : "Start Navigation") {
                    feature.startNavigationFromInput()
                }
                .buttonStyle(.borderedProminent)
                .disabled(feature.queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if feature.isNavigating {
                    Button("Stop", role: .destructive) {
                        feature.stopNavigation()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if feature.authStatus != .authorizedAlways && feature.authStatus != .authorizedWhenInUse {
                Button("Allow Location Access") {
                    feature.requestLocationPermission()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(feature.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if feature.isNavigating {
                    Text("\(feature.nextStepDistance) · \(feature.nextInstruction)")
                        .font(.subheadline)
                    Text("Remaining: \(feature.remainingDistance) · ETA \(feature.etaText) · Zoom \(Int(feature.zoomMeters))m")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
