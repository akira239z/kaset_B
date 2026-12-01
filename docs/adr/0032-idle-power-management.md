# ADR-0032: Idle Power Management

## Status

Accepted

## Context

Kaset is often left running for hours with nothing playing: paused, between
listening sessions, or with the lid closed. Upstream issue #244 reports the app
showing "Preventing Sleep: Yes" in Activity Monitor and `pmset -g log` showing
DarkWake cycles roughly every 11 to 12 minutes with `wifibt` as the wake reason,
on battery, with the lid closed. Earlier energy work (#355, #540) removed
recurring timers and layout-driven animations but left four sources of idle cost:

1. **The hidden YouTube Music page never unloads.** Per
   [ADR-0001](0001-webview-playback.md) playback runs in a singleton `WKWebView`
   that stays on `music.youtube.com` for the life of the app, and the launch path
   preloads the Home page even before anything plays. Pausing the `<video>`
   element does not stop the web app itself: its own JavaScript timers,
   analytics and logging requests, long-lived HTTPS connections and periodic
   Google session cookie refreshes keep running. Those network wakeups match the
   `wifibt` DarkWake cadence in #244.
2. **The equalizer engine never stops.** [ADR-0017](0017-equalizer.md) runs a
   HAL `AudioDeviceIOProc` on an aggregate device built over the default output.
   Once started it ran until the EQ was disabled or the app quit, so its
   real-time I/O thread kept firing every buffer and the output device stayed
   active while nothing played. A running output device is a standard reason
   for `coreaudiod` to hold a `PreventUserIdleSystemSleep` assertion on the
   app's behalf, which is one plausible explanation for #244 being hard to
   reproduce with the EQ off.
3. **The queue's now-playing bars ticked a 30 Hz main-thread `Timer`.** The
   `WaveformView` in `QueueTableCellView` predates `EqualizerBarsView` and woke
   the main thread 30 times a second while the current row was animating.
4. **Decorative loops ran while paused.** The player bar marquee scrolled long
   titles forever, and the YouTube ambient "live" backdrop redrew window-sized
   blurred gradients at 8 Hz even with the video paused.

## Decision

### Unload the playback page when music is idle

`MusicPlaybackIdleSuspender` watches `PlayerService` with Observation and swaps
the playback document for the internal blank document when music has not been
playing for an idle delay:

| Condition | Delay |
|-----------|-------|
| Default | 5 minutes |
| Low Power Mode | 1 minute |
| Display sleeps while not playing | Immediately |
| System is about to sleep | Immediately, after the existing pause |

The unload reuses the existing navigation-failure recovery contract rather than
adding a new playback state. `SingletonPlayerWebView.unloadIdlePlaybackDocument`
pauses and suppresses surviving media, stops the Web Audio keepalive,
invalidates document navigation state, clears `currentVideoId`, calls
`PlayerService.deferRestoredPlaybackAfterNavigationFailure()`, and loads the
generation-scoped blank URL, the same steps the crash and navigation-failure
handlers already take. Pressing play then follows the deferred restored load
path used after launch: a full page load of the same video, a seek to the saved
position, and autoplay. The native queue remains authoritative, and remote
commands are owned natively by `NowPlayingManager`, so media keys and Control
Center keep working while the page is blank.

The suspender skips the unload while a video surface is showing, while AirPlay is
connected, and while music is loading, playing or buffering. It postpones (up to
three one-minute retries) while a playback transition, document navigation, or
playback confirmation is in flight. The idle timer is re-armed on observed
playback state changes and whenever a playback document finishes loading, which
covers the launch-time Home preload.

The delay can be overridden without UI for testing or personal preference:

```bash
defaults write com.sertacozercan.Kaset kaset.playback.idleUnloadDelaySeconds -float 120
```

A value of `0` or less disables idle unloading, including the display-sleep and
system-sleep triggers. Low Power Mode still caps a
positive override at one minute. No settings UI was added, to avoid a new
localized string across every catalog locale for a power-user knob.

### Stop the equalizer engine when playback is idle

`EqualizerService` stops its engine 30 seconds after all playback stops, and
30 seconds after any engine start that happens while nothing plays (launch,
output device changes, or adjusting EQ settings while paused). `KasetApp` reports
combined music and YouTube activity through `playbackActivityChanged(isActive:)`
so the EQ is not cut off under a playing YouTube video. `retryStartIfEnabled()`
restarts the engine when either music or YouTube playback starts. The status
reads `.standby` while stopped, which the settings UI already handles.

### Animate the queue bars in Core Animation

The queue cell now uses `EqualizerBarsView`, which runs repeating `CABasicAnimation`s
in the render server and holds still when out of a window, stopped, or under
Reduce Motion. The equalizer is removed from a row when it stops being the
current track.

### Hold decorative motion while paused

`PlayerBarMarqueeText` takes an `isActive` flag; both player bars pass their
playing state, and an inactive marquee follows the existing Reduce Motion path.
`AmbientVideoBackdrop` uses `TimelineView(.animation(minimumInterval:paused:))`
at the same 8 Hz cap and pauses on the last frame while the watched video is not
playing.

## Consequences

- An idle Kaset no longer runs YouTube Music's web app, its network connections,
  or the EQ audio I/O thread, removing the background CPU, network and audio
  device activity that kept the Mac from deep idle.
- The first play after an unload costs a full page load (typically one to three
  seconds on a good connection) instead of an instant resume. Short pauses under
  the idle delay are unaffected.
- YouTube Music's own web queue and any page-only state are rebuilt on reload,
  exactly as after an app relaunch with a restored session.
- After an EQ idle stop, the first half second of resumed playback is heard
  without EQ while the existing 500 ms retry delay restarts the engine.
- The YouTube watch `WKWebView` still stays loaded while a paused video remains
  in the player bar; unloading it needs a separate deferred-reload state and is
  left for follow-up work.
