import Foundation
import BitChordCore

/// What the listener's quick skips taught AutoPlay/radio, kept on this device only.
///
/// A quick skip — pressing next while an AutoPlay suggestion has only just started
/// sounding — is the clearest "not this" a listener gives without pressing dislike.
/// One skip may just mean "not now", so a song is only kept out of radio/AutoPlay
/// after two quick skips, and the record expires after a month. An artist skipped quickly
/// several times is demoted: their tracks go to the back of a batch and at most one
/// is taken per batch. Nothing here ever removes a track the listener chose by hand,
/// and a batch that cannot fill without skipped material fills from it rather than
/// starving (see ``AutoplayLoader/loadTracks(existing:seedSong:limit:skipLearning:)``).
public struct SkipLearning: Codable, Equatable, Sendable {
    /// One quickly-skipped song. Title/artist are kept so the same recording under a
    /// different id (audio cut vs. video cut) is recognised, like ``QueueBuilder`` does.
    public struct SkippedSong: Codable, Equatable, Sendable {
        public var videoId: String
        public var title: String
        public var artist: String
        public var count: Int
        public var lastSkippedAt: Date
    }

    /// Quick skips per artist key (``QueueBuilder/artistSet(_:)`` names).
    public struct ArtistSkips: Codable, Equatable, Sendable {
        public var count: Int
        public var lastSkippedAt: Date
    }

    /// Pressing next at or before this point in a sounding AutoPlay track counts as a
    /// quick skip. Long enough to have heard what the song is, short enough that
    /// skipping after the intro still teaches; past it, next is just next.
    public static let quickSkipThresholdMs: Int64 = 20_000
    /// Below this, the track may not have sounded at all (still buffering, stalled,
    /// failed): skipping then says nothing about the song, so nothing is learned.
    public static let quickSkipMinimumMs: Int64 = 1_000
    /// Quick skips of one song before it is kept out of suggestions.
    public static let songSkipThreshold = 2
    /// A skip record older than this no longer counts.
    public static let recordLifetime: TimeInterval = 30 * 24 * 60 * 60
    /// Quick skips of one artist before their tracks are demoted in a batch.
    public static let artistDemotionThreshold = 3
    /// Most tracks a demoted artist may contribute to one batch.
    public static let demotedArtistBatchLimit = 1
    /// Bounds, newest kept: a taste memory, not an archive.
    public static let maxSkippedSongs = 500
    public static let maxArtists = 200

    public private(set) var songs: [SkippedSong] = []
    public private(set) var artists: [String: ArtistSkips] = [:]

    public init() {}

    public var isEmpty: Bool { songs.isEmpty && artists.isEmpty }

    /// Whether `song` was quickly skipped often enough, recently enough, to keep
    /// it out of suggestions (same id, or same recording).
    public func isSkipped(_ song: Song, at date: Date = Date()) -> Bool {
        songs.contains {
            $0.count >= Self.songSkipThreshold
                && date.timeIntervalSince($0.lastSkippedAt) <= Self.recordLifetime
                && ($0.videoId == song.videoId
                    || QueueBuilder.isSameRecording(
                        Song(videoId: $0.videoId, title: $0.title, artist: $0.artist), song))
        }
    }

    /// Drops records older than ``recordLifetime``.
    public mutating func pruneExpired(at date: Date = Date()) {
        songs.removeAll { date.timeIntervalSince($0.lastSkippedAt) > Self.recordLifetime }
        artists = artists.filter {
            date.timeIntervalSince($0.value.lastSkippedAt) <= Self.recordLifetime
        }
    }

    /// Whether `song`'s artist has been quickly skipped often enough to demote.
    /// The seed's own artist is never demoted: starting a station on them is the
    /// listener asking for more of them, whatever earlier skips said.
    public func isDemoted(_ song: Song, seedSong: Song, at date: Date = Date()) -> Bool {
        let seedArtists = QueueBuilder.artistSet(seedSong.artist)
        let songArtists = QueueBuilder.artistSet(song.artist)
        // A track by the seed artist (even with a demoted collaborator) is what the
        // listener asked the station for.
        guard songArtists.isDisjoint(with: seedArtists) else { return false }
        return songArtists.contains {
            guard let entry = artists[$0] else { return false }
            return entry.count >= Self.artistDemotionThreshold
                && date.timeIntervalSince(entry.lastSkippedAt) <= Self.recordLifetime
        }
    }

    /// Per-artist batch caps for demoted artists, keyed like ``QueueBuilder`` counts.
    public func demotedArtistCaps(seedSong: Song, at date: Date = Date()) -> [String: Int] {
        let seedArtists = QueueBuilder.artistSet(seedSong.artist)
        return artists.reduce(into: [:]) { caps, entry in
            if entry.value.count >= Self.artistDemotionThreshold,
               date.timeIntervalSince(entry.value.lastSkippedAt) <= Self.recordLifetime,
               !seedArtists.contains(entry.key) {
                caps[entry.key] = Self.demotedArtistBatchLimit
            }
        }
    }

    /// Records a quick skip of `song`. `weight` above 1 is for an explicit
    /// dislike, which says "not this" outright rather than "not now".
    public mutating func recordSkip(_ song: Song, at date: Date = Date(), weight: Int = 1) {
        pruneExpired(at: date)
        // The same recording skipped again — under either id, audio or video cut —
        // refreshes its one record but does not inflate the artist's count:
        // demotion is for skipping several of their songs, not one song several times.
        let existing = songs.firstIndex {
            $0.videoId == song.videoId
                || QueueBuilder.isSameRecording(
                    Song(videoId: $0.videoId, title: $0.title, artist: $0.artist), song)
        }
        let alreadyRecorded = existing != nil
        if let index = existing {
            songs[index].count += weight
            songs[index].title = song.title
            songs[index].artist = song.artist
            songs[index].lastSkippedAt = date
        } else {
            songs.append(SkippedSong(
                videoId: song.videoId, title: song.title, artist: song.artist,
                count: weight, lastSkippedAt: date))
        }
        if songs.count > Self.maxSkippedSongs {
            songs.sort { $0.lastSkippedAt > $1.lastSkippedAt }
            songs.removeLast(songs.count - Self.maxSkippedSongs)
        }
        for artist in alreadyRecorded ? [] : QueueBuilder.artistSet(song.artist) {
            var entry = artists[artist] ?? ArtistSkips(count: 0, lastSkippedAt: date)
            entry.count += 1
            entry.lastSkippedAt = date
            artists[artist] = entry
        }
        if artists.count > Self.maxArtists {
            let keep = artists.sorted { $0.value.lastSkippedAt > $1.value.lastSkippedAt }
                .prefix(Self.maxArtists)
            artists = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
    }

    /// The listener chose this song by hand: it is wanted again, whatever a skip said.
    /// Only the song is forgotten, not the artist's count — one deliberate play does
    /// not erase a pattern, and the demotion only ever reorders.
    public mutating func forget(_ song: Song) {
        songs.removeAll {
            $0.videoId == song.videoId
                || QueueBuilder.isSameRecording(
                    Song(videoId: $0.videoId, title: $0.title, artist: $0.artist), song)
        }
    }
}

/// Persists ``SkipLearning`` in `UserDefaults` as JSON, like the blocked-artists set.
/// Local only: never synced, never sent anywhere.
@MainActor
public final class SkipLearningStore {
    private static let key = "skipLearning.v1"

    private let defaults: UserDefaults
    public private(set) var learning: SkipLearning

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(SkipLearning.self, from: data) {
            learning = decoded
            learning.pruneExpired()
        } else {
            learning = SkipLearning()
        }
    }

    public func recordSkip(_ song: Song, weight: Int = 1) {
        learning.recordSkip(song, weight: weight)
        save()
    }

    public func forget(_ song: Song) {
        let before = learning.songs.count
        learning.forget(song)
        if learning.songs.count != before { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(learning) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
