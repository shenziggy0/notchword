import Foundation
import Testing
@testable import Englishwords

struct ReleaseUpdateTests {
    @Test func selectsMacPackageFromPublishedReleases() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("tests/update-check/releases.json"))
        let releases = try JSONDecoder().decode([MacRelease].self, from: data)
        #expect(releases.compactMap(\.packageVersion).max()?.text == "0.6.1")
    }

    @Test func comparesNumericComponents() throws {
        let installed = try #require(ReleaseVersion("0.6.9"))
        let available = try #require(ReleaseVersion("0.6.10"))
        #expect(installed < available)
        #expect(!(available < available))
        #expect(ReleaseVersion("0.6.11-beta") == nil)
    }
}
