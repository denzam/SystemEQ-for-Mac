# Contributing to SystemEQ for Mac

Thanks for your interest in improving SystemEQ. This is a small, focused
project — external contributions are welcome, but please read this before you
start so you do not waste effort.

## How contributions work

- **Contributions are welcome.** Bug fixes, documentation, translations,
  community EQ presets and focused code changes from any contributor can be
  submitted as pull requests.
- **Ask first for larger changes.** Open a GitHub Discussion (Ideas) or an
  issue before starting a new feature, a UI redesign or a large refactor, so
  the scope can be agreed before you write code. Small bug fixes, docs fixes,
  localization updates and community presets can go straight to a PR.
- **One maintainer reviews and merges.** Repository write access, merge
  decisions and releases stay with the maintainer. Every PR is reviewed before
  merging and may receive change requests or be declined if it is out of scope.
- **No guaranteed timeframe.** This is a single-maintainer hobby project, so
  reviews happen on a best-effort basis. If a PR has been quiet for a while, a
  polite comment is welcome.
- **Keep PRs small and focused.** Base each PR on current `main`, keep one fix
  or feature per PR, and separate refactoring from behaviour changes.
- **Authorship is preserved.** Accepted commits keep your authorship. No
  separate CLA is required; by contributing you agree your changes ship under
  the project license below.
- **Be respectful.** Keep issues, Discussions and reviews constructive and on
  topic.

## Ground rules

- **License:** SystemEQ is distributed under **GPLv3**. By contributing you
  agree your changes ship under the same license. Closed-source forks are
  not allowed.
- **No paid features.** The app is and will remain free. Donations are
  fine; paywalls, "pro" tiers, telemetry, or analytics will not be merged.
- **Signing is required for public releases.** Since v1.4.6, official releases
  use Developer ID signing and Apple notarization, with signed Sparkle updates.
  Contributors can build and test locally without the maintainer’s certificate,
  private keys or notarization credentials. Never commit credentials or private
  keys. App Store entitlements and sandbox compatibility are outside this project.

## Reporting issues

1. Search [existing issues](https://github.com/denzam/SystemEQ-for-Mac/issues)
   and [Discussions](https://github.com/denzam/SystemEQ-for-Mac/discussions) first.
2. Include: macOS version, Mac model (Apple Silicon / Intel), SystemEQ
   version, BlackHole version, exact steps to reproduce, and any console
   output (`Console.app` → filter `com.denzam.SystemEQ`).
3. For audio glitches, attach a 5–10 s recording or a description of the
   sample rate / buffer size in use.
4. Remove personal data from screenshots, logs and diagnostic reports before
   posting. Report security vulnerabilities privately as described in
   [SECURITY.md](SECURITY.md).

## Development setup

- Xcode 16.2 or newer
- macOS 13 (Ventura) or newer
- macOS 14.4+: Automatic audio backend uses native capture; BlackHole 2ch is
  needed for macOS 13–14.3, fallback and explicit BlackHole-mode runtime tests

```bash
git clone https://github.com/denzam/SystemEQ-for-Mac.git
cd SystemEQ-for-Mac
open "SystemEQ for Mac.xcodeproj"
```

There is no `Package.swift` — the project is a plain Xcode project.

## Coding conventions

Defined in [`AGENTS.md`](AGENTS.md). Highlights:

- Logging: `dlog(_:category:)` only — never `print`. **Never** log inside
  the audio render callback.
- Localization: `LocalizationManager.shared.text(for: .key)` — do not
  hardcode UI strings.
- Feature flags: check `FeatureRegistry` before adding a new feature.
- Section markers: `// MARK: - Name`.
- Performance markers: `// ⚡` for hot-path code, `// 🔧` for
  thread-safety-sensitive code.
- The audio render callback must remain RT-safe: no locks, no allocations,
  no Swift runtime calls that can block, no `dlog`.

`BiquadFilterVDSP` is the production filter (real vDSP, batch processing).
Do not replace it with the scalar `BiquadFilterChain` fallback.

`SPSCRingBuffer` is lock-free with C11 atomics. Do not change its size or
its memory ordering without a benchmark.

## Localization

SystemEQ ships English, Italian and Ukrainian. New languages and translation
updates are welcome; translations should be maintained as new UI strings are
added.

- Add the language to `AppLanguage` in `SystemEQ for Mac/LocalizationManager.swift`,
  add its `displayName` and `flag`, and add a `Translations_<LANG>.swift`
  dictionary in `SystemEQ for Mac/Localization/` containing every
  `LocalizedString` key. Add the new Swift file to the Xcode project target.
- Keep English as the default language and make new languages opt-in in
  Settings → Language. Existing users must keep their selected language.
- Do not disable Sparkle updates, change signing, notarization, entitlements or
  release workflows for a localization. Upstream builds and update feeds must
  stay compatible.
- Update `AppIconManager` and its tests for the new language case (add localized
  icon assets or use the default app icon fallback), and update
  `LocalizationManagerTests` so all languages cover all keys.
- Add a translated README (for example `README.<lang>.md`) and link it from the
  existing READMEs. Update `CHANGELOG.md` under `## [Unreleased]`.
- Run the Xcode tests (including `LocalizationManagerTests` and
  `AppIconManagerTests`) and `./Scripts/code_quality_check.sh`.

## Community EQ presets

1. Make sure you can share the preset under GPLv3 and note its measurement
   source (or that it was tuned by ear), rig, headphone edition and impedance in
   the PR description. Do not include personal data or copied measurement data
   you do not have permission to redistribute.
2. Add a UTF-8 AutoEq parametric `.txt` file to `Scripts/CommunityPresets/`
   with a `Preamp:` line and at least one enabled filter. Use the
   [DT 770 Pro X preset](Scripts/CommunityPresets/Beyerdynamic%20DT%20770%20Pro%20X%20%C2%B7%20Alpagan%20Barut.txt)
   as an example.
3. Add an entry to the [catalog index](Scripts/CommunityPresets/index.json)
   with the preset's filename in `file`. Use the exact headphone model and
   note the edition or impedance in `name` when relevant. Each combination
   of `brand`, `model`, and `author` can appear once.
4. From the repository root, run `python3 Scripts/test_eq_database_builder.py -v`
   on macOS before opening the PR. The scheduled database rebuild picks up
   merged presets.

## Pull requests

1. Fork → branch from current `main` (`feature/your-feature` or `fix/short-description`).
2. Keep PRs small and focused. One feature or one fix per PR. Link the related
   issue or Discussion.
3. Enable the pre-commit hook once per clone (`git config core.hooksPath .githooks`),
   or run `./Scripts/code_quality_check.sh` directly.
4. Run the relevant tests locally and note what you tested, which macOS
   version and audio hardware you used, and what remains untested.
5. Update `CHANGELOG.md` under an `## [Unreleased]` section.
6. If you change behaviour visible to users, update all three READMEs
   (`README.md`, `README.ua.md`, `README.it.md`). If you add a new language
   README, link it from the existing READMEs too.
7. Open the PR against `main`. Describe what changed and how you tested it.
8. Be ready to answer review questions or make focused follow-up changes.

## What is unlikely to be merged

- Telemetry, crash reporting, or network calls unrelated to AutoEQ data,
  ProjectM presets or user-initiated app updates.
- App Store / sandbox compatibility shims.
- Code obfuscation, licensing checks, or DRM.
- Large refactors without a prior issue or Discussion discussing the motivation.

## Questions

Open a [GitHub Discussion](https://github.com/denzam/SystemEQ-for-Mac/discussions)
— use **Q&A** for usage questions and **Ideas** for feature suggestions — or
an issue tagged `question`.
