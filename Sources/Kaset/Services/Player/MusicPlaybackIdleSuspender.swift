import AppKit
import Foundation
import Observation

@MainActor
final class MusicPlaybackIdleSuspender {
    enum Decision: Equatable {
        case suspend
        case retryLater
        case skip
    }

    enum Trigger: String {
        case idleTimeout = "idle timeout"
        case displaySleep = "display sleep"
        case systemSleep = "system sleep"
    }

    struct Conditions: Equatable {
        var hasLoadedDocument: Bool
        var state: PlayerService.PlaybackState
        var isAwaitingPlaybackConfirmation: Bool
        var isPlaybackTransitionInFlight: Bool
        var isDocumentNavigationInFlight: Bool
        var isShowingVideoSurface: Bool
        var isAirPlayConnected: Bool
    }

    static let shared = MusicPlaybackIdleSuspender()

    static let idleDelayOverrideKey = "kaset.playback.idleUnloadDelaySeconds"
    nonisolated static let defaultIdleDelay: Duration = .seconds(5 * 60)
    nonisolated static let lowPowerIdleDelay: Duration = .seconds(60)
    nonisolated static let retryDelay: Duration = .seconds(60)
    nonisolated static let maxRetries = 3
    nonisolated static let timerTolerance: Duration = .seconds(15)

    private let logger = DiagnosticsLogger.player
    private weak var playerService: PlayerService?
    private var idleTask: Task<Void, Never>?
    private var retryCount = 0
    private var observationGeneration = 0
    private var notificationObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    nonisolated static func decision(for conditions: Conditions) -> Decision {
        guard conditions.hasLoadedDocument else { return .skip }
        switch conditions.state {
        case .loading, .playing, .buffering:
            return .skip
        case .idle, .paused, .ended, .error:
            break
        }
        guard !conditions.isShowingVideoSurface, !conditions.isAirPlayConnected else { return .skip }
        guard !conditions.isAwaitingPlaybackConfirmation,
              !conditions.isPlaybackTransitionInFlight,
              !conditions.isDocumentNavigationInFlight
        else { return .retryLater }
        return .suspend
    }

    nonisolated static func idleDelay(overrideSeconds: Double?, lowPowerModeEnabled: Bool) -> Duration? {
        if let overrideSeconds {
            guard overrideSeconds.isFinite, overrideSeconds > 0 else { return nil }
            let requested = Duration.seconds(overrideSeconds)
            return lowPowerModeEnabled ? min(requested, Self.lowPowerIdleDelay) : requested
        }
        return lowPowerModeEnabled ? Self.lowPowerIdleDelay : Self.defaultIdleDelay
    }

    func start(playerService: PlayerService) {
        guard self.playerService !== playerService else { return }
        self.stop()
        self.playerService = playerService
        self.observationGeneration &+= 1
        self.registerPlaybackObservation(generation: self.observationGeneration)
        self.registerSystemObservers()
        self.scheduleIdleCheck()
    }

    func stop() {
        self.observationGeneration &+= 1
        self.idleTask?.cancel()
        self.idleTask = nil
        self.retryCount = 0
        for observer in self.notificationObservers {
            observer.center.removeObserver(observer.token)
        }
        self.notificationObservers.removeAll()
        self.playerService = nil
    }

    func playbackDocumentDidLoad() {
        self.retryCount = 0
        self.scheduleIdleCheck()
    }

    @discardableResult
    func suspendNow(trigger: Trigger) -> Bool {
        guard let playerService, self.currentIdleDelay() != nil else { return false }
        let treatsPlaybackAsPaused = trigger == .systemSleep
        let conditions = self.conditions(for: playerService, treatingPlaybackAsPaused: treatsPlaybackAsPaused)
        guard Self.decision(for: conditions) == .suspend else { return false }
        self.idleTask?.cancel()
        self.idleTask = nil
        self.retryCount = 0
        self.unloadPlaybackDocument(playerService: playerService, trigger: trigger)
        return true
    }

    private func registerPlaybackObservation(generation: Int) {
        guard generation == self.observationGeneration, let playerService else { return }
        withObservationTracking {
            _ = playerService.state
            _ = playerService.showVideo
            _ = playerService.isAirPlayConnected
            _ = playerService.isPendingRestoredLoadDeferred
            _ = playerService.isRestoringPlaybackSession
            _ = playerService.pendingPlayVideoId
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.playbackObservationChanged(generation: generation)
            }
        }
    }

    private func playbackObservationChanged(generation: Int) {
        guard generation == self.observationGeneration else { return }
        self.retryCount = 0
        self.scheduleIdleCheck()
        self.registerPlaybackObservation(generation: generation)
    }

    private func registerSystemObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let displaySleepToken = workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.suspendNow(trigger: .displaySleep)
            }
        }
        self.notificationObservers.append((workspaceCenter, displaySleepToken))

        let powerStateToken = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleIdleCheck()
            }
        }
        self.notificationObservers.append((NotificationCenter.default, powerStateToken))
    }

    private func currentIdleDelay() -> Duration? {
        let override = (UserDefaults.standard.object(forKey: Self.idleDelayOverrideKey) as? NSNumber)?.doubleValue
        return Self.idleDelay(
            overrideSeconds: override,
            lowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private func scheduleIdleCheck(after requestedDelay: Duration? = nil) {
        self.idleTask?.cancel()
        self.idleTask = nil
        guard let playerService, let configuredDelay = self.currentIdleDelay() else { return }
        guard Self.decision(for: self.conditions(for: playerService)) != .skip else { return }
        let delay = requestedDelay ?? configuredDelay
        let generation = self.observationGeneration
        self.idleTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay, tolerance: Self.timerTolerance)
            } catch {
                return
            }
            self?.idleDelayElapsed(generation: generation)
        }
    }

    private func idleDelayElapsed(generation: Int) {
        guard generation == self.observationGeneration, let playerService else { return }
        self.idleTask = nil
        switch Self.decision(for: self.conditions(for: playerService)) {
        case .suspend:
            self.retryCount = 0
            self.unloadPlaybackDocument(playerService: playerService, trigger: .idleTimeout)
        case .retryLater:
            guard self.retryCount < Self.maxRetries else { return }
            self.retryCount += 1
            self.scheduleIdleCheck(after: Self.retryDelay)
        case .skip:
            break
        }
    }

    private func conditions(
        for playerService: PlayerService,
        treatingPlaybackAsPaused: Bool = false
    ) -> Conditions {
        let webPlayer = SingletonPlayerWebView.shared
        return Conditions(
            hasLoadedDocument: webPlayer.hasLoadedPlaybackDocument,
            state: treatingPlaybackAsPaused ? .paused : playerService.state,
            isAwaitingPlaybackConfirmation: !treatingPlaybackAsPaused && playerService.isAwaitingPlaybackConfirmation,
            isPlaybackTransitionInFlight: playerService.pendingNativeQueueAdvance != nil
                || playerService.isStoppingPlayback
                || playerService.isAwaitingWebRestoredTrack
                || (!treatingPlaybackAsPaused && playerService.isRestoringPlaybackSession),
            isDocumentNavigationInFlight: webPlayer.isDocumentNavigationInProgress,
            isShowingVideoSurface: playerService.showVideo || webPlayer.displayMode != .hidden,
            isAirPlayConnected: playerService.isAirPlayConnected
        )
    }

    private func unloadPlaybackDocument(playerService: PlayerService, trigger: Trigger) {
        self.logger.info("Unloading idle YouTube Music document (\(trigger.rawValue, privacy: .public))")
        let hasTrack = playerService.pendingPlayVideoId != nil || playerService.currentTrack != nil
        SingletonPlayerWebView.shared.unloadIdlePlaybackDocument(defersPlayback: hasTrack)
    }
}
