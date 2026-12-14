import MapKit
import SwiftUI

struct MapCameraTarget: Equatable {
    let id = UUID()
    /// 坐标为空时回到系统定位。
    let coordinate: SimulatedCoordinate?
}

/// 路线与途经点均使用 MapKit 显示坐标，几何或顺序变化时应更换 id。
struct MapRouteOverlay {
    let id: UUID
    let displayCoordinates: [CLLocationCoordinate2D]
    let viaCoordinates: [CLLocationCoordinate2D]

    init(
        id: UUID = UUID(),
        displayCoordinates: [CLLocationCoordinate2D],
        viaCoordinates: [CLLocationCoordinate2D] = []
    ) {
        self.id = id
        self.displayCoordinates = displayCoordinates
        self.viaCoordinates = viaCoordinates
    }
}

struct CustomMapView: UIViewRepresentable {
    @Binding var selectedCoordinate: SimulatedCoordinate?
    @Binding var selectedName: String?
    @Binding var errorMessage: String?

    let cameraTarget: MapCameraTarget?
    var routeOverlay: MapRouteOverlay? = nil
    var panelHeight: CGFloat = 0
    var onRouteTap: ((CLLocationCoordinate2D) -> Void)? = nil

    func makeUIView(context: Context) -> MKMapView {
        // 沿用默认初始化方式，避免旧款 iPad 在 iOS 15 首次布局时生成零尺寸渲染器。
        let mapView = MKMapView()
        mapView.delegate = context.coordinator
        mapView.mapType = .standard
        mapView.backgroundColor = .systemBackground
        mapView.showsUserLocation = true
        mapView.showsCompass = true
        mapView.showsScale = true
        mapView.isRotateEnabled = true
        mapView.isPitchEnabled = false
        mapView.pointOfInterestFilter = .includingAll

        let initialRegion = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 35.8617, longitude: 104.1954),
            span: MKCoordinateSpan(latitudeDelta: 28, longitudeDelta: 36)
        )
        mapView.setRegion(initialRegion, animated: false)

        let tapRecognizer = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tapRecognizer.cancelsTouchesInView = false
        mapView.addGestureRecognizer(tapRecognizer)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.parent = self

        if routeOverlay == nil {
            if let selectedCoordinate,
               (context.coordinator.lastRenderedCoordinate != selectedCoordinate
                || !context.coordinator.isSelectionPinVisible(on: mapView)) {
                context.coordinator.renderPin(
                    for: selectedCoordinate,
                    on: mapView
                )
            } else if selectedCoordinate == nil,
                      context.coordinator.lastRenderedCoordinate != nil {
                context.coordinator.clearSelection(on: mapView)
            }
        }

        if let cameraTarget,
           context.coordinator.lastCameraTargetID != cameraTarget.id {
            context.coordinator.lastCameraTargetID = cameraTarget.id
            if let coordinate = cameraTarget.coordinate {
                context.coordinator.renderPin(for: coordinate, on: mapView)
                context.coordinator.centerMap(
                    on: coordinate,
                    mapView: mapView,
                    animated: !UIAccessibility.isReduceMotionEnabled
                )
            } else {
                context.coordinator.followSystemLocation(on: mapView)
            }
        }

        if context.coordinator.lastRouteOverlayID != routeOverlay?.id {
            context.coordinator.renderRoute(routeOverlay, on: mapView)
        }

        // 保留定点选择，但暂时隐藏可能与起点重叠的图钉。
        if routeOverlay != nil {
            context.coordinator.hideSelectionPin(on: mapView)
            context.coordinator.scheduleRouteFit(on: mapView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var parent: CustomMapView
        let selectionPin = MKPointAnnotation()
        let routeStartPin = MKPointAnnotation()
        let routeEndPin = MKPointAnnotation()
        private var viaPins: [MKPointAnnotation] = []
        var lastRenderedCoordinate: SimulatedCoordinate?
        var lastCameraTargetID: UUID?
        var lastRouteOverlayID: UUID?

        private var hasCenteredOnUser = false
        private var hasRenderedMap = false
        private var routePolyline: MKPolyline?
        private var lastViewport: CGRect?
        private var pendingFit: DispatchWorkItem?

        init(parent: CustomMapView) {
            self.parent = parent
            selectionPin.title = "已选位置"
            routeStartPin.title = "起点"
            routeEndPin.title = "终点"
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended,
                  let mapView = gesture.view as? MKMapView else { return }

            let point = gesture.location(in: mapView)
            let mapCoordinate = mapView.convert(point, toCoordinateFrom: mapView)
            if let onRouteTap = parent.onRouteTap {
                onRouteTap(mapCoordinate)
                return
            }
            guard parent.routeOverlay == nil else { return }
            let wgs84Coordinate = CoordTransform.gcj02ToWgs84(mapCoordinate)
            parent.selectedName = nil
            parent.selectedCoordinate = SimulatedCoordinate(wgs84Coordinate)
        }

        func renderPin(
            for coordinate: SimulatedCoordinate,
            on mapView: MKMapView
        ) {
            if mapView.userTrackingMode != .none {
                mapView.setUserTrackingMode(.none, animated: false)
            }

            selectionPin.coordinate = CoordTransform.wgs84ToGcj02(
                coordinate.coreLocationCoordinate
            )

            if !mapView.annotations.contains(where: { $0 === selectionPin }) {
                mapView.addAnnotation(selectionPin)
            }
            lastRenderedCoordinate = coordinate
        }

        func clearSelection(on mapView: MKMapView) {
            hideSelectionPin(on: mapView)
            lastRenderedCoordinate = nil
        }

        func isSelectionPinVisible(on mapView: MKMapView) -> Bool {
            mapView.annotations.contains { $0 === selectionPin }
        }

        func hideSelectionPin(on mapView: MKMapView) {
            if isSelectionPinVisible(on: mapView) {
                mapView.removeAnnotation(selectionPin)
            }
        }

        func followSystemLocation(on mapView: MKMapView) {
            clearSelection(on: mapView)
            mapView.setUserTrackingMode(.follow, animated: !UIAccessibility.isReduceMotionEnabled)
        }

        func renderRoute(
            _ route: MapRouteOverlay?,
            on mapView: MKMapView
        ) {
            clearRoute(on: mapView)
            lastRouteOverlayID = route?.id

            guard let route else { return }

            let coordinates = route.displayCoordinates.filter {
                CLLocationCoordinate2DIsValid($0)
                    && $0.latitude.isFinite
                    && $0.longitude.isFinite
            }
            guard coordinates.count >= 2,
                  let start = coordinates.first,
                  let end = coordinates.last else { return }

            // 停止跟随，避免定位更新将镜头拉离路线。
            if mapView.userTrackingMode != .none {
                mapView.setUserTrackingMode(.none, animated: false)
            }

            routeStartPin.coordinate = start
            routeEndPin.coordinate = end
            viaPins = route.viaCoordinates.enumerated().map { index, coordinate in
                let pin = MKPointAnnotation()
                pin.coordinate = coordinate
                pin.title = "途经点 \(index + 1)"
                return pin
            }
            mapView.addAnnotations([routeStartPin, routeEndPin] + viaPins)

            let polyline = MKPolyline(
                coordinates: coordinates,
                count: coordinates.count
            )
            routePolyline = polyline
            mapView.addOverlay(polyline, level: .aboveRoads)
        }

        func scheduleRouteFit(on mapView: MKMapView) {
            guard let routePolyline, !mapView.bounds.isEmpty else { return }
            let size = mapView.bounds.size
            let safe = mapView.safeAreaInsets
            let top = min(safe.top + 24, size.height * 0.25)
            let padding = UIEdgeInsets(
                top: top,
                left: min(safe.left + 32, size.width * 0.25),
                bottom: min(safe.bottom + parent.panelHeight + 20, max(0, size.height - top - 100)),
                right: min(safe.right + 32, size.width * 0.25)
            )
            // 合并旋转与面板动画中的尺寸变化，用户平移、缩放时不重新居中。
            let viewport = CGRect(origin: .zero, size: size).inset(by: padding).integral
            guard viewport != lastViewport else { return }
            lastViewport = viewport
            pendingFit?.cancel()
            let fit = DispatchWorkItem { [weak mapView] in
                let rect = routePolyline.boundingMapRect
                guard !rect.isNull else { return }
                // 水平、竖直路线可能只有一个维度有长度，保留全程并扩展较短的边。
                let minimum = MKMapPointsPerMeterAtLatitude(routePolyline.coordinate.latitude) * 80
                let width = max(minimum, rect.size.width)
                let height = max(minimum, rect.size.height)
                let bounds = MKMapRect(
                    x: rect.origin.x - (width - rect.size.width) / 2,
                    y: rect.origin.y - (height - rect.size.height) / 2,
                    width: width, height: height
                )
                mapView?.setVisibleMapRect(bounds, edgePadding: padding, animated: !UIAccessibility.isReduceMotionEnabled)
            }
            pendingFit = fit
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: fit)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            scheduleRouteFit(on: mapView)
        }

        private func clearRoute(on mapView: MKMapView) {
            pendingFit?.cancel()
            pendingFit = nil
            lastViewport = nil
            let previousPolyline = routePolyline
            routePolyline = nil
            if let previousPolyline {
                mapView.removeOverlay(previousPolyline)
            }

            let routeAnnotations: [MKAnnotation] = ([routeStartPin, routeEndPin] + viaPins)
                .filter { routeAnnotation in
                    mapView.annotations.contains { $0 === routeAnnotation }
                }
            if !routeAnnotations.isEmpty {
                mapView.removeAnnotations(routeAnnotations)
            }
            viaPins.removeAll()
        }

        func centerMap(
            on coordinate: SimulatedCoordinate,
            mapView: MKMapView,
            animated: Bool
        ) {
            let displayCoordinate = CoordTransform.wgs84ToGcj02(
                coordinate.coreLocationCoordinate
            )
            mapView.setRegion(
                MKCoordinateRegion(
                    center: displayCoordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
                ),
                animated: animated
            )
        }

        func mapView(_ mapView: MKMapView, didUpdate userLocation: MKUserLocation) {
            guard !hasCenteredOnUser,
                  parent.selectedCoordinate == nil,
                  parent.routeOverlay == nil,
                  let coordinate = userLocation.location?.coordinate else { return }

            hasCenteredOnUser = true
            mapView.setRegion(
                MKCoordinateRegion(
                    center: coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.04, longitudeDelta: 0.04)
                ),
                animated: !UIAccessibility.isReduceMotionEnabled
            )
        }

        func mapView(
            _ mapView: MKMapView,
            rendererFor overlay: MKOverlay
        ) -> MKOverlayRenderer {
            guard let routePolyline,
                  let polyline = overlay as? MKPolyline,
                  polyline === routePolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }

            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = .systemBlue
            renderer.lineWidth = 6
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        func mapView(
            _ mapView: MKMapView,
            viewFor annotation: MKAnnotation
        ) -> MKAnnotationView? {
            guard !(annotation is MKUserLocation) else { return nil }

            let identifier: String
            let tintColor: UIColor
            let glyphText: String

            if annotation === routeStartPin {
                identifier = "route-start"
                tintColor = .systemGreen
                glyphText = "起"
            } else if annotation === routeEndPin {
                identifier = "route-end"
                tintColor = .systemRed
                glyphText = "终"
            } else if let index = viaPins.firstIndex(where: { $0 === annotation }) {
                identifier = "route-via"
                tintColor = .systemIndigo
                glyphText = String(index + 1)
            } else {
                return nil
            }

            let annotationView = (
                mapView.dequeueReusableAnnotationView(withIdentifier: identifier)
                    as? MKMarkerAnnotationView
            ) ?? MKMarkerAnnotationView(
                annotation: annotation,
                reuseIdentifier: identifier
            )
            annotationView.annotation = annotation
            annotationView.markerTintColor = tintColor
            annotationView.glyphText = glyphText
            annotationView.displayPriority = .required
            return annotationView
        }

        func mapViewDidFinishLoadingMap(_ mapView: MKMapView) {
            hasRenderedMap = true
            updateErrorMessage(nil)
        }

        func mapViewDidFailLoadingMap(_ mapView: MKMapView, withError error: Error) {
            guard !hasRenderedMap else { return }
            updateErrorMessage("地图暂时无法载入，请检查网络或点此重试。")
        }

        private func updateErrorMessage(_ message: String?) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.errorMessage = message
            }
        }
    }
}
