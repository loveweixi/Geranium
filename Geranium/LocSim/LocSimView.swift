import MapKit
import SwiftUI
import UIKit

struct LocSimView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var locationAuthorization = LocationAuthorizationModel()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var interactionMode: InteractionMode = .point
    @State private var selectedCoordinate: SimulatedCoordinate?
    @State private var selectedName: String?
    @State private var activeCoordinate: SimulatedCoordinate?
    @State private var mapCameraTarget: MapCameraTarget?
    @State private var mapErrorMessage: String?
    @State private var mapIdentity = UUID()
    @State private var savedLocations: [SavedLocation] = []
    @State private var panelHeight: CGFloat = 0
    @State private var panelCollapsed = false
    @State private var tappedWaypoint: RouteWaypoint?
    @State private var choosingMapAction = false
    @State private var isShowingAddLocation = false
    @State private var isShowingFavorites = false
    @State private var status: Status = .waitingForSelection

    @State private var routeStart: RouteWaypoint?
    @State private var routeDestination: RouteWaypoint?
    @State private var viaPoints: [RouteWaypoint] = []
    @State private var customDuration: TimeInterval?
    @State private var isEditingViaPoints = false
    @State private var isEditingDuration = false
    @State private var routeTransportMode: RouteTransportMode = .driving
    @State private var routePlan: RouteSimulationPlan?
    @State private var routeState: RouteState = .idle
    @State private var routeErrorMessage: String?
    @State private var routeEndpointTarget: RouteEndpointTarget?
    @State private var activeRouteSession: ActiveRouteSession?
    @State private var planningTask: Task<Void, Never>?

    var body: some View {
        mapScreen
            .confirmationDialog(
                "将地图选点用于", isPresented: $choosingMapAction,
                titleVisibility: .visible, presenting: tappedWaypoint
            ) { waypoint in
                Button("添加为途经点") { setRouteEndpoint(.via, waypoint: waypoint) }
                Button("设为起点") { setRouteEndpoint(.start, waypoint: waypoint) }
                Button("设为终点") { setRouteEndpoint(.destination, waypoint: waypoint) }
                Button("取消", role: .cancel) {}
            }
    }

    private var mapScreen: some View {
        ZStack {
            Color(uiColor: .secondarySystemBackground)
                .ignoresSafeArea()

            CustomMapView(
                selectedCoordinate: mapSelection,
                selectedName: $selectedName,
                errorMessage: $mapErrorMessage,
                cameraTarget: interactionMode == .route && routePlan != nil ? nil : mapCameraTarget,
                routeOverlay: currentRouteOverlay,
                panelHeight: panelHeight,
                onRouteTap: interactionMode == .route ? handleRouteTap : nil
            )
            .id(mapIdentity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            GeometryReader { bounds in
                VStack(spacing: 8) {
                    if let mapErrorMessage {
                        mapErrorBanner(mapErrorMessage)
                    } else if interactionMode == .point {
                        searchPanel
                    } else if activeRouteSession == nil && routePlan == nil && !panelCollapsed {
                        routeMapHint
                    }
                    Spacer(minLength: 0)
                    controlPanel(maxHeight: max(134, bounds.size.height - 136))
                        .background(GeometryReader { panel in
                            Color.clear.preference(key: PanelHeightKey.self, value: panel.size.height)
                        })
                        .onPreferenceChange(PanelHeightKey.self) { panelHeight = $0 }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
        .sheet(isPresented: $isShowingAddLocation) {
            LocationEditorView(
                title: "添加位置",
                initialName: selectedName ?? "",
                initialCoordinate: pointTarget
            ) { name, coordinate in
                savedLocations = SavedLocationStore.add(
                    name: name,
                    coordinate: coordinate
                )
                selectAndCenter(coordinate, name: name)
            }
        }
        .sheet(isPresented: $isShowingFavorites) {
            FavoriteLocationsView(
                locations: $savedLocations,
                onSelect: { location in
                    selectAndCenter(location.coordinate, name: location.name)
                }
            )
        }
        .sheet(item: $routeEndpointTarget) { target in
            RouteEndpointSearchView(
                target: target,
                nearbyCoordinate: target == .point ? pointTarget : routeSearchAnchor(for: target),
                mapSelection: target == .point ? nil : (activeCoordinate ?? selectedCoordinate),
                savedLocations: savedLocations
            ) { waypoint in
                if target == .point {
                    selectAndCenter(
                        SimulatedCoordinate(CoordTransform.gcj02ToWgs84(waypoint.coordinate)),
                        name: waypoint.name
                    )
                } else {
                    setRouteEndpoint(target, waypoint: waypoint)
                }
            }
        }
        .sheet(isPresented: $isEditingViaPoints) {
            ViaPointEditor(
                points: viaPoints,
                start: routeStart,
                destination: routeDestination,
                mapSelection: activeCoordinate ?? selectedCoordinate,
                savedLocations: savedLocations
            ) { points in
                guard points != viaPoints else { return }
                viaPoints = points
                recalculateRouteIfPossible()
            }
        }
        .sheet(isPresented: $isEditingDuration) {
            RouteDurationEditor(duration: customDuration, estimate: routePlan?.expectedTravelTime) {
                customDuration = $0
            }
        }
        .onAppear {
            locationAuthorization.requestAuthorization()
            reloadSavedLocations()
            restoreRouteSessionIfNeeded()
        }
        .onChange(of: selectedCoordinate) { newCoordinate in
            guard newCoordinate != nil else { return }
            if interactionMode == .point { panelCollapsed = false }
            if activeCoordinate == nil {
                status = .ready
            }
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                reloadSavedLocations()
                restoreRouteSessionIfNeeded()
            }
        }
        .onChange(of: routeTransportMode) { _ in
            recalculateRouteIfPossible()
        }
        .onChange(of: interactionMode) { newMode in
            panelCollapsed = false
            if newMode == .route, activeRouteSession == nil {
                if routeStart == nil, let point = activeCoordinate ?? selectedCoordinate {
                    routeStart = RouteWaypoint(
                        name: activeCoordinate == nil ? (selectedName ?? "地图选点") : "当前定点",
                        coordinate: CoordTransform.wgs84ToGcj02(point.coreLocationCoordinate)
                    )
                }
                if routePlan == nil, planningTask == nil {
                    recalculateRouteIfPossible()
                }
            }
            if newMode == .point, activeRouteSession != nil, selectedCoordinate == nil {
                mapCameraTarget = MapCameraTarget(coordinate: nil)
            }
        }
    }

    private var mapSelection: Binding<SimulatedCoordinate?> {
        if interactionMode == .point { return $selectedCoordinate }
        guard activeRouteSession == nil, let start = routeStart else { return .constant(nil) }
        return .constant(SimulatedCoordinate(CoordTransform.gcj02ToWgs84(start.coordinate)))
    }

    private var searchPanel: some View {
        Button {
            routeEndpointTarget = .point
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                Text("搜索地点或地址")
                Spacer()
            }
            .foregroundColor(.secondary)
            .padding(.horizontal, 16)
            .frame(maxWidth: 560, minHeight: 48)
            .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        }
        .buttonStyle(.plain)
    }

    private var routeMapHint: some View {
        let hint = routeStart == nil ? "轻点地图选起点" :
            (routeDestination == nil ? "轻点地图选终点" : "轻点地图添加途经点或更换起终点")
        return Label(hint, systemImage: "hand.tap")
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.thickMaterial, in: Capsule())
            .allowsHitTesting(false)
    }

    private func handleRouteTap(_ coordinate: CLLocationCoordinate2D) {
        guard activeRouteSession == nil, routeState != .starting else { return }
        panelCollapsed = false
        let wgs = SimulatedCoordinate(CoordTransform.gcj02ToWgs84(coordinate))
        let waypoint = RouteWaypoint(
            name: String(format: "%.4f, %.4f", wgs.latitude, wgs.longitude),
            coordinate: coordinate
        )
        if routeStart == nil {
            setRouteEndpoint(.start, waypoint: waypoint)
        } else if routeDestination == nil {
            setRouteEndpoint(.destination, waypoint: waypoint)
        } else {
            tappedWaypoint = waypoint
            choosingMapAction = true
        }
    }

    private func controlPanel(maxHeight: CGFloat) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker("模拟方式", selection: $interactionMode) {
                    ForEach(InteractionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Button {
                    panelCollapsed.toggle()
                } label: {
                    Image(systemName: panelCollapsed ? "chevron.up" : "chevron.down")
                        .font(.headline)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(panelCollapsed ? "展开操作面板" : "收起操作面板")
            }

            if panelCollapsed {
                if let session = activeRouteSession {
                    routeProgress(session, compact: true)
                } else if activeCoordinate != nil {
                    Label("定点进行中", systemImage: "location.fill")
                        .font(.subheadline.weight(.medium))
                }
            } else {
                PanelBody(maxHeight: maxHeight - 76) {
                    if interactionMode == .point {
                        pointControlContent
                    } else {
                        routeControlContent
                    }
                }
            }
        }
        .disabled(routeState == .starting)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, panelCollapsed ? 8 : 16)
        .frame(maxWidth: 560)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 5)
    }

    private var pointControlContent: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: pointTarget == nil ? "hand.tap.fill" : "mappin.circle.fill")
                    .font(.title2)
                    .foregroundColor(pointTarget == nil ? .secondary : .accentColor)
                    .frame(width: 38, height: 38)
                    .background(
                        Circle()
                            .fill(
                                pointTarget == nil
                                    ? Color.secondary.opacity(0.12)
                                    : Color.accentColor.opacity(0.14)
                            )
                    )

                if let selectedCoordinate {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(selectedName ?? "已选位置")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(coordinateText(selectedCoordinate))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                } else if let session = activeRouteSession, session.samples != nil {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("当前轨迹位置")
                            .font(.subheadline.weight(.semibold))
                        Text("切换时原地定点，也可另选位置")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("选择一个位置")
                            .font(.subheadline.weight(.semibold))
                        Text("轻点地图、搜索或从收藏夹选择")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()
                if activeRouteSession != nil, selectedCoordinate != nil {
                    Button("用轨迹位置") {
                        selectedCoordinate = nil
                        selectedName = nil
                        mapCameraTarget = MapCameraTarget(coordinate: nil)
                    }
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44)
                } else if let session = activeRouteSession {
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        Text(context.date >= session.expectedArrivalAt ? "轨迹已到达" : "轨迹进行中")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.green)
                    }
                } else {
                    statusLabel
                }
            }

            simulationActions {
                Button(action: startSimulation) {
                    Text(activeRouteSession == nil ? "开始" : "切换到定点")
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .disabled(pointTarget == nil || activeCoordinate != nil)
            }

            HStack(spacing: 10) {
                panelActionButton(title: "添加位置", systemImage: "plus.circle.fill") {
                    isShowingAddLocation = true
                }

                panelActionButton(
                    title: "收藏夹",
                    systemImage: "star.fill",
                    badge: "\(savedLocations.count)"
                ) {
                    isShowingFavorites = true
                }
            }
        }
    }

    @ViewBuilder
    private var routeControlContent: some View {
        if let activeRouteSession {
            activeRouteContent(activeRouteSession)
        } else {
            routeDraftContent
        }
    }

    private var routeDraftContent: some View {
        VStack(spacing: 8) {
            if activeCoordinate != nil {
                HStack(spacing: 8) {
                    Label("定点进行中", systemImage: "location.fill")
                        .foregroundColor(.primary)
                    Spacer()
                    Button(role: .destructive, action: stopSimulation) {
                        Text("结束").frame(minHeight: 32)
                    }
                    Button(action: restoreRealLocation) {
                        Text("恢复").frame(minHeight: 32)
                    }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
            }

            HStack(spacing: 8) {
                VStack(spacing: 0) {
                    routeEndpointButton(title: "起点", waypoint: routeStart, color: .green) {
                        routeEndpointTarget = .start
                    }
                    Divider().padding(.leading, 32)
                    routeEndpointButton(title: "终点", waypoint: routeDestination, color: .red) {
                        routeEndpointTarget = .destination
                    }
                }
                .background(Color(uiColor: .secondarySystemBackground).opacity(0.76))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Button(action: swapRouteEndpoints) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.headline)
                        .frame(width: 32, height: 68)
                }
                .buttonStyle(.bordered)
                .disabled(routeStart == nil && routeDestination == nil)
                .accessibilityLabel("反转路线及途经点顺序")
            }

            HStack(spacing: 8) {
                panelActionButton(
                    title: viaPoints.isEmpty ? "添加途经点" : "途经点 \(viaPoints.count)",
                    systemImage: viaPoints.isEmpty ? "plus.circle" : "list.number"
                ) {
                    if viaPoints.isEmpty {
                        routeEndpointTarget = .via
                    } else {
                        isEditingViaPoints = true
                    }
                }
                panelActionButton(
                    title: customDuration.map { "总耗时 " + formatDuration($0) } ?? "设置总耗时",
                    systemImage: "clock"
                ) {
                    isEditingDuration = true
                }
            }

            Picker("出行方式", selection: $routeTransportMode) {
                ForEach(RouteTransportMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if let routeErrorMessage {
                Label(routeErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let routePlan {
                HStack {
                    Text(formatDistance(routePlan.distance))
                    Text("地图预计 \(formatDuration(routePlan.expectedTravelTime))")
                        .foregroundColor(.secondary)
                    Spacer(minLength: 0)
                    if let customDuration {
                        Text(String(format: "均速 %.1f km/h", routePlan.distance * 3.6 / customDuration))
                            .foregroundColor(.primary)
                            .monospacedDigit()
                    }
                }
                .font(.footnote.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)

                HStack(spacing: 8) {
                    routePrimaryButton(
                        title: routeState == .starting ? "正在启动" : (activeCoordinate == nil ? "开始" : "切换到轨迹"),
                        systemImage: routeState == .starting ? "hourglass" : "location.fill",
                        color: .accentColor,
                        action: startRouteSimulation
                    )
                    Button(action: recalculateRouteIfPossible) {
                        Label("重算", systemImage: "arrow.clockwise")
                            .font(.headline)
                            .frame(minHeight: 46)
                    }
                    .buttonStyle(.bordered)
                }
            } else if routeState == .calculating {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在规划路线…")
                    Spacer()
                    Button("取消", action: invalidateRoutePlan)
                }
                .frame(minHeight: 46)
            } else {
                routePrimaryButton(
                    title: "规划路线", systemImage: "map.fill", color: .blue,
                    action: recalculateRouteIfPossible
                )
                .disabled(routeStart == nil || routeDestination == nil)
            }
        }
    }

    private func activeRouteContent(_ session: ActiveRouteSession) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: session.transportMode == .driving ? "car.fill" : "figure.walk")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.accentColor.opacity(0.12)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(session.startName) → \(session.destinationName)")
                        .font(.headline)
                        .lineLimit(2)
                    Text("\(session.transportMode.displayName) · \(formatDistance(session.distance)) · 全程 \(formatDuration(session.expectedTravelTime))")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
            }
            routeProgress(session, compact: false)
            simulationActions {
                if session.samples != nil {
                    Button {
                        switchToPoint(selection: nil)
                    } label: {
                        Text("切换到定点").frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint("停在当前轨迹位置")
                }
            }
        }
    }

    private func simulationActions<Primary: View>(@ViewBuilder primary: () -> Primary) -> some View {
        Group {
            if dynamicTypeSize >= .xxLarge {
                VStack(spacing: 8) {
                    primary()
                    stopAndRestoreButtons
                }
            } else {
                HStack(spacing: 8) {
                    primary()
                    stopAndRestoreButtons
                }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            }
        }
        .font(.headline)
    }

    private func routeProgress(_ session: ActiveRouteSession, compact: Bool) -> some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let date = context.date
            let arrived = date >= session.expectedArrivalAt
            let progress = session.progress(at: date)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(arrived ? "已到达终点" : "轨迹进行中 · \(Int(progress * 100))%")
                        .fontWeight(.semibold)
                    Spacer()
                    Text(arrived ? "已停留" : routeRemainingText(session, at: date))
                        .foregroundColor(.secondary)
                }
                .font(.subheadline)
                .monospacedDigit()
                ProgressView(value: progress)
                    .tint(Color.accentColor)
                if !compact && !arrived {
                    let next = session.remainingViaPoints(at: date).first
                    HStack {
                        Text("下一站  \(next?.name ?? session.destinationName)")
                            .lineLimit(1)
                        Spacer()
                        Text("预计 \(session.expectedArrivalAt, style: .time) 到达")
                            .fixedSize()
                    }
                    .font(.footnote)
                    .foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var stopAndRestoreButtons: some View {
        Button(role: .destructive, action: stopSimulation) {
            Text("结束").frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.bordered)
        .disabled(activeCoordinate == nil && activeRouteSession == nil)
        Button(action: restoreRealLocation) {
            Text("恢复").frame(maxWidth: .infinity, minHeight: 36)
        }
        .buttonStyle(.bordered)
        .accessibilityHint("结束模拟并返回真实位置")
    }

    private func routeEndpointButton(
        title: String,
        waypoint: RouteWaypoint?,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Circle()
                    .fill(color)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(routeWaypointName(waypoint))
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(waypoint == nil ? .secondary : .primary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func routePrimaryButton(
        title: String,
        systemImage: String,
        color: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 46)
        }
        .buttonStyle(.borderedProminent)
        .tint(color)
    }

    private func routeWaypointName(_ waypoint: RouteWaypoint?) -> String {
        guard let waypoint, !waypoint.name.isEmpty else { return "请选择" }
        return waypoint.name
    }

    private func mapErrorBanner(_ message: String) -> some View {
        Button {
            mapErrorMessage = nil
            mapIdentity = UUID()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: 560)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func panelActionButton(
        title: String,
        systemImage: String,
        badge: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                Text(title)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.14))
                        .clipShape(Capsule())
                }
            }
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 34)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch status {
        case .waitingForSelection:
            EmptyView()
        case .ready:
            Text("就绪")
                .font(.caption)
                .foregroundColor(.secondary)
        case .simulating:
            Label("进行中", systemImage: "location.fill")
                .font(.caption.weight(.semibold))
                .foregroundColor(.green)
        case .stopped:
            Text("已结束")
                .font(.caption)
                .foregroundColor(.secondary)
        case .restored:
            Label("已恢复", systemImage: "location.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundColor(.blue)
        }
    }

    private var currentRouteOverlay: MapRouteOverlay? {
        guard interactionMode == .route else { return nil }
        if let routePlan {
            return MapRouteOverlay(
                id: routePlan.id,
                displayCoordinates: routePlan.displayCoordinates,
                viaCoordinates: routePlan.viaCoordinates
            )
        }
        guard let activeRouteSession,
              activeRouteSession.routeDisplayCoordinates.count >= 2 else { return nil }
        return MapRouteOverlay(
            id: activeRouteSession.id,
            displayCoordinates: activeRouteSession.routeDisplayCoordinates.map(\.coreLocationCoordinate),
            viaCoordinates: activeRouteSession.viaPoints?.map(\.displayCoordinate.coreLocationCoordinate) ?? []
        )
    }

    private var pointTarget: SimulatedCoordinate? {
        selectedCoordinate ?? activeRouteSession?.coordinate(at: Date())
    }

    private func routeSearchAnchor(
        for target: RouteEndpointTarget
    ) -> SimulatedCoordinate? {
        let oppositeEndpoint = target == .start
            ? (viaPoints.first ?? routeDestination)
            : (viaPoints.last ?? routeStart)
        guard let oppositeEndpoint else { return selectedCoordinate }
        return SimulatedCoordinate(
            CoordTransform.gcj02ToWgs84(oppositeEndpoint.coordinate)
        )
    }

    private func setRouteEndpoint(
        _ target: RouteEndpointTarget,
        waypoint: RouteWaypoint
    ) {
        switch target {
        case .start:
            routeStart = waypoint
        case .destination:
            routeDestination = waypoint
        case .via:
            viaPoints.append(waypoint)
        case .point:
            return
        }
        recalculateRouteIfPossible()
    }

    private func swapRouteEndpoints() {
        let oldStart = routeStart
        routeStart = routeDestination
        routeDestination = oldStart
        viaPoints.reverse()
        recalculateRouteIfPossible()
    }

    private func recalculateRouteIfPossible() {
        guard activeRouteSession == nil, routeState != .starting else { return }
        invalidateRoutePlan()
        guard let routeStart, let routeDestination else { return }
        let mode = routeTransportMode
        let stops = viaPoints
        routeState = .calculating
        planningTask = Task { @MainActor in
            do {
                let plan = try await RouteSimulationPlanner.calculateRoute(
                    from: routeStart, via: stops, to: routeDestination, mode: mode
                )
                guard !Task.isCancelled else { return }
                routePlan = plan
                routeState = .ready
            } catch {
                guard !Task.isCancelled else { return }
                routeErrorMessage = error.localizedDescription
                routeState = .idle
            }
            planningTask = nil
        }
    }

    private func invalidateRoutePlan() {
        planningTask?.cancel()
        planningTask = nil
        routePlan = nil
        routeErrorMessage = nil
        routeState = .idle
    }

    private func startRouteSimulation() {
        guard routeState == .ready, activeRouteSession == nil, let routePlan else { return }
        let duration = customDuration
        routeState = .starting
        routeErrorMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let session = try LocSimManager.start(route: routePlan, customDuration: duration)
                DispatchQueue.main.async {
                    activeCoordinate = nil
                    activeRouteSession = session
                    selectedCoordinate = nil
                    selectedName = nil
                    mapCameraTarget = nil
                    status = .waitingForSelection
                    routeState = .active
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } catch {
                DispatchQueue.main.async {
                    routeErrorMessage = error.localizedDescription
                    routeState = .ready
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
    }

    private func restoreRouteSessionIfNeeded() {
        guard activeRouteSession == nil, activeCoordinate == nil, routeState != .starting,
              let session = LocSimManager.activeRouteSession else { return }
        activeRouteSession = session
        interactionMode = .route
        routeState = .active
        routeTransportMode = session.transportMode
        routeStart = RouteWaypoint(
            name: session.startName, coordinate: session.startDisplayCoordinate.coreLocationCoordinate
        )
        routeDestination = RouteWaypoint(
            name: session.destinationName, coordinate: session.destinationDisplayCoordinate.coreLocationCoordinate
        )
        viaPoints = (session.viaPoints ?? []).map {
            RouteWaypoint(name: $0.name, coordinate: $0.displayCoordinate.coreLocationCoordinate)
        }
        customDuration = session.customDuration
    }

    private func formatDistance(_ distance: CLLocationDistance) -> String {
        if distance < 1_000 {
            return "\(Int(distance.rounded())) 米"
        }
        return String(format: "%.1f 公里", distance / 1_000)
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let totalMinutes = max(1, Int(ceil(duration / 60)))
        if totalMinutes < 60 {
            return "\(totalMinutes) 分钟"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        return minutes == 0 ? "\(hours) 小时" : "\(hours) 小时 \(minutes) 分钟"
    }

    private func routeRemainingText(
        _ session: ActiveRouteSession,
        at date: Date
    ) -> String {
        let remaining = max(0, session.expectedArrivalAt.timeIntervalSince(date))
        return remaining > 0 ? "剩余约 \(formatDuration(remaining))" : "已到达终点"
    }

    private func selectAndCenter(
        _ coordinate: SimulatedCoordinate,
        name: String? = nil
    ) {
        panelCollapsed = false
        selectedCoordinate = coordinate
        selectedName = name
        mapCameraTarget = MapCameraTarget(coordinate: coordinate)
        if activeCoordinate == nil {
            status = .ready
        }
    }

    private func coordinateText(_ coordinate: SimulatedCoordinate) -> String {
        String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)
    }

    private func startSimulation() {
        switchToPoint(selection: selectedCoordinate)
    }

    private func switchToPoint(selection: SimulatedCoordinate?) {
        let date = Date()
        guard routeState != .starting, activeCoordinate == nil,
              let target = selection ?? activeRouteSession?.coordinate(at: date) else { return }
        let name = selection == nil ? "轨迹定点" : selectedName
        LocSimManager.start(at: target)
        if let session = activeRouteSession {
            let remaining = session.expectedArrivalAt.timeIntervalSince(date)
            viaPoints = session.remainingViaPoints(at: date).map {
                RouteWaypoint(name: $0.name, coordinate: $0.displayCoordinate.coreLocationCoordinate)
            }
            if remaining <= 0 {
                routeDestination = nil
            }
            // 继续原行程时只沿用剩余时长；另选定点后由地图重估。
            customDuration = selection == nil && session.customDuration != nil && remaining > 0
                ? ceil(remaining / 60) * 60 : nil
            if selection != nil {
                viaPoints = []
                routeDestination = nil
            }
        }
        activeRouteSession = nil
        activeCoordinate = target
        interactionMode = .point
        selectAndCenter(target, name: name)
        status = .simulating
        invalidateRoutePlan()
        routeStart = RouteWaypoint(
            name: name ?? "当前定点",
            coordinate: CoordTransform.wgs84ToGcj02(target.coreLocationCoordinate)
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func stopSimulation() {
        guard routeState != .starting else { return }
        LocSimManager.stop()
        activeCoordinate = nil
        activeRouteSession = nil
        if routeState == .active {
            routeState = routePlan == nil ? .idle : .ready
        }
        status = .stopped
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func restoreRealLocation() {
        guard routeState != .starting else { return }
        stopSimulation()
        selectedCoordinate = nil
        selectedName = nil
        invalidateRoutePlan()
        mapCameraTarget = MapCameraTarget(coordinate: nil)
        status = .restored
        locationAuthorization.requestAuthorization()
    }

    private func reloadSavedLocations() {
        savedLocations = SavedLocationStore.load()
    }

    private enum Status {
        case waitingForSelection
        case ready
        case simulating
        case stopped
        case restored
    }
}

private struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct PanelBody<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollView(showsIndicators: height > maxHeight) {
            content()
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { height = proxy.size.height }
                        .onChange(of: proxy.size.height) { height = $0 }
                })
        }
        .frame(height: height == 0 ? maxHeight : min(maxHeight, height))
    }
}

private enum InteractionMode: String, CaseIterable, Identifiable {
    case point
    case route

    var id: String { rawValue }

    var title: String {
        switch self {
        case .point:
            return "定点"
        case .route:
            return "轨迹"
        }
    }
}

private enum RouteEndpointTarget: String, Identifiable {
    case point
    case start
    case destination
    case via

    var id: String { rawValue }

    var title: String {
        switch self {
        case .point:
            return "选择定点"
        case .start:
            return "选择起点"
        case .destination:
            return "选择终点"
        case .via:
            return "选择途经点"
        }
    }
}

private enum RouteState: Equatable {
    case idle
    case calculating
    case ready
    case starting
    case active
}

private struct ViaPointEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var points: [RouteWaypoint]
    @State private var editingIndex: Int?
    @State private var isPicking = false
    let start: RouteWaypoint?
    let destination: RouteWaypoint?
    let mapSelection: SimulatedCoordinate?
    let savedLocations: [SavedLocation]
    let onSave: ([RouteWaypoint]) -> Void

    init(
        points: [RouteWaypoint], start: RouteWaypoint?, destination: RouteWaypoint?,
        mapSelection: SimulatedCoordinate?, savedLocations: [SavedLocation],
        onSave: @escaping ([RouteWaypoint]) -> Void
    ) {
        _points = State(initialValue: points)
        self.start = start
        self.destination = destination
        self.mapSelection = mapSelection
        self.savedLocations = savedLocations
        self.onSave = onSave
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Label(start?.name ?? "待选起点", systemImage: "location.circle.fill")
                        .foregroundColor(.green)
                    ForEach(Array(points.enumerated()), id: \.offset) { index, waypoint in
                        viaRow(waypoint, index: index)
                    }
                    .onDelete { points.remove(atOffsets: $0) }
                    .onMove { points.move(fromOffsets: $0, toOffset: $1) }
                    Button {
                        editingIndex = nil
                        isPicking = true
                    } label: {
                        Label("添加途经点", systemImage: "plus.circle.fill")
                    }
                    Label(destination?.name ?? "待选终点", systemImage: "flag.fill")
                        .foregroundColor(.red)
                } footer: {
                    Text("点名称更换地点。可拖动排序，或点右侧菜单移动和删除。经过时不停留。")
                }
            }
            .navigationTitle("途经点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onSave(points)
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $isPicking, onDismiss: { editingIndex = nil }) {
                let anchor = points.last ?? start ?? destination
                RouteEndpointSearchView(
                    target: .via,
                    nearbyCoordinate: anchor.map {
                        SimulatedCoordinate(CoordTransform.gcj02ToWgs84($0.coordinate))
                    } ?? mapSelection,
                    mapSelection: mapSelection,
                    savedLocations: savedLocations
                ) { waypoint in
                    if let editingIndex {
                        points[editingIndex] = waypoint
                    } else {
                        points.append(waypoint)
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func viaRow(_ waypoint: RouteWaypoint, index: Int) -> some View {
        HStack(spacing: 8) {
            Button {
                editingIndex = index
                isPicking = true
            } label: {
                HStack {
                    Text("\(index + 1)")
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.indigo))
                    Text(waypoint.name).foregroundColor(.primary)
                    Spacer()
                    Image(systemName: "pencil")
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Menu {
                Button("上移") { points.swapAt(index, index - 1) }.disabled(index == 0)
                Button("下移") { points.swapAt(index, index + 1) }.disabled(index + 1 >= points.count)
                Button("删除", role: .destructive) { points.remove(at: index) }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .accessibilityLabel("调整第 \(index + 1) 个途经点")
        }
    }
}

private struct RouteEndpointSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var searchModel = LocationSearchModel()
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    let target: RouteEndpointTarget
    let nearbyCoordinate: SimulatedCoordinate?
    let mapSelection: SimulatedCoordinate?
    let savedLocations: [SavedLocation]
    let onSelect: (RouteWaypoint) -> Void

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("搜索地点或地址", text: $query)
                        .focused($searchFocused)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .submitLabel(.search)
                        .onSubmit { performSearch() }
                        .onChange(of: query) { _ in searchModel.clear() }

                    if !query.isEmpty {
                        Button {
                            query = ""
                            searchModel.clear()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空搜索")
                        .frame(width: 44, height: 44)
                    }

                    if searchModel.isSearching {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("搜索", action: performSearch)
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(12)
                .background(Color(uiColor: .secondarySystemBackground))

                List {
                    if query.isEmpty, let mapSelection {
                        Section("地图") {
                            Button {
                                select(
                                    name: "地图当前选点",
                                    coordinate: CoordTransform.wgs84ToGcj02(
                                        mapSelection.coreLocationCoordinate
                                    )
                                )
                            } label: {
                                Label("使用地图当前选点", systemImage: "mappin.circle.fill")
                            }
                        }
                    }

                    if query.isEmpty && !savedLocations.isEmpty {
                        Section("收藏夹") {
                            ForEach(savedLocations) { location in
                                Button {
                                    select(
                                        name: location.name,
                                        coordinate: CoordTransform.wgs84ToGcj02(
                                            location.coordinate.coreLocationCoordinate
                                        )
                                    )
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(location.name)
                                            .foregroundColor(.primary)
                                        Text(coordinateText(location.coordinate))
                                            .font(.caption.monospacedDigit())
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }

                    if !searchModel.results.isEmpty {
                        Section("搜索结果") {
                            ForEach(searchModel.results) { result in
                                Button {
                                    select(name: result.name, coordinate: result.coordinate)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "mappin.and.ellipse")
                                            .foregroundColor(.accentColor)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(result.name)
                                                .foregroundColor(.primary)
                                            if !result.subtitle.isEmpty {
                                                Text(result.subtitle)
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                                    .lineLimit(2)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else if let errorMessage = searchModel.errorMessage {
                        Section {
                            Label(errorMessage, systemImage: "magnifyingglass")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
            .onAppear { searchFocused = true }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func performSearch() {
        searchFocused = false
        searchModel.search(query: query, near: nearbyCoordinate)
    }

    private func select(name: String, coordinate: CLLocationCoordinate2D) {
        onSelect(RouteWaypoint(name: name, coordinate: coordinate))
        dismiss()
    }

    private func coordinateText(_ coordinate: SimulatedCoordinate) -> String {
        String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)
    }
}

private struct FavoriteLocationsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var locations: [SavedLocation]
    @State private var editingLocation: SavedLocation?

    let onSelect: (SavedLocation) -> Void

    var body: some View {
        NavigationView {
            Group {
                if locations.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "star.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text("还没有收藏位置")
                            .font(.headline)
                        Text("点击“添加位置”保存当前位置，也可以手动输入坐标。")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(30)
                } else {
                    List {
                        ForEach(locations) { location in
                            HStack(spacing: 10) {
                                Button {
                                    onSelect(location)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "mappin.circle.fill")
                                            .font(.title2)
                                            .foregroundColor(.accentColor)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(location.name)
                                                .font(.body.weight(.medium))
                                                .foregroundColor(.primary)
                                            Text(coordinateText(location.coordinate))
                                                .font(.caption.monospacedDigit())
                                                .foregroundColor(.secondary)
                                        }

                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    editingLocation = location
                                } label: {
                                    Image(systemName: "pencil.circle")
                                        .font(.title2)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("修改 \(location.name)")
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    delete(location)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }

                                Button {
                                    editingLocation = location
                                } label: {
                                    Label("修改", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("已收藏的位置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(item: $editingLocation) { location in
            LocationEditorView(
                title: "修改位置",
                initialName: location.name,
                initialCoordinate: location.coordinate
            ) { name, coordinate in
                locations = SavedLocationStore.update(
                    id: location.id,
                    name: name,
                    coordinate: coordinate
                )
            }
        }
    }

    private func delete(_ location: SavedLocation) {
        guard let index = locations.firstIndex(where: { $0.id == location.id }) else { return }
        locations = SavedLocationStore.delete(
            at: IndexSet(integer: index),
            from: locations
        )
    }

    private func coordinateText(_ coordinate: SimulatedCoordinate) -> String {
        String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)
    }
}

private struct LocationEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var latitudeText: String
    @State private var longitudeText: String
    @State private var validationMessage: String?

    let title: String
    let onSave: (String, SimulatedCoordinate) -> Void

    init(
        title: String,
        initialName: String,
        initialCoordinate: SimulatedCoordinate?,
        onSave: @escaping (String, SimulatedCoordinate) -> Void
    ) {
        self.title = title
        self.onSave = onSave
        _name = State(initialValue: initialName)
        _latitudeText = State(
            initialValue: initialCoordinate.map { String(format: "%.6f", $0.latitude) } ?? ""
        )
        _longitudeText = State(
            initialValue: initialCoordinate.map { String(format: "%.6f", $0.longitude) } ?? ""
        )
    }

    var body: some View {
        NavigationView {
            Form {
                Section("位置信息") {
                    TextField("名称", text: $name)
                    TextField("纬度（-90 至 90）", text: $latitudeText)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("经度（-180 至 180）", text: $longitudeText)
                        .keyboardType(.numbersAndPunctuation)
                }

                if let validationMessage {
                    Section {
                        Text(validationMessage)
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        validateAndSave()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func validateAndSave() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationMessage = "请输入位置名称。"
            return
        }

        guard let latitude = parseCoordinate(latitudeText),
              let longitude = parseCoordinate(longitudeText),
              (-90...90).contains(latitude),
              (-180...180).contains(longitude) else {
            validationMessage = "请输入有效的纬度和经度。"
            return
        }

        onSave(
            trimmedName,
            SimulatedCoordinate(latitude: latitude, longitude: longitude)
        )
        dismiss()
    }

    private func parseCoordinate(_ text: String) -> Double? {
        Double(
            text
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "，", with: ".")
                .replacingOccurrences(of: ",", with: ".")
        )
    }
}

private struct LocationSearchResult: Identifiable {
    let id = UUID()
    let name: String
    let subtitle: String
    let coordinate: CLLocationCoordinate2D
}

private final class LocationSearchModel: ObservableObject {
    @Published private(set) var results: [LocationSearchResult] = []
    @Published private(set) var isSearching = false
    @Published private(set) var errorMessage: String?

    private var currentSearch: MKLocalSearch?

    func search(query: String, near coordinate: SimulatedCoordinate?) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            clear()
            return
        }

        currentSearch?.cancel()
        results = []
        errorMessage = nil
        isSearching = true

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmedQuery
        request.resultTypes = [.address, .pointOfInterest]

        if let coordinate {
            request.region = MKCoordinateRegion(
                center: CoordTransform.wgs84ToGcj02(coordinate.coreLocationCoordinate),
                span: MKCoordinateSpan(latitudeDelta: 1.5, longitudeDelta: 1.5)
            )
        }

        let search = MKLocalSearch(request: request)
        currentSearch = search
        search.start { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self,
                      self.currentSearch === search else { return }

                self.currentSearch = nil
                self.isSearching = false

                if error != nil {
                    self.errorMessage = "搜索失败，请检查网络后重试。"
                    return
                }

                self.results = (response?.mapItems ?? []).prefix(12).map { item in
                    let placemark = item.placemark
                    let addressParts = [
                        placemark.thoroughfare,
                        placemark.locality,
                        placemark.administrativeArea,
                        placemark.country
                    ]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }

                    return LocationSearchResult(
                        name: item.name ?? "未命名地点",
                        subtitle: addressParts.joined(separator: " · "),
                        coordinate: placemark.coordinate
                    )
                }

                if self.results.isEmpty {
                    self.errorMessage = "没有找到匹配的地点。"
                }
            }
        }
    }

    func clear() {
        currentSearch?.cancel()
        currentSearch = nil
        results = []
        errorMessage = nil
        isSearching = false
    }
}

private struct RouteDurationEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var hours: String
    @State private var minutes: String
    private let estimate: TimeInterval?
    private let onSave: (TimeInterval?) -> Void

    init(duration: TimeInterval?, estimate: TimeInterval?, onSave: @escaping (TimeInterval?) -> Void) {
        let total = duration.flatMap { Int(exactly: ceil($0 / 60)) }
        _hours = State(initialValue: total.map { String($0 / 60) } ?? "")
        _minutes = State(initialValue: total.map { String($0 % 60) } ?? "")
        self.estimate = estimate
        self.onSave = onSave
    }

    private var customDuration: TimeInterval? {
        guard let h = UInt(hours.isEmpty ? "0" : hours),
              let m = UInt(minutes.isEmpty ? "0" : minutes), m < 60 else { return nil }
        let seconds = TimeInterval(h) * 3600 + TimeInterval(m) * 60
        guard seconds > 0, seconds < Date.distantFuture.timeIntervalSinceNow else { return nil }
        return seconds
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack {
                        TextField("0", text: $hours).accessibilityLabel("小时")
                        Text("小时")
                        TextField("0", text: $minutes).accessibilityLabel("分钟")
                        Text("分钟")
                    }
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                } header: {
                    Text("全程总耗时")
                } footer: {
                    if hours.isEmpty && minutes.isEmpty {
                        Text("两项留空时自动使用地图预估。")
                    } else if customDuration == nil {
                        Text("请输入有效的整数时长，至少 1 分钟，分钟栏填 0 至 59。")
                            .foregroundColor(.red)
                    } else {
                        Text("各段按地图预计时间的比例分配总耗时，途经点不停留。")
                    }
                }

                Button {
                    save(nil)
                } label: {
                    HStack {
                        Text("使用地图预估")
                        Spacer()
                        if let estimate, let total = Int(exactly: ceil(estimate / 60)) {
                            Text("约 \(total) 分钟").foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("总耗时")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save(customDuration) }
                        .disabled((!hours.isEmpty || !minutes.isEmpty) && customDuration == nil)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func save(_ duration: TimeInterval?) {
        onSave(duration)
        dismiss()
    }
}
