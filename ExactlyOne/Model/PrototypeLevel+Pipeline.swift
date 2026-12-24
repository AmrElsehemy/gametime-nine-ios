import Foundation
import GameTimeCore
import GameTimePersistence

extension PrototypeLevel {
    init(
        definition: LevelDefinition,
        initialMarkers: Set<BoardCoordinate>,
        solution: [BoardCoordinate],
        focusTuning: ExactlyOneFocusTuning? = nil,
        chapter: Int = 1
    ) {
        self.definition = definition
        self.initialMarkers = initialMarkers
        self.solution = solution
        self.focusTuning = focusTuning ?? .initial(size: definition.size)
        self.chapter = chapter
    }
}

extension PrototypeLevels {
    /// Validated data-driven catalog. Gameplay can switch from the five hard-coded
    /// vertical-slice levels to this collection without changing puzzle rules.
    static let production: [PrototypeLevel] = {
        do {
            return try ExactlyOneLevelCatalog.validatedBundled().map(\.level)
        } catch {
            preconditionFailure("Invalid bundled Exactly One level pack: \(error)")
        }
    }()

    /// Validated alongside `production`: the validator rejects a pack whose
    /// chapter list does not match its levels.
    static let productionChapters: [ExactlyOneChapter] = {
        do {
            return try ExactlyOneLevelCatalog.loadBundled().resolvedChapters
        } catch {
            preconditionFailure("Invalid bundled Exactly One chapter list: \(error)")
        }
    }()
}

// MARK: - Persistence and progression

enum ExactlyOnePlayMode: String, Codable, Equatable, Sendable {
    case progression
    case daily
}

struct ExactlyOneLevelProgress: Codable, Equatable, Sendable {
    var completionCount: Int
    var bestDurationSeconds: Double?
    var lastCompletedDayKey: String?
    var mastery: ExactlyOnePersonalMastery? = nil

    init(
        completionCount: Int = 0,
        bestDurationSeconds: Double? = nil,
        lastCompletedDayKey: String? = nil
    ) {
        self.completionCount = completionCount
        self.bestDurationSeconds = bestDurationSeconds
        self.lastCompletedDayKey = lastCompletedDayKey
    }

    mutating func recordCompletion(
        durationSeconds: Double?,
        dayKey: String
    ) {
        completionCount += 1
        lastCompletedDayKey = dayKey

        guard let durationSeconds,
              durationSeconds.isFinite,
              durationSeconds >= 0 else {
            return
        }

        if let currentBest = bestDurationSeconds {
            bestDurationSeconds = min(currentBest, durationSeconds)
        } else {
            bestDurationSeconds = durationSeconds
        }
    }
}

struct ExactlyOneStreakState: Codable, Equatable, Sendable {
    var currentCount: Int
    var longestCount: Int
    var lastCompletedDayKey: String?

    static let empty = ExactlyOneStreakState(
        currentCount: 0,
        longestCount: 0,
        lastCompletedDayKey: nil
    )

    /// The streak to show on `todayDayKey`: the saved count while it can still be continued, 0 once two
    /// days in a row have been missed. `currentCount` itself only changes at the next completion.
    func displayedCount(todayDayKey: String) -> Int {
        guard let today = DailyDay(key: todayDayKey) else { return currentCount }
        return ExactlyOneStreakPolicy.dailyStreak(from: self)
            .displayed(today: today, policy: ExactlyOneStreakPolicy.missPolicy)
    }
}

struct ExactlyOneSavedSession: Codable, Equatable, Sendable {
    let mode: ExactlyOnePlayMode
    let levelID: String
    let dayKey: String?
    var markers: [BoardCoordinate]
    var focusAttempt: ExactlyOneFocusAttempt? = nil
}

struct ExactlyOneSaveState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 3

    var schemaVersion: Int
    var currentLevelID: String?
    var unlockedLevelIDs: [String]
    var levelProgress: [String: ExactlyOneLevelProgress]
    var progressionSession: ExactlyOneSavedSession?
    var dailySession: ExactlyOneSavedSession?
    var lastPlayMode: ExactlyOnePlayMode
    var dailyCompletions: [String: String]
    var streak: ExactlyOneStreakState

    static func fresh(levels: [PrototypeLevel]) -> ExactlyOneSaveState {
        let firstID = levels.first?.definition.id
        return ExactlyOneSaveState(
            schemaVersion: currentSchemaVersion,
            currentLevelID: firstID,
            unlockedLevelIDs: firstID.map { [$0] } ?? [],
            levelProgress: [:],
            progressionSession: nil,
            dailySession: nil,
            lastPlayMode: .progression,
            dailyCompletions: [:],
            streak: .empty
        )
    }

    /// Best star rating earned on a level in any mode; 0 if never rated.
    func stars(for levelID: String) -> Int {
        levelProgress[levelID]?.mastery?.stars ?? 0
    }

    func stars(in levels: some Sequence<PrototypeLevel>) -> Int {
        levels.reduce(0) { $0 + stars(for: $1.definition.id) }
    }

    /// Unlocks the first level of every chapter whose star gate is now met and
    /// returns the chapters that just opened. An opened chapter stays open even
    /// if a later catalog raises its gate.
    mutating func unlockEarnedChapters(
        levels: [PrototypeLevel],
        chapters: [ExactlyOneChapter]
    ) -> [ExactlyOneChapter] {
        var opened: [ExactlyOneChapter] = []
        for chapter in chapters {
            guard let firstID = levels.first(where: {
                      $0.chapter == chapter.number
                  })?.definition.id,
                  !unlockedLevelIDs.contains(firstID),
                  ExactlyOneChapterGate.status(
                      of: chapter,
                      levels: levels,
                      progress: self
                  ) == .open else {
                continue
            }
            unlockedLevelIDs.append(firstID)
            opened.append(chapter)
        }
        return opened
    }

    func session(for mode: ExactlyOnePlayMode) -> ExactlyOneSavedSession? {
        switch mode {
        case .progression:
            return progressionSession
        case .daily:
            return dailySession
        }
    }

    mutating func setSession(_ session: ExactlyOneSavedSession) {
        lastPlayMode = session.mode
        switch session.mode {
        case .progression:
            progressionSession = session
        case .daily:
            dailySession = session
        }
    }

    mutating func clearSession(for mode: ExactlyOnePlayMode) {
        switch mode {
        case .progression:
            progressionSession = nil
        case .daily:
            dailySession = nil
        }
    }

    mutating func recordProgressionCompletion(
        levelID: String,
        nextLevelID: String?,
        durationSeconds: Double?,
        dayKey: String
    ) {
        recordLevelCompletion(
            levelID: levelID,
            durationSeconds: durationSeconds,
            dayKey: dayKey
        )

        if let nextLevelID {
            if !unlockedLevelIDs.contains(nextLevelID) {
                unlockedLevelIDs.append(nextLevelID)
            }
            currentLevelID = nextLevelID
        } else {
            currentLevelID = levelID
        }

        progressionSession = nil
    }

    mutating func recordDailyCompletion(
        levelID: String,
        durationSeconds: Double?,
        dayKey: String
    ) {
        recordLevelCompletion(
            levelID: levelID,
            durationSeconds: durationSeconds,
            dayKey: dayKey
        )

        if dailyCompletions[dayKey] == nil {
            dailyCompletions[dayKey] = levelID
            streak = ExactlyOneStreakPolicy.applyingCompletion(
                dayKey: dayKey,
                to: streak
            )
        }

        dailySession = nil
    }

    private mutating func recordLevelCompletion(
        levelID: String,
        durationSeconds: Double?,
        dayKey: String
    ) {
        var progress = levelProgress[levelID] ?? ExactlyOneLevelProgress()
        progress.recordCompletion(
            durationSeconds: durationSeconds,
            dayKey: dayKey
        )
        levelProgress[levelID] = progress
    }

    func sanitized(levels: [PrototypeLevel], todayDayKey: String) -> ExactlyOneSaveState {
        let catalogIDs = levels.map(\.definition.id)
        let validIDs = Set(catalogIDs)
        let firstID = catalogIDs.first

        var cleaned = self
        cleaned.schemaVersion = Self.currentSchemaVersion
        cleaned.unlockedLevelIDs = catalogIDs.filter {
            unlockedLevelIDs.contains($0)
        }

        if let firstID, !cleaned.unlockedLevelIDs.contains(firstID) {
            cleaned.unlockedLevelIDs.insert(firstID, at: 0)
        }

        if let currentLevelID,
           validIDs.contains(currentLevelID) {
            cleaned.currentLevelID = currentLevelID
            if !cleaned.unlockedLevelIDs.contains(currentLevelID) {
                cleaned.unlockedLevelIDs.append(currentLevelID)
            }
        } else {
            cleaned.currentLevelID = firstID
        }

        cleaned.levelProgress = levelProgress.filter {
            validIDs.contains($0.key)
        }
        cleaned.dailyCompletions = dailyCompletions.filter {
            validIDs.contains($0.value)
        }

        cleaned.progressionSession = sanitizedSession(
            progressionSession,
            expectedMode: .progression,
            levels: levels,
            todayDayKey: todayDayKey
        )
        cleaned.dailySession = sanitizedSession(
            dailySession,
            expectedMode: .daily,
            levels: levels,
            todayDayKey: todayDayKey
        )

        if cleaned.lastPlayMode == .daily && cleaned.dailySession == nil {
            cleaned.lastPlayMode = .progression
        }

        return cleaned
    }

    private func sanitizedSession(
        _ session: ExactlyOneSavedSession?,
        expectedMode: ExactlyOnePlayMode,
        levels: [PrototypeLevel],
        todayDayKey: String
    ) -> ExactlyOneSavedSession? {
        guard let session,
              session.mode == expectedMode,
              let level = levels.first(where: {
                  $0.definition.id == session.levelID
              }) else {
            return nil
        }

        if expectedMode == .daily && session.dayKey != todayDayKey {
            return nil
        }

        // Givens can't be removed in play; restore any a saved session lacks.
        let validMarkers = Set(session.markers.filter(level.definition.contains))
            .union(level.initialMarkers)
            .sorted()

        return ExactlyOneSavedSession(
            mode: expectedMode,
            levelID: session.levelID,
            dayKey: expectedMode == .daily ? session.dayKey : nil,
            markers: validMarkers,
            focusAttempt: session.focusAttempt
        )
    }
}

enum ExactlyOneSaveError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case missingSchemaVersion
}

enum ExactlyOneSaveCodec {
    private struct SchemaProbe: Decodable {
        let schemaVersion: Int
    }

    private struct LegacyV1: Codable {
        let schemaVersion: Int
        let currentLevelID: String?
        let unlockedLevelIDs: [String]
        let completedLevelIDs: [String]
    }

    private struct LegacyV2: Codable {
        let schemaVersion: Int
        let currentLevelID: String?
        let unlockedLevelIDs: [String]
        let levelProgress: [String: ExactlyOneLevelProgress]
        let activeSession: ExactlyOneSavedSession?
        let dailyCompletions: [String: String]
        let streak: ExactlyOneStreakState
    }

    static func encode(_ state: ExactlyOneSaveState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    static func decode(_ data: Data) throws -> ExactlyOneSaveState {
        let decoder = JSONDecoder()
        let probe: SchemaProbe
        do {
            probe = try decoder.decode(SchemaProbe.self, from: data)
        } catch {
            throw ExactlyOneSaveError.missingSchemaVersion
        }

        switch probe.schemaVersion {
        case ExactlyOneSaveState.currentSchemaVersion:
            return try decoder.decode(ExactlyOneSaveState.self, from: data)
        case 2:
            let legacy = try decoder.decode(LegacyV2.self, from: data)
            return ExactlyOneSaveState(
                schemaVersion: ExactlyOneSaveState.currentSchemaVersion,
                currentLevelID: legacy.currentLevelID,
                unlockedLevelIDs: legacy.unlockedLevelIDs,
                levelProgress: legacy.levelProgress,
                progressionSession: legacy.activeSession?.mode == .progression
                    ? legacy.activeSession
                    : nil,
                dailySession: legacy.activeSession?.mode == .daily
                    ? legacy.activeSession
                    : nil,
                lastPlayMode: legacy.activeSession?.mode ?? .progression,
                dailyCompletions: legacy.dailyCompletions,
                streak: legacy.streak
            )
        case 1:
            let legacy = try decoder.decode(LegacyV1.self, from: data)
            var progress: [String: ExactlyOneLevelProgress] = [:]
            for levelID in legacy.completedLevelIDs {
                progress[levelID] = ExactlyOneLevelProgress(completionCount: 1)
            }
            return ExactlyOneSaveState(
                schemaVersion: ExactlyOneSaveState.currentSchemaVersion,
                currentLevelID: legacy.currentLevelID,
                unlockedLevelIDs: legacy.unlockedLevelIDs,
                levelProgress: progress,
                progressionSession: nil,
                dailySession: nil,
                lastPlayMode: .progression,
                dailyCompletions: [:],
                streak: .empty
            )
        default:
            throw ExactlyOneSaveError.unsupportedSchemaVersion(probe.schemaVersion)
        }
    }
}

@MainActor
final class ExactlyOneProgressStore {
    // Older save schemas migrate in place under this key, so it must not
    // change once the app has shipped.
    private static let defaultKey = "exactlyone.progress.save.v2"

    /// GameTimeKit's SaveStore with Exactly One's own codec, so the format and migrations are unchanged.
    /// A save that cannot be read (corrupted, or written by a newer build) is backed up instead of deleted.
    private let store: SaveStore<ExactlyOneSaveState>
    private(set) var lastRecovery: SaveRecovery?

    init(
        defaults: UserDefaults = .standard,
        key: String = ExactlyOneProgressStore.defaultKey
    ) {
        store = SaveStore(
            key: key,
            codec: SaveCodec(encode: ExactlyOneSaveCodec.encode, decode: ExactlyOneSaveCodec.decode),
            defaults: defaults,
            // Never returned: load(levels:) builds a fresh state for the levels it is given.
            makeDefault: { ExactlyOneSaveState.fresh(levels: []) }
        )
    }

    func load(
        levels: [PrototypeLevel],
        now: Date = Date()
    ) -> ExactlyOneSaveState {
        lastRecovery = nil
        switch store.load() {
        case let .loaded(decoded):
            let sanitized = decoded.sanitized(
                levels: levels,
                todayDayKey: ExactlyOneUTCDate.dayKey(for: now)
            )
            if sanitized != decoded {
                save(sanitized)
            }
            return sanitized
        case .fresh:
            return ExactlyOneSaveState.fresh(levels: levels)
        case let .recovered(_, recovery):
            lastRecovery = recovery
            return ExactlyOneSaveState.fresh(levels: levels)
        }
    }

    func save(_ state: ExactlyOneSaveState) {
        store.save(state)
    }

    @discardableResult
    func reset(levels: [PrototypeLevel]) -> ExactlyOneSaveState {
        store.reset()
        return ExactlyOneSaveState.fresh(levels: levels)
    }
}

// MARK: - Chapters

enum ExactlyOneChapterGate: Equatable, Sendable {
    case open
    case locked(earnedStars: Int, requiredStars: Int)

    /// Stars from every earlier chapter count toward a gate, so replaying an
    /// old puzzle for a better rating is how a player catches up. Chapters
    /// don't also require finishing the previous chapter: the star total
    /// already implies most of it.
    static func status(
        of chapter: ExactlyOneChapter,
        levels: [PrototypeLevel],
        progress: ExactlyOneSaveState
    ) -> ExactlyOneChapterGate {
        guard chapter.requiredStars > 0 else { return .open }
        let earned = progress.stars(in: levels.filter { $0.chapter < chapter.number })
        return earned >= chapter.requiredStars
            ? .open
            : .locked(earnedStars: earned, requiredStars: chapter.requiredStars)
    }
}

// MARK: - Daily challenge and streak

/// UTC day keys from GameTimeKit's shared daily calendar.
enum ExactlyOneUTCDate {
    static func dayKey(for date: Date) -> String {
        DailyCalendar.utc.day(for: date).key
    }

    static func dayDistance(from startKey: String, to endKey: String) -> Int? {
        guard let start = DailyDay(key: startKey), let end = DailyDay(key: endKey) else { return nil }
        return start.distance(to: end)
    }
}

enum ExactlyOneDailyChallenge {
    /// Daily draws only from Chapter 1. Adding chapters must not change which
    /// board a given day selects, or players on different app versions would
    /// race different puzzles on the same leaderboard.
    static func pool(from levels: [PrototypeLevel]) -> [PrototypeLevel] {
        Array(levels.prefix { $0.chapter == 1 })
    }

    static func levelIndex(
        for date: Date,
        in levels: [PrototypeLevel],
        excludingFirst onboardingCount: Int,
        overrideLevelID: String? = nil
    ) -> Int? {
        guard !levels.isEmpty else { return nil }

        let start = min(max(0, onboardingCount), levels.count)
        let candidateIndices = Array(levels.indices.dropFirst(start))
        guard !candidateIndices.isEmpty else { return levels.indices.first }

        if let overrideLevelID,
           let index = candidateIndices.first(where: {
               levels[$0].definition.id == overrideLevelID
           }) {
            return index
        }

        let key = "exactly-one-daily-v1|\(ExactlyOneUTCDate.dayKey(for: date))"
        let hash = StableHash.fnv1a(key)
        return candidateIndices[Int(hash % UInt64(candidateIndices.count))]
    }
}

enum ExactlyOneStreakPolicy {
    /// A same-day repeat is ignored. Consecutive UTC days increment the streak.
    /// One missed UTC day preserves (but does not increment) the current streak.
    /// Larger gaps reset to one. Using UTC makes timezone changes non-destructive.
    static let missPolicy: DailyStreak.MissPolicy = .forgiveOneMissedDay

    static func applyingCompletion(
        dayKey: String,
        to streak: ExactlyOneStreakState
    ) -> ExactlyOneStreakState {
        guard let day = DailyDay(key: dayKey) else { return streak }
        if let previous = streak.lastCompletedDayKey, DailyDay(key: previous) == nil {
            return streak
        }
        var shared = dailyStreak(from: streak)
        guard shared.recordCompletion(on: day, policy: missPolicy) else { return streak }
        return ExactlyOneStreakState(
            currentCount: shared.current,
            longestCount: shared.longest,
            lastCompletedDayKey: shared.lastCompletedDay?.key
        )
    }

    /// The saved streak as GameTimeKit's `DailyStreak`; the save format itself is unchanged.
    static func dailyStreak(from streak: ExactlyOneStreakState) -> DailyStreak {
        DailyStreak(
            current: streak.currentCount,
            longest: streak.longestCount,
            lastCompletedDay: streak.lastCompletedDayKey.flatMap(DailyDay.init(key:))
        )
    }
}
