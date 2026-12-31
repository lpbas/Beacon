import XCTest
import ServiceManagement

final class InstallLocationTests: XCTestCase {
    private let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
    private let app = URL(fileURLWithPath: "/Volumes/Example/Beacon.app", isDirectory: true)

    func testSameVolume() {
        XCTAssertEqual(locate(app: "A", applications: "A"), .applicationsVolume)
    }

    func testDifferentVolume() {
        XCTAssertEqual(locate(app: "B", applications: "A"), .otherVolume)
    }

    func testUnknownVolume() {
        XCTAssertEqual(locate(app: nil, applications: "A"), .unknown)
        XCTAssertEqual(locate(app: "A", applications: nil), .unknown)
        XCTAssertEqual(locate(app: nil, applications: nil), .unknown)
    }

    func testTranslocatedAppIsUnknown() {
        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/1234/d/Beacon.app")
        let location = InstallLocation.locate(app: translocated, applications: applications) { url in
            (url == translocated ? "B" : "A") as NSString
        }
        XCTAssertEqual(location, .unknown)
    }

    func testRealVolumeIdentifiers() {
        XCTAssertEqual(InstallLocation.locate(app: applications), .applicationsVolume)
        XCTAssertEqual(InstallLocation.locate(app: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).app")), .unknown)
    }

    // MARK: - Login item repair

    func testMovedAppRegistersAgain() {
        XCTAssertTrue(needsRepair(status: .enabled, registeredPath: "/Volumes/Example/Beacon.app"))
        XCTAssertTrue(needsRepair(status: .notFound, registeredPath: "/Volumes/Example/Beacon.app"))
        XCTAssertTrue(needsRepair(status: .notRegistered, registeredPath: ""), "Retries after a failed registration")
    }

    func testEnabledItemWithoutRecordedPathRegistersAgain() {
        XCTAssertTrue(needsRepair(status: .enabled, registeredPath: nil))
    }

    func testUnmovedAppIsLeftAlone() {
        XCTAssertFalse(needsRepair(status: .enabled, registeredPath: "/Applications/Beacon.app"))
        XCTAssertFalse(needsRepair(status: .notRegistered, registeredPath: "/Applications/Beacon.app"))
    }

    func testUserChoiceIsRespected() {
        XCTAssertFalse(needsRepair(wants: false, status: .enabled, registeredPath: nil))
        XCTAssertFalse(needsRepair(status: .requiresApproval, registeredPath: "/Volumes/Example/Beacon.app"))
        XCTAssertFalse(needsRepair(status: .notRegistered, registeredPath: nil))
    }

    func testOnlyRepairsOnApplicationsVolume() {
        XCTAssertFalse(needsRepair(location: .otherVolume, status: .enabled, registeredPath: nil))
        XCTAssertFalse(needsRepair(location: .unknown, status: .enabled, registeredPath: nil))
    }

    // MARK: - Helpers

    private func locate(app appVolume: String?, applications applicationsVolume: String?) -> InstallLocation {
        InstallLocation.locate(app: app, applications: applications) { url in
            (url == self.app ? appVolume : applicationsVolume) as NSString?
        }
    }

    private func needsRepair(wants: Bool = true,
                             location: InstallLocation = .applicationsVolume,
                             status: SMAppService.Status,
                             registeredPath: String?) -> Bool {
        LoginItemRepair.isNeeded(wantsLaunchAtLogin: wants,
                                 location: location,
                                 status: status,
                                 registeredPath: registeredPath,
                                 currentPath: "/Applications/Beacon.app")
    }
}
