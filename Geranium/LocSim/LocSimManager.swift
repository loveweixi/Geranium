import CoreLocation
import Combine
import Foundation

final class LocSimManager {
    private enum SimulationBehavior {
        // 沿用 locsim 的 GPX 播放参数，按时间戳下发，结束后保持末点。
        static let timestampedTrack: UInt8 = 2
        static let holdLastEntry: UInt8 = 1
    }

    private static let simulationManager = CLSimulationManager()
    private static let operationLock = NSLock()
    private static let activeRouteSessionKey = "LocSim.ActiveRouteSession.v3"
    private static let legacyActiveRouteSessionKeys = [
        "LocSim.ActiveRouteSession.v1",
        "LocSim.ActiveRouteSession.v2"
    ]

    static var activeRouteSession: ActiveRouteSession? {
        operationLock.lock()
        defer { operationLock.unlock() }
        return loadActiveRouteSession()
    }

    static func start(at coordinate: SimulatedCoordinate) {
        let location = CLLocation(
            coordinate: coordinate.coreLocationCoordinate,
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: 5,
            timestamp: Date()
        )

        operationLock.lock()
        defer { operationLock.unlock() }

        simulationManager.stopLocationSimulation()
        simulationManager.clearSimulatedLocations()
        simulationManager.appendSimulatedLocation(location)
        simulationManager.flush()
        simulationManager.startLocationSimulation()
        clearPersistedRouteSessions()
        notifyAutomaticTimeZoneUpdate()
    }

    static func start(route: RouteSimulationPlan, customDuration: TimeInterval?) throws -> ActiveRouteSession {
        // 先完成可能失败的采样和编码，准备期间保留正在运行的定点。
        let duration = customDuration ?? route.expectedTravelTime
        let locations = try route.makeSimulationLocations(startingAt: Date(), duration: duration)
        let session = try ActiveRouteSession(
            route: route, locations: locations, customDuration: customDuration
        )
        guard let sessionData = try? JSONEncoder().encode(session) else {
            throw RouteSimulationError.sessionPersistenceFailed
        }

        operationLock.lock()
        defer { operationLock.unlock() }

        simulationManager.stopLocationSimulation()
        simulationManager.clearSimulatedLocations()
        simulationManager.locationDeliveryBehavior = SimulationBehavior.timestampedTrack
        simulationManager.locationRepeatBehavior = SimulationBehavior.holdLastEntry
        for location in locations {
            simulationManager.appendSimulatedLocation(location)
        }
        simulationManager.flush()

        simulationManager.startLocationSimulation()

        UserDefaults.standard.set(sessionData, forKey: activeRouteSessionKey)
        notifyAutomaticTimeZoneUpdate()
        return session
    }

    static func stop() {
        operationLock.lock()
        defer { operationLock.unlock() }

        simulationManager.stopLocationSimulation()
        simulationManager.clearSimulatedLocations()
        simulationManager.flush()
        clearPersistedRouteSessions()
        notifyAutomaticTimeZoneUpdate()
    }

    private static func loadActiveRouteSession() -> ActiveRouteSession? {
        guard let data = UserDefaults.standard.data(forKey: activeRouteSessionKey) else {
            return nil
        }
        guard let session = try? JSONDecoder().decode(ActiveRouteSession.self, from: data) else {
            UserDefaults.standard.removeObject(forKey: activeRouteSessionKey)
            return nil
        }
        return session
    }

    private static func clearPersistedRouteSessions() {
        UserDefaults.standard.removeObject(forKey: activeRouteSessionKey)
        for key in legacyActiveRouteSessionKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private static func notifyAutomaticTimeZoneUpdate() {
        CFNotificationCenterPostNotificationWithOptions(
            CFNotificationCenterGetDarwinNotifyCenter(),
            .init("AutomaticTimeZoneUpdateNeeded" as CFString),
            nil,
            nil,
            kCFNotificationDeliverImmediately
        )
    }
}

final class LocationAuthorizationModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined

    override init() {
        super.init()
        locationManager.delegate = self
    }

    func requestAuthorization() {
        locationManager.requestWhenInUseAuthorization()
    }

    func locationManager(_ manager: CLLocationManager, didChangeAuthorization status: CLAuthorizationStatus) {
        authorizationStatus = status
    }
}
