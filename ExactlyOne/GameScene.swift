import Foundation
import SpriteKit
import UIKit
import GameTimeCore
import GameTimeExperience

enum ExactlyOneCapturePreset: String, CaseIterable, Sendable {
    case simple
    case placement
    case territories
    case daily
    case solved

    static func parse(arguments: [String]) -> ExactlyOneCapturePreset? {
        guard let flag = arguments.firstIndex(of: "--exactly-one-capture"),
              arguments.indices.contains(flag + 1) else {
            return nil
        }
        return ExactlyOneCapturePreset(rawValue: arguments[flag + 1])
    }

    static var current: ExactlyOneCapturePreset? {
        parse(arguments: ProcessInfo.processInfo.arguments)
    }
}

/// Vertical layout of the board between the header and the footer. The header uses
/// fixed insets while the board scales with the screen, so on short screens (iPhone SE)
/// the header first moves up a little and then the board shrinks until both fit.
struct ExactlyOneSceneLayout: Equatable {
    static let platePadding: CGFloat = 10
    static let modeRowOffset: CGFloat = 62
    static let buttonHeight: CGFloat = 42
    private static let maximumHeaderLift: CGFloat = 20
    private static let buttonGap: CGFloat = 4

    let headerLift: CGFloat
    let focusHUDY: CGFloat
    let boardSide: CGFloat
    let boardCenterY: CGFloat
    let footerY: CGFloat
    let modeButtonWidth: CGFloat
    let controlButtonWidth: CGFloat

    init(size: CGSize) {
        footerY = max(72, size.height * 0.115)
        // Buttons are centered at fixed fractions of the width: 0.38 and 0.26 apart.
        modeButtonWidth = min(140, size.width * 0.38 - Self.buttonGap)
        controlButtonWidth = min(100, size.width * 0.26 - Self.buttonGap)

        let preferredSide = min(size.width - 36, size.height * 0.54, 470)
        let bottom = footerY + Self.modeRowOffset + Self.buttonHeight / 2 + 12
        let top = size.height - 186
        let shortfall = preferredSide + Self.platePadding - (top - bottom)
        headerLift = min(Self.maximumHeaderLift, max(0, shortfall))
        focusHUDY = size.height - 174 + headerLift

        boardSide = max(0, min(preferredSide, top + headerLift - bottom - Self.platePadding))
        let halfPlate = (boardSide + Self.platePadding) / 2
        boardCenterY = max(bottom + halfPlate, min(size.height * 0.53, top + headerLift - halfPlate))
    }
}

@MainActor
final class GameScene: SKScene {
    private enum NodeName {
        static let reset = "action:reset"
        static let undo = "action:undo"
        static let hint = "action:hint"
        static let next = "action:next"
        static let sound = "action:sound"
        static let haptics = "action:haptics"
        static let daily = "action:daily"
        static let levels = "action:levels"
        static let levelSelectClose = "action:levels-close"
        static let levelSelectPrevious = "action:levels-previous"
        static let levelSelectNext = "action:levels-next"
        static let levelTilePrefix = "level:"
        static let levelSelect = "level-select"
        static let headerSubtitle = "header-subtitle"
        static let cellPrefix = "cell:"
        static let completionBadge = "completion-badge"
    }

    private let canvasColor = SKColor.exactlyOne(hex: 0x0E1617)
    private let inkColor = SKColor.exactlyOne(hex: 0xF5F1E8)
    private let pebbleColor = SKColor.exactlyOne(hex: 0x171A1B)
    private let boardPlateColor = SKColor.exactlyOne(hex: 0x152124)
    private let warningColor = SKColor.exactlyOne(hex: 0xFF796B)
    private let hintColor = SKColor.exactlyOne(hex: 0x7AD6C3)
    private let accentColor = SKColor.exactlyOne(hex: 0x54BDD0)
    private let regionPalette: [SKColor] = [
        .exactlyOne(hex: 0xC97062),
        .exactlyOne(hex: 0xD79A59),
        .exactlyOne(hex: 0xCEB453),
        .exactlyOne(hex: 0x68AA82),
        .exactlyOne(hex: 0x58A9AB),
        .exactlyOne(hex: 0x648FC4),
        .exactlyOne(hex: 0x826CB8),
        .exactlyOne(hex: 0xAE6C92),
        .exactlyOne(hex: 0x9C8F7A)
    ]

    private let levels = PrototypeLevels.production
    private let chapters = PrototypeLevels.productionChapters
    private static let levelsPerSelectPage = 20
    private let tutorialStore = ExactlyOneTutorialCompletionStore()
    private lazy var tutorialSession = ExactlyOneTutorialSession(
        isActive: !tutorialStore.isComplete
    )
    private var emittedTutorialEvents: [ExactlyOneTutorialEvent] = []

    private let feedbackPreferences = ExactlyOneFeedbackPreferenceStore()
    private lazy var feedback = ExactlyOneFeedbackEngine(preferences: feedbackPreferences)

    private let progressStore = ExactlyOneProgressStore()
    private var hasReportedSaveRecovery = false
    private lazy var progress = capturePreset == nil
        ? progressStore.load(levels: levels)
        : ExactlyOneSaveState.fresh(levels: levels)
    private var playMode: ExactlyOnePlayMode = .progression
    private var dailyChallengeDayKey: String?
    private var focus = ExactlyOneFocusAttempt(tuning: .initial(size: 6))
    private var focusOrigin: TimeInterval = 0
    private var lastFocusSecond = -1
    private var newPersonalBest = false
    private var inputLocked = false
    private var levelStartedAt: TimeInterval = 0

    private var moveHistory = ExactlyOneMoveHistory()
    private var activeHint: ExactlyOneHint?
    private var emittedGameplayIntents: [ExactlyOneGameplayIntent] = []

    private let diagnostics = ExactlyOneDiagnosticsBuffer()
    private var replayRecorder: ExactlyOneReplayRecorder?
    private var lastCompletedReplay: ExactlyOneReplay?

    /// Set before the scene is presented; capture runs keep the in-memory debug client so nothing is sent.
    var analyticsClient: ExactlyOneAnalyticsClient = ExactlyOneDebugAnalyticsClient()
    private lazy var analytics = ExactlyOneAnalyticsTracker(client: analyticsClient)
    private var analyticsSessionStartedAt: TimeInterval?
    private var analyticsAttemptID = UUID()
    private var hasActiveAnalyticsLevel = false

    private var levelIndex = 0
    private var levelSelectPage: Int?
    private var levelSelectPausedAt: TimeInterval?
    /// Set when the last completion opened a chapter; the results card then
    /// offers to jump straight into it.
    private var openedChapter: ExactlyOneChapter?
    private var notice: (text: String, until: TimeInterval)?
    private var boardState: ExactlyOneBoardState?
    private var latestEvaluation = BoardEvaluation(violations: [], isSolved: false)
    private var isLevelComplete = false
    private var hasPresentedScene = false
    private let capturePreset = ExactlyOneCapturePreset.current

    private var tutorialLevelCount: Int {
        min(5, levels.count)
    }

    private var currentLevel: PrototypeLevel {
        levels[levelIndex]
    }

    private var uptime: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private var todayDayKey: String {
        ExactlyOneUTCDate.dayKey(for: Date())
    }

    private var activeDailyDayKey: String {
        dailyChallengeDayKey ?? todayDayKey
    }

    override func didMove(to view: SKView) {
        backgroundColor = canvasColor
        view.ignoresSiblingOrder = true

        if let capturePreset {
            applyCapturePreset(capturePreset)
        } else {
            beginAnalyticsSessionIfNeeded()
            beginGameCenterIfNeeded()
            unlockEarnedChaptersOnLaunch()
            if boardState == nil {
                restoreSavedSession()
            } else {
                renderScene()
            }
            reportSaveRecoveryIfNeeded()
        }
        hasPresentedScene = true
    }

    override func willMove(from view: SKView) {
        trackCurrentLevelAbandonIfNeeded(reason: "scene_exit")

        if let startedAt = analyticsSessionStartedAt {
            analytics.track(
                .sessionEnd,
                durationSeconds: max(0, uptime - startedAt),
                dedupeKey: "session_end"
            )
            analyticsSessionStartedAt = nil
        }
        super.willMove(from: view)
    }

    override func didChangeSize(_ oldSize: CGSize) {
        guard hasPresentedScene else { return }
        renderScene()
    }

    override func update(_ currentTime: TimeInterval) {
        if let notice, uptime >= notice.until {
            self.notice = nil
            renderScene()
        }
        guard levelSelectPage == nil else { return }
        updateFocus()
        guard playMode == .progression,
              tutorialSession.isActive,
              levelIndex < tutorialLevelCount,
              !isLevelComplete else {
            return
        }

        let events = tutorialSession.assistanceDue(
            levelID: currentLevel.definition.id,
            now: uptime
        )
        guard !events.isEmpty else { return }

        emitTutorialEvents(events)
        renderScene()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !inputLocked, capturePreset == nil, let location = touches.first?.location(in: self) else { return }
        updateFocus()
        let hitNodes = nodes(at: location)

        if levelSelectPage != nil {
            handleLevelSelectTouch(hitNodes)
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.levels }) {
            openLevelSelect()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.sound }) {
            toggleSound()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.haptics }) {
            toggleHaptics()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.daily }) {
            toggleDailyChallenge()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.undo }) {
            undoCurrentMove()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.hint }) {
            previewHint()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.reset }) {
            resetCurrentLevel()
            return
        }

        if hitNodes.contains(where: { $0.name == NodeName.next }) {
            advanceLevel()
            return
        }

        guard !isLevelComplete, focus.canPlay,
              let coordinate = hitNodes.compactMap({ coordinate(from: $0.name) }).first,
              var state = boardState else {
            return
        }

        // Pre-filled pebbles are part of the puzzle; its unique-solution
        // guarantee only holds while they stay on the board.
        if currentLevel.initialMarkers.contains(coordinate) {
            feedback.play(.invalid)
            return
        }

        let markerWasPresent = state.markers.contains(coordinate)
        let changed = state.toggleMarker(
            at: coordinate,
            level: currentLevel.definition
        )
        guard changed else { return }

        if markerWasPresent { focus.reversal(at: focusTime) }
        else {
            let wasInspecting = focus.phase == .inspecting
            focus.committedPlacement(at: focusTime)
            if wasInspecting { analytics.track(.focusStarted, level: currentLevel, mode: playMode) }
        }
        boardState = state
        moveHistory.record(state.markers)
        activeHint = nil
        latestEvaluation = ExactlyOneConstraintEngine.evaluate(
            state,
            level: currentLevel.definition
        )
        persistActiveSession(state)
        recordGameplayIntent(
            kind: markerWasPresent ? .remove : .place,
            coordinate: coordinate
        )

        let placedMarker = !markerWasPresent && state.markers.contains(coordinate)
        let invalidPlacement = placedMarker
            && latestEvaluation.conflictingCoordinates.contains(coordinate)

        if invalidPlacement {
            analytics.track(
                .invalidMove,
                level: currentLevel,
                mode: playMode,
                durationSeconds: max(0, uptime - levelStartedAt)
            )
        }

        if playMode == .progression,
           tutorialSession.isActive,
           levelIndex < tutorialLevelCount {
            emitTutorialEvents(
                tutorialSession.recordInteraction(
                    isValid: !invalidPlacement,
                    levelID: currentLevel.definition.id,
                    now: uptime
                )
            )
        }

        if playMode == .progression,
           latestEvaluation.isSolved,
           levelIndex == tutorialLevelCount - 1,
           tutorialSession.isActive {
            tutorialStore.markComplete()
            emitTutorialEvents(
                tutorialSession.complete(levelID: currentLevel.definition.id)
            )
        }

        renderScene()

        if markerWasPresent {
            feedback.play(.removal)
        } else if invalidPlacement {
            feedback.play(.invalid)
            animateConflict(at: coordinate)
        } else {
            feedback.play(.placement)
            animatePlacement(at: coordinate)
        }

        if latestEvaluation.isSolved, focus.solve(at: focusTime) != nil {
            isLevelComplete = true
            recordCompletion()
            lastCompletedReplay = replayRecorder?.replay
            diagnostics.add("level", "completed:\(currentLevel.definition.id)")
            let isMilestone = playMode == .daily
                || openedChapter != nil
                || (levelIndex + 1).isMultiple(of: 5)
            feedback.play(isMilestone ? .milestone : .solved)
            presentCompletion()
        }
    }

    private func applyCapturePreset(_ preset: ExactlyOneCapturePreset) {
        guard !levels.isEmpty else {
            preconditionFailure("Exactly One capture requires at least one validated bundled level")
        }

        // Capture mode is deterministic, offline, and side-effect free: no analytics,
        // persistence, ads, Game Center auth, or debug chrome.
        tutorialSession = ExactlyOneTutorialSession(isActive: false)
        // Mid-game state: a fresh save has only puzzle 1 unlocked, which would
        // turn the solved card's "Next puzzle" into "Levels".
        progress.unlockedLevelIDs = levels.filter { $0.chapter == 1 }.map(\.definition.id)
        playMode = preset == .daily ? .daily : .progression
        dailyChallengeDayKey = preset == .daily ? "2026-09-19" : nil
        if preset == .daily {
            progress.streak = ExactlyOneStreakState(
                currentCount: 5,
                longestCount: 8,
                lastCompletedDayKey: "2026-09-18"
            )
        }

        let standard = Array(levels.indices.dropFirst(tutorialLevelCount))
        func firstIndex(size: Int, offset: Int = 0) -> Int? {
            Array(standard.filter { levels[$0].definition.size == size }.dropFirst(offset)).first
        }

        let index: Int
        switch preset {
        case .simple:
            index = firstIndex(size: 6) ?? min(tutorialLevelCount, levels.count - 1)
        case .placement:
            index = firstIndex(size: 6, offset: 3) ?? firstIndex(size: 6) ?? 0
        case .territories:
            index = firstIndex(size: 9) ?? standard.last ?? 0
        case .daily:
            index = firstIndex(size: 7) ?? standard.first ?? 0
        case .solved:
            index = firstIndex(size: 8) ?? standard.last ?? 0
        }

        levelIndex = index
        let level = currentLevel
        let orderedSolution = level.solution.sorted()
        let markers: Set<BoardCoordinate>
        switch preset {
        case .simple:
            markers = Set(orderedSolution.dropLast(min(2, orderedSolution.count)))
        case .placement:
            markers = Set(orderedSolution.enumerated().compactMap { pair in
                pair.offset.isMultiple(of: 2) ? pair.element : nil
            })
        case .territories:
            markers = Set(orderedSolution.prefix(max(3, orderedSolution.count / 3)))
        case .daily:
            markers = Set(orderedSolution.prefix(max(3, orderedSolution.count / 2)))
        case .solved:
            markers = Set(orderedSolution)
        }

        let state = ExactlyOneBoardState(level: level.definition, markers: markers)
        boardState = state
        moveHistory.reset(to: state.markers)
        activeHint = nil
        latestEvaluation = ExactlyOneConstraintEngine.evaluate(state, level: level.definition)
        isLevelComplete = preset == .solved
        levelStartedAt = uptime
        // Fixed Focus Clock readings, so the HUD and results card appear in
        // screenshots without depending on how fast the simulator launches.
        focus = ExactlyOneFocusAttempt(tuning: level.focusTuning)
        focus.committedPlacement(at: 0)
        switch preset {
        case .simple: focus.advance(to: 9_000)
        case .placement: focus.advance(to: 14_000)
        case .territories: focus.advance(to: 38_000)
        case .daily: focus.advance(to: 21_000)
        case .solved:
            focus.solve(at: max(1_000, focus.tuning.threeStarTime * 4 / 5))
            newPersonalBest = true
        }
        replayRecorder = nil
        hasActiveAnalyticsLevel = false
        renderScene()

        if preset == .solved {
            presentCompletion()
        }
    }

    private func restoreSavedSession() {
        guard !levels.isEmpty else {
            preconditionFailure("Exactly One requires at least one validated bundled level")
        }

        if let session = progress.session(for: progress.lastPlayMode),
           let index = levels.firstIndex(where: {
               $0.definition.id == session.levelID
           }) {
            playMode = session.mode
            dailyChallengeDayKey = session.mode == .daily
                ? (session.dayKey ?? todayDayKey)
                : nil
            diagnostics.add("save", "restored:\(session.levelID)")
            loadLevel(
                at: index,
                restoring: Set(session.markers)
            )
            return
        }

        playMode = .progression
        dailyChallengeDayKey = nil
        let currentID = progress.currentLevelID
        let index = levels.firstIndex(where: {
            $0.definition.id == currentID
        }) ?? 0
        loadLevel(at: index)
    }

    private func loadLevel(
        at index: Int,
        restoring restoredMarkers: Set<BoardCoordinate>? = nil
    ) {
        guard !levels.isEmpty else {
            preconditionFailure("Exactly One requires at least one validated bundled level")
        }

        levelIndex = max(0, min(index, levels.count - 1))
        openedChapter = nil
        let level = currentLevel
        let savedFocus = progress.session(for: playMode)?.focusAttempt
        focus = restoredMarkers == nil ? ExactlyOneFocusAttempt(tuning: level.focusTuning)
            : (savedFocus?.tuning == level.focusTuning ? savedFocus! : ExactlyOneFocusAttempt(tuning: level.focusTuning))
        if restoredMarkers != nil { focus.markRestored() }
        focusOrigin = uptime - Double(focus.timelineMilliseconds) / 1_000
        newPersonalBest = false
        lastFocusSecond = -1
        let markers = restoredMarkers ?? level.initialMarkers
        let state = ExactlyOneBoardState(
            level: level.definition,
            markers: markers
        )
        boardState = state
        moveHistory.reset(to: state.markers)
        activeHint = nil
        latestEvaluation = ExactlyOneConstraintEngine.evaluate(
            state,
            level: level.definition
        )
        isLevelComplete = false
        levelStartedAt = uptime
        replayRecorder = ExactlyOneReplayRecorder(
            level: level,
            mode: playMode,
            dayKey: playMode == .daily ? activeDailyDayKey : nil,
            initialMarkers: state.markers,
            appVersion: ExactlyOneRuntimeMetadata.appVersion,
            buildVersion: ExactlyOneRuntimeMetadata.buildVersion
        )
        replayRecorder?.setInitialFocus(focus)
        diagnostics.add("level", "loaded:\(level.definition.id)")

        analyticsAttemptID = UUID()
        hasActiveAnalyticsLevel = true
        analytics.track(
            .levelStarted,
            level: level,
            mode: playMode,
            extra: ["restored": restoredMarkers == nil ? "false" : "true"],
            dedupeKey: "level_started:\(analyticsAttemptID.uuidString)"
        )
        if playMode == .daily {
            analytics.track(
                .dailyStarted,
                level: level,
                mode: playMode,
                extra: ["day_key": activeDailyDayKey],
                dedupeKey: "daily_started:\(activeDailyDayKey)"
            )
        }

        if playMode == .progression {
            progress.currentLevelID = level.definition.id
        }
        persistActiveSession(state)

        if playMode == .progression,
           tutorialSession.isActive,
           levelIndex < tutorialLevelCount {
            emitTutorialEvents(
                tutorialSession.beginLevel(
                    index: levelIndex,
                    levelID: level.definition.id,
                    now: uptime
                )
            )
        }
        renderScene()
        childNode(withName: "board")?.run(GameTimeMotion.levelEnter(reduceMotion: UIAccessibility.isReduceMotionEnabled))

        if restoredMarkers != nil && latestEvaluation.isSolved {
            recognizeRestoredSolvedLevel()
        }
    }

    private func persistActiveSession(_ state: ExactlyOneBoardState) {
        guard capturePreset == nil else { return }
        progress.setSession(
            ExactlyOneSavedSession(
                mode: playMode,
                levelID: currentLevel.definition.id,
                dayKey: playMode == .daily ? activeDailyDayKey : nil,
                markers: state.markers.sorted(),
                focusAttempt: focus
            )
        )
        progressStore.save(progress)
    }

    private func recognizeRestoredSolvedLevel() {
        guard !isLevelComplete, latestEvaluation.isSolved else { return }

        isLevelComplete = true

        if playMode == .progression,
           levelIndex == tutorialLevelCount - 1,
           tutorialSession.isActive {
            tutorialStore.markComplete()
            emitTutorialEvents(
                tutorialSession.complete(levelID: currentLevel.definition.id)
            )
        }

        recordCompletion(restored: true)
        lastCompletedReplay = replayRecorder?.replay
        diagnostics.add("level", "restored_completed:\(currentLevel.definition.id)")
        presentCompletion()
    }

    private func undoCurrentMove() {
        updateFocus()
        guard !isLevelComplete, focus.canPlay,
              let previousMarkers = moveHistory.undo() else {
            return
        }

        let restored = ExactlyOneBoardState(
            level: currentLevel.definition,
            markers: previousMarkers
        )
        focus.reversal(at: focusTime)
        boardState = restored
        activeHint = nil
        latestEvaluation = ExactlyOneConstraintEngine.evaluate(
            restored,
            level: currentLevel.definition
        )
        persistActiveSession(restored)
        recordGameplayIntent(kind: .undo)
        analytics.track(
            .undo,
            level: currentLevel,
            mode: playMode,
            durationSeconds: max(0, uptime - levelStartedAt)
        )
        feedback.play(.undo)
        renderScene()
    }

    private func previewHint() {
        updateFocus()
        guard !isLevelComplete, focus.canPlay,
              let state = boardState,
              let hint = ExactlyOneHintEngine.nextHint(
                level: currentLevel,
                state: state
              ) else {
            return
        }

        focus.hint(at: focusTime)
        activeHint = hint
        persistActiveSession(state)
        recordGameplayIntent(
            kind: .hintPreview,
            coordinate: hint.coordinate
        )
        analytics.track(
            .hint,
            level: currentLevel,
            mode: playMode,
            durationSeconds: max(0, uptime - levelStartedAt),
            extra: ["hint_action": hint.action.rawValue]
        )
        feedback.play(.hint)
        renderScene()
    }

    private func resetCurrentLevel() {
        guard !inputLocked else { return }
        analytics.track(isLevelComplete ? .replay : .retry, level: currentLevel, mode: playMode)
        trackCurrentLevelAbandonIfNeeded(reason: "retry")
        loadLevel(at: levelIndex)
    }

    private func recordCompletion(restored: Bool = false) {
        let result = restored ? nil : focus.result
        let elapsed = result.flatMap { $0.isRanked ? Double($0.elapsedMilliseconds) / 1_000 : nil }
        replayRecorder?.finishFocus(result, at: focus.timelineMilliseconds)
        if let result {
            var levelProgress = progress.levelProgress[currentLevel.definition.id] ?? ExactlyOneLevelProgress()
            var mastery = levelProgress.mastery ?? ExactlyOnePersonalMastery()
            newPersonalBest = mastery.record(result)
            levelProgress.mastery = mastery
            progress.levelProgress[currentLevel.definition.id] = levelProgress
            analytics.track(.masteryCompleted, level: currentLevel, mode: playMode, extra: [
                "stars": String(result.stars), "score": String(result.score),
                "clean_solve": String(result.cleanSolve), "hints": String(result.hintsUsed),
                "ranked": String(result.isRanked),
                "personal_best": String(newPersonalBest), "scoring_version": "1"
            ])
        }
        let levelID = currentLevel.definition.id
        let gameCenter = ExactlyOneGameCenterService.shared

        let opened = progress.unlockEarnedChapters(levels: levels, chapters: chapters)
        for chapter in opened {
            announceChapterUnlock(chapter)
        }
        openedChapter = playMode == .progression ? opened.last : nil

        analytics.track(
            .levelCompleted,
            level: currentLevel,
            mode: playMode,
            durationSeconds: elapsed,
            dedupeKey: "level_completed:\(analyticsAttemptID.uuidString)"
        )
        hasActiveAnalyticsLevel = false
        gameCenter.report(.firstSolve)

        switch playMode {
        case .progression:
            // The next puzzle in the same chapter always unlocks; the first
            // puzzle of the next chapter only once its star gate is met.
            let next = levels.indices.contains(levelIndex + 1) ? levels[levelIndex + 1] : nil
            let nextLevelID = next.flatMap { next in
                next.chapter == currentLevel.chapter
                    || progress.unlockedLevelIDs.contains(next.definition.id)
                    ? next.definition.id
                    : nil
            }
            if let next, nextLevelID == nil,
               let chapter = self.chapter(numbered: next.chapter),
               case .locked(let earned, let required) = ExactlyOneChapterGate.status(
                   of: chapter,
                   levels: levels,
                   progress: progress
               ) {
                showNotice(
                    "Chapter \(chapter.number) opens at \(required)★  ·  You have \(earned)★",
                    seconds: 12
                )
            }
            progress.recordProgressionCompletion(
                levelID: levelID,
                nextLevelID: nextLevelID,
                durationSeconds: elapsed,
                dayKey: todayDayKey
            )
            if levelIndex == tutorialLevelCount - 1 {
                gameCenter.report(.tutorialComplete)
            }
            if let firstOfChapterTwo = chapterIndices(2).first,
               progress.unlockedLevelIDs.contains(levels[firstOfChapterTwo].definition.id) {
                gameCenter.report(.chapterTwoOpen)
            }
            if currentLevel.chapter == 2 && isLastInChapter {
                gameCenter.report(.chapterTwoComplete)
            }
        case .daily:
            analytics.track(
                .dailyCompleted,
                level: currentLevel,
                mode: playMode,
                durationSeconds: elapsed,
                extra: ["day_key": activeDailyDayKey],
                dedupeKey: "daily_completed:\(activeDailyDayKey)"
            )
            progress.recordDailyCompletion(
                levelID: levelID,
                durationSeconds: elapsed,
                dayKey: activeDailyDayKey
            )
            if let result, activeDailyDayKey == todayDayKey {
                gameCenter.submitDailySolve(result: result)
            }
            gameCenter.report(.firstDaily)
            if progress.streak.currentCount >= 7 {
                gameCenter.report(.streakSeven)
            }
        }

        progressStore.save(progress)
    }

    private func advanceLevel() {
        if playMode == .daily {
            resumeProgression()
            return
        }

        if let openedChapter,
           let first = chapterIndices(openedChapter.number).first {
            loadLevel(at: first)
            return
        }

        let nextIndex = levelIndex + 1
        if nextIndex < levels.count {
            guard progress.unlockedLevelIDs.contains(levels[nextIndex].definition.id) else {
                openLevelSelect()
                return
            }
            loadLevel(at: nextIndex)
        } else {
            progress.currentLevelID = levels.first?.definition.id
            progressStore.save(progress)
            loadLevel(at: 0)
        }
    }

    private func toggleDailyChallenge() {
        guard !tutorialSession.isActive || playMode == .daily else { return }

        if playMode == .daily {
            resumeProgression()
            return
        }

        // The pool is a prefix of `levels`, so its indices are catalog indices.
        guard let dailyIndex = ExactlyOneDailyChallenge.levelIndex(
            for: Date(),
            in: ExactlyOneDailyChallenge.pool(from: levels),
            excludingFirst: tutorialLevelCount
        ) else {
            return
        }

        if !isLevelComplete, let state = boardState {
            persistActiveSession(state)
        }
        trackCurrentLevelAbandonIfNeeded(reason: "daily_switch")
        playMode = .daily
        dailyChallengeDayKey = todayDayKey

        if let session = progress.dailySession,
           session.dayKey == todayDayKey,
           session.levelID == levels[dailyIndex].definition.id {
            loadLevel(at: dailyIndex, restoring: Set(session.markers))
        } else {
            loadLevel(at: dailyIndex)
        }
    }

    private func resumeProgression() {
        if !isLevelComplete, let state = boardState {
            persistActiveSession(state)
        }
        trackCurrentLevelAbandonIfNeeded(reason: "progression_resume")
        playMode = .progression
        dailyChallengeDayKey = nil

        if let session = progress.progressionSession,
           let targetIndex = levels.firstIndex(where: {
               $0.definition.id == session.levelID
           }) {
            loadLevel(at: targetIndex, restoring: Set(session.markers))
            return
        }

        let targetID = progress.currentLevelID
        let targetIndex = levels.firstIndex(where: {
            $0.definition.id == targetID
        }) ?? 0
        loadLevel(at: targetIndex)
    }

    private func toggleSound() {
        let nextValue = !feedbackPreferences.current.soundEnabled
        feedbackPreferences.setSoundEnabled(nextValue)
        if nextValue {
            feedback.play(.placement)
        }
        renderScene()
    }

    private func toggleHaptics() {
        let nextValue = !feedbackPreferences.current.hapticsEnabled
        feedbackPreferences.setHapticsEnabled(nextValue)
        if nextValue {
            feedback.play(.placement)
        }
        renderScene()
    }

    private var layout: ExactlyOneSceneLayout { ExactlyOneSceneLayout(size: size) }

    private func renderScene() {
        guard let state = boardState else { return }

        removeAllChildren()
        backgroundColor = canvasColor
        addBackdrop()

        addHeader()

        let boardSide = layout.boardSide
        let boardCenter = CGPoint(x: size.width / 2, y: layout.boardCenterY)
        let board = makeBoard(
            side: boardSide,
            state: state
        )
        board.position = boardCenter
        addChild(board)

        addFooter()
        addFocusHUD()
        if isLevelComplete { addCompletionBadge(animated: false) }
        addLevelSelect()
    }

    private var focusTime: Int {
        Int(min(86_400_000, max(0, (uptime - focusOrigin) * 1_000)))
    }

    private func updateFocus() {
        guard capturePreset == nil, boardState != nil, !isLevelComplete,
              levelSelectPage == nil else { return }
        let oldStars = focus.stars
        focus.advance(to: focusTime)
        if focus.stars != oldStars {
            analytics.track(.focusThreshold, level: currentLevel, mode: playMode,
                            extra: ["stars": String(focus.stars)])
        }
        if lastFocusSecond != focus.elapsedMilliseconds / 1_000 {
            lastFocusSecond = focus.elapsedMilliseconds / 1_000
            childNode(withName: "focusHUD")?.removeFromParent()
            addFocusHUD()
            if let state = boardState { persistActiveSession(state) }
        }
    }

    private func addFocusHUD() {
        let label = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        label.name = "focusHUD"
        label.text = focus.phase == .inspecting ? "★★★  ·  Place a pebble to start" :
            "\(String(repeating: "★", count: focus.stars))\(String(repeating: "☆", count: 3 - focus.stars))  ·  \(focus.elapsedMilliseconds / 1_000)s"
        label.fontSize = min(18, size.width * 0.045)
        label.fontColor = inkColor
        label.position = CGPoint(x: size.width / 2, y: layout.focusHUDY)
        label.isAccessibilityElement = true
        label.accessibilityLabel = label.text
        addChild(label)
    }

    private func addBackdrop() {
        let haze: [(CGPoint, CGFloat, SKColor)] = [
            (CGPoint(x: size.width * 0.10, y: size.height * 0.88), size.width * 0.78, SKColor.exactlyOne(hex: 0x18342F)),
            (CGPoint(x: size.width * 0.94, y: size.height * 0.66), size.width * 0.70, SKColor.exactlyOne(hex: 0x173044)),
            (CGPoint(x: size.width * 0.50, y: size.height * 0.18), size.width * 0.85, SKColor.exactlyOne(hex: 0x2A241B))
        ]

        for (position, diameter, color) in haze {
            let glow = SKShapeNode(ellipseOf: CGSize(width: diameter, height: diameter))
            glow.position = position
            glow.fillColor = color.withAlphaComponent(0.23)
            glow.strokeColor = .clear
            glow.zPosition = -100
            addChild(glow)
        }
    }

    private func addHeader() {
        let eyebrow = SKLabelNode(fontNamed: "AvenirNext-Medium")
        if playMode == .daily {
            eyebrow.text = "DAILY  ·  \(activeDailyDayKey)"
        } else if tutorialSession.isActive && levelIndex < tutorialLevelCount {
            eyebrow.text = "LEARN BY PLAYING  ·  \(levelIndex + 1) / \(tutorialLevelCount)"
        } else {
            let indices = chapterIndices(currentLevel.chapter)
            let position = levelIndex - (indices.first ?? 0) + 1
            eyebrow.text = "CHAPTER \(currentLevel.chapter)  ·  PUZZLE \(position) / \(indices.count)"
        }
        eyebrow.fontSize = 12
        eyebrow.fontColor = inkColor.withAlphaComponent(0.46)
        eyebrow.horizontalAlignmentMode = .center
        eyebrow.position = CGPoint(x: size.width / 2, y: size.height - 78 + layout.headerLift)
        addChild(eyebrow)

        let copy = headerCopy

        let title = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        title.text = copy.title
        title.fontSize = min(21, size.width * 0.052)
        title.fontColor = inkColor
        title.horizontalAlignmentMode = .center
        title.position = CGPoint(x: size.width / 2, y: size.height - 112 + layout.headerLift)
        addChild(title)

        let activeNotice = notice.flatMap { uptime < $0.until ? $0.text : nil }
        let subtitle = SKLabelNode(fontNamed: "AvenirNext-Regular")
        subtitle.name = NodeName.headerSubtitle
        subtitle.text = activeNotice ?? copy.subtitle
        subtitle.fontSize = 13
        subtitle.fontColor = activeNotice == nil ? inkColor.withAlphaComponent(0.58) : hintColor
        subtitle.horizontalAlignmentMode = .center
        subtitle.position = CGPoint(x: size.width / 2, y: size.height - 140 + layout.headerLift)
        addChild(subtitle)
    }

    private var headerCopy: (title: String, subtitle: String) {
        if let activeHint {
            let action = activeHint.action == .place ? "Place" : "Remove"
            return ("Hint: \(action.lowercased()) the marked pebble", activeHint.reason)
        }

        if playMode == .daily {
            let count = progress.streak.displayedCount(todayDayKey: todayDayKey)
            let streakCopy = count > 0
                ? "Current streak: \(count). One missed day is forgiven."
                : "Solve once today to start your streak."
            return ("Today’s puzzle", streakCopy)
        }

        guard tutorialSession.isActive && levelIndex < tutorialLevelCount else {
            return (
                "One pebble in every territory",
                "One per row  ·  One per column  ·  No touching"
            )
        }

        switch levelIndex {
        case 0:
            return ("Place the last pebble", "Finish this nearly-complete board.")
        case 1:
            return ("One per row. One per column.", "Keep every row and column unique.")
        case 2:
            return ("One in every territory", "Each colored territory gets one pebble.")
        case 3:
            return ("Pebbles can’t touch", "Leave at least one cell between neighbors.")
        default:
            return ("You’ve got it", "Use all four rules together.")
        }
    }

    private func makeBoard(
        side: CGFloat,
        state: ExactlyOneBoardState
    ) -> SKNode {
        let container = SKNode()
        container.name = "board"

        let shadow = SKShapeNode(
            rectOf: CGSize(width: side + 10, height: side + 10),
            cornerRadius: 24
        )
        shadow.fillColor = SKColor.black.withAlphaComponent(0.42)
        shadow.strokeColor = .clear
        shadow.position = CGPoint(x: 0, y: -7)
        shadow.zPosition = -3
        container.addChild(shadow)

        let plate = SKShapeNode(
            rectOf: CGSize(width: side + 10, height: side + 10),
            cornerRadius: 24
        )
        plate.fillColor = boardPlateColor.withAlphaComponent(0.98)
        plate.strokeColor = SKColor.white.withAlphaComponent(0.10)
        plate.lineWidth = 1
        plate.zPosition = -2
        container.addChild(plate)

        let dimension = currentLevel.definition.size
        let cellSide = side / CGFloat(dimension)
        let visualCellSide = max(8, cellSide - 4.0)
        let half = CGFloat(dimension - 1) / 2
        let conflicts = latestEvaluation.conflictingCoordinates

        for row in 0..<dimension {
            for column in 0..<dimension {
                let coordinate = BoardCoordinate(row: row, column: column)
                let regionID = currentLevel.definition.regionID(at: coordinate) ?? 0
                let position = boardPosition(
                    for: coordinate,
                    cellSide: cellSide,
                    half: half
                )

                let cellShadow = SKShapeNode(
                    rectOf: CGSize(width: visualCellSide, height: visualCellSide),
                    cornerRadius: max(6, cellSide * 0.14)
                )
                cellShadow.position = CGPoint(x: position.x, y: position.y - 3)
                cellShadow.fillColor = SKColor.black.withAlphaComponent(0.30)
                cellShadow.strokeColor = .clear
                cellShadow.zPosition = -0.2
                container.addChild(cellShadow)

                let cell = SKShapeNode(
                    rectOf: CGSize(width: visualCellSide, height: visualCellSide),
                    cornerRadius: max(6, cellSide * 0.14)
                )
                cell.name = cellName(for: coordinate)
                cell.position = position
                cell.fillColor = regionPalette[regionID % regionPalette.count]
                    .withAlphaComponent(0.96)
                cell.strokeColor = SKColor.white.withAlphaComponent(0.13)
                cell.lineWidth = 1.2
                cell.zPosition = 0
                container.addChild(cell)

                let sheen = SKShapeNode(
                    rectOf: CGSize(width: visualCellSide * 0.78, height: 1.2),
                    cornerRadius: 0.6
                )
                sheen.position = CGPoint(
                    x: position.x,
                    y: position.y + visualCellSide * 0.34
                )
                sheen.fillColor = SKColor.white.withAlphaComponent(0.13)
                sheen.strokeColor = .clear
                sheen.zPosition = 0.5
                container.addChild(sheen)

                if state.markers.contains(coordinate) {
                    let pebble = makePebble(
                        diameter: cellSide * 0.54,
                        isConflicting: conflicts.contains(coordinate)
                    )
                    pebble.name = cellName(for: coordinate)
                    pebble.position = position
                    pebble.zPosition = 3
                    container.addChild(pebble)
                }
            }
        }

        addTutorialGuidance(
            to: container,
            side: side,
            cellSide: cellSide,
            half: half,
            state: state
        )
        addHintGuidance(
            to: container,
            side: side,
            cellSide: cellSide,
            half: half
        )

        return container
    }

    private func addTutorialGuidance(
        to board: SKNode,
        side: CGFloat,
        cellSide: CGFloat,
        half: CGFloat,
        state: ExactlyOneBoardState
    ) {
        guard activeHint == nil,
              playMode == .progression,
              tutorialSession.isActive,
              levelIndex < tutorialLevelCount,
              tutorialSession.currentAssistance != .none,
              let target = currentLevel.solution.first(where: {
                  !state.markers.contains($0)
              }) else {
            return
        }

        let targetPosition = boardPosition(
            for: target,
            cellSide: cellSide,
            half: half
        )

        let ring = SKShapeNode(
            ellipseOf: CGSize(width: cellSide * 0.76, height: cellSide * 0.76)
        )
        ring.position = targetPosition
        ring.fillColor = .clear
        ring.strokeColor = SKColor.white.withAlphaComponent(0.96)
        ring.lineWidth = tutorialSession.currentAssistance == .strong ? 4 : 2.5
        ring.glowWidth = tutorialSession.currentAssistance == .strong ? 3 : 1
        ring.zPosition = 8
        board.addChild(ring)

        if UIAccessibility.isReduceMotionEnabled {
            ring.alpha = 0.82
        } else {
            ring.run(
                .repeatForever(
                    .sequence([
                        .group([
                            .scale(to: 1.16, duration: 0.55),
                            .fadeAlpha(to: 0.40, duration: 0.55)
                        ]),
                        .group([
                            .scale(to: 1.0, duration: 0.55),
                            .fadeAlpha(to: 1.0, duration: 0.55)
                        ])
                    ])
                )
            )
        }

        guard tutorialSession.currentAssistance >= .contextual else { return }

        let callout = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        callout.text = tutorialGuidanceText
        callout.fontSize = 13
        callout.fontColor = inkColor.withAlphaComponent(0.82)
        callout.horizontalAlignmentMode = .center
        callout.verticalAlignmentMode = .center
        callout.position = CGPoint(x: 0, y: -side / 2 - 28)
        callout.zPosition = 10
        board.addChild(callout)

        if tutorialSession.currentAssistance == .strong {
            let pointer = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
            pointer.text = "↓"
            pointer.fontSize = 24
            pointer.fontColor = inkColor.withAlphaComponent(0.78)
            pointer.position = CGPoint(
                x: targetPosition.x,
                y: targetPosition.y + cellSide * 0.48
            )
            pointer.zPosition = 9
            board.addChild(pointer)
        }
    }

    private func addHintGuidance(
        to board: SKNode,
        side: CGFloat,
        cellSide: CGFloat,
        half: CGFloat
    ) {
        guard let activeHint else { return }

        let targetPosition = boardPosition(
            for: activeHint.coordinate,
            cellSide: cellSide,
            half: half
        )

        let ring = SKShapeNode(
            ellipseOf: CGSize(width: cellSide * 0.80, height: cellSide * 0.80)
        )
        ring.position = targetPosition
        ring.fillColor = .clear
        ring.strokeColor = hintColor
        ring.lineWidth = 3
        ring.glowWidth = 1
        ring.zPosition = 9
        board.addChild(ring)

        let symbol = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        symbol.text = activeHint.action == .place ? "+" : "−"
        symbol.fontSize = max(18, cellSide * 0.30)
        symbol.fontColor = hintColor
        symbol.verticalAlignmentMode = .center
        symbol.horizontalAlignmentMode = .center
        symbol.position = CGPoint(
            x: targetPosition.x + cellSide * 0.30,
            y: targetPosition.y + cellSide * 0.30
        )
        symbol.zPosition = 10
        board.addChild(symbol)

        let callout = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        callout.text = activeHint.action == .place
            ? "Place a pebble in the marked cell."
            : "Remove the pebble from the marked cell."
        callout.fontSize = 13
        callout.fontColor = hintColor
        callout.horizontalAlignmentMode = .center
        callout.position = CGPoint(x: 0, y: -side / 2 - 28)
        callout.zPosition = 10
        board.addChild(callout)

        if !UIAccessibility.isReduceMotionEnabled {
            ring.run(
                .repeatForever(
                    .sequence([
                        .fadeAlpha(to: 0.42, duration: 0.55),
                        .fadeAlpha(to: 1.0, duration: 0.55)
                    ])
                )
            )
        }
    }

    private var tutorialGuidanceText: String {
        switch levelIndex {
        case 0:
            return "Try the glowing cell."
        case 1:
            return "Find the row and column still missing a pebble."
        case 2:
            return "Look for a territory with no pebble yet."
        case 3:
            return "Keep the next pebble away from its neighbors."
        default:
            return "Use row, column, territory and spacing together."
        }
    }

    private func boardPosition(
        for coordinate: BoardCoordinate,
        cellSide: CGFloat,
        half: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: (CGFloat(coordinate.column) - half) * cellSide,
            y: (half - CGFloat(coordinate.row)) * cellSide
        )
    }

    private func animatePlacement(at coordinate: BoardCoordinate) {
        guard let board = childNode(withName: "board") else {
            return
        }

        let name = cellName(for: coordinate)
        guard let pebble = board.children.last(where: {
            $0.name == name && $0.zPosition >= 3
        }) else {
            return
        }

        pebble.run(GameTimeMotion.placementPop(reduceMotion: UIAccessibility.isReduceMotionEnabled))
    }

    private func animateConflict(at coordinate: BoardCoordinate) {
        guard let board = childNode(withName: "board") else { return }
        let names = Set(latestEvaluation.conflictingCoordinates.union([coordinate]).map(cellName))
        for node in board.children where names.contains(node.name ?? "") {
            node.run(GameTimeMotion.invalidShake(reduceMotion: UIAccessibility.isReduceMotionEnabled))
        }
    }

    private func makePebble(
        diameter: CGFloat,
        isConflicting: Bool
    ) -> SKNode {
        let root = SKNode()

        let contactShadow = SKShapeNode(
            ellipseOf: CGSize(width: diameter * 0.74, height: diameter * 0.32)
        )
        contactShadow.fillColor = SKColor.black.withAlphaComponent(0.48)
        contactShadow.strokeColor = .clear
        contactShadow.position = CGPoint(x: 0, y: -diameter * 0.27)
        contactShadow.zPosition = -1
        root.addChild(contactShadow)

        let body = SKShapeNode(path: pebblePath(diameter: diameter))
        body.fillColor = pebbleColor
        body.strokeColor = isConflicting
            ? warningColor
            : SKColor.white.withAlphaComponent(0.22)
        body.lineWidth = isConflicting ? 3.2 : 1
        root.addChild(body)

        let highlight = SKShapeNode(
            ellipseOf: CGSize(width: diameter * 0.18, height: diameter * 0.12)
        )
        highlight.fillColor = SKColor.white.withAlphaComponent(0.55)
        highlight.strokeColor = .clear
        highlight.position = CGPoint(
            x: -diameter * 0.12,
            y: diameter * 0.16
        )
        highlight.zRotation = -0.4
        root.addChild(highlight)

        if isConflicting {
            let ring = SKShapeNode(
                ellipseOf: CGSize(width: diameter * 1.26, height: diameter * 1.26)
            )
            ring.fillColor = .clear
            ring.strokeColor = warningColor.withAlphaComponent(0.86)
            ring.lineWidth = 2
            ring.glowWidth = 1
            ring.zPosition = -0.5
            root.addChild(ring)
        }

        return root
    }

    private func pebblePath(diameter: CGFloat) -> CGPath {
        let radius = diameter / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: radius))
        path.addCurve(
            to: CGPoint(x: radius * 0.88, y: radius * 0.05),
            control1: CGPoint(x: radius * 0.52, y: radius * 0.92),
            control2: CGPoint(x: radius * 0.90, y: radius * 0.52)
        )
        path.addCurve(
            to: CGPoint(x: 0, y: -radius * 0.92),
            control1: CGPoint(x: radius * 0.82, y: -radius * 0.46),
            control2: CGPoint(x: radius * 0.44, y: -radius * 0.90)
        )
        path.addCurve(
            to: CGPoint(x: -radius * 0.88, y: radius * 0.05),
            control1: CGPoint(x: -radius * 0.44, y: -radius * 0.90),
            control2: CGPoint(x: -radius * 0.82, y: -radius * 0.46)
        )
        path.addCurve(
            to: CGPoint(x: 0, y: radius),
            control1: CGPoint(x: -radius * 0.90, y: radius * 0.52),
            control2: CGPoint(x: -radius * 0.52, y: radius * 0.92)
        )
        path.closeSubpath()
        return path
    }

    private func addFooter() {
        guard !isLevelComplete else { return }

        let layout = self.layout
        let footerY = layout.footerY

        if !tutorialSession.isActive || playMode == .daily {
            let showsLevels = playMode == .progression
            let dailyTitle = playMode == .daily
                ? "Back to levels"
                : "Daily  ·  \(progress.streak.displayedCount(todayDayKey: todayDayKey))"
            let daily = makeButton(
                title: dailyTitle,
                name: NodeName.daily,
                width: showsLevels ? layout.modeButtonWidth : 150
            )
            daily.position = CGPoint(
                x: showsLevels ? size.width * 0.31 : size.width / 2,
                y: footerY + ExactlyOneSceneLayout.modeRowOffset
            )
            addChild(daily)

            if showsLevels {
                let stars = progress.stars(in: levels)
                let levelsButton = makeButton(
                    title: stars > 0 ? "Levels  ·  \(stars)★" : "Levels",
                    name: NodeName.levels,
                    width: layout.modeButtonWidth
                )
                levelsButton.position = CGPoint(x: size.width * 0.69, y: footerY + ExactlyOneSceneLayout.modeRowOffset)
                addChild(levelsButton)
            }
        }

        let controls: [(String, String, CGFloat)] = [
            (moveHistory.canUndo ? "↶  Undo" : "↶  Undo —", NodeName.undo, 0.24),
            (activeHint == nil ? "◇  Hint" : "◇  Hint ✓", NodeName.hint, 0.50),
            ("↻  Reset", NodeName.reset, 0.76)
        ]

        for control in controls {
            let button = makeButton(
                title: control.0,
                name: control.1,
                width: layout.controlButtonWidth
            )
            button.position = CGPoint(x: size.width * control.2, y: footerY)
            if control.1 == NodeName.undo && !moveHistory.canUndo {
                button.alpha = 0.34
            }
            addChild(button)
        }
    }

    private func makeButton(
        title: String,
        name: String,
        width: CGFloat = 116
    ) -> SKNode {
        let root = SKNode()
        root.name = name

        let shape = SKShapeNode(
            rectOf: CGSize(width: width, height: 42),
            cornerRadius: 21
        )
        shape.name = name
        shape.fillColor = SKColor.white.withAlphaComponent(0.075)
        shape.strokeColor = SKColor.white.withAlphaComponent(0.12)
        shape.lineWidth = 1
        root.addChild(shape)

        let label = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        label.name = name
        label.text = title
        label.fontSize = 12
        label.fontColor = inkColor.withAlphaComponent(0.88)
        label.verticalAlignmentMode = .center
        label.horizontalAlignmentMode = .center
        root.addChild(label)

        return root
    }

    private func presentCompletion() {
        guard childNode(withName: NodeName.completionBadge) == nil else { return }
        guard let board = childNode(withName: "board") else { return }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled

        let isMilestone = playMode == .daily
            || openedChapter != nil
            || (levelIndex + 1).isMultiple(of: 5)
        let pebbles = board.children.filter {
            $0.name?.hasPrefix(NodeName.cellPrefix) == true && $0.zPosition >= 3
        }
        GameTimeMotion.runStaggered(
            isMilestone ? GameTimeMotion.milestonePulse(reduceMotion: reduceMotion)
                : GameTimeMotion.successPulse(reduceMotion: reduceMotion),
            on: pebbles, step: reduceMotion ? 0 : 0.04
        )
        GameTimeParticles.playBurst(in: board, at: .zero, color: accentColor,
                                    style: isMilestone ? .milestone : .success,
                                    reduceMotion: reduceMotion)

        addCompletionBadge(animated: !reduceMotion)
    }

    // renderScene() re-adds this while solved, so a sound/haptic toggle or a
    // resize never strands the player without the Next button.
    private func addCompletionBadge(animated: Bool) {
        let reduceMotion = !animated
        childNode(withName: NodeName.completionBadge)?.removeFromParent()

        let badge = SKShapeNode(
            rectOf: CGSize(width: min(280, size.width - 56), height: 214),
            cornerRadius: 28
        )
        badge.name = NodeName.completionBadge
        badge.fillColor = SKColor.exactlyOne(hex: 0x17332E).withAlphaComponent(0.98)
        badge.strokeColor = accentColor.withAlphaComponent(0.55)
        badge.lineWidth = 1
        badge.position = CGPoint(x: size.width / 2, y: size.height * 0.51)
        badge.zPosition = 20
        badge.setScale(reduceMotion ? 1.0 : 0.84)
        badge.alpha = reduceMotion ? 1.0 : 0
        addChild(badge)

        let solved = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
        if playMode == .daily {
            solved.text = "Daily solved · \(progress.streak.currentCount)-day streak"
        } else if let openedChapter {
            solved.text = "Chapter \(openedChapter.number) unlocked!"
        } else if levelIndex == levels.count - 1 {
            solved.text = "All chapters complete!"
        } else {
            solved.text = isLastInChapter ? "Chapter complete!" : "Puzzle solved!"
        }
        solved.fontSize = playMode == .daily ? 18 : 23
        solved.fontColor = inkColor
        solved.position = CGPoint(x: 0, y: 72)
        solved.verticalAlignmentMode = .center
        badge.addChild(solved)

        let nextTitle: String
        if playMode == .daily {
            nextTitle = "Back to levels"
        } else if let openedChapter {
            nextTitle = "Play Chapter \(openedChapter.number)"
        } else if levelIndex == levels.count - 1 {
            nextTitle = "Play again"
        } else if !progress.unlockedLevelIDs.contains(levels[levelIndex + 1].definition.id) {
            nextTitle = "Levels"
        } else {
            nextTitle = "Next puzzle"
        }
        let next = makeButton(title: nextTitle, name: NodeName.next, width: 142)
        next.position = CGPoint(x: 62, y: -75)
        next.setScale(0.88)
        if let shape = next.children.compactMap({ $0 as? SKShapeNode }).first {
            shape.fillColor = accentColor.withAlphaComponent(0.92)
            shape.strokeColor = SKColor.white.withAlphaComponent(0.18)
        }
        if let label = next.children.compactMap({ $0 as? SKLabelNode }).first {
            label.fontColor = SKColor.exactlyOne(hex: 0x0C1A1D)
        }
        badge.addChild(next)
        let replay = makeButton(title: "Replay", name: NodeName.reset, width: 108)
        replay.position = CGPoint(x: -72, y: -75)
        replay.setScale(0.88)
        badge.addChild(replay)
        if let result = focus.result {
            let best = progress.levelProgress[currentLevel.definition.id]?.mastery?.best?.score
            let target = result.stars == 1 ? focus.tuning.twoStarTime : focus.tuning.threeStarTime
            let lines = [String(repeating: "★", count: result.stars) + String(repeating: "☆", count: 3 - result.stars),
                "\(result.score) points · \(String(format: "%.1f", Double(result.elapsedMilliseconds) / 1_000))s",
                newPersonalBest ? "New personal best!" : "Best: \(best.map(String.init) ?? "—")",
                result.stars < 3 ? "Next star: \(target / 1_000)s · replay to improve" : "Three-star solve"]
            for (index, text) in lines.enumerated() {
                let label = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
                label.text = text; label.fontSize = index == 0 ? 24 : 12
                label.fontColor = inkColor
                label.position = CGPoint(x: 0, y: 37 - index * 24)
                badge.addChild(label)
            }
        }

        if !reduceMotion {
            badge.run(
                .group([
                    .fadeIn(withDuration: 0.18),
                    .scale(to: 1.0, duration: 0.28)
                ])
            )
        }
    }

    // MARK: - Chapters and level select

    private var isLastInChapter: Bool {
        !levels.indices.contains(levelIndex + 1)
            || levels[levelIndex + 1].chapter != currentLevel.chapter
    }

    private func chapter(numbered number: Int) -> ExactlyOneChapter? {
        chapters.first { $0.number == number }
    }

    /// Catalog indices of a chapter's levels; the validator keeps them contiguous.
    private func chapterIndices(_ number: Int) -> [Int] {
        levels.indices.filter { levels[$0].chapter == number }
    }

    private var levelSelectPages: [(chapter: ExactlyOneChapter, indices: [Int])] {
        chapters.flatMap { chapter -> [(chapter: ExactlyOneChapter, indices: [Int])] in
            let indices = chapterIndices(chapter.number)
            return stride(from: 0, to: indices.count, by: Self.levelsPerSelectPage).map { start in
                let end = min(start + Self.levelsPerSelectPage, indices.count)
                return (chapter: chapter, indices: Array(indices[start..<end]))
            }
        }
    }

    private func unlockEarnedChaptersOnLaunch() {
        // Players who already earned enough stars before a chapter shipped get
        // it as soon as they open the update.
        let opened = progress.unlockEarnedChapters(levels: levels, chapters: chapters)
        guard !opened.isEmpty else { return }
        progressStore.save(progress)
        for chapter in opened {
            announceChapterUnlock(chapter)
        }
    }

    private func announceChapterUnlock(_ chapter: ExactlyOneChapter) {
        analytics.track(
            .chapterUnlocked,
            extra: [
                "chapter": String(chapter.number),
                "total_stars": String(progress.stars(in: levels))
            ],
            dedupeKey: "chapter_unlocked:\(chapter.number)"
        )
        if chapter.number == 2 {
            ExactlyOneGameCenterService.shared.report(.chapterTwoOpen)
        }
        showNotice("Chapter \(chapter.number) is open  ·  Find it in Levels")
    }

    /// Replaces the header subtitle for a few seconds, where it can't collide
    /// with the board, results card or footer on any screen size.
    private func showNotice(_ text: String, seconds: TimeInterval = 8) {
        notice = (text, uptime + seconds)
        // Update in place: a full re-render would cut short the solve animation.
        if let subtitle = childNode(withName: NodeName.headerSubtitle) as? SKLabelNode {
            subtitle.text = text
            subtitle.fontColor = hintColor
        }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func openLevelSelect() {
        guard playMode == .progression, !tutorialSession.isActive else { return }
        updateFocus()
        // The Focus Clock pauses while the picker covers the board.
        levelSelectPausedAt = uptime
        levelSelectPage = levelSelectPages.firstIndex { $0.indices.contains(levelIndex) } ?? 0
        analytics.track(.levelSelectOpened, level: currentLevel, mode: playMode)
        renderScene()
    }

    private func closeLevelSelect() {
        if let pausedAt = levelSelectPausedAt {
            focusOrigin += uptime - pausedAt
        }
        levelSelectPausedAt = nil
        levelSelectPage = nil
        renderScene()
    }

    private func handleLevelSelectTouch(_ hitNodes: [SKNode]) {
        let names = Set(hitNodes.compactMap(\.name))
        let pageCount = levelSelectPages.count

        if names.contains(NodeName.levelSelectClose) {
            closeLevelSelect()
        } else if names.contains(NodeName.levelSelectPrevious), let page = levelSelectPage, page > 0 {
            levelSelectPage = page - 1
            renderScene()
        } else if names.contains(NodeName.levelSelectNext), let page = levelSelectPage, page + 1 < pageCount {
            levelSelectPage = page + 1
            renderScene()
        } else if let index = names.compactMap({ catalogIndex(forTileNamed: $0) }).first {
            selectLevel(at: index)
        }
    }

    private func selectLevel(at index: Int) {
        guard levels.indices.contains(index) else { return }
        let level = levels[index]
        guard progress.unlockedLevelIDs.contains(level.definition.id) else {
            feedback.play(.invalid)
            return
        }

        analytics.track(.levelSelected, level: level, mode: .progression)
        if index == levelIndex && !isLevelComplete {
            closeLevelSelect()
            return
        }

        levelSelectPage = nil
        levelSelectPausedAt = nil
        trackCurrentLevelAbandonIfNeeded(reason: "level_select")
        loadLevel(at: index)
    }

    private func catalogIndex(forTileNamed name: String) -> Int? {
        guard name.hasPrefix(NodeName.levelTilePrefix) else { return nil }
        return Int(name.dropFirst(NodeName.levelTilePrefix.count))
    }

    private func addLevelSelect() {
        let pages = levelSelectPages
        guard let pageIndex = levelSelectPage, pages.indices.contains(pageIndex) else { return }
        let page = pages[pageIndex]
        let chapter = page.chapter
        let chapterLevelIndices = chapterIndices(chapter.number)
        let chapterLevels = chapterLevelIndices.map { levels[$0] }
        let chapterStart = chapterLevelIndices.first ?? 0

        let overlay = SKNode()
        overlay.name = NodeName.levelSelect
        overlay.zPosition = 50
        addChild(overlay)

        let scrim = SKShapeNode(rect: CGRect(origin: .zero, size: size))
        scrim.fillColor = canvasColor.withAlphaComponent(0.97)
        scrim.strokeColor = .clear
        overlay.addChild(scrim)

        let subtitle: String
        if case .locked(let earned, let required) = ExactlyOneChapterGate.status(
            of: chapter,
            levels: levels,
            progress: progress
        ), !progress.unlockedLevelIDs.contains(chapterLevels.first?.definition.id ?? "") {
            subtitle = "Opens at \(required)★  ·  You have \(earned)★"
        } else {
            subtitle = "\(progress.stars(in: chapterLevels)) / \(chapterLevels.count * 3)★"
        }

        let headings: [(String, String, CGFloat, CGFloat, CGFloat)] = [
            ("CHAPTER \(chapter.number)", "AvenirNext-Medium", 12, 0.46, 78),
            (chapter.title, "AvenirNext-DemiBold", min(21, size.width * 0.052), 1, 112),
            (subtitle, "AvenirNext-Regular", 13, 0.58, 140)
        ]
        for (text, font, fontSize, alpha, inset) in headings {
            let label = SKLabelNode(fontNamed: font)
            label.text = text
            label.fontSize = fontSize
            label.fontColor = inkColor.withAlphaComponent(alpha)
            label.horizontalAlignmentMode = .center
            label.position = CGPoint(x: size.width / 2, y: size.height - inset)
            overlay.addChild(label)
        }

        let columns = 5
        let spacing: CGFloat = 10
        let tile = min(64, (size.width - 48 - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        let rowsPerPage = Self.levelsPerSelectPage / columns
        let gridHeight = CGFloat(rowsPerPage) * (tile + spacing) - spacing
        let gridTop = size.height * 0.52 + gridHeight / 2

        for (offset, index) in page.indices.enumerated() {
            let level = levels[index]
            let id = level.definition.id
            let unlocked = progress.unlockedLevelIDs.contains(id)
            let completed = (progress.levelProgress[id]?.completionCount ?? 0) > 0
            let stars = progress.stars(for: id)
            let number = index - chapterStart + 1
            let name = "\(NodeName.levelTilePrefix)\(index)"
            let center = CGPoint(
                x: size.width / 2 + (CGFloat(offset % columns) - CGFloat(columns - 1) / 2) * (tile + spacing),
                y: gridTop - tile / 2 - CGFloat(offset / columns) * (tile + spacing)
            )

            let shape = SKShapeNode(rectOf: CGSize(width: tile, height: tile), cornerRadius: 14)
            shape.name = name
            shape.position = center
            shape.fillColor = SKColor.white.withAlphaComponent(unlocked ? 0.08 : 0.025)
            let isCurrent = index == levelIndex
            shape.strokeColor = isCurrent ? accentColor : SKColor.white.withAlphaComponent(0.12)
            shape.lineWidth = isCurrent ? 2 : 1
            shape.isAccessibilityElement = true
            shape.accessibilityLabel = unlocked
                ? "Puzzle \(number), \(stars) of 3 stars"
                : "Puzzle \(number), locked"
            overlay.addChild(shape)

            let label = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
            label.name = name
            label.text = "\(number)"
            label.fontSize = 17
            label.fontColor = inkColor.withAlphaComponent(unlocked ? 0.9 : 0.28)
            label.verticalAlignmentMode = .center
            label.horizontalAlignmentMode = .center
            label.position = CGPoint(x: center.x, y: center.y + (completed ? 6 : 0))
            overlay.addChild(label)

            if completed {
                let rating = SKLabelNode(fontNamed: "AvenirNext-DemiBold")
                rating.name = name
                rating.text = String(repeating: "★", count: stars) + String(repeating: "☆", count: 3 - stars)
                rating.fontSize = 10
                rating.fontColor = accentColor
                rating.verticalAlignmentMode = .center
                rating.horizontalAlignmentMode = .center
                rating.position = CGPoint(x: center.x, y: center.y - 14)
                overlay.addChild(rating)
            }
        }

        let footerY = max(72, size.height * 0.115)
        let navigation: [(String, String, CGFloat, Bool)] = [
            ("‹  Prev", NodeName.levelSelectPrevious, 0.24, pageIndex > 0),
            ("Next  ›", NodeName.levelSelectNext, 0.76, pageIndex + 1 < pages.count)
        ]
        for (title, name, x, enabled) in navigation {
            let button = makeButton(title: title, name: name, width: 100)
            button.position = CGPoint(x: size.width * x, y: footerY + 62)
            button.alpha = enabled ? 1 : 0.34
            overlay.addChild(button)
        }

        let pageLabel = SKLabelNode(fontNamed: "AvenirNext-Medium")
        pageLabel.text = "\(pageIndex + 1) / \(pages.count)"
        pageLabel.fontSize = 12
        pageLabel.fontColor = inkColor.withAlphaComponent(0.46)
        pageLabel.verticalAlignmentMode = .center
        pageLabel.position = CGPoint(x: size.width / 2, y: footerY + 62)
        overlay.addChild(pageLabel)

        let close = makeButton(title: "Close", name: NodeName.levelSelectClose, width: 150)
        close.position = CGPoint(x: size.width / 2, y: footerY)
        overlay.addChild(close)
    }

    private func beginAnalyticsSessionIfNeeded() {
        guard analyticsSessionStartedAt == nil else { return }
        analytics.resetSessionDeduplication()
        analytics.trackFirstOpenIfNeeded()
        analytics.track(.sessionStart, dedupeKey: "session_start")
        analyticsSessionStartedAt = uptime
    }

    /// A save that could not be read was backed up rather than lost; count how often that happens.
    /// Reported once per scene: the tracker's dedupe keys reset with each analytics session.
    private func reportSaveRecoveryIfNeeded() {
        guard !hasReportedSaveRecovery, progressStore.lastRecovery != nil else { return }
        hasReportedSaveRecovery = true
        analytics.track(.saveRecovered, extra: ["store": "progress"])
    }

    private func beginGameCenterIfNeeded() {
        let gameCenter = ExactlyOneGameCenterService.shared
        gameCenter.diagnosticHandler = { [weak self] message in
            self?.diagnostics.add("game_center", message)
        }
        gameCenter.authenticateIfNeeded()
    }

    private func trackCurrentLevelAbandonIfNeeded(reason: String) {
        guard hasActiveAnalyticsLevel,
              !isLevelComplete,
              boardState != nil,
              levels.indices.contains(levelIndex) else {
            return
        }

        analytics.track(
            .levelAbandoned,
            level: currentLevel,
            mode: playMode,
            durationSeconds: max(0, uptime - levelStartedAt),
            extra: ["reason": reason],
            dedupeKey: "level_abandoned:\(analyticsAttemptID.uuidString)"
        )
        hasActiveAnalyticsLevel = false
    }

    private func recordGameplayIntent(
        kind: ExactlyOneGameplayIntentKind,
        coordinate: BoardCoordinate? = nil
    ) {
        let intent = ExactlyOneGameplayIntent(
            kind: kind,
            levelID: currentLevel.definition.id,
            coordinate: coordinate
        )
        emittedGameplayIntents.append(intent)
        replayRecorder?.record(intent, at: focus.timelineMilliseconds)

        if emittedGameplayIntents.count > 200 {
            emittedGameplayIntents.removeFirst(
                emittedGameplayIntents.count - 200
            )
        }

        #if DEBUG
        let coordinateText = coordinate.map {
            "\($0.row),\($0.column)"
        } ?? "-"
        print("[ExactlyOneIntent] \(kind.rawValue) \(coordinateText)")
        #endif
    }

    private func makeSupportPackage() -> ExactlyOneSupportPackage {
        ExactlyOneSupportPackage(
            schemaVersion: ExactlyOneSupportPackage.currentSchemaVersion,
            appVersion: ExactlyOneRuntimeMetadata.appVersion,
            buildVersion: ExactlyOneRuntimeMetadata.buildVersion,
            deviceClass: ExactlyOneRuntimeMetadata.deviceClass,
            osClass: ExactlyOneRuntimeMetadata.osClass,
            levelID: levels.indices.contains(levelIndex)
                ? currentLevel.definition.id
                : nil,
            levelSchemaVersion: levels.indices.contains(levelIndex)
                ? currentLevel.definition.schemaVersion
                : nil,
            replay: lastCompletedReplay ?? replayRecorder?.replay,
            breadcrumbs: diagnostics.breadcrumbs
        )
    }

    #if DEBUG
    private func exportCurrentReplay() throws -> URL? {
        guard let replay = lastCompletedReplay ?? replayRecorder?.replay else {
            return nil
        }
        let data = try ExactlyOneReplayCodec.encode(replay)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("exactly-one-replay-\(replay.replayID.uuidString).json")
        try data.write(to: url, options: .atomic)
        diagnostics.add("replay", "exported:\(replay.replayID.uuidString)")
        return url
    }

    private func importReplay(from url: URL) throws -> ExactlyOneReplay {
        let replay = try ExactlyOneReplayCodec.decode(Data(contentsOf: url))
        diagnostics.add("replay", "imported:\(replay.replayID.uuidString)")
        return replay
    }
    #endif

    private func emitTutorialEvents(_ events: [ExactlyOneTutorialEvent]) {
        guard !events.isEmpty else { return }

        emittedTutorialEvents.append(contentsOf: events)
        if emittedTutorialEvents.count > 100 {
            emittedTutorialEvents.removeFirst(emittedTutorialEvents.count - 100)
        }

        for event in events {
            switch event.name {
            case ExactlyOneAnalyticsEventName.tutorialStarted.rawValue:
                analytics.track(
                    .tutorialStarted,
                    level: currentLevel,
                    mode: playMode,
                    extra: event.properties,
                    dedupeKey: "tutorial_started"
                )
            case ExactlyOneAnalyticsEventName.tutorialCompleted.rawValue:
                analytics.track(
                    .tutorialCompleted,
                    level: currentLevel,
                    mode: playMode,
                    extra: event.properties,
                    dedupeKey: "tutorial_completed"
                )
            default:
                break
            }

            #if DEBUG
            print("[ExactlyOneTutorial] \(event.name) \(event.properties)")
            #endif
        }
    }

    private func cellName(for coordinate: BoardCoordinate) -> String {
        "\(NodeName.cellPrefix)\(coordinate.row):\(coordinate.column)"
    }

    private func coordinate(from nodeName: String?) -> BoardCoordinate? {
        guard let nodeName,
              nodeName.hasPrefix(NodeName.cellPrefix) else {
            return nil
        }

        let values = nodeName
            .dropFirst(NodeName.cellPrefix.count)
            .split(separator: ":")
        guard values.count == 2,
              let row = Int(values[0]),
              let column = Int(values[1]) else {
            return nil
        }
        return BoardCoordinate(row: row, column: column)
    }
}

private extension SKColor {
    static func exactlyOne(hex: UInt32, alpha: CGFloat = 1) -> SKColor {
        SKColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}
