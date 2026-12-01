import CoreLocation
import MapLibre
import QuartzCore
import UIKit

/// Applies one native camera transition for each reported navigation fix.
@MainActor
final class NavigationManeuverCamera {
    struct RouteProgress: Equatable {
        struct Turn: Equatable {
            let latitude: CLLocationDegrees
            let longitude: CLLocationDegrees

            init(coordinate: CLLocationCoordinate2D) {
                latitude = coordinate.latitude
                longitude = coordinate.longitude
            }

            init?(validating coordinate: CLLocationCoordinate2D) {
                guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
                self.init(coordinate: coordinate)
            }

            var coordinate: CLLocationCoordinate2D {
                .init(latitude: latitude, longitude: longitude)
            }
        }

        struct CompoundManeuvers: Equatable {
            let first: Turn
            let second: Turn
            let stepCountBeforeFirst: Int
            let path: [Turn]
            let endsAtRoundaboutExit: Bool

            func containsNextTurn(in progress: RouteProgress) -> Bool {
                (progress.remainingStepCount == stepCountBeforeFirst && progress.nextTurn == first) ||
                    isApproachingSecond(in: progress)
            }

            func isApproachingSecond(in progress: RouteProgress) -> Bool {
                progress.remainingStepCount == stepCountBeforeFirst - 1 && progress.nextTurn == second
            }
        }

        struct Approach: Equatable {
            let lookaheadBounds: RouteBounds?
            let maneuverPath: [Turn]
            let bearingTarget: Turn?
        }

        let remainingStepCount: Int
        let distanceToTurn: CLLocationDistance
        let remainingDistance: CLLocationDistance
        let currentStepStart: Turn?
        let nextTurn: Turn?
        let startsRoundaboutExitHoldAtNextTurn: Bool
        let outgoingPath: [Turn]
        let compoundManeuvers: CompoundManeuvers?
        let approach: Approach?
    }

    struct RoundaboutExitZoomHold {
        let minimumZoom: Double
        let releaseAtRemainingDistance: CLLocationDistance

        init?(
            after previous: RouteProgress,
            advancingTo current: RouteProgress,
            wasApproachingExit: Bool,
            distance: CLLocationDistance,
            zoom: Double
        ) {
            guard distance > 0, wasApproachingExit,
                  current.remainingStepCount == previous.remainingStepCount - 1,
                  let exit = previous.nextTurn, exit == current.currentStepStart
            else { return nil }

            // Subtract the approach so the hold starts at the exit, even if this fix is already past it.
            let releaseDistance = previous.remainingDistance - previous.distanceToTurn - distance
            guard releaseDistance.isFinite else { return nil }
            releaseAtRemainingDistance = releaseDistance
            minimumZoom = zoom
        }

        func isActive(at remainingDistance: CLLocationDistance) -> Bool {
            remainingDistance.isFinite && remainingDistance > releaseAtRemainingDistance
        }
    }

    struct RouteBounds: Equatable {
        let southwest: RouteProgress.Turn
        let northeast: RouteProgress.Turn

        init?(from location: CLLocationCoordinate2D, through points: some Sequence<RouteProgress.Turn>) {
            self.init(from: location) { visit in points.forEach(visit) }
        }

        init?(
            from location: CLLocationCoordinate2D,
            sampling points: (_ visit: (RouteProgress.Turn) -> Void) -> Void
        ) {
            var southwest = location
            var northeast = location
            points { point in
                // Use the shorter span when the remaining road crosses the antimeridian.
                let delta = point.longitude - location.longitude
                let longitude = location.longitude + (abs(delta) <= 180 ? delta : delta.remainder(dividingBy: 360))
                southwest.latitude = min(southwest.latitude, point.latitude)
                northeast.latitude = max(northeast.latitude, point.latitude)
                southwest.longitude = min(southwest.longitude, longitude)
                northeast.longitude = max(northeast.longitude, longitude)
            }
            guard southwest.latitude != northeast.latitude || southwest.longitude != northeast.longitude else { return nil }
            self.southwest = .init(coordinate: southwest)
            self.northeast = .init(coordinate: northeast)
        }
    }

    struct Update: Equatable {
        let location: CLLocation
        let preparedPuckLocation: CLLocation?
        let followZoom: Double
        let pitch: Double
        let automaticallyAdjustsZoom: Bool
        let configuration: NavigationFollowCameraConfiguration
        let progress: RouteProgress?
    }

    struct Viewport: Equatable {
        let size: CGSize
        let insets: UIEdgeInsets

        var maneuverRiderBounds: CGRect {
            let usableBounds = CGRect(origin: .zero, size: size).inset(by: insets)
            // Keep the puck out of the side quarters and the top and bottom fifths.
            return usableBounds.insetBy(dx: usableBounds.width * 0.25, dy: usableBounds.height * 0.20)
        }
    }

    private weak var map: MLNMapView?
    private var latestUpdate: Update?
    private var lastAppliedUpdate: Update?
    private var lastAppliedViewport: Viewport?
    private var previousProgress: RouteProgress?
    private var closeTurnZoom: Double?
    private var roundaboutExitZoomHold: RoundaboutExitZoomHold?
    private var compoundManeuvers: RouteProgress.CompoundManeuvers?
    private var courseArrow: CAShapeLayer?

    static func routePrefix(
        from turn: RouteProgress.Turn,
        through coordinates: some Sequence<CLLocationCoordinate2D>,
        distance: CLLocationDistance
    ) -> [RouteProgress.Turn] {
        var path: [RouteProgress.Turn] = []
        visitRoutePrefix(from: turn, through: coordinates, distance: distance) { path.append($0) }
        return path
    }

    static func visitRoutePrefix(
        from turn: RouteProgress.Turn,
        through coordinates: some Sequence<CLLocationCoordinate2D>,
        distance: CLLocationDistance,
        visit: (RouteProgress.Turn) -> Void
    ) {
        guard distance > 0 else { return }
        var previous = turn
        var previousLocation = CLLocation(latitude: turn.latitude, longitude: turn.longitude)
        var remaining = distance
        for coordinate in coordinates {
            guard let point = RouteProgress.Turn(validating: coordinate) else { break }
            let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
            let segment = location.distance(from: previousLocation)
            guard segment.isFinite, segment > 0 else { continue }
            if segment >= remaining {
                visit(.init(coordinate: interpolatedCoordinate(
                    from: previous.coordinate, to: point.coordinate, fraction: remaining / segment
                )))
                break
            }
            visit(point)
            remaining -= segment
            previous = point
            previousLocation = location
        }
    }

    private func makeCourseArrow() -> CAShapeLayer {
        let arrow = CAShapeLayer()
        arrow.bounds = CGRect(x: 0, y: 0, width: 32, height: 36)
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 16, y: 2))
        path.addLine(to: CGPoint(x: 30, y: 33))
        path.addLine(to: CGPoint(x: 16, y: 27))
        path.addLine(to: CGPoint(x: 2, y: 33))
        path.close()
        arrow.path = path.cgPath
        arrow.strokeColor = UIColor.white.cgColor
        arrow.lineWidth = 2.5
        arrow.lineJoin = .round
        arrow.zPosition = 1
        return arrow
    }

    func attach(to map: MLNMapView) {
        stop()
        self.map = map
    }

    func stop() {
        courseArrow?.removeFromSuperlayer()
        courseArrow?.removeAllAnimations()
        latestUpdate = nil
        lastAppliedUpdate = nil
        lastAppliedViewport = nil
        previousProgress = nil
        closeTurnZoom = nil
        roundaboutExitZoomHold = nil
        compoundManeuvers = nil
    }

    func update(_ update: Update?, locationManager: any NavigationDrivenLocationManager) {
        guard let update else {
            stop()
            return
        }
        if let latestUpdate, update.location.timestamp < latestUpdate.location.timestamp {
            return
        }
        latestUpdate = update
        applyLatestUpdate(locationManager: locationManager)
    }

    func applyLatestUpdate(locationManager: any NavigationDrivenLocationManager) {
        guard let update = latestUpdate,
              let map, map.style != nil, !map.bounds.isEmpty,
              CLLocationCoordinate2DIsValid(update.location.coordinate)
        else { return }

        let previous = lastAppliedUpdate
        let configuration = update.configuration
        let configurationChanged = previous?.configuration != configuration
        let viewport = Viewport(size: map.bounds.size, insets: map.contentInset)
        let viewportChanged = configuration.maneuverFraming != nil && lastAppliedViewport != viewport
        let elapsed = previous.map { update.location.timestamp.timeIntervalSince($0.location.timestamp) } ?? 0
        let settingsChanged = previous.map {
            $0.followZoom != update.followZoom || $0.pitch != update.pitch ||
                $0.automaticallyAdjustsZoom != update.automaticallyAdjustsZoom || configurationChanged
        } ?? true
        // A reroute can invalidate or restore progress before the next location fix.
        let progressAvailabilityChanged = (previous?.progress == nil) != (update.progress == nil)
        guard elapsed > 0 || settingsChanged || viewportChanged || progressAvailabilityChanged else { return }

        let lastLocation = locationManager.lastLocation
        let puckLocation = update.preparedPuckLocation ?? update.location
        let hasNewPosition = lastLocation.coordinate.latitude != puckLocation.coordinate.latitude ||
            lastLocation.coordinate.longitude != puckLocation.coordinate.longitude ||
            lastLocation.course != puckLocation.course

        if map.gestureRecognizers?.contains(where: { $0.state == .began || $0.state == .changed }) == true {
            if hasNewPosition { locationManager.lastLocation = puckLocation }
            return
        }

        if configurationChanged {
            previousProgress = nil
            closeTurnZoom = nil
            roundaboutExitZoomHold = nil
            compoundManeuvers = nil
        }
        lastAppliedUpdate = update
        lastAppliedViewport = viewport
        let puckInterval = update.location.timestamp.timeIntervalSince(lastLocation.timestamp)
        let interval = hasNewPosition && puckInterval > 0 ? puckInterval : elapsed
        // Keep center, bearing, pitch and zoom on the measured location cadence.
        let duration = interval > 0 ? min(1, max(0.15, interval)) : 0.45
        let rider = update.location.coordinate
        let nextTurn = update.progress?.nextTurn.map { [$0] } ?? []
        let approach = update.progress?.approach
        let baseFit = update.automaticallyAdjustsZoom && update.progress != nil
            ? cameraFitting(
                approach?.lookaheadBounds ?? RouteBounds(from: rider, through: nextTurn),
                using: map.camera,
                on: map,
                padding: configuration.maneuverPadding
            )
            : nil

        var desiredPitch = update.pitch
        if let pitch = configuration.maneuverPitch, let progress = update.progress {
            let distance = pitch.distanceRange
            let span = distance.upperBound - distance.lowerBound
            let fraction = span > 0
                ? (progress.distanceToTurn - distance.lowerBound) / span
                : (progress.distanceToTurn > distance.lowerBound ? 1.0 : 0.0)
            desiredPitch = Double(pitch.cruisingPitch) * easedFraction(fraction)
            if map.minimumPitch > 0 { map.minimumPitch = 0 }
            if map.maximumPitch < pitch.cruisingPitch { map.maximumPitch = pitch.cruisingPitch }
        }

        // Native location updates still drive the puck. This controller owns the camera while following.
        if map.userTrackingMode != .none {
            map.setUserTrackingMode(.none, animated: false, completionHandler: nil)
        }
        if !map.showsUserLocation {
            map.showsUserLocation = true
        }

        let pose = map.camera
        let displayedCenter = pose.centerCoordinate
        pose.centerCoordinate = rider
        if let targetHeading = targetHeading(for: update) {
            let headingDelta = (targetHeading - pose.heading).remainder(dividingBy: 360)
            let heading = limitedMove(
                from: pose.heading,
                toward: pose.heading + headingDelta,
                maximumChange: configuration.maximumHeadingDegreesPerSecond * duration
            )
            pose.heading = (heading + 360).truncatingRemainder(dividingBy: 360)
        }
        pose.pitch = limitedMove(
            from: Double(pose.pitch),
            toward: desiredPitch,
            maximumChange: configuration.maximumPitchDegreesPerSecond * duration
        )
        let currentZoom = map.zoomLevel
        let exitZoom = updateRoundaboutExitZoomHold(for: update, zoom: currentZoom)
        let activeCompound = compoundManeuvers(for: update)
        var framingWeight = maneuverFramingWeight(for: update)
        if let activeCompound, let progress = update.progress, activeCompound.isApproachingSecond(in: progress) {
            // The second turn just became the next one. Keep the whole pair in view through the handoff.
            framingWeight = 1
        }
        let maneuverFit: (center: CLLocationCoordinate2D, zoom: Double)?
        if framingWeight > 0, let framing = configuration.maneuverFraming {
            let padding = framing.viewportPadding
            maneuverFit = cameraFitting(
                RouteBounds(from: rider) { visit in
                    approach?.maneuverPath.forEach(visit)
                    if let activeCompound {
                        activeCompound.path.forEach(visit)
                    } else {
                        nextTurn.forEach(visit)
                        update.progress?.outgoingPath.forEach(visit)
                    }
                },
                using: pose,
                on: map,
                padding: .init(top: padding, left: padding, bottom: padding, right: padding)
            )
        } else {
            maneuverFit = nil
        }
        var desiredZoom = targetZoom(for: update, currentZoom: currentZoom, fittedZoom: baseFit?.zoom)
        if update.automaticallyAdjustsZoom, let maneuverFit, maneuverFit.zoom < desiredZoom {
            let fitZoom = max(configuration.zoomRange.lowerBound, maneuverFit.zoom)
            desiredZoom += (fitZoom - desiredZoom) * framingWeight
        }
        if let exitZoom {
            desiredZoom = max(desiredZoom, exitZoom)
        }
        desiredZoom = min(map.maximumZoomLevel, max(map.minimumZoomLevel, desiredZoom))
        let zoom = animatedZoom(toward: desiredZoom, from: currentZoom, for: update, duration: duration)
        if let maneuverFit {
            // Keep the rider in frame while zooming out or when manual zoom is tighter than the turn fit.
            let centerWeight = min(framingWeight, pow(2, maneuverFit.zoom - zoom))
            pose.centerCoordinate = Self.interpolatedCoordinate(
                from: rider, to: maneuverFit.center, fraction: centerWeight
            )
        }
        if !settingsChanged, !viewportChanged,
           previous?.progress?.remainingStepCount == update.progress?.remainingStepCount,
           let stabilization = configuration.lowSpeedCenterStabilization,
           shouldHoldCenter(
               from: displayedCenter, to: pose.centerCoordinate, speed: update.location.speed,
               stabilization: stabilization, on: map
           ) {
            pose.centerCoordinate = displayedCenter
        }
        let edgePadding = riderAnchorPadding(for: update, viewport: viewport, maneuverWeight: framingWeight)
        if maneuverFit != nil, let framing = configuration.maneuverFraming {
            limitManeuverCenter(
                for: rider, pose: pose, zoom: zoom, viewport: viewport,
                edgePadding: edgePadding, maximumDisplacement: framing.maximumRiderDisplacement, on: map
            )
        }
        pose.altitude = MLNAltitudeForZoomLevel(zoom, pose.pitch, pose.centerCoordinate.latitude, map.bounds.size)
        if hasNewPosition {
            locationManager.lastLocation = puckLocation
        }
        if configuration.showsCourseArrow {
            updateCourseArrow(on: map, course: update.location.course, heading: pose.heading, duration: duration)
        } else {
            courseArrow?.removeFromSuperlayer()
            courseArrow?.removeAllAnimations()
        }
        map.setCamera(
            pose,
            withDuration: duration,
            animationTimingFunction: CAMediaTimingFunction(name: .linear),
            edgePadding: edgePadding,
            completionHandler: nil
        )
    }

    private func limitManeuverCenter(
        for rider: CLLocationCoordinate2D, pose: MLNMapCamera, zoom: Double,
        viewport: Viewport, edgePadding: UIEdgeInsets, maximumDisplacement: CGFloat?, on map: MLNMapView
    ) {
        let proposedCenter = pose.centerCoordinate
        let projection = map.mapProjection()
        let insets = UIEdgeInsets(
            top: viewport.insets.top + edgePadding.top,
            left: viewport.insets.left + edgePadding.left,
            bottom: viewport.insets.bottom + edgePadding.bottom,
            right: viewport.insets.right + edgePadding.right
        )
        let fraction = Self.maximumManeuverCenterFraction(
            in: viewport.maneuverRiderBounds, maximumDisplacement: maximumDisplacement
        ) { fraction in
            pose.centerCoordinate = Self.interpolatedCoordinate(from: rider, to: proposedCenter, fraction: fraction)
            pose.altitude = MLNAltitudeForZoomLevel(zoom, pose.pitch, pose.centerCoordinate.latitude, viewport.size)
            projection.setCamera(pose, with: insets)
            return projection.convert(rider)
        }
        pose.centerCoordinate = Self.interpolatedCoordinate(from: rider, to: proposedCenter, fraction: fraction)
    }

    static func maximumManeuverCenterFraction(
        in riderBounds: CGRect, maximumDisplacement: CGFloat? = nil, projectedRider: (Double) -> CGPoint
    ) -> Double {
        guard !riderBounds.isEmpty, maximumDisplacement != 0 else { return 0 }
        if let maximumDisplacement, min(riderBounds.width, riderBounds.height) <= 2 * maximumDisplacement {
            return 0
        }
        let anchor = maximumDisplacement.map { _ in projectedRider(0) }
        func contains(_ point: CGPoint) -> Bool {
            guard riderBounds.contains(point) else { return false }
            guard let anchor, let maximumDisplacement else { return true }
            return hypot(point.x - anchor.x, point.y - anchor.y) <= maximumDisplacement
        }

        if contains(projectedRider(1)) { return 1 }
        guard contains(anchor ?? projectedRider(0)) else { return 0 }

        // Find the furthest usable shift under the target zoom, pitch, and bearing.
        var inside = 0.0
        var outside = 1.0
        for _ in 0..<7 {
            let midpoint = (inside + outside) / 2
            if contains(projectedRider(midpoint)) {
                inside = midpoint
            } else {
                outside = midpoint
            }
        }
        return inside
    }

    private func riderAnchorPadding(for update: Update, viewport: Viewport, maneuverWeight: Double) -> UIEdgeInsets {
        guard let longSegment = update.configuration.routeLookahead?.longSegment,
              longSegment.riderAnchorOffset > 0 else { return .zero }

        let weight: CGFloat
        if longSegment.keepsRiderAnchorWhileFollowing {
            weight = 1
        } else if update.location.course.isFinite, update.location.course >= 0, let progress = update.progress {
            weight = CGFloat(longSegment.weight(for: progress.distanceToTurn) * (1 - maneuverWeight))
        } else {
            return .zero
        }

        let height = max(0, viewport.size.height - viewport.insets.top - viewport.insets.bottom)
        // MapLibre centers the rider in the padded map area.
        return .init(top: 2 * height * longSegment.riderAnchorOffset * weight, left: 0, bottom: 0, right: 0)
    }

    private func targetHeading(for update: Update) -> CLLocationDirection? {
        let course = update.location.course
        guard course.isFinite, course >= 0 else { return nil }
        guard let anticipation = update.configuration.bearingAnticipation,
              update.location.speed.isFinite, update.location.speed >= anticipation.minimumSpeed,
              let target = update.progress?.approach?.bearingTarget,
              let roadBearing = Self.bearing(from: update.location.coordinate, to: target.coordinate)
        else { return course }

        let adjustment = (roadBearing - course).remainder(dividingBy: 360)
        let limitedAdjustment = min(anticipation.maximumDeviation, max(-anticipation.maximumDeviation, adjustment))
        // Fade out when the target is behind the rider, where the turn direction can flip across 180°.
        let weight = 1 - easedFraction((abs(adjustment) - 90) / 60)
        return course + limitedAdjustment * weight
    }

    private func shouldHoldCenter(
        from current: CLLocationCoordinate2D,
        to target: CLLocationCoordinate2D,
        speed: CLLocationSpeed,
        stabilization: NavigationFollowCameraConfiguration.LowSpeedCenterStabilization,
        on map: MLNMapView
    ) -> Bool {
        guard stabilization.maximumScreenShift > 0, (0...stabilization.maximumSpeed).contains(speed) else { return false }
        let start = map.convert(current, toPointTo: map)
        let end = map.convert(target, toPointTo: map)
        return hypot(end.x - start.x, end.y - start.y) <= stabilization.maximumScreenShift
    }

    private static func bearing(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> CLLocationDirection? {
        let longitudeDelta = (end.longitude - start.longitude).remainder(dividingBy: 360) * .pi / 180
        let startLatitude = start.latitude * .pi / 180
        let endLatitude = end.latitude * .pi / 180
        let east = sin(longitudeDelta) * cos(endLatitude)
        let north = cos(startLatitude) * sin(endLatitude) -
            sin(startLatitude) * cos(endLatitude) * cos(longitudeDelta)
        // A chord shorter than roughly five meters is too sensitive to location noise.
        guard hypot(east, north) > 5.0 / 6_371_000 else { return nil }
        return atan2(east, north) * 180 / .pi
    }

    private func updateCourseArrow(
        on map: MLNMapView,
        course: CLLocationDirection,
        heading: CLLocationDirection,
        duration: TimeInterval
    ) {
        guard let userLocation = map.userLocation, let annotationView = map.view(for: userLocation) else { return }

        // The native annotation still owns placement and interpolation of the puck.
        let targetAngle = (course.isFinite && course >= 0 ? course - heading : 0) * .pi / 180
        let arrow = courseArrow ?? makeCourseArrow()
        courseArrow = arrow
        let isInstalled = arrow.superlayer === annotationView.layer
        let transform = (arrow.presentation() ?? arrow).transform
        let displayedAngle = Double(atan2(transform.m12, transform.m11))
        let angleDelta = (targetAngle - displayedAngle).remainder(dividingBy: 2 * .pi)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arrow.position = CGPoint(x: annotationView.bounds.midX, y: annotationView.bounds.midY)
        arrow.fillColor = map.tintColor.cgColor
        arrow.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(targetAngle)))
        if !isInstalled {
            annotationView.layer.addSublayer(arrow)
        }
        CATransaction.commit()

        if isInstalled {
            let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
            rotation.fromValue = displayedAngle
            rotation.toValue = displayedAngle + angleDelta
            rotation.duration = duration
            rotation.timingFunction = CAMediaTimingFunction(name: .linear)
            arrow.add(rotation, forKey: "courseRotation")
        }
    }

    func targetZoom(for update: Update, currentZoom: Double, fittedZoom: Double?) -> Double {
        guard update.automaticallyAdjustsZoom, let progress = update.progress else {
            previousProgress = nil
            closeTurnZoom = nil
            // Hold the visible scale while a reroute has no usable progress.
            return update.automaticallyAdjustsZoom ? currentZoom : update.followZoom
        }

        let configuration = update.configuration
        if let previousProgress, progress.remainingStepCount != previousProgress.remainingStepCount {
            if let hold = configuration.nearbyTurnHold,
               progress.remainingStepCount == previousProgress.remainingStepCount - 1,
               previousProgress.nextTurn != nil, previousProgress.distanceToTurn <= hold.completedTurnDistance,
               progress.nextTurn != nil, progress.distanceToTurn <= hold.nextTurnDistance {
                closeTurnZoom = min(configuration.zoomRange.upperBound, currentZoom)
            } else {
                // Start easing back toward the fitted zoom as soon as there's room after the turn.
                closeTurnZoom = nil
            }
        }
        previousProgress = progress

        let fittedTarget = min(
            configuration.zoomRange.upperBound,
            max(configuration.minimumZoom(for: update.location.speed), fittedZoom ?? currentZoom)
        )
        return max(fittedTarget, closeTurnZoom ?? fittedTarget)
    }

    private func cameraFitting(
        _ routeBounds: RouteBounds?,
        using pose: MLNMapCamera,
        on map: MLNMapView,
        padding: UIEdgeInsets
    ) -> (center: CLLocationCoordinate2D, zoom: Double)? {
        guard let routeBounds else { return nil }
        let viewport = map.bounds.inset(by: map.contentInset).inset(by: padding)
        guard !viewport.isEmpty else { return nil }

        let bounds = MLNCoordinateBounds(sw: routeBounds.southwest.coordinate, ne: routeBounds.northeast.coordinate)
        let camera = map.camera(pose, fitting: bounds, edgePadding: padding)
        let zoom = MLNZoomLevelForAltitude(
            camera.altitude, camera.pitch, camera.centerCoordinate.latitude, map.bounds.size
        )
        guard zoom.isFinite, CLLocationCoordinate2DIsValid(camera.centerCoordinate) else { return nil }
        return (camera.centerCoordinate, zoom)
    }

    private func maneuverFramingWeight(for update: Update) -> Double {
        guard let range = update.configuration.maneuverFraming?.distanceRange,
              let distance = update.progress?.distanceToTurn else { return 0 }
        if distance <= range.lowerBound { return 1 }
        if distance >= range.upperBound { return 0 }
        return 1 - easedFraction((distance - range.lowerBound) / (range.upperBound - range.lowerBound))
    }

    private func updateRoundaboutExitZoomHold(for update: Update, zoom: Double) -> Double? {
        guard update.automaticallyAdjustsZoom, let progress = update.progress,
              let distance = update.configuration.maneuverFraming?.roundaboutExitZoomHoldDistance,
              distance > 0
        else {
            roundaboutExitZoomHold = nil
            return nil
        }
        if let previousProgress, let newHold = RoundaboutExitZoomHold(
            after: previousProgress,
            advancingTo: progress,
            wasApproachingExit: previousProgress.startsRoundaboutExitHoldAtNextTurn ||
                (compoundManeuvers?.endsAtRoundaboutExit == true &&
                    compoundManeuvers?.isApproachingSecond(in: previousProgress) == true),
            distance: distance,
            zoom: zoom
        ) {
            roundaboutExitZoomHold = newHold
        }
        guard let roundaboutExitZoomHold, roundaboutExitZoomHold.isActive(at: progress.remainingDistance) else {
            self.roundaboutExitZoomHold = nil
            return nil
        }
        return roundaboutExitZoomHold.minimumZoom
    }

    private func compoundManeuvers(for update: Update) -> RouteProgress.CompoundManeuvers? {
        guard let progress = update.progress else {
            compoundManeuvers = nil
            return nil
        }
        if let compoundManeuvers, compoundManeuvers.containsNextTurn(in: progress) {
            return compoundManeuvers
        }
        compoundManeuvers = progress.compoundManeuvers
        return compoundManeuvers
    }

    private func animatedZoom(toward target: Double, from current: Double, for update: Update, duration: TimeInterval) -> Double {
        guard update.automaticallyAdjustsZoom else { return target }
        let delta = target - current
        guard abs(delta) > update.configuration.zoomDeadband else { return current }
        let transition = delta < 0 ? update.configuration.zoomOut : update.configuration.zoomIn
        let response = 1 - exp(-duration / transition.responseTime)
        return limitedMove(
            from: current,
            toward: current + delta * response,
            maximumChange: transition.maximumLevelsPerSecond * duration
        )
    }

    private static func interpolatedCoordinate(
        from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D, fraction: Double
    ) -> CLLocationCoordinate2D {
        let longitudeDelta = (end.longitude - start.longitude).remainder(dividingBy: 360)
        return .init(
            latitude: start.latitude + (end.latitude - start.latitude) * fraction,
            longitude: (start.longitude + longitudeDelta * fraction).remainder(dividingBy: 360)
        )
    }

    private func limitedMove(from current: Double, toward target: Double, maximumChange: Double) -> Double {
        current + min(maximumChange, max(-maximumChange, target - current))
    }

    private func easedFraction(_ fraction: Double) -> Double {
        let t = min(1, max(0, fraction))
        return t * t * (3 - 2 * t)
    }
}
