import XCTest
import BitChordCore
@testable import PlaybackQueue

/// Learning from quick skips: a skipped suggestion is not offered again, an artist
/// skipped often goes last and is capped, and nothing starves or touches hand-picked
/// tracks.
final class SkipLearningTests: XCTestCase {

    private func song(_ id: String, _ artist: String) -> Song {
        Song(videoId: id, title: "Song \(id)", artist: artist)
    }

    func testASkippedSongIsNotOfferedAgainButFillsAnOtherwiseEmptyBatch() async throws {
        var learning = SkipLearning()
        learning.recordSkip(song("bad", "Artist A"))
        XCTAssertFalse(learning.isSkipped(song("bad", "Artist A")),
                       "one skip may just mean not now")
        learning.recordSkip(song("bad", "Artist A"))
        let radio = FakeRadioSource()
        radio.setStation("seed", [song("bad", "Artist A"), song("good", "Artist B")])
        let seed = song("seed", "Seed Artist")

        let picked = try await AutoplayLoader(source: radio)
            .loadTracks(existing: [seed], seedSong: seed, limit: 1, skipLearning: learning)
        XCTAssertEqual(picked.map(\.videoId), ["good"])

        // Nothing else can fill the batch: the skipped song fills it rather than
        // leaving the queue empty.
        radio.setStation("seed", [song("bad", "Artist A")])
        let filled = try await AutoplayLoader(source: radio)
            .loadTracks(existing: [seed], seedSong: seed, limit: 1, skipLearning: learning)
        XCTAssertEqual(filled.map(\.videoId), ["bad"])
    }

    func testTheSameRecordingUnderAnotherIdIsAlsoSkipped() async throws {
        var learning = SkipLearning()
        learning.recordSkip(Song(videoId: "audio", title: "Kesariya", artist: "Arijit Singh"))
        learning.recordSkip(Song(videoId: "audio", title: "Kesariya", artist: "Arijit Singh"))
        let radio = FakeRadioSource()
        radio.setStation("seed", [
            Song(videoId: "video", title: "Kesariya (Official Video)", artist: "Arijit Singh"),
            song("good", "Artist B"),
        ])
        let seed = song("seed", "Seed Artist")
        let picked = try await AutoplayLoader(source: radio)
            .loadTracks(existing: [seed], seedSong: seed, limit: 1, skipLearning: learning)
        XCTAssertEqual(picked.map(\.videoId), ["good"])
    }

    func testAnArtistSkippedOftenGoesLastAndIsCappedAtOnePerBatch() async throws {
        var learning = SkipLearning()
        for id in ["x1", "x2", "x3"] { learning.recordSkip(song(id, "Skipped Artist")) }
        let radio = FakeRadioSource()
        radio.setStation("seed", [
            song("d1", "Skipped Artist"), song("d2", "Skipped Artist"),
            song("g1", "Good Artist"), song("g2", "Other Artist"),
        ])
        let seed = song("seed", "Seed Artist")
        let picked = try await AutoplayLoader(source: radio)
            .loadTracks(existing: [seed], seedSong: seed, limit: 4, skipLearning: learning)
        XCTAssertEqual(picked.map(\.videoId), ["g1", "g2", "d1"], "demoted last, one per batch even with room for more")
    }

    func testTheSeedArtistIsNeverDemoted() async throws {
        var learning = SkipLearning()
        for id in ["x1", "x2", "x3"] { learning.recordSkip(song(id, "Seed Artist")) }
        let radio = FakeRadioSource()
        radio.setStation("seed", [song("s1", "Seed Artist"), song("g1", "Good Artist")])
        let seed = song("seed", "Seed Artist")
        let picked = try await AutoplayLoader(source: radio)
            .loadTracks(existing: [seed], seedSong: seed, limit: 2, skipLearning: learning)
        XCTAssertEqual(picked.map(\.videoId), ["s1", "g1"])
    }

    func testSkipRecordsExpireAfterAMonth() {
        var learning = SkipLearning()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        learning.recordSkip(song("bad", "Artist A"), at: start)
        learning.recordSkip(song("bad", "Artist A"), at: start)
        XCTAssertTrue(learning.isSkipped(song("bad", "Artist A"), at: start))
        let later = start.addingTimeInterval(SkipLearning.recordLifetime + 1)
        XCTAssertFalse(learning.isSkipped(song("bad", "Artist A"), at: later))
        learning.pruneExpired(at: later)
        XCTAssertTrue(learning.isEmpty)
    }

    @MainActor
    func testLearningPersistsAcrossStores() {
        let defaults = UserDefaults(suiteName: "skip-learning-tests-\(UUID().uuidString)")!
        let store = SkipLearningStore(defaults: defaults)
        store.recordSkip(song("bad", "Artist A"))
        store.recordSkip(song("bad", "Artist A"))
        let relaunched = SkipLearningStore(defaults: defaults)
        XCTAssertTrue(relaunched.learning.isSkipped(song("bad", "Artist A")))
        relaunched.forget(song("bad", "Artist A"))
        XCTAssertFalse(SkipLearningStore(defaults: defaults).learning.isSkipped(song("bad", "Artist A")))
    }

    @MainActor
    func testOnlyAQuickSkipOfASoundingSuggestionTeaches() {
        let defaults = UserDefaults(suiteName: "skip-learning-tests-\(UUID().uuidString)")!
        let store = SkipLearningStore(defaults: defaults)
        let controller = PlaybackQueueController(
            settings: makeSettings(), skipLearningStore: store)

        // A hand-picked track teaches nothing, however fast the skip.
        controller.playSongs([testSong("manual"), testSong("next")], startIndex: 0)
        controller.noteUserSkip(positionMs: 3_000, isPlaying: true)
        XCTAssertTrue(store.learning.isEmpty)

        // A suggestion that has not sounded yet (stall/failure) teaches nothing.
        controller.playSongs(
            [testSong("suggestion", tier: .autoplay), testSong("next")], startIndex: 0)
        controller.noteUserSkip(positionMs: 0, isPlaying: false)
        XCTAssertTrue(store.learning.isEmpty)

        // Nor does a late skip: past the threshold, next is just next.
        controller.noteUserSkip(positionMs: SkipLearning.quickSkipThresholdMs + 1, isPlaying: true)
        XCTAssertTrue(store.learning.isEmpty)

        // A quick skip of the sounding suggestion is recorded, but one skip
        // does not keep it out yet; the second quick skip does.
        controller.noteUserSkip(positionMs: 3_000, isPlaying: true)
        XCTAssertFalse(store.learning.isEmpty)
        XCTAssertFalse(store.learning.isSkipped(testSong("suggestion")))
        controller.noteUserSkip(positionMs: 3_000, isPlaying: true)
        XCTAssertTrue(store.learning.isSkipped(testSong("suggestion")))

        // Choosing it by hand later forgets the song.
        controller.playSong(testSong("suggestion"), source: QueueSource(title: "Search", type: .search))
        XCTAssertFalse(store.learning.isSkipped(testSong("suggestion")))
    }
}
