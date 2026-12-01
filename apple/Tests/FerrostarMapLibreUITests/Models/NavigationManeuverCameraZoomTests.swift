import CoreLocation
import XCTest
@testable import FerrostarMapLibreUI

final class NavigationManeuverCameraZoomTests: XCTestCase {
    @MainActor
    func testAutomaticZoomHoldsWithoutProgressAndResumesWhenProgressReturns() {
        let camera = NavigationManeuverCamera()
        let onRoute = update(automaticallyAdjustsZoom: true, progress: progress)
        let rerouting = update(automaticallyAdjustsZoom: true, progress: nil)

        XCTAssertEqual(camera.targetZoom(for: onRoute, currentZoom: 16, fittedZoom: 13.5), 13.5)
        XCTAssertEqual(camera.targetZoom(for: rerouting, currentZoom: 13.5, fittedZoom: nil), 13.5)
        XCTAssertEqual(camera.targetZoom(for: rerouting, currentZoom: 13.5, fittedZoom: nil), 13.5)
        XCTAssertEqual(camera.targetZoom(for: onRoute, currentZoom: 13.5, fittedZoom: 15), 15)
    }

    @MainActor
    func testManualZoomUsesRequestedLevelWithOrWithoutProgress() {
        let camera = NavigationManeuverCamera()
        let onRoute = update(automaticallyAdjustsZoom: false, progress: progress)
        let rerouting = update(automaticallyAdjustsZoom: false, progress: nil)

        XCTAssertEqual(camera.targetZoom(for: onRoute, currentZoom: 13.5, fittedZoom: 15), 16)
        XCTAssertEqual(camera.targetZoom(for: rerouting, currentZoom: 13.5, fittedZoom: nil), 16)
    }

    private func update(
        automaticallyAdjustsZoom: Bool, progress: NavigationManeuverCamera.RouteProgress?
    ) -> NavigationManeuverCamera.Update {
        .init(location: CLLocation(latitude: 47, longitude: 13),
              preparedPuckLocation: nil, followZoom: 16, pitch: 45,
              automaticallyAdjustsZoom: automaticallyAdjustsZoom,
              configuration: .init(zoomRange: 13.5...17), progress: progress)
    }

    private var progress: NavigationManeuverCamera.RouteProgress {
        .init(remainingStepCount: 4, distanceToTurn: 150, remainingDistance: 500,
              currentStepStart: nil, nextTurn: nil, startsRoundaboutExitHoldAtNextTurn: false,
              outgoingPath: [], compoundManeuvers: nil, approach: nil)
    }
}
