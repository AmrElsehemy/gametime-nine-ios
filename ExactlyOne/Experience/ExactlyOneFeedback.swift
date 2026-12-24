import AVFoundation
import CoreHaptics
import Foundation
import GameTimeAnalytics
import GameTimePersistence
import GameTimeServices
import UIKit

enum ExactlyOneFeedbackEvent: String, CaseIterable, Sendable {
    case placement
    case removal
    case invalid
    case hint
    case undo
    case reset
    case solved
    case milestone
}

struct ExactlyOneFeedbackCue: Equatable, Sendable {
    let hapticIntensity: Float
    let hapticSharpness: Float
    let frequency: Double
    let duration: Double
    let gain: Float

    static func cue(for event: ExactlyOneFeedbackEvent) -> ExactlyOneFeedbackCue {
        switch event {
        case .placement:
            return .init(hapticIntensity: 0.48, hapticSharpness: 0.58, frequency: 520, duration: 0.055, gain: 0.13)
        case .removal:
            return .init(hapticIntensity: 0.28, hapticSharpness: 0.30, frequency: 330, duration: 0.045, gain: 0.09)
        case .invalid:
            return .init(hapticIntensity: 0.72, hapticSharpness: 0.84, frequency: 185, duration: 0.085, gain: 0.11)
        case .hint:
            return .init(hapticIntensity: 0.36, hapticSharpness: 0.42, frequency: 660, duration: 0.070, gain: 0.10)
        case .undo:
            return .init(hapticIntensity: 0.24, hapticSharpness: 0.34, frequency: 390, duration: 0.045, gain: 0.08)
        case .reset:
            return .init(hapticIntensity: 0.30, hapticSharpness: 0.24, frequency: 285, duration: 0.070, gain: 0.08)
        case .solved:
            return .init(hapticIntensity: 0.70, hapticSharpness: 0.52, frequency: 780, duration: 0.120, gain: 0.14)
        case .milestone:
            return .init(hapticIntensity: 0.86, hapticSharpness: 0.62, frequency: 920, duration: 0.140, gain: 0.15)
        }
    }
}

struct ExactlyOneFeedbackPreferences: Equatable, Sendable {
    var soundEnabled: Bool
    var hapticsEnabled: Bool

    static let defaults = ExactlyOneFeedbackPreferences(
        soundEnabled: true,
        hapticsEnabled: true
    )
}

/// Sound and haptics through GameTimeKit's FeedbackSettingsStore, under the keys the Settings screen's
/// @AppStorage toggles use.
@MainActor
final class ExactlyOneFeedbackPreferenceStore {
    private let settings: FeedbackSettingsStore

    init(defaults: UserDefaults = .standard) {
        settings = FeedbackSettingsStore(
            soundKey: "exactlyone.preferences.soundEnabled",
            hapticsKey: "exactlyone.preferences.hapticsEnabled",
            defaults: defaults
        )
    }

    var current: ExactlyOneFeedbackPreferences {
        let current = settings.current
        return ExactlyOneFeedbackPreferences(
            soundEnabled: current.soundEnabled,
            hapticsEnabled: current.hapticsEnabled
        )
    }

    func setSoundEnabled(_ enabled: Bool) {
        settings.setSoundEnabled(enabled)
    }

    func setHapticsEnabled(_ enabled: Bool) {
        settings.setHapticsEnabled(enabled)
    }
}

@MainActor
final class ExactlyOneFeedbackEngine {
    private let preferences: ExactlyOneFeedbackPreferenceStore
    private var hapticEngine: CHHapticEngine?
    private let audioEngine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let audioFormat = AVAudioFormat(
        standardFormatWithSampleRate: 44_100,
        channels: 1
    )!
    private var audioConfigured = false
    private var audioReady = false

    init(preferences: ExactlyOneFeedbackPreferenceStore = .init()) {
        self.preferences = preferences
        prepareHaptics()
        prepareAudio()
    }

    func play(_ event: ExactlyOneFeedbackEvent) {
        let settings = preferences.current
        let cue = ExactlyOneFeedbackCue.cue(for: event)

        if settings.hapticsEnabled {
            playHaptic(event, cue: cue)
        }
        if settings.soundEnabled {
            playTone(cue)
        }
    }

    private func prepareHaptics() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }

        do {
            let engine = try CHHapticEngine()
            engine.isAutoShutdownEnabled = true
            engine.resetHandler = { [weak self] in
                Task { @MainActor in
                    try? self?.hapticEngine?.start()
                }
            }
            try engine.start()
            hapticEngine = engine
        } catch {
            hapticEngine = nil
        }
    }

    private func playHaptic(_ semanticEvent: ExactlyOneFeedbackEvent, cue: ExactlyOneFeedbackCue) {
        guard let hapticEngine else {
            playUIKitFallback(semanticEvent)
            return
        }

        let intensity = CHHapticEventParameter(
            parameterID: .hapticIntensity,
            value: cue.hapticIntensity
        )
        let sharpness = CHHapticEventParameter(
            parameterID: .hapticSharpness,
            value: cue.hapticSharpness
        )
        let hapticEvent = CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [intensity, sharpness],
            relativeTime: 0
        )

        do {
            try hapticEngine.start()
            let pattern = try CHHapticPattern(events: [hapticEvent], parameters: [])
            let player = try hapticEngine.makePlayer(with: pattern)
            try player.start(atTime: 0)
        } catch {
            playUIKitFallback(semanticEvent)
        }
    }

    private func playUIKitFallback(_ event: ExactlyOneFeedbackEvent) {
        switch event {
        case .invalid:
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .solved, .milestone:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        default:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func prepareAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])

            if !audioConfigured {
                audioEngine.attach(player)
                audioEngine.connect(player, to: audioEngine.mainMixerNode, format: audioFormat)
                audioConfigured = true
            }

            if !audioEngine.isRunning {
                try audioEngine.start()
            }
            audioReady = true
        } catch {
            audioReady = false
        }
    }

    private func playTone(_ cue: ExactlyOneFeedbackCue) {
        if !audioReady || !audioEngine.isRunning {
            prepareAudio()
        }
        guard audioReady else { return }

        let frameCount = AVAudioFrameCount(audioFormat.sampleRate * cue.duration)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: audioFormat,
            frameCapacity: frameCount
        ), let samples = buffer.floatChannelData?[0] else {
            return
        }

        buffer.frameLength = frameCount
        let sampleRate = audioFormat.sampleRate
        let attackFrames = max(1, Int(Double(frameCount) * 0.12))

        for frame in 0..<Int(frameCount) {
            let time = Double(frame) / sampleRate
            let phase = 2.0 * Double.pi * cue.frequency * time
            let attack = min(1.0, Double(frame) / Double(attackFrames))
            let release = max(0, 1.0 - Double(frame) / Double(frameCount))
            let envelope = attack * release * release
            let fundamental = sin(phase)
            let overtone = 0.18 * sin(phase * 2.01)
            samples[frame] = Float((fundamental + overtone) * envelope) * cue.gain
        }

        player.scheduleBuffer(buffer, at: nil, options: .interrupts)
        if !player.isPlaying {
            player.play()
        }
    }
}

// MARK: - Puzzle assistance primitives

enum ExactlyOneHintAction: String, Equatable, Sendable {
    case place
    case remove
}

struct ExactlyOneHint: Equatable, Sendable {
    let action: ExactlyOneHintAction
    let coordinate: BoardCoordinate
    let reason: String
}

enum ExactlyOneHintEngine {
    static func nextHint(
        level: PrototypeLevel,
        state: ExactlyOneBoardState
    ) -> ExactlyOneHint? {
        let authoredSolution = Set(level.solution)
        let initial = level.initialMarkers
        let evaluation = ExactlyOneConstraintEngine.evaluate(
            state,
            level: level.definition
        )

        // A rule conflict marks every participant, including correct solution
        // markers. Only tell the player to remove a conflicting marker when that
        // marker is itself outside the unique authored solution.
        if let wrongConflict = evaluation.conflictingCoordinates
            .subtracting(authoredSolution)
            .subtracting(initial)
            .sorted()
            .first {
            return ExactlyOneHint(
                action: .remove,
                coordinate: wrongConflict,
                reason: "This pebble conflicts with another rule."
            )
        }

        if let wrong = state.markers
            .subtracting(authoredSolution)
            .subtracting(initial)
            .sorted()
            .first {
            return ExactlyOneHint(
                action: .remove,
                coordinate: wrong,
                reason: "This placement leads away from the unique solution."
            )
        }

        if let missing = level.solution.first(where: {
            !state.markers.contains($0)
        }) {
            return ExactlyOneHint(
                action: .place,
                coordinate: missing,
                reason: "A useful next placement is highlighted."
            )
        }

        return nil
    }
}

struct ExactlyOneMoveHistory: Equatable, Sendable {
    private(set) var states: [Set<BoardCoordinate>] = []

    var canUndo: Bool { states.count > 1 }

    mutating func reset(to markers: Set<BoardCoordinate>) {
        states = [markers]
    }

    mutating func record(_ markers: Set<BoardCoordinate>) {
        guard states.last != markers else { return }
        states.append(markers)
    }

    mutating func undo() -> Set<BoardCoordinate>? {
        guard states.count > 1 else { return nil }
        states.removeLast()
        return states.last
    }
}

enum ExactlyOneGameplayIntentKind: String, Equatable, Sendable {
    case place
    case remove
    case undo
    case reset
    case hintPreview = "hint_preview"
}

struct ExactlyOneGameplayIntent: Equatable, Sendable {
    let kind: ExactlyOneGameplayIntentKind
    let levelID: String
    let coordinate: BoardCoordinate?
}

// MARK: - Deterministic replay

struct ExactlyOneReplayEvent: Codable, Equatable, Sendable {
    let sequence: Int
    let kind: String
    let coordinate: BoardCoordinate?
    var timestampMilliseconds: Int? = nil
}

struct ExactlyOneReplay: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 2

    let schemaVersion: Int
    let replayID: UUID
    let appVersion: String
    let buildVersion: String
    let levelID: String
    let levelSchemaVersion: Int
    let mode: String
    let dayKey: String?
    let initialMarkers: [BoardCoordinate]
    var events: [ExactlyOneReplayEvent]
    var initialFocus: ExactlyOneFocusAttempt? = nil
    var focusResult: ExactlyOneMasteryResult? = nil
    var completedAtMilliseconds: Int? = nil
}

enum ExactlyOneReplayError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case levelMismatch(expected: String, actual: String)
    case levelSchemaMismatch(expected: Int, actual: Int)
    case malformedEvent(sequence: Int)
}

struct ExactlyOneReplayRecorder: Sendable {
    private(set) var replay: ExactlyOneReplay

    init(
        level: PrototypeLevel,
        mode: ExactlyOnePlayMode,
        dayKey: String?,
        initialMarkers: Set<BoardCoordinate>,
        appVersion: String,
        buildVersion: String,
        replayID: UUID = UUID()
    ) {
        replay = ExactlyOneReplay(
            schemaVersion: ExactlyOneReplay.currentSchemaVersion,
            replayID: replayID,
            appVersion: appVersion,
            buildVersion: buildVersion,
            levelID: level.definition.id,
            levelSchemaVersion: level.definition.schemaVersion,
            mode: mode.rawValue,
            dayKey: dayKey,
            initialMarkers: initialMarkers.sorted(),
            events: []
        )
    }

    mutating func setInitialFocus(_ attempt: ExactlyOneFocusAttempt) { replay.initialFocus = attempt }

    mutating func finishFocus(_ result: ExactlyOneMasteryResult?, at milliseconds: Int) {
        replay.focusResult = result
        replay.completedAtMilliseconds = result == nil ? nil : milliseconds
    }

    mutating func record(_ intent: ExactlyOneGameplayIntent, at milliseconds: Int? = nil) {
        guard intent.levelID == replay.levelID else { return }
        replay.events.append(
            ExactlyOneReplayEvent(
                sequence: replay.events.count,
                kind: intent.kind.rawValue,
                coordinate: intent.coordinate,
                timestampMilliseconds: milliseconds
            )
        )
    }
}

enum ExactlyOneReplayPlayer {
    static func finalState(
        replay: ExactlyOneReplay,
        level: PrototypeLevel
    ) throws -> ExactlyOneBoardState {
        guard (1...ExactlyOneReplay.currentSchemaVersion).contains(replay.schemaVersion) else {
            throw ExactlyOneReplayError.unsupportedSchemaVersion(replay.schemaVersion)
        }
        guard replay.levelID == level.definition.id else {
            throw ExactlyOneReplayError.levelMismatch(
                expected: level.definition.id,
                actual: replay.levelID
            )
        }
        guard replay.levelSchemaVersion == level.definition.schemaVersion else {
            throw ExactlyOneReplayError.levelSchemaMismatch(
                expected: level.definition.schemaVersion,
                actual: replay.levelSchemaVersion
            )
        }

        var state = ExactlyOneBoardState(
            level: level.definition,
            markers: Set(replay.initialMarkers)
        )
        var history = ExactlyOneMoveHistory()
        history.reset(to: state.markers)

        for (index, event) in replay.events.enumerated() {
            guard event.sequence == index,
                  let kind = ExactlyOneGameplayIntentKind(rawValue: event.kind) else {
                throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence)
            }

            switch kind {
            case .place:
                guard let coordinate = event.coordinate,
                      state.placeMarker(at: coordinate, level: level.definition) else {
                    throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence)
                }
                history.record(state.markers)
            case .remove:
                guard let coordinate = event.coordinate,
                      state.removeMarker(at: coordinate) else {
                    throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence)
                }
                history.record(state.markers)
            case .undo:
                guard let markers = history.undo() else {
                    throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence)
                }
                state = ExactlyOneBoardState(level: level.definition, markers: markers)
            case .reset:
                state = ExactlyOneBoardState(
                    level: level.definition,
                    markers: level.initialMarkers
                )
                history.reset(to: state.markers)
            case .hintPreview:
                break
            }
        }

        return state
    }
}

enum ExactlyOneReplayCodec {
    static func encode(_ replay: ExactlyOneReplay) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(replay)
    }

    static func decode(_ data: Data) throws -> ExactlyOneReplay {
        try JSONDecoder().decode(ExactlyOneReplay.self, from: data)
    }
}

// MARK: - Diagnostics and support

struct ExactlyOneDiagnosticBreadcrumb: Codable, Equatable, Sendable {
    let timestamp: Date
    let category: String
    let message: String
}

@MainActor
final class ExactlyOneDiagnosticsBuffer {
    private let capacity: Int
    private(set) var breadcrumbs: [ExactlyOneDiagnosticBreadcrumb] = []

    init(capacity: Int = 50) {
        self.capacity = max(1, capacity)
    }

    func add(
        _ category: String,
        _ message: String,
        at timestamp: Date = Date()
    ) {
        breadcrumbs.append(
            ExactlyOneDiagnosticBreadcrumb(
                timestamp: timestamp,
                category: category,
                message: message
            )
        )
        if breadcrumbs.count > capacity {
            breadcrumbs.removeFirst(breadcrumbs.count - capacity)
        }
    }
}

struct ExactlyOneSupportPackage: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let appVersion: String
    let buildVersion: String
    let deviceClass: String
    let osClass: String
    let levelID: String?
    let levelSchemaVersion: Int?
    let replay: ExactlyOneReplay?
    let breadcrumbs: [ExactlyOneDiagnosticBreadcrumb]
}

@MainActor
enum ExactlyOneRuntimeMetadata {
    static var appVersion: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
    }

    static var buildVersion: String {
        Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
    }

    static var deviceClass: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
    }

    static var osClass: String {
        "iOS \(UIDevice.current.systemVersion)"
    }
}

// MARK: - Analytics

enum ExactlyOneAnalyticsEventName: String, CaseIterable, Sendable {
    case focusStarted = "attempt_timer_started"
    case focusThreshold = "star_threshold"
    case masteryCompleted = "mastery_completed"
    case replay = "replay_from_results"
    case retry = "retry_attempt"
    case firstOpen = "first_open"
    case sessionStart = "session_start"
    case sessionEnd = "session_end"
    case tutorialStarted = "tutorial_started"
    case tutorialCompleted = "tutorial_completed"
    case levelStarted = "level_started"
    case levelCompleted = "level_completed"
    case levelAbandoned = "level_abandoned"
    case invalidMove = "invalid_move"
    case undo
    case reset
    case hint
    case dailyStarted = "daily_started"
    case dailyCompleted = "daily_completed"
    case chapterUnlocked = "chapter_unlocked"
    case levelSelectOpened = "level_select_opened"
    case levelSelected = "level_selected"
    case rewardOfferShown = "reward_offer_shown"
    case rewardOfferAccepted = "reward_offer_accepted"
    case rewardCompleted = "reward_completed"
    case iapStarted = "iap_started"
    case iapCompleted = "iap_completed"
    /// At launch, the saved progress could not be read and was backed up instead of being deleted.
    case saveRecovered = "save_recovered"
}

struct ExactlyOneAnalyticsEvent: Equatable, Sendable {
    let name: ExactlyOneAnalyticsEventName
    let properties: [String: String]
}

protocol ExactlyOneAnalyticsClient: AnyObject {
    func track(_ event: ExactlyOneAnalyticsEvent)
}

final class ExactlyOneNoOpAnalyticsClient: ExactlyOneAnalyticsClient {
    func track(_ event: ExactlyOneAnalyticsEvent) {}
}

final class ExactlyOneDebugAnalyticsClient: ExactlyOneAnalyticsClient {
    private let capacity: Int
    private(set) var events: [ExactlyOneAnalyticsEvent] = []

    init(capacity: Int = 200) {
        self.capacity = max(1, capacity)
    }

    func track(_ event: ExactlyOneAnalyticsEvent) {
        events.append(event)
        if events.count > capacity {
            events.removeFirst(events.count - capacity)
        }
        #if DEBUG
        print("[ExactlyOneAnalytics] \(event.name.rawValue) \(event.properties)")
        #endif
    }
}

/// Forwards Exactly One's events to GameTimeKit's analytics pipeline, which keeps a local copy and,
/// while the player leaves sharing on, sends them anonymously to the studio's PostHog project. The
/// pipeline records `first_open` and sessions itself, so the game's own versions are not forwarded.
final class ExactlyOnePipelineAnalyticsClient: ExactlyOneAnalyticsClient {
    static let pipelineOwnedEvents: Set<ExactlyOneAnalyticsEventName> = [.firstOpen, .sessionStart, .sessionEnd]

    private let pipeline: any AnalyticsClient
    private let onLevelCompleted: () -> Void

    /// `onLevelCompleted` runs once per forwarded `level_completed`, so the pipeline's
    /// `session_end.levels_completed` counts solved puzzles.
    init(pipeline: any AnalyticsClient, onLevelCompleted: @escaping () -> Void = {}) {
        self.pipeline = pipeline
        self.onLevelCompleted = onLevelCompleted
    }

    func track(_ event: ExactlyOneAnalyticsEvent) {
        guard !Self.pipelineOwnedEvents.contains(event.name) else { return }
        pipeline.track(AnalyticsEvent(name: event.name.rawValue, properties: event.properties))
        if event.name == .levelCompleted { onLevelCompleted() }
    }
}

/// The app's single analytics pipeline. Events are kept in `Application Support/ExactlyOne/events.jsonl`
/// and sent to PostHog while sharing is on (the default; Settings has the switch). A build without
/// `PostHogAPIKey` in its Info.plist sends nothing.
@MainActor
enum ExactlyOneAnalytics {
    /// Exactly One's slug in the studio's shared PostHog project.
    static let gameID = "exactly-one"
    static let schemaVersion = 1

    static let pipeline: AnalyticsPipeline = {
        let info = Bundle.main.infoDictionary ?? [:]
        let context = AnalyticsPipeline.Context(
            game: gameID,
            appVersion: ExactlyOneRuntimeMetadata.appVersion,
            build: ExactlyOneRuntimeMetadata.buildVersion,
            idiom: UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone",
            osMajor: UIDevice.current.systemVersion.split(separator: ".").first.map(String.init) ?? "?",
            language: Locale.current.language.languageCode?.identifier ?? "?",
            schemaVersion: schemaVersion
        )
        let clients: [any AnalyticsClient] = PostHogConfiguration(infoDictionary: info).map {
            [PostHogAnalyticsClient(
                configuration: $0,
                queueFileURL: PostHogAnalyticsClient.standardQueueURL(directory: "ExactlyOne")
            )]
        } ?? []
        return AnalyticsPipeline(
            store: FileEventStore(fileURL: FileEventStore.standardURL(directory: "ExactlyOne")),
            clients: clients,
            context: context,
            keyPrefix: "exactlyone.analytics",
            sharingByDefault: true,
            // Players from before analytics already recorded their first open; don't count them as new.
            predatesAnalytics: !ExactlyOneAnalyticsLifecycleStore().shouldSendFirstOpen
        )
    }()
}

@MainActor
final class ExactlyOneAnalyticsLifecycleStore {
    private enum Key {
        static let firstOpenSent = "exactlyone.analytics.firstOpenSent"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var shouldSendFirstOpen: Bool {
        !defaults.bool(forKey: Key.firstOpenSent)
    }

    func markFirstOpenSent() {
        defaults.set(true, forKey: Key.firstOpenSent)
    }
}

@MainActor
final class ExactlyOneAnalyticsTracker {
    private let client: ExactlyOneAnalyticsClient
    private let lifecycleStore: ExactlyOneAnalyticsLifecycleStore
    private var criticalKeys: Set<String> = []

    init(
        client: ExactlyOneAnalyticsClient = ExactlyOneNoOpAnalyticsClient(),
        lifecycleStore: ExactlyOneAnalyticsLifecycleStore = .init()
    ) {
        self.client = client
        self.lifecycleStore = lifecycleStore
    }

    func trackFirstOpenIfNeeded() {
        guard lifecycleStore.shouldSendFirstOpen else { return }
        track(.firstOpen, dedupeKey: "first_open")
        lifecycleStore.markFirstOpenSent()
    }

    func track(
        _ name: ExactlyOneAnalyticsEventName,
        level: PrototypeLevel? = nil,
        mode: ExactlyOnePlayMode? = nil,
        durationSeconds: TimeInterval? = nil,
        extra: [String: String] = [:],
        dedupeKey: String? = nil
    ) {
        if let dedupeKey {
            guard criticalKeys.insert(dedupeKey).inserted else { return }
        }

        var properties: [String: String] = [
            "app_version": ExactlyOneRuntimeMetadata.appVersion,
            "build_version": ExactlyOneRuntimeMetadata.buildVersion
        ]

        if let level {
            properties["level_id"] = level.definition.id
            properties["level_version"] = String(level.definition.schemaVersion)
            properties["board_size"] = String(level.definition.size)
            properties["chapter"] = String(level.chapter)
        }
        if let mode {
            properties["mode"] = mode.rawValue
        }
        if let durationSeconds {
            properties["duration_ms"] = String(Int(max(0, durationSeconds) * 1_000))
        }
        for (key, value) in extra {
            properties[key] = value
        }

        client.track(
            ExactlyOneAnalyticsEvent(name: name, properties: properties)
        )
    }

    func resetSessionDeduplication() {
        criticalKeys = criticalKeys.filter { $0 == "first_open" }
    }
}

extension ExactlyOneReplayPlayer {
    /// Recomputes scoring from timed logical input, never from animation duration.
    /// Legacy recordings remain playable but cannot establish ranked mastery.
    static func masteryResult(replay: ExactlyOneReplay, level: PrototypeLevel) throws -> ExactlyOneMasteryResult? {
        guard replay.schemaVersion == 2, var attempt = replay.initialFocus,
              attempt.tuning == level.focusTuning,
              let completedAt = replay.completedAtMilliseconds else { return nil }
        let final = try finalState(replay: replay, level: level)
        guard ExactlyOneConstraintEngine.evaluate(final, level: level.definition).isSolved else {
            throw ExactlyOneReplayError.malformedEvent(sequence: replay.events.count)
        }
        for event in replay.events {
            guard let timestamp = event.timestampMilliseconds,
                  timestamp >= attempt.timelineMilliseconds,
                  let kind = ExactlyOneGameplayIntentKind(rawValue: event.kind) else {
                throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence)
            }
            attempt.advance(to: timestamp)
            guard attempt.canPlay else { throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence) }
            switch kind {
            case .place: attempt.committedPlacement(at: timestamp)
            case .remove, .undo: attempt.reversal(at: timestamp)
            case .hintPreview: attempt.hint(at: timestamp)
            case .reset: throw ExactlyOneReplayError.malformedEvent(sequence: event.sequence)
            }
        }
        guard completedAt >= attempt.timelineMilliseconds,
              let result = attempt.solve(at: completedAt), result == replay.focusResult else {
            throw ExactlyOneReplayError.malformedEvent(sequence: replay.events.count)
        }
        return result
    }
}
