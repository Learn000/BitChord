import Foundation
import BitChordCore

// Ports playback/Autoplay.kt and the AutoPlay constants of PlaybackService.kt.

/// Where AutoPlay and "Start radio" get related songs.
///
/// Declared here because PlaybackQueue depends only on Core. The app backs it with InnerTube's
/// radio (YouTube Music's `RDAMVM<videoId>` watch queue) and, for source-backed tracks, with a
/// Sources/InnerTube search that finds the track's YouTube counterpart.
public protocol AutoplayRadioSource: Sendable {
    /// The YouTube id that should seed a station for `song`, or nil when it has none.
    ///
    /// Module tracks do not carry YouTube ids, so they are matched on YouTube before the radio
    /// request (Android's `youtubeSeedFor`). The default returns `song.videoId`, which is right for
    /// every catalogue row, and nil for a file on this device, whose id is a local URI.
    func youtubeSeed(for song: Song) async -> String?

    /// The related tracks YouTube Music's radio for `seedVideoId` lists, in order. Throws on a
    /// network or parse failure, which AutoPlay distinguishes from an empty station.
    func radio(seedVideoId: String) async throws -> [Song]
}

extension AutoplayRadioSource {
    /// Android passes a device file's `content://` id to YouTube's radio as it is, and the request
    /// fails every time the queue reaches one; there is no station to find for a local URI.
    public func youtubeSeed(for song: Song) async -> String? { song.isDeviceFile ? nil : song.videoId }
}

/// A track's measured tempo and sustained energy (0...1), from an analysis already
/// stored on this device. PlaybackQueue does not depend on Automix, so the app
/// supplies these; nothing here ever downloads or analyses a track to get one.
public struct TempoProfile: Sendable, Equatable {
    public var bpm: Double
    public var energy: Double
    public init(bpm: Double, energy: Double) {
        self.bpm = bpm
        self.energy = energy
    }
}

/// "Similar tempo" (off by default): a soft re-ordering of one batch tier by closeness
/// to the seed's BPM and energy. A track with no stored analysis falls back to its
/// artist's average over the analysed tracks at hand, then to title words
/// (remix/sped up against acoustic/piano/lofi/slowed/live/גרסה שקטה). Unknown is
/// neutral — it sits between close and far, never punished for being unknown — and
/// with no seed signal at all the order is left exactly as YouTube gave it.
enum TempoSimilarity {
    static func sorted(_ songs: [Song], seedSong: Song, pool: [Song],
                       profile: (Song) -> TempoProfile?) -> [Song] {
        var cache: [String: TempoProfile?] = [:]
        func known(_ song: Song) -> TempoProfile? {
            if let cached = cache[song.videoId] { return cached }
            let value = profile(song).flatMap { $0.bpm > 0 && $0.bpm.isFinite ? $0 : nil }
            cache.updateValue(value, forKey: song.videoId)
            return value
        }
        // Artist averages over every analysed track at hand (seed, queue, candidates).
        var byArtist: [String: [TempoProfile]] = [:]
        for song in pool {
            guard let value = known(song) else { continue }
            for artist in QueueBuilder.artistSet(song.artist) { byArtist[artist, default: []].append(value) }
        }
        func effective(_ song: Song) -> TempoProfile? {
            if let value = known(song) { return value }
            let averages = QueueBuilder.artistSet(song.artist).compactMap { artist -> TempoProfile? in
                guard let values = byArtist[artist], !values.isEmpty else { return nil }
                return TempoProfile(bpm: values.map(\.bpm).reduce(0, +) / Double(values.count),
                                    energy: values.map(\.energy).reduce(0, +) / Double(values.count))
            }
            guard !averages.isEmpty else { return nil }
            return TempoProfile(bpm: averages.map(\.bpm).reduce(0, +) / Double(averages.count),
                                energy: averages.map(\.energy).reduce(0, +) / Double(averages.count))
        }
        let seedProfile = effective(seedSong)
        let seedClass = titleClass(seedSong)
        guard seedProfile != nil || seedClass != nil else { return songs }
        func score(_ song: Song) -> Double {
            var value: Double
            if let seedProfile, let candidate = effective(song) {
                // Octave-folded BPM distance: 70 against 140 is the same pulse.
                var ratio = candidate.bpm / seedProfile.bpm
                while ratio > 1.414 { ratio /= 2 }
                while ratio < 0.707 { ratio *= 2 }
                value = abs(log2(ratio)) * 1.2 + abs(candidate.energy - seedProfile.energy) * 0.5
            } else {
                value = 0.32
            }
            switch (seedClass, titleClass(song)) {
            case (.some(let seed), .some(let candidate)) where seed == candidate: value -= 0.08
            case (.some, .some): value += 0.18
            case (.none, .some): value += 0.05
            default: break
            }
            return value
        }
        return songs.enumerated()
            .sorted { (score($0.element), $0.offset) < (score($1.element), $1.offset) }
            .map(\.element)
    }

    private enum TitleClass { case energetic, calm }

    private static func titleClass(_ song: Song) -> TitleClass? {
        let title = song.title.lowercased()
        let energetic = ["remix", "sped up", "nightcore", "רמיקס"]
        let calm = ["acoustic", "piano", "lofi", "lo-fi", "slowed", "live", "אקוסטי", "פסנתר", "גרסה שקטה", "שקטה"]
        if energetic.contains(where: title.contains) { return .energetic }
        if calm.contains(where: title.contains) { return .calm }
        return nil
    }
}

/// Loads, de-duplicates and tags AutoPlay batches and explicit stations.
public struct AutoplayLoader: Sendable {
    /// Most AutoPlay-suggested tracks kept queued ahead of the current one at once.
    public static let maxQueuedAutoplay = 10
    /// A full first page for an explicitly requested station ("Start radio"), before AutoPlay tops
    /// it up.
    public static let initialStationTracks = 24

    /// How much of the head of YouTube's list a batch may draw from before it is allowed to look
    /// further down. The head is the most similar end of the mix; taking a batch from the whole
    /// list let AutoPlay drift away from the seed as the queue turned over. Sized off the batch
    /// it feeds (15 for a 10-track top-up, 36 for a 24-track station) with room for the
    /// de-duplication and artist caps in ``QueueBuilder`` to discard some of the head without
    /// starving the batch. This is the one knob for "more similar": smaller is closer, larger is
    /// more varied, and `Int.max` restores the old whole-list behaviour.
    static func similarHeadCount(limit: Int) -> Int {
        max(15, limit + max(5, limit / 2))
    }

    public let source: any AutoplayRadioSource

    public init(source: any AutoplayRadioSource) {
        self.source = source
    }

    /// Loads one batch related to `seedSong`: nothing already in `existing`, no recording twice, no
    /// artist taking over (see ``QueueBuilder``), at most `limit` tracks. Each comes back as a fresh
    /// AUTOPLAY entry carrying the seed's station name and "Playing from" source, so the whole
    /// station keeps naming itself after skips.
    ///
    /// An empty result (no YouTube seed, or nothing new in the mix) is not an error; a failed radio
    /// request throws.
    public func loadTracks(
        existing: [Song],
        seedSong: Song,
        limit: Int = maxQueuedAutoplay,
        skipLearning: SkipLearning = SkipLearning(),
        similarRadio: Bool = true,
        tempoProfile: ((Song) -> TempoProfile?)? = nil
    ) async throws -> [Song] {
        guard let seed = await source.youtubeSeed(for: seedSong) else { return [] }
        let related = try await source.radio(seedVideoId: seed)
        // "More similar radio" off: the plain batch from before — YouTube's whole list
        // in its own order, no head limit, no language preference, no skip learning.
        // De-duplication and the artist caps in QueueBuilder still apply; they predate it.
        guard similarRadio else {
            let candidates = tempoProfile.map {
                TempoSimilarity.sorted(related, seedSong: seedSong, pool: existing + related, profile: $0)
            } ?? related
            let picked = QueueBuilder.extend(existing: existing, candidates: candidates, limit: limit)
            return picked.map { song in
                var tagged = song
                tagged.radioName = seedSong.radioName
                tagged.playbackSource = seedSong.playbackSource
                tagged.playbackSourceType = seedSong.playbackSourceType
                tagged.playbackSourceId = seedSong.playbackSourceId
                return tagged.asQueueEntry(.autoplay)
            }
        }
        // Head of the list first (see ``similarHeadCount(limit:)``); only when the head cannot
        // fill the batch — everything in it already queued, played, or capped out — does the
        // batch reach further down, so the queue never starves and nothing repeats while the
        // head still has something new.
        let head = Array(related.prefix(Self.similarHeadCount(limit: limit)))
        let tail = Array(related.dropFirst(head.count))
        // Language preference, soft: within the head, tracks written in the seed's script
        // (Hebrew title for a Hebrew seed, Latin for Latin, …) go first; then the rest of the
        // head, then the tail the same way. It only reorders — if there are not enough in the
        // seed's language the batch fills from the rest of the list, never an empty queue.
        let seedScript = Script.of(seedSong)
        let scriptTiers: [[Song]] = seedScript == nil
            ? [head, tail]
            : [
                head.filter { Script.of($0) == seedScript },
                head.filter { Script.of($0) != seedScript },
                tail.filter { Script.of($0) == seedScript },
                tail.filter { Script.of($0) != seedScript },
            ]
        // Skip learning, soft like the language preference: a quickly-skipped song is
        // not offered again and an often-skipped artist goes to the back of the batch,
        // but only as order — if nothing else can fill the batch, skipped material
        // fills it rather than leaving the queue empty.
        var ordinary: [[Song]] = []
        var demoted: [[Song]] = []
        var skipped: [Song] = []
        for tier in scriptTiers {
            var offeredOrdinary: [Song] = []
            var offeredDemoted: [Song] = []
            for song in tier {
                if skipLearning.isSkipped(song) {
                    skipped.append(song)
                } else if skipLearning.isDemoted(song, seedSong: seedSong) {
                    offeredDemoted.append(song)
                } else {
                    offeredOrdinary.append(song)
                }
            }
            ordinary.append(offeredOrdinary)
            demoted.append(offeredDemoted)
        }
        // Demoted artists go to the back of the whole batch, after every ordinary
        // tier; skipped songs only fill what nothing else could.
        var tiers = ordinary + demoted + [skipped]
        // Similar tempo only re-orders within each tier, so head/language/skip
        // priorities stand; it never filters, so the batch cannot starve.
        if let tempoProfile {
            tiers = tiers.map { TempoSimilarity.sorted($0, seedSong: seedSong, pool: existing + related, profile: tempoProfile) }
        }
        let demotedCaps = skipLearning.demotedArtistCaps(seedSong: seedSong)
        var picked: [Song] = []
        var artistCounts: [String: Int] = [:]
        for tier in tiers where picked.count < limit {
            let batch = QueueBuilder.extend(
                existing: existing + picked,
                candidates: tier,
                limit: limit - picked.count,
                seedArtistSong: seedSong,
                artistCounts: artistCounts,
                artistCapOverrides: demotedCaps
            )
            for song in batch {
                if let key = QueueBuilder.artistSet(song.artist).min() {
                    artistCounts[key, default: 0] += 1
                }
            }
            picked += batch
        }
        return picked.map { song in
            var tagged = song
            tagged.radioName = seedSong.radioName
            tagged.playbackSource = seedSong.playbackSource
            tagged.playbackSourceType = seedSong.playbackSourceType
            tagged.playbackSourceId = seedSong.playbackSourceId
            return tagged.asQueueEntry(.autoplay)
        }
    }
}


/// The writing script of a song's title and artist, as a rough language signal. YouTube gives
/// no per-track language field, so script is what there is: it separates Hebrew from Latin
/// from Arabic/Cyrillic/CJK well, and cannot separate languages that share a script (English
/// from Spanish, both Latin). Used only to prefer, never to exclude.
enum Script: Equatable {
    case hebrew, arabic, cyrillic, latin, han, hiragana, katakana, hangul, devanagari, greek, thai, armenian, georgian

    /// The dominant script among the letters of `song`'s title and artist, or nil when there
    /// are no letters to judge by (a title of digits and punctuation).
    static func of(_ song: Song) -> Script? {
        var counts: [Script: Int] = [:]
        var firstSeen: [Script] = []
        for scalar in (song.title + " " + song.artist).unicodeScalars {
            guard let script = of(scalar) else { continue }
            if counts[script] == nil { firstSeen.append(script) }
            counts[script, default: 0] += 1
        }
        // Dominant script; a tie goes to whichever appeared first, deterministically.
        return firstSeen.max { (counts[$0] ?? 0) < (counts[$1] ?? 0) }
    }

    private static func of(_ scalar: Unicode.Scalar) -> Script? {
        switch scalar.value {
        case 0x0590...0x05FF: return .hebrew
        case 0x0600...0x06FF, 0x0750...0x077F, 0x08A0...0x08FF: return .arabic
        case 0x0400...0x04FF: return .cyrillic
        case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F: return .latin
        case 0x4E00...0x9FFF: return .han
        case 0x3040...0x309F: return .hiragana
        case 0x30A0...0x30FF: return .katakana
        case 0xAC00...0xD7AF: return .hangul
        case 0x0900...0x097F: return .devanagari
        case 0x0370...0x03FF: return .greek
        case 0x0E00...0x0E7F: return .thai
        case 0x0530...0x058F: return .armenian
        case 0x10A0...0x10FF: return .georgian
        default: return nil
        }
    }
}

/// What AutoPlay needs to know about a Listen Together party. The app fills it from
/// ListenTogether's state (PlaybackQueue does not depend on that module).
public struct AutoplayPartyContext: Hashable, Sendable {
    public struct Member: Hashable, Sendable {
        public var memberId: String
        public var isHost: Bool
        public var connected: Bool

        public init(memberId: String, isHost: Bool = false, connected: Bool = true) {
            self.memberId = memberId
            self.isHost = isHost
            self.connected = connected
        }
    }

    /// The party code; nil outside a party.
    public var code: String?
    /// This device's member id.
    public var yourMemberId: String?
    public var members: [Member]
    /// The party's own AutoPlay switch, which overrides this phone's while in the party.
    public var partyAutoplayEnabled: Bool
    /// The host has locked the party to their own controls.
    public var hostOnlyControl: Bool
    /// This device is a listener in a party its host controls: queue edits are refused.
    public var controlsLocked: Bool
    /// The party's canonical queue after its current track, as queue songs (manual tracks
    /// `.userQueue`, AutoPlay's `.autoplay`). A tap on a song while in a party keeps only the manual ones.
    public var upcomingTracks: [Song]

    /// Not in a party.
    public static let solo = AutoplayPartyContext()

    public init(
        code: String? = nil,
        yourMemberId: String? = nil,
        members: [Member] = [],
        partyAutoplayEnabled: Bool = true,
        hostOnlyControl: Bool = false,
        controlsLocked: Bool = false,
        upcomingTracks: [Song] = []
    ) {
        self.code = code
        self.yourMemberId = yourMemberId
        self.members = members
        self.partyAutoplayEnabled = partyAutoplayEnabled
        self.hostOnlyControl = hostOnlyControl
        self.controlsLocked = controlsLocked
        self.upcomingTracks = upcomingTracks
    }

    public var inParty: Bool { code != nil }
}

/// The questions AutoPlay asks before it does anything.
public enum AutoplayPolicy {
    /// Most tracks a party member may have queued ahead of the party's current one.
    public static let maxPartyUpcoming = 25

    /// How long a party supplier waits for its AutoPlay tracks to appear in the party's queue before
    /// treating them as refused. See ``PlaybackQueueController/partyAutoplaySupplier``.
    public static let partyQueueEchoTimeout: Duration = .seconds(5)

    /// A radio that came back empty or failed while the current track is the last one gets one
    /// more try after this long: bounded, so a radio with no usable unique songs doesn't turn into
    /// permanent background polling.
    public static let emptyRefreshDelay: Duration = .seconds(2)
    public static let maxEmptyRefreshes = 1

    /// Whether AutoPlay is on for the music this device is playing.
    ///
    /// In a party it is the party's setting and not this phone's: AutoPlay is shared there, so one
    /// member's preference can't be what decides. `localPreference` (AppSettings.autoplay) applies
    /// everywhere else. Shared by the queue and every surface that draws the toggle, because they
    /// went their own ways once and the result was a button that lied: the player read the local
    /// preference while the service obeyed the party's.
    public static func isEnabled(party: AutoplayPartyContext, localPreference: Bool) -> Bool {
        party.inParty ? party.partyAutoplayEnabled : localPreference
    }

    /// The one device in a party that tops the queue up, or nil if there is none.
    ///
    /// Everybody runs this over the same membership and gets the same answer, which is what stops
    /// five phones appending five different sets of suggestions to one queue. The host supplies
    /// while it is connected; otherwise the lowest connected member id takes over, chosen for being
    /// stable rather than for meaning anything.
    ///
    /// Except in a party locked to its host, where there is no stand-in: the server refuses a
    /// listener's `queueAdd` there (`host_only`), so electing one produced a control that was always
    /// refused. Returning nil lets AutoPlay wait for the host, which is the party's own policy.
    public static func supplierId(party: AutoplayPartyContext) -> String? {
        guard party.inParty else { return nil }
        let host = party.members.first { $0.isHost && $0.connected }?.memberId
        if party.hostOnlyControl { return host }
        return host ?? party.members.filter(\.connected).map(\.memberId).min()
    }

    /// Whether AutoPlay should forget its last seed and try the current track again.
    ///
    /// A completed load normally leaves its seed behind to de-duplicate the several callbacks one
    /// queue edit causes. If the edit leaves the current track with nothing after it, though, the
    /// seed is no longer useful: keeping it would make an enabled AutoPlay queue stay empty forever.
    public static func queueNeedsRefresh(
        enabled: Bool,
        repeatAll: Bool,
        currentIndex: Int,
        itemCount: Int,
        loadInProgress: Bool
    ) -> Bool {
        enabled && !repeatAll && !loadInProgress && currentIndex >= 0 && currentIndex == itemCount - 1
    }
}
