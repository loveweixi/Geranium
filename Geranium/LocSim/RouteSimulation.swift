import CoreLocation
import Foundation
import MapKit

enum RouteTransportMode: String, Codable, CaseIterable, Identifiable {
    case driving
    case walking

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .driving:
            return "驾车"
        case .walking:
            return "步行"
        }
    }

    fileprivate var mapKitTransportType: MKDirectionsTransportType {
        switch self {
        case .driving:
            return .automobile
        case .walking:
            return .walking
        }
    }
}

struct RouteWaypoint: Equatable {
    let name: String
    let coordinate: CLLocationCoordinate2D

    init(name: String, coordinate: CLLocationCoordinate2D) {
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.coordinate = coordinate
    }

    static func == (lhs: RouteWaypoint, rhs: RouteWaypoint) -> Bool {
        lhs.name == rhs.name
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

struct RouteLeg {
    let polyline: MKPolyline
    let distance: CLLocationDistance
    let expectedTravelTime: TimeInterval
}

struct RouteSimulationPlan: Identifiable {
    let id = UUID()
    let start: RouteWaypoint
    let via: [RouteWaypoint]
    let destination: RouteWaypoint
    let transportMode: RouteTransportMode
    let displayCoordinates: [CLLocationCoordinate2D]
    let viaCoordinates: [CLLocationCoordinate2D]
    let distance: CLLocationDistance
    let expectedTravelTime: TimeInterval

    private let paths: [RoutePath]
    private let legEndFractions: [Double]
    private static let maximumLocationCount = 3_600

    init(
        start: RouteWaypoint,
        via: [RouteWaypoint],
        destination: RouteWaypoint,
        transportMode: RouteTransportMode,
        legs: [RouteLeg]
    ) throws {
        guard legs.count == via.count + 1 else { throw RouteSimulationError.routeNotFound }
        guard legs.count < Self.maximumLocationCount else { throw RouteSimulationError.tooManyLegs }

        var paths: [RoutePath] = []
        var coordinates: [CLLocationCoordinate2D] = []
        var junctions: [CLLocationCoordinate2D] = []
        var totalDistance: CLLocationDistance = 0
        var cumulativeETAs: [TimeInterval] = []

        for (index, leg) in legs.enumerated() {
            do {
                let path = try RoutePath(leg: leg, previousEnd: paths.last?.points.last)
                paths.append(path)
                totalDistance += leg.distance > 0 ? leg.distance : path.length
                cumulativeETAs.append((cumulativeETAs.last ?? 0) + leg.expectedTravelTime)
                // 两段共用前一段的终点，路线上和模拟队列里都只保留一次。
                if let junction = coordinates.last {
                    junctions.append(junction)
                }
                coordinates.append(contentsOf: path.points.dropFirst(index == 0 ? 0 : 1).map(\.coordinate))
            } catch {
                throw RouteSimulationError.legFailed(index + 1, error.localizedDescription)
            }
        }

        let totalTime = cumulativeETAs[legs.count - 1]
        self.legEndFractions = cumulativeETAs.map { $0 / totalTime }
        self.start = start
        self.via = via
        self.destination = destination
        self.transportMode = transportMode
        self.displayCoordinates = coordinates
        self.viaCoordinates = junctions
        self.paths = paths
        self.distance = totalDistance
        self.expectedTravelTime = totalTime
    }

    // 每段至少有一个间隔，其余按累计预计耗时分配。会话复用相同下标读取实际到达时间。
    fileprivate func endStep(forLeg index: Int, totalSteps: Int) -> Int {
        let extraSteps = Double(totalSteps - paths.count) * legEndFractions[index]
        return index + 1 + Int(extraSteps.rounded())
    }

    func makeSimulationLocations(
        startingAt startDate: Date,
        duration: TimeInterval
    ) throws -> [CLLocation] {
        guard duration.isFinite, duration > 0 else { throw RouteSimulationError.invalidTravelTime }

        let steps = max(paths.count, Int(min(Double(Self.maximumLocationCount - 1), ceil(duration / 2))))
        var samples: [(coordinate: CLLocationCoordinate2D, timestamp: Date)] = []
        samples.reserveCapacity(steps + 1)
        samples.append((CoordTransform.gcj02ToWgs84(displayCoordinates[0]), startDate))

        var previousEnd: TimeInterval = 0
        for (index, path) in paths.enumerated() {
            let endTime = duration * legEndFractions[index]
            let stepCount = endStep(forLeg: index, totalSteps: steps) - (samples.count - 1)
            var segment = 1
            for step in 1...stepCount {
                let progress = Double(step) / Double(stepCount)
                let point = path.coordinate(at: progress, segment: &segment)
                let offset = step == stepCount ? endTime : previousEnd + (endTime - previousEnd) * progress
                samples.append((CoordTransform.gcj02ToWgs84(point), startDate.addingTimeInterval(offset)))
            }
            previousEnd = endTime
        }

        var locations: [CLLocation] = []
        locations.reserveCapacity(samples.count)
        var course: CLLocationDirection = 0
        for index in samples.indices {
            let (coordinate, timestamp) = samples[index]
            var speed: CLLocationSpeed = 0
            if index < samples.count - 1 {
                let next = samples[index + 1]
                let interval = next.timestamp.timeIntervalSince(timestamp)
                guard interval > 0 else { throw RouteSimulationError.invalidTravelTime }
                let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
                let there = CLLocation(latitude: next.coordinate.latitude, longitude: next.coordinate.longitude)
                speed = here.distance(from: there) / interval
                course = RoutePath.bearing(from: coordinate, to: next.coordinate)
            }

            locations.append(
                CLLocation(
                    coordinate: coordinate,
                    altitude: 0,
                    horizontalAccuracy: 5,
                    verticalAccuracy: 5,
                    course: course,
                    speed: speed,
                    timestamp: timestamp
                )
            )
        }
        return locations
    }
}

enum RouteSimulationPlanner {
    @MainActor
    static func calculateRoute(
        from start: RouteWaypoint,
        via: [RouteWaypoint],
        to destination: RouteWaypoint,
        mode: RouteTransportMode
    ) async throws -> RouteSimulationPlan {
        let stops = [start] + via + [destination]
        var legs: [RouteLeg] = []
        var departure = Date()
        for index in 1..<stops.count {
            try Task.checkCancellation()
            let from = stops[index - 1]
            let to = stops[index]
            do {
                guard CLLocationCoordinate2DIsValid(from.coordinate),
                      CLLocationCoordinate2DIsValid(to.coordinate) else {
                    throw RouteSimulationError.invalidCoordinate
                }
                guard from.coordinate.latitude != to.coordinate.latitude
                        || from.coordinate.longitude != to.coordinate.longitude else {
                    throw RouteSimulationError.routeTooShort
                }
                let request = MKDirections.Request()
                request.source = mapItem(for: from)
                request.destination = mapItem(for: to)
                request.transportType = mode.mapKitTransportType
                request.departureDate = departure
                let directions = MKDirections(request: request)
                let response = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    return try await directions.calculate()
                } onCancel: {
                    Task { @MainActor in directions.cancel() }
                }
                try Task.checkCancellation()
                guard let route = response.routes.first else {
                    throw RouteSimulationError.routeNotFound
                }
                legs.append(RouteLeg(
                    polyline: route.polyline,
                    distance: route.distance,
                    expectedTravelTime: route.expectedTravelTime
                ))
                departure.addTimeInterval(route.expectedTravelTime)
            } catch {
                try Task.checkCancellation()
                throw RouteSimulationError.legFailed(index, error.localizedDescription)
            }
        }
        try Task.checkCancellation()
        return try RouteSimulationPlan(
            start: start, via: via, destination: destination, transportMode: mode, legs: legs
        )
    }

    private static func mapItem(for waypoint: RouteWaypoint) -> MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: waypoint.coordinate))
        if !waypoint.name.isEmpty {
            item.name = waypoint.name
        }
        return item
    }
}

enum RouteSimulationError: LocalizedError, Equatable {
    case invalidCoordinate
    case routeNotFound
    case routeTooShort
    case invalidTravelTime
    case tooManyLegs
    case insufficientSamples
    case legFailed(Int, String)
    case sessionPersistenceFailed

    var errorDescription: String? {
        switch self {
        case .invalidCoordinate:
            return "地点坐标无效。"
        case .routeNotFound:
            return "没有找到可用路线，请调整地点或出行方式。"
        case .routeTooShort:
            return "相邻地点太近，请重新选择。"
        case .invalidTravelTime:
            return "路线耗时无效。"
        case .tooManyLegs:
            return "途经点数量超出轨迹容量，请减少途经点。"
        case .insufficientSamples:
            return "路线采样点不足，无法开始模拟。"
        case .legFailed(let number, let reason):
            return "第 \(number) 段规划失败，\(reason)"
        case .sessionPersistenceFailed:
            return "无法保存本次轨迹模拟状态。"
        }
    }
}

private struct RoutePath {
    let points: [MKMapPoint]
    let length: CLLocationDistance
    private let distances: [CLLocationDistance]

    init(leg: RouteLeg, previousEnd: MKMapPoint?) throws {
        guard leg.polyline.pointCount >= 2 else { throw RouteSimulationError.routeTooShort }
        guard leg.expectedTravelTime.isFinite, leg.expectedTravelTime > 0 else {
            throw RouteSimulationError.invalidTravelTime
        }

        // 同一地点在相邻两次规划中可能吸附到不同车道，把两处之间的距离算进后一段。
        let source = leg.polyline.points()
        var points = [previousEnd ?? source[0]]
        var distances: [CLLocationDistance] = [0]
        var total: CLLocationDistance = 0
        for index in 0..<leg.polyline.pointCount {
            let point = source[index]
            let distance = points[points.count - 1].distance(to: point)
            if distance == 0 { continue }
            total += distance
            points.append(point)
            distances.append(total)
        }
        guard total.isFinite, total > 0 else { throw RouteSimulationError.routeTooShort }

        self.points = points
        self.distances = distances
        self.length = total
    }

    func coordinate(at progress: Double, segment: inout Int) -> CLLocationCoordinate2D {
        if progress == 1 { return points[points.count - 1].coordinate }
        let target = progress * length
        while segment < points.count - 1 && distances[segment] < target {
            segment += 1
        }
        let base = distances[segment - 1]
        let fraction = (target - base) / (distances[segment] - base)
        let first = points[segment - 1]
        let second = points[segment]
        return MKMapPoint(
            x: first.x + (second.x - first.x) * fraction,
            y: first.y + (second.y - first.y) * fraction
        ).coordinate
    }

    static func bearing(
        from start: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D
    ) -> CLLocationDirection {
        let startLatitude = start.latitude * .pi / 180
        let destinationLatitude = destination.latitude * .pi / 180
        let longitudeDelta = (destination.longitude - start.longitude) * .pi / 180

        let y = sin(longitudeDelta) * cos(destinationLatitude)
        let x = cos(startLatitude) * sin(destinationLatitude)
            - sin(startLatitude) * cos(destinationLatitude) * cos(longitudeDelta)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}

struct SimulatedCoordinate: Codable, Equatable, Hashable {
    let latitude: Double
    let longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var coreLocationCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct ActiveRouteSession: Codable, Equatable, Identifiable {
    let id: UUID
    let startName: String
    let destinationName: String
    let startDisplayCoordinate: SimulatedCoordinate
    let destinationDisplayCoordinate: SimulatedCoordinate
    let routeDisplayCoordinates: [SimulatedCoordinate]
    let transportMode: RouteTransportMode
    let startedAt: Date
    let expectedArrivalAt: Date
    let distance: CLLocationDistance
    let expectedTravelTime: TimeInterval

    struct ViaPoint: Codable, Equatable {
        let name: String
        let displayCoordinate: SimulatedCoordinate
        let offset: TimeInterval
    }

    struct Sample: Codable, Equatable {
        let offset: TimeInterval
        let coordinate: SimulatedCoordinate
    }

    // 上一版会话只有展示折线，没有途经点和带时间的定位点。
    let viaPoints: [ViaPoint]?
    let samples: [Sample]?
    let customDuration: TimeInterval?

    init(route: RouteSimulationPlan, locations: [CLLocation], customDuration: TimeInterval?) throws {
        guard locations.count >= route.via.count + 2,
              let first = locations.first, let last = locations.last else {
            throw RouteSimulationError.insufficientSamples
        }
        id = route.id
        startName = route.start.name
        destinationName = route.destination.name
        startDisplayCoordinate = SimulatedCoordinate(route.start.coordinate)
        destinationDisplayCoordinate = SimulatedCoordinate(route.destination.coordinate)
        routeDisplayCoordinates = Self.downsampledDisplayCoordinates(
            route.displayCoordinates
        ).map(SimulatedCoordinate.init)
        viaPoints = route.via.indices.map { index in
            let endStep = route.endStep(forLeg: index, totalSteps: locations.count - 1)
            return ViaPoint(
                name: route.via[index].name,
                displayCoordinate: SimulatedCoordinate(route.viaCoordinates[index]),
                offset: locations[endStep].timestamp.timeIntervalSince(first.timestamp)
            )
        }
        samples = locations.map {
            Sample(
                offset: $0.timestamp.timeIntervalSince(first.timestamp),
                coordinate: SimulatedCoordinate($0.coordinate)
            )
        }
        transportMode = route.transportMode
        startedAt = first.timestamp
        expectedArrivalAt = last.timestamp
        distance = route.distance
        expectedTravelTime = last.timestamp.timeIntervalSince(first.timestamp)
        self.customDuration = customDuration
    }

    // 定点接管时使用截止此刻已排到的最后一个点，避免按折线顶点数量估算路程。
    func coordinate(at date: Date) -> SimulatedCoordinate? {
        guard let samples else { return nil }
        let elapsed = date.timeIntervalSince(startedAt)
        return (samples.last { $0.offset <= elapsed } ?? samples.first)?.coordinate
    }

    func remainingViaPoints(at date: Date) -> [ViaPoint] {
        let elapsed = date.timeIntervalSince(startedAt)
        return (viaPoints ?? []).filter { $0.offset > elapsed }
    }

    // 只缩减恢复预览用的折线，实际定位点保留原始时间和精度。
    private static func downsampledDisplayCoordinates(
        _ coordinates: [CLLocationCoordinate2D],
        maximumCount: Int = 600
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > maximumCount, maximumCount >= 2 else {
            return coordinates
        }

        let lastIndex = coordinates.count - 1
        return (0..<maximumCount).map { outputIndex in
            let progress = Double(outputIndex) / Double(maximumCount - 1)
            let sourceIndex = Int((Double(lastIndex) * progress).rounded())
            return coordinates[min(lastIndex, sourceIndex)]
        }
    }

    func progress(at date: Date) -> Double {
        guard expectedTravelTime > 0 else { return 1 }
        let elapsed = date.timeIntervalSince(startedAt)
        return min(1, max(0, elapsed / expectedTravelTime))
    }
}
