# Changelog

All notable changes to SystemEQ for Mac are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Simplified Chinese (`zh-Hans`) interface language, contributed by @clear-train. Select it in Settings → Language; English remains the default and existing language choices are preserved.

## [1.5.1] — 2026-12-12

### Added
- System, Light, Dark and Vice Neon themes, with refreshed glass cards and centered feature windows.
- Room tuning, hearing compensation, saved profiles and A/B comparison are now together in the Calibration window.
- Native Process Tap buffer size selector in Routing (`Automatic`, `8`, `16`, `32`, `64`, `128`, `256`, `512`, `1024` frames) with immediate restart when active and preserved output volume/mute.
- Measurement rig labels and per-rig selection in AutoEQ search when a headphone model has multiple measurements from the same source, with backward-compatible favorite migration and response verification.
- Bundled the community Beyerdynamic DT 770 Pro X preset by Alpagan Barut and made it searchable by author.

### Changed
- Update the main window subtitle to describe SystemEQ as a semi-professional audio equalizer (EN/IT/UK).
- Make the AutoEQ fixed-band preview easier to read.
- Polish the Visualizer idle and running states.
- Coalesce noisy diagnostic events and record AutoEQ/preset actions in the local diagnostic log.
- Keep Release builds free of code-coverage instrumentation.

### Fixed
- Preserve output volume, mute state and user preamp during backend switches, Native buffer changes, fallback and recovery.
- Restore the active calibration profile without overwriting manual EQ changes, and keep Clean Sound A/B comparison from swapping Profile A to Profile B on return.
- Preserve Direct AutoEQ previews and honor an explicit fixed-band selection.
- Allow AutoEQ preamps below −20 dB when deeper attenuation is required, without silently dropping Direct filters or applying calibration twice.
- Keep 10/31 band previews from applying or persisting stale interpolated gains while Apply is pending.
- Reopen the main window from the Dock and recreate it after it was closed.
- Keep experimental Personalized, standalone Room Tuning and Resonance Finder features off by default.
- Bound AutoEQ index and text downloads, keep the last working index on failure, verify the ProjectM preset archive SHA-256 before extraction, and stop downloads when the task is cancelled.
- Copy the Homebrew install command instead of running it in Terminal, and remove the Apple Events entitlement and usage description.
- Harden Setup Assistant test-tone ownership and routing guidance so an interrupted or stale test tone is not reported as success.

### Thanks
- Thanks to @AlpaganB for the community Beyerdynamic DT 770 Pro X preset (#39).

## [1.5.0] — 2026-11-27

Direct parametric EQ, community presets and clearer diagnostics for missing system audio.

### Added
- Apply compatible AutoEQ presets with their original parametric filters and see the calculated EQ response, including preamp, output boost and room correction. Automatic import continues to use the selected 10 or 31 fixed bands.
- Browse bundled community AutoEQ presets and retain each preset’s declared preamp when importing.
- See whether BlackHole has microphone access and whether system audio reaches the input and post-EQ stages. The diagnostic report includes the permission state, the last BlackHole input read error and separate test-tone results.
- Inspect Native callback timing in optional real-time diagnostics.

### Fixed
- Improve Native recovery when USB audio devices disconnect, reappear, or report temporarily unavailable audio metadata.
- Protect BlackHole resampling against overshoot and nonfinite samples, and report audio-thread scheduling failures.
- Improve headroom estimates for high-shelf filters and support compatible AutoEQ presets at sample rates such as 32 kHz.
- Fix Quick Import selection and fallback author search. Show a catalog preset’s target curve when it is supplied by the preset metadata.
- Accept AutoEq GraphicEQ exports that end just below 20 kHz when rebuilding the catalog.

### Changed
- Update Sparkle to 2.10.1.
- Expand database tests to cover multiple community presets for the same headphone model and run the builder tests in pull request CI.

## [1.4.9] — 2026-11-04

Optional automatic profile headroom adjustment and safer test tones on multichannel audio interfaces.

### Added
- Optional automatic Auto Preamp adjustment when calibration profiles are enabled, changed or disabled, including switching between profiles on the same audio interface; disabled by default and available in calibration settings (#36)

### Fixed
- Resonance Finder sweep and test tones no longer crash the app when the output device has more than two channels; tones and the player use stereo 48 kHz, with the mixer handling output channel and sample-rate conversion (#37)
- Welcome setup now explains that BlackHole is optional with Native capture and links to official installation resources

### Changed
- Native media-key access controls are available in Audio Routing
- Download statistics show package and release-file totals, including separate Homebrew package downloads

### Thanks
- Thanks to @thebigshock for suggesting automatic profile headroom adjustment (#36)
- Thanks to @mstcgalis for reporting, investigating and fixing the multichannel test-tone crash (#37)

## [1.4.8] — 2026-10-31

Live calibration comparison controls, profile-level attenuation, safer saved data and Native volume keys.

### Added
- Saved equal-loudness profiles can be reopened in the calibration wizard with their existing values, identity and notes; profiles have a separate overall level control that attenuates the entire response, including 1000 Hz, without reshaping the EQ
- Native outputs without available hardware volume controls support software volume and mute through the media keys, with per-output saved levels and a passive on-screen indicator; media-key capture requires Accessibility permission
- Optional daily background update checks while the app is running, including login launch; checks are disabled initially and downloading and installing remain manual
- Official package download statistics and badges count DMG/ZIP downloads, including repeat downloads and updates, rather than unique users or installations

### Fixed
- Calibration comparison volume changes affect the current test signal immediately while the reference stays unchanged, for both sine tones and filtered noise
- Auto Preamp and the headroom warning include calibration band boosts and profile-level attenuation at the current processing sample rate
- Newly saved 10-band calibration profiles show their original ten bands in the editor; older profiles without recorded band-mode metadata retain the full editor to preserve their values
- Calibration and personalized profiles, AutoEQ favorites and device-preset assignments are protected against overwriting existing data after loading or decoding errors; personalized profile writes are atomic, and failed writes preserve the previous state
- Switching capture backends releases BlackHole audio units before restoring physical-device sample rates; negotiation preserves the current output rate where possible and handles unequal input/output buffer sizes
- DMG icons and file labels no longer overlap the installation instructions; the included multilingual guide is named Installation.txt

### Changed
- Routing now contains the capture-backend selector and shows the active backend and processing sample rate
- Updated bundled ProjectM from 4.1.6 to 4.1.8 and refreshed pinned build dependencies; expanded regression coverage for asynchronous AutoEQ restoration

### Thanks
- Thanks to @JsyTheDev for testing updates and reporting the calibration, profile and installer issues in #34

## [1.4.7] — 2026-10-24

Manual problem reports and response-based gain matching for room A/B comparison.

### Added
- Settings now provides a privacy-safe diagnostic preview, an optional description, the support address and a Copy Message button; users send the copied report themselves, without automatic uploads

### Fixed
- Room A/B comparison attenuates the bypass phase using a broadband filter-response estimate, recalculates matching after sample-rate changes and clears temporary compensation on stop or profile replacement while preserving the base EQ
- AutoEQ favorites remain unchanged when encoding or the persistence adapter fails

### Changed
- AutoEQ preset loading, index parsing, caches and favorites storage are separated from the interface while preserving request cancellation and preset-application ownership
- Installation and security documentation now describe signed releases and current setup; the repository's example Homebrew cask references the existing signed v1.4.6 release

## [1.4.6] — 2026-10-23

Signed distribution and manual in-app updates, reliable AutoEQ imports, restored calibration state, automatic EQ recovery after sleep, and adaptive ProjectM preset selection.

### Fixed
- AutoEQ imports preserve the source response in 10-band and 31-band modes, account for headroom, and avoid applying preamp attenuation twice
- Newly imported AutoEQ presets apply immediately; reopening the window preserves manual EQ, and switching output devices refreshes the applied preset
- Invalid offline-index updates preserve the existing cache, and failed cache writes are reported as update failures
- EQ rejects non-finite or unstable filter parameters at low sample rates; Native capture rejects invalid sample-rate metadata and failed input setup cannot report a successful silent start
- Audio-route recovery preserves the intent to enable EQ, and idle EQ no longer displays active routing
- Device-change events during sleep and wake recovery no longer discard automatic EQ restoration
- Saving or leaving calibration restores the base EQ; saved room profiles restore notch filters, and closing the room window stops A/B comparison
- Routing shows the actual Native or BlackHole capture status instead of a non-functional input selector
- ProjectM automatic transitions respect Auto and Lock controls; library-driven preset changes update the displayed identity, favorites, and adaptive state
- Exhausted ProjectM preset retries preserve the identity of the last displayed preset, avoid additional retry bursts, and disconnect callbacks safely during shutdown
- EQ database and index generation validate staged data before replacing existing outputs, preserving previous files when parsing, SQLite operations, or publication fails

### Added
- Manual in-app updates through Sparkle: check, download, verify and install signed releases, then restart from the update window; signed feeds and archives are required, and automatic checks, downloads and system profiling are disabled

### Changed
- ProjectM remembers presets that remain slow on each Mac and skips them in automatic rotation and preset navigation for seven days; direct manual selection remains available
- Release builds use Developer ID signing and Apple notarization for the app and DMG, verify matching ZIP/DMG contents and distribution signatures and tickets, publish an Ed25519-signed update feed, and clean up temporary signing credentials before publication
- Updated installation instructions for the signed distribution workflow; microphone and system-audio permissions still require the user's approval

## [1.4.4] — 2026-10-10

Calibration profile persistence, reliable audio-route changes, and ProjectM crash fixes.

### Fixed
- Calibration profiles now remain applied on top of the base EQ after EQ restarts and routing changes in both 10-band and 31-band modes; saved adjustments can be viewed and edited
- Looped calibration playback responds immediately to reference and band-level volume slider changes
- Native-to-BlackHole switching negotiates mismatched device sample rates instead of stalling, and live sample-rate changes rebuild the active EQ and room filters
- Resampler skips unused neighboring samples at zero interpolation phase, preventing stale NaN values from contaminating valid audio
- BlackHole restarts preserve system volume and mute state without treating delayed device notifications as user volume changes
- Internal Native capture devices are excluded from output selection, and routing status reflects the actual active EQ state
- Mono outputs and stale sleep/wake recovery are handled without leaving an obsolete route active
- ProjectM no longer crashes when presets request missing random textures; the pinned 4.1.6 library includes the upstream null-pointer fix
- Manual ProjectM Shuffle keeps the selected category and weight filters, and minimized visualizer windows can be restored from the control panel
- Visualizer IPC callbacks and teardown release resources safely; permission-query errors no longer trigger false watchdog termination
- Audio callback-age diagnostics no longer wrap into extremely large elapsed times during concurrent timestamp updates
- AutoEQ snapshots preserve complete preset state and handle nullable database rows
- Setup instructions and permission prompts match the selected Native or BlackHole backend

### Added
- VoiceOver descriptions for EQ curves and adjustable EQ sliders
- Language-specific app icons with reproducible asset verification
- Audio and IPC regression checks with Address Sanitizer and Thread Sanitizer in CI

### Changed
- Release and setup scripts fail on invalid inputs or failed dependencies and preserve previous builds and mounted work when packaging fails
- ProjectM preset downloads are pinned and verified before extraction
- Updated the bundled AutoEQ database from the October scheduled update
- Removed unused legacy DSP, routing, localization, and design code

## [1.4.3] — 2026-09-27

Audio engine stability, device buffer adaptation, and resampler boundary fixes.

### Fixed
- CoreAudioEngine device setup no longer aborts when input and output devices have differing buffer frame sizes (e.g. AirPods, USB DACs); SPSCRingBuffer adapts mismatched block sizes
- Resampler linear interpolation now enforces strict window boundary checking, preventing reads past available producer samples and eliminating IEEE 754 NaN generation on edge cases
- BiquadFilterVDSP sanitizes incoming non-finite samples and auto-recovers delay lines from transient NaN corruption, preventing permanent silence
- Room correction notch filters are preserved and automatically recalculated when the engine sample rate changes (e.g. 48 kHz to 96 kHz)
- DevicePresetManager ignores the initial startup device notification, preserving the user's selected startup mode (such as Start Clean)
- ProjectM helper audio ring buffer writes samples prior to publishing write index with batch atomic updates, preventing consumer data races and buffer overflow
- ProjectM IPC helper client avoids double-freeing send buffers between timer cancel handlers and deinit

### Changed
- Streamlined onboarding flow by removing obsolete Accessibility permission step, adding reactive audio permission updates with System Settings fallback, and clarifying Native audio capture availability on macOS 14.4+

### Added
- Targeted edge-case unit tests covering resampler boundary limits, DSP NaN recovery, and room filter sample rate rebuilds
- Automated test execution in GitHub Actions Code Quality workflow before release tagging

## [1.4.2] — 2026-09-19

Compatibility with macOS 27, window interaction improvements, and audio engine fixes.

### Fixed
- Restored window dragging and titlebar compatibility on macOS 27 by making window backgrounds draggable and maintaining opaque titlebars
- Routing in active Native (Process Tap) mode no longer displays stale BlackHole input in status and device lists
- Failed Native start restores the previous physical output before falling back to Automatic/BlackHole routing
- Fixed app launch delays caused by synchronous calibration profile decoding during UI initialization
- ProjectM adaptive FPS no longer permanently blacklists slow presets; scales render resolution down first and switches presets after persistent low framerates
- ProjectM startup replay reliably applies category, weight, quality, shuffle, and lock settings selected before helper launch or during IPC reconnections
- AutoEQ preset loading in 10-band and 31-band modes now uses bundled SQLite directly without blocking on network index creation
- Addressed compiler capture warnings in ProjectM helper preset scanning

### Performance
- Published audio peak meter snapshots outside the render callback using lock-free atomics and throttled UI polling to prevent CPU spikes
- Reduced AutoEQ search result rendering workload using `LazyVStack` and single-pass candidate ranking
- Avoided recreating AutoEQ URLSession and network resources on view updates by isolating legacy caching into a dedicated repository
- Extracted pure `EQProcessor` out of `AutoEQView` to reduce SwiftUI re-render overhead

### Changed
- Diagnostics format 3 with bounded in-memory event history, session start markers, and clear audio health metrics
- Local installer retains only the last three verified backups and cleans staging artifacts after install

## [1.4.1] — 2026-08-28

Small UI polish and documentation aligned with the native audio route.

### Fixed
- Main window height now follows its content, removing unused space below the feature list

### Changed
- Installation and setup guidance now describes Automatic native routing on macOS 14.4+ and BlackHole as its fallback

## [1.4.0] — 2026-08-26

Native system-audio capture, unified EQ controls, and safer output switching.

### Added
- A native Process Tap routing backend on macOS 14.4 and later; Automatic mode prefers it and falls back to BlackHole when unavailable
- A manual update checker in Settings that opens the latest GitHub release when a newer version is available
- A live limiter gain-reduction indicator for evaluating output gain without guessing when dynamics are being compressed

### Changed
- Output gain now supports up to +12 dB, with linked-stereo limiting at boosted levels and safety limiting for positive preamp gain
- Auto preamp uses the combined filter response instead of only the largest individual band gain
- EQ controls are consolidated in the AutoEQ window; manual band editing remains available without loading a preset
- AutoEQ favorites use a compact browser while keeping existing saved favorites compatible

### Fixed
- BlackHole routing uses a single effective volume stage, recovers unexpected virtual-device volume changes, and avoids quiet physical output after routing starts
- Audio routing no longer interrupts system streams while the native Process Tap starts
- Restored the selected 10/31-band mode correctly when the app launches
- Outputs without an assigned preset now receive a flat EQ with 0 dB preamp instead of keeping the previous device's curve
- Per-output presets are reapplied even when two devices use the same base preset with different settings; invalid saved mappings fall back to flat EQ
- Automatic native-to-BlackHole fallback no longer shows a stale manual-setup warning
- Restored manual EQ band editing after removing the redundant standalone Equalizer window

## [1.3.0] — 2026-08-16

Audio reliability, safer output control, and privacy-safe diagnostics.

### Added
- Output Boost from +0 to +3 dB, protected by a linked-stereo safety limiter to prevent clipping
- A diagnostic report export in Settings that contains only SystemEQ state and recent app events; it excludes audio, media, device names, identifiers, file paths, and raw macOS logs

### Changed
- SystemEQ now restores the exact last playback configuration — including manual band edits, preamp, and the active preset — after an EQ toggle or app relaunch

### Fixed
- Kept the physical output's volume when routing starts through BlackHole, preventing unexpectedly quiet audio after login launch or restart
- Preamp values now rebuild and affect the live vDSP filter chain
- Turning EQ off and on from the routing screen no longer loses the active preset
- Preserved the intended EQ state when startup routing temporarily fails because an output device is unavailable
- Audio meters show silence as −∞ dB instead of non-finite or implausibly low values

## [1.2.0] — 2026-08-09

Launch reliability overhaul and two community-requested features
([#30](https://github.com/denzam/SystemEQ-for-Mac/issues/30),
[#31](https://github.com/denzam/SystemEQ-for-Mac/issues/31)).

### Added
- Auto-switch preset per output device (opt-in): the preset applied on each output is remembered and re-applied when you switch outputs, and launch restore follows the connected output (#31)
- "Hide Dock Icon" setting: run the app from the menu bar only; the two icon toggles guard each other so the app always stays reachable (#30)
- The AutoEQ window now remembers the last applied preset of any origin — database presets included — and shows it on open without touching the running EQ

### Fixed
- "Launch at login" never actually registered a login item; the toggle now uses the system service, reflects the real registration status, and reverts when the system refuses
- The saved preset was not restored on launch in 31-band mode (band array rebuilt one run-loop turn too late)
- EQ state was not restored at all when the app auto-started at login without opening a window
- Opening the AutoEQ window could silently replace the active preset with a stale custom import or a flat all-zero EQ
- A failed startup restore (device not yet available, permission not yet granted) permanently disabled future restores
- Oversized gain arrays could crash the 10-band apply path
- Database update checks no longer report success without checking; buffer sizes follow the actual `MaximumFramesPerSlice` the audio units accept
- Running the test suite no longer erases the developer's saved preset

## [1.1.2] — 2026-07-26

Security audit follow-up. See [SECURITY.md](SECURITY.md) for the full audit
report, including findings accepted as known risk.

### Security
- Pinned all GitHub Actions to full commit SHAs so a retargeted version tag cannot alter the workflow that builds and publishes releases
- Audio render callbacks now validate the frame count supplied by CoreAudio against the preallocated buffer capacity instead of trusting it
- Imported `.txt` presets are bounded in size and filter count, and every gain and preamp value is checked for range before it reaches the audio engine

### Added
- `SECURITY.md` with the vulnerability reporting process, security model, and audit history

## [1.1.1] — 2026-07-25

Reliability, security, and release-readiness update.

### Fixed
- Prevented high idle CPU usage caused by app-wide UI updates from the peak meter
- Restored EQ routing safely after sleep/wake, output-device disconnects, and device replugging
- Preserved the real system output and original device sample rates when routing stops or the app quits
- Hardened ProjectM IPC against stale connections, descriptor reuse, partial writes, and cross-session responses
- Fixed FTS5 searches for headphone names containing punctuation
- Restored warnings and errors to Release-build logging

### Changed
- Updated BlackHole integration to 0.7.1 and made its update checker fail safely
- Added release tests and version verification to the GitHub Actions release workflow
- Standardized contributor instructions for any AI-assisted or manual workflow

## [1.1.0] — 2026-06-13

Preset persistence, app-wide tooltips, and a major visualizer overhaul.

### Added
- Imported `.txt` AutoEQ presets now persist across app and Mac restarts (stored as raw text + preamp) and can be saved to favorites — no need to re-import after a reboot
- App-wide native tooltips: hovering truncated text shows the full value after a short delay, without shifting any layout
- Visualizer quality picker (Low / Medium / High) that live-adjusts render resolution, plus a visible FPS counter in the status bar
- Full preset browser: every visualizer preset grouped by category with search and visualizer-specific favorites; picking a preset outside the current filter switches to "All" automatically

### Changed
- Visualizer "Auto" toggle now also stops timer-based preset switching when off, so a chosen preset stays put
- Heavy presets adaptively lower render resolution to hold a high framerate; presets that stay below 30 FPS for a couple of seconds are blacklisted and auto-skipped (only while Auto is on and Lock is off)

### Fixed
- Removed the redundant Show/Hide favorites button in AutoEQ (the bookmark counter is the single toggle)
- Visualizer preset list could come back empty: the large list response shared the audio IPC queue and overflowed the socket buffer — reads now run on a dedicated queue and both sides drain/write fully
- Quality changes are no longer queued behind render frames on the main runloop, so the picker responds immediately even on slow presets

## [1.0.7] — 2026-05-30

New AutoEQ import feature plus localization fixes.

### Added
- AutoEQ window now supports importing user-supplied `.txt` presets via a new "Import .txt" button. Auto-detects four formats: AutoEQ Parametric, AutoEQ GraphicEQ, AutoEQ FixedBandEQ, and EqualizerAPO (incl. Peak / Low Shelf / High Shelf / Low Pass / High Pass filters). Parametric bands are expanded to the current 10/31-band grid via the existing biquad-response math in `EQConverter`, so the audio hot path (`BiquadFilterVDSP`, `SPSCRingBuffer`, `CoreAudioEngine`) is unchanged
- Four new localized strings (EN/IT/UK) for the import button, tooltip, success and error messages

### Fixed
- AutoEQ window no longer kept stale English text in the index-status label ("Index: N (updated X weeks ago)") after switching language while the window was open. The status is now derived from raw `(count, timestamp)` state and reformatted on every redraw, so a language change is reflected immediately
- AutoEQ window now refreshes its localized labels live when the language is changed from the Settings window. `LocalizationManager` and `AudioEngine` are held via `@StateObject` instead of `@ObservedObject`, which guarantees the `@Published` subscription survives container-driven view rebuilds
- Switching band mode (10 ↔ 31) right after importing a custom parametric preset now re-maps and re-applies bands even when the cached `parsed10` and `parsed31` arrays share the same instance

### Changed
- CI: bumped `softprops/action-gh-release` from `v2` to `v3` to move the release workflow off the deprecated Node.js 20 runtime ahead of GitHub's mid-2026 cutoff

## [1.0.6] — 2026-05-16

Follow-up to v1.0.5.

### Fixed

- `LocalizationManager.setLanguage(_:)` no longer issues a redundant `queue.async { saveLanguage() }`. The `@Published currentLanguage` already persists via its `didSet`; the extra write could race ahead of the main-thread update on background-thread callers and store a stale value to `UserDefaults` (#21)

## [1.0.5] — 2026-05-16

Critical hang fix and a rendering regression in AutoEQ.

### Fixed

- App froze on the main thread when switching language after opening and closing the Visualizer. `LocalizationManager.setLanguage(_:)` no longer dispatches the `@Published` write through a `queue.async(.barrier)` that could deadlock against SwiftUI layout-time reads of `localizedString(for:)`; the getter is now lock-free and the save runs on a background queue without a barrier
- AutoEQ window labels ("Type a model name to search", "Band Mode", "Favorites", "Mapped Preview") rendered upside-down after a language change. The animated `blur(radius:)` cycle in `ViewBlurModifier` left CALayer transforms in an inconsistent state for the affected Text views; the modifier is now a no-op

## [1.0.4] — 2026-05-16

Robustness improvements and Code Quality cleanup.

### Changed
- Repository-wide `swiftformat` pass to clear pre-existing violations and unblock the Code Quality CI workflow (#12)

### Fixed
- Preset archive root selection now requires the candidate entry to be a directory and short-circuits on filename, so a stray `README` / `LICENSE` at the archive top level cannot be picked as the presets root (#11, #12)

## [1.0.3] — 2026-05-16

Performance follow-up to v1.0.2.

### Changed
- `ProjectMHelper` scans ~9,800 preset files on a `.userInitiated` queue instead of the main thread, eliminating the UI hang seen on first run (#8)
- Preset archive extraction filters out macOS-generated metadata folders (`__MACOSX`, dotfiles) when locating the content root (#8)

## [1.0.2] — 2026-05-16

Bug-fix release.

### Fixed
- Visualizer launched with `0 presets` because `~/Library/Application Support/SystemEQ/presets/` was never provisioned by the installer or the Cask — only projectM's idle preset rendered and the category picker was empty. `ProjectMHelper` now downloads `presets-cream-of-the-crop` on first run when the directory is empty, then populates the playlist without a restart (#5)

## [1.0.1] — 2026-05-16

Installer UX improvements. No application code changes.

### Added
- DMG ships with a custom background image showing the drag-to-Applications arrow and Gatekeeper bypass instructions
- `README - HOW TO OPEN.txt` bundled inside the DMG window (English, Italian, Ukrainian) with first-launch steps and Privacy & Security guidance
- `dmg-assets/generate-background.swift` generator script invoked from the release workflow

### Changed
- Release workflow (`.github/workflows/release.yml`) copies the `dmg-assets/README - HOW TO OPEN.txt` and renders the background before calling `create-dmg`

## [1.0.0] — 2026-05-10

First public release.

### Added
- 10/31-band parametric equalizer with `BiquadFilterVDSP` (vDSP_biquad fast path)
- AutoEQ database integration: 8 665 headphone models, 8 850 presets (SQLite, 18 MB)
- Calibration module: hearing test, custom profiles, A/B comparison
- BlackHole 2ch integration with automated Setup Assistant
- Real-time visualizer: Spectrum, Waveform, Particles, Psychedelic (ProjectM helper)
- Multi-language UI: English, Italian, Ukrainian
- AppKit `NSStatusItem` menu bar controller
- GitHub Actions release workflow producing unsigned `.dmg` and `.zip`
- Homebrew Cask formula with automatic quarantine flag removal

### Changed
- Audio engine: real `vDSP_biquad` replaces scalar implementation (~29× faster callback)
- Filter swap is lock-free via `std::atomic<Filter*>` exchange
- `SPSCRingBuffer`, `BiquadFilterVDSP`, `PeakMeter` migrated to C11 atomics
- `ProjectMHelper` / `ProjectMHelperClient` migrated off deprecated `OSAtomic`
- Welcome window placement now uses the active `NSScreen`, not `NSScreen.main`
- Idle CPU usage reduced from ~30 % to ~16 % after switching to `NSStatusItem`

### Fixed
- Audio callback overload caused by debouncing + lock-free filter swap
- Visualizer freeze on fullscreen toggle (Metal configuration)
- Buffer-size mismatch between input and output AUHAL units
- Real-time thread policy now applied to the audio callback thread

[1.4.4]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.4.4
[1.4.1]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.4.1
[1.4.0]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.4.0
[1.3.0]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.3.0
[1.2.0]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.2.0
[1.1.2]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.1.2
[1.1.1]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.1.1
[1.1.0]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.1.0
[1.0.7]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.7
[1.0.6]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.6
[1.0.5]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.5
[1.0.4]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.4
[1.0.3]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.3
[1.0.2]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.2
[1.0.1]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.1
[1.0.0]: https://github.com/denzam/SystemEQ-for-Mac/releases/tag/v1.0.0
