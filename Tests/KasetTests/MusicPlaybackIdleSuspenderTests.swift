import Foundation
import Testing
import WebKit
@testable import Kaset

@Suite("Music playback idle suspension", .serialized, .tags(.service))
@MainActor
struct MusicPlaybackIdleSuspenderTests {
    private static func conditions(
        hasLoadedDocument: Bool = true,
        state: PlayerService.PlaybackState = .paused,
        isAwaitingPlaybackConfirmation: Bool = false,
        isPlaybackTransitionInFlight: Bool = false,
        isDocumentNavigationInFlight: Bool = false,
        isShowingVideoSurface: Bool = false,
        isAirPlayConnected: Bool = false
    ) -> MusicPlaybackIdleSuspender.Conditions {
        MusicPlaybackIdleSuspender.Conditions(
            hasLoadedDocument: hasLoadedDocument,
            state: state,
            isAwaitingPlaybackConfirmation: isAwaitingPlaybackConfirmation,
            isPlaybackTransitionInFlight: isPlaybackTransitionInFlight,
            isDocumentNavigationInFlight: isDocumentNavigationInFlight,
            isShowingVideoSurface: isShowingVideoSurface,
            isAirPlayConnected: isAirPlayConnected
        )
    }

    @Test("A loaded page with nothing playing is unloaded")
    func idlePageIsSuspended() {
        for state in [PlayerService.PlaybackState.paused, .idle, .ended, .error("boom")] {
            #expect(MusicPlaybackIdleSuspender.decision(for: Self.conditions(state: state)) == .suspend)
        }
    }

    @Test("Active playback is never unloaded")
    func activePlaybackIsKept() {
        for state in [PlayerService.PlaybackState.playing, .loading, .buffering] {
            #expect(MusicPlaybackIdleSuspender.decision(for: Self.conditions(state: state)) == .skip)
        }
    }

    @Test("A blank page, a visible video, or an AirPlay route is left alone")
    func nothingToSuspendOrUserVisible() {
        #expect(MusicPlaybackIdleSuspender.decision(for: Self.conditions(hasLoadedDocument: false)) == .skip)
        #expect(MusicPlaybackIdleSuspender.decision(for: Self.conditions(isShowingVideoSurface: true)) == .skip)
        #expect(MusicPlaybackIdleSuspender.decision(for: Self.conditions(isAirPlayConnected: true)) == .skip)
    }

    @Test("In-flight transitions postpone the unload instead of interrupting them")
    func transitionsRetryLater() {
        #expect(MusicPlaybackIdleSuspender.decision(
            for: Self.conditions(isAwaitingPlaybackConfirmation: true)
        ) == .retryLater)
        #expect(MusicPlaybackIdleSuspender.decision(
            for: Self.conditions(isPlaybackTransitionInFlight: true)
        ) == .retryLater)
        #expect(MusicPlaybackIdleSuspender.decision(
            for: Self.conditions(isDocumentNavigationInFlight: true)
        ) == .retryLater)
    }

    @Test("Idle delay defaults to five minutes and shortens in Low Power Mode")
    func defaultIdleDelays() {
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: nil, lowPowerModeEnabled: false) == .seconds(300))
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: nil, lowPowerModeEnabled: true) == .seconds(60))
    }

    @Test("The defaults override sets the delay, is capped in Low Power Mode, and disables at zero")
    func overriddenIdleDelays() {
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: 120, lowPowerModeEnabled: false) == .seconds(120))
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: 120, lowPowerModeEnabled: true) == .seconds(60))
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: 30, lowPowerModeEnabled: true) == .seconds(30))
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: 0, lowPowerModeEnabled: false) == nil)
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: -5, lowPowerModeEnabled: true) == nil)
        #expect(MusicPlaybackIdleSuspender.idleDelay(overrideSeconds: .nan, lowPowerModeEnabled: false) == nil)
    }

    @Test("A web view that never loaded a document has nothing to unload")
    func emptyWebViewHasNoPlaybackDocument() {
        let player = SingletonPlayerWebView.makeTestInstance(webView: WKWebView(frame: .zero))
        #expect(!player.hasLoadedPlaybackDocument)
        player.unloadIdlePlaybackDocument(defersPlayback: true)
        #expect(player.currentVideoId == nil)

        let detached = SingletonPlayerWebView.makeTestInstance()
        #expect(!detached.hasLoadedPlaybackDocument)
    }

    @Test("The deferral used by an unload keeps the track and position for the next play")
    func unloadDeferralKeepsTrackAndPosition() {
        let playerService = PlayerService()
        defer { playerService.clearRestoredPlaybackSessionState() }
        let song = TestFixtures.makeSong(id: "idle-unload-video")
        playerService.currentTrack = song
        playerService.pendingPlayVideoId = song.videoId
        playerService.progress = 87
        playerService.duration = 200
        playerService.state = .paused

        playerService.deferRestoredPlaybackAfterNavigationFailure()

        #expect(playerService.state == .paused)
        #expect(playerService.isPendingRestoredLoadDeferred)
        #expect(playerService.pendingPlayVideoId == song.videoId)
        #expect(playerService.pendingRestoredSeek == 87)
        #expect(playerService.shouldLoadPendingVideoBeforePlayback)
        #expect(!playerService.shouldAutoplayPlaybackDocument)
    }
}
