import UIKit
import XCTest
@testable import FerrostarMapLibreUI

final class NavigationManeuverCameraFramingTests: XCTestCase {
    @MainActor
    func testKeepsTheFullShiftWhenRiderFits() {
        let bounds = CGRect(x: 100, y: 40, width: 200, height: 120)
        let fraction = NavigationManeuverCamera.maximumManeuverCenterFraction(in: bounds) { fraction in
            CGPoint(x: 200 - 70 * fraction, y: 100 + 50 * fraction)
        }
        XCTAssertEqual(fraction, 1)
    }

    @MainActor
    func testStopsTheShiftBeforeTheRiderReachesACorner() {
        let viewport = NavigationManeuverCamera.Viewport(
            size: CGSize(width: 800, height: 400),
            insets: UIEdgeInsets(top: 100, left: 380, bottom: 20, right: 20)
        )
        let bounds = viewport.maneuverRiderBounds
        XCTAssertEqual(bounds, CGRect(x: 480, y: 156, width: 200, height: 168))

        func projectedRider(_ fraction: Double) -> CGPoint {
            CGPoint(x: 580 - fraction * 200, y: 240 + fraction * 200)
        }

        let fraction = NavigationManeuverCamera.maximumManeuverCenterFraction(
            in: bounds, projectedRider: projectedRider
        )
        XCTAssertEqual(fraction, 0.42, accuracy: 1.0 / 128)
        XCTAssertTrue(bounds.contains(projectedRider(fraction)))
    }

    @MainActor
    func testKeepsRiderCenteredWhenViewportCannotFitThePuck() {
        let fraction = NavigationManeuverCamera.maximumManeuverCenterFraction(in: .zero) { _ in
            .zero
        }
        XCTAssertEqual(fraction, 0)
    }

    @MainActor
    func testCapsDiagonalMovementFromTheFollowAnchor() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 150)
        func projectedRider(_ fraction: Double) -> CGPoint {
            CGPoint(x: 100 + 50 * fraction, y: 100 - 50 * fraction)
        }

        let fraction = NavigationManeuverCamera.maximumManeuverCenterFraction(
            in: bounds, maximumDisplacement: 18, projectedRider: projectedRider
        )
        let point = projectedRider(fraction)
        XCTAssertGreaterThan(fraction, 0)
        XCTAssertLessThanOrEqual(hypot(point.x - 100, point.y - 100), 18)
        XCTAssertEqual(fraction, 18 / hypot(50, 50), accuracy: 1.0 / 128)
    }

    @MainActor
    func testViewportBoundaryCanLimitMovementBeforeTheDisplacementCap() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 150)
        let fraction = NavigationManeuverCamera.maximumManeuverCenterFraction(
            in: bounds, maximumDisplacement: 18
        ) { fraction in
            CGPoint(x: 195 + 20 * fraction, y: 100)
        }
        XCTAssertEqual(fraction, 0.25, accuracy: 1.0 / 128)
    }

    @MainActor
    func testKeepsTheFollowAnchorFixedInATightViewport() {
        let bounds = CGRect(x: 0, y: 0, width: 30, height: 100)
        let fraction = NavigationManeuverCamera.maximumManeuverCenterFraction(
            in: bounds, maximumDisplacement: 18
        ) { fraction in
            CGPoint(x: 15 + 10 * fraction, y: 50)
        }
        XCTAssertEqual(fraction, 0)
    }
}
