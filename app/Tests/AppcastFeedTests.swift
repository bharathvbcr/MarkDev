import XCTest
@testable import MarkDevKit

final class AppcastFeedTests: XCTestCase {
    private let sampleXML = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel>
        <title>MarkDev Releases</title>
        <item>
          <title>MarkDev 0.2.0</title>
          <sparkle:version>12</sparkle:version>
          <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
          <sparkle:releaseNotesLink>https://github.com/bharathvbcr/MarkDev/releases/tag/v0.2.0</sparkle:releaseNotesLink>
          <enclosure url="https://github.com/bharathvbcr/MarkDev/releases/download/v0.2.0/MarkDev-0.2.0-macos.dmg"
                     length="42000000"
                     type="application/octet-stream"
                     sparkle:edSignature="BASE64SIGNATURE==" />
        </item>
      </channel>
    </rss>
    """

    func testParsesSignedSparkleAppcastItemAndChecksOSCompatibility() throws {
        let parser = AppcastFeedParser()
        let items = try parser.parse(Data(sampleXML.utf8))
        XCTAssertEqual(items.count, 1)

        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.title, "MarkDev 0.2.0")
        XCTAssertEqual(item.buildVersion, "12")
        XCTAssertEqual(item.shortVersion, "0.2.0")
        XCTAssertEqual(item.minimumSystemVersion, "15.0")
        XCTAssertEqual(item.edSignature, "BASE64SIGNATURE==")
        XCTAssertEqual(item.byteLength, 42_000_000)

        XCTAssertTrue(
            item.isCompatible(with: OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0))
        )
        XCTAssertTrue(
            item.isCompatible(with: OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        )
        XCTAssertFalse(
            item.isCompatible(with: OperatingSystemVersion(majorVersion: 14, minorVersion: 7, patchVersion: 0))
        )
    }

    func testRejectsEmptyOrUnsignedItems() throws {
        let unsignedXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <sparkle:version>12</sparkle:version>
              <sparkle:shortVersionString>0.2.0</sparkle:shortVersionString>
              <enclosure url="https://example.test/MarkDev.dmg" length="100" />
            </item>
          </channel>
        </rss>
        """
        let parser = AppcastFeedParser()
        let items = try parser.parse(Data(unsignedXML.utf8))
        XCTAssertTrue(items.isEmpty)
    }
}
