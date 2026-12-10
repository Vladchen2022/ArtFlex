import Foundation
import Testing
@testable import ArtFlex

@Suite("External project open requests")
struct ExternalProjectOpenRequestBufferTests {
    @Test
    func buffersEveryFinderRequestInDeliveryOrder() {
        let first = URL(fileURLWithPath: "/tmp/ColdLaunch.artflex")
        let second = URL(fileURLWithPath: "/tmp/Next.artflex")
        let third = URL(fileURLWithPath: "/tmp/SeparateEvent.artflex")
        var buffer = ExternalProjectOpenRequestBuffer()

        let acceptedBatch = buffer.append([first, second])
        let acceptedSeparateEvent = buffer.append([third])
        #expect(acceptedBatch)
        #expect(acceptedSeparateEvent)
        #expect(buffer.takeNext() == first.standardizedFileURL)
        #expect(buffer.takeAll() == [second.standardizedFileURL, third.standardizedFileURL])
        #expect(buffer.takeNext() == nil)
    }

    @Test
    func avoidsAddingTheSameProjectTwiceWhilePending() {
        let project = URL(fileURLWithPath: "/tmp/AlreadyRunning.artflex")
        let duplicate = URL(fileURLWithPath: "/tmp/Unused/../AlreadyRunning.artflex")
        var buffer = ExternalProjectOpenRequestBuffer()

        let acceptedBatch = buffer.append([project, duplicate])
        let acceptedDuplicate = buffer.append([duplicate])
        #expect(acceptedBatch)
        #expect(acceptedDuplicate)
        #expect(buffer.takeAll() == [project.standardizedFileURL])
        let acceptedLater = buffer.append([project])
        #expect(acceptedLater)
        #expect(buffer.takeNext() == project.standardizedFileURL)
    }

    @Test
    func rejectsUnrelatedFilesAndNormalizesLegacyPackageDescendants() throws {
        var buffer = ExternalProjectOpenRequestBuffer()
        let unrelatedURL = URL(fileURLWithPath: "/tmp/Image.png")
        let manifestURL = URL(fileURLWithPath: "/tmp/Legacy.artflex/manifest.json")
        let remoteURL = try #require(URL(string: "https://example.test/Legacy.artflex"))

        let acceptedUnrelated = buffer.append([unrelatedURL, remoteURL])
        let acceptedBatch = buffer.append([manifestURL, unrelatedURL])
        #expect(!acceptedUnrelated)
        #expect(acceptedBatch)
        #expect(buffer.takeAll() == [URL(fileURLWithPath: "/tmp/Legacy.artflex", isDirectory: true).standardizedFileURL])
    }
}
