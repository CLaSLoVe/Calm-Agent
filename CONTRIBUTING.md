# Contributing to Orvlet

Orvlet is a native macOS side-screen assistant. A task keeps its state, controls,
conversation and source across compact and expanded views. Contributions should
preserve that continuity and the calm Pearl & Ink visual language.

Read the [product contract](docs/architecture/product-contract.md) and
[architecture map](docs/architecture/README.md) before changing behavior.

## Build and run

Use a Mac with Xcode (including its command-line tools), Python 3, and a logged-in
desktop session. The project targets macOS 14. Open `Orvlet.xcodeproj`, select the
**Orvlet** scheme and **My Mac**, or build from the repository root:

```sh
./scripts/build.sh Debug
open .build/Build/Products/Debug/Ferrila.app
```

The macOS build scripts and `scripts/check.py` share a per-user lock across
checkouts and allow up to four parallel compiler jobs per build.
Each run has a private workspace.
Standalone Debug builds keep the app at its usual path. Checks retain their
reports and screenshots. The runner removes its compiler output and temporary
test profiles on success, failure or cancellation. A later invocation reclaims
interrupted workspaces after their processes exit. Explicit build directories
(`--build-root` or `ORVLET_DERIVED_DATA`) belong to the caller.

Native builds keep the verified CEF download for offline reuse and unpack it
for each run. Replacing the primary release retains the two latest rollback
bundles in `.local/build-backups`. User-installed extensions live in the local
Chromium profile, outside the build workspace.

No model credentials or signing account are required to compile or run local
fixture checks. Configure your own provider in **Settings → Models** for real
requests. Review access in **Settings → Access**. The project uses Xcode's
filesystem-synchronized groups; Swift files added under `Orvlet/` or
`Tests/AppChecks/` are picked up automatically.

Run `python3 scripts/app_backup.py dist/Ferrila-WebKit.app` before replacing an existing release.
`./scripts/build.sh Release` builds `dist/Ferrila-WebKit.app` for Apple silicon and Intel.
It checks the bundle for credentials, signs it locally, and verifies its signature.
The signing script uses `ORVLET_SIGNING_IDENTITY`, a local certificate fingerprint,
a single matching identity, or an ad hoc signature. Local builds do not include
Apple notarization. See the [WebKit update guide](docs/architecture/webkit-updates.zh-CN.md)
for signed archive and feed preparation.

`./scripts/build.sh Release --system-browser` creates `dist/Ferrila-Browser.app`.
This variant does not use macOS App Sandbox, because installed browser processes
cannot inherit Orvlet's sandbox. Chromium's own renderer sandbox remains enabled.
The standard build and its entitlements are unchanged. See
[default-browser ownership and compatibility](docs/system-browser.md).

## Work on a change

1. Choose the owning feature folder from the architecture map. Keep business
   behavior out of view bodies and startup code. Runtime and data services accept
   narrow dependencies; adapters at the composition root own application state.
2. Preserve stored schemas and migration readers. Renaming a Swift type is not a
   reason to change saved JSON keys, preference keys, task IDs or tool wire names.
3. Use existing task ownership, revision, verification and cancellation boundaries.
   A late response must not replace a newer edit or resurrect a closed task.
4. Keep primary controls direct and permanent chrome sparse. Use
   `Orvlet/Presentation/CalmVisualStyle.swift` for native and generated UI.
5. Format changed Swift files with `xcrun swift-format format --in-place <files>`.
   The root `.swift-format` defines the shared style; `scripts/format.sh` formats
   the complete source and native checks.

## macOS intent and recovery

For predictions, typed requests, follow-ups and fast paths, the model chooses the
action, object, card grouping and delivery. Never infer these from keywords,
regular expressions, prefixes, app identity or candidate order. Execute only
against validated handles. If a target disappears, stop. An explicit `unsure`
requires clarification even if only one candidate remains.

Opening the command bar with an empty draft asks the model for one to three
useful suggestions, even without a selection, history or Accessibility access.
Pass available capabilities, anonymous activity counts, time-of-day habits and
aggregate feedback. The model can propose a new task. Never fill the bar with
fixed commands. An empty passive observation makes no request.

Keep unrelated titles and events out of launch predictions. A view opening
automatically does not establish focus. Bind suggestions about selected text
or readable documents to the source. Once the person types, the model can
address other tasks explicitly or abstain. Feedback categories never route
execution.

Keep privacy screening separate from intent. Allow ordinary numbers such as 25
and block sensitive material before cloud prediction. Pass small active memory
sets directly to the model. Rank larger sets with local sentence embeddings.
If ranking is unavailable, keep only the context that fits the budget.

Share one retry across failed collection and replanning for a request. Bound
reads and inference with deadlines, discard late results and never replay a
possibly completed write. Run `python3 scripts/check.py composer-input memory core`
after changes to these paths. These checks exercise player targeting, numeric
drafts, sensitive inputs, semantic recall, clarification and retry limits.

## Validate the behavior

```sh
# Short background checks for startup, task handling and recovery:
python3 scripts/check.py
# With a current Debug build, select the affected suite:
python3 scripts/check.py --skip-build memory
# For a full background regression run:
python3 scripts/check.py --skip-build --full
# Visible UI checks only when explicitly requested and the desktop is available:
# python3 scripts/check.py --skip-build --show-ui consistency side-screen
```

For runtime/data boundary changes, `./scripts/check-services.sh` also type-checks
those services without application, agent, browser or view source files. This
quick architectural check does not launch the app or call a provider.

The default runs only `core`. Use `--full` for the broader background suites.
Visible suites require `--show-ui` and an explicit user request; do not run them
while the user is working. Reports stay under `.local/checks/`. Native WebKit
checks still need a desktop session outside the restricted coding sandbox.
See [check ownership](docs/architecture/checks.md) before adding a check; avoid
repeating a shared group in another umbrella suite.

Inspect actual rendered UI and interactions for visual changes. A clean build
cannot establish layout quality or that a public service worked. Debug live
checks explicitly require `--allow-live-services`; they use the configured
provider and may incur charges or perform the actions named by that check.
Do not run them against private tasks or personal data as fixtures. Report what
was tested and what still depends on real-provider acceptance.

## Privacy and pull requests

- Keep keys in the application's private local credential store. Never put real
  keys, exported user sessions, pairing codes, screenshots of private data, or
  signing material in the repository or app resources. `.gitignore` is only one
  layer; source, staged/history and bundle scans protect different boundaries.
- Use synthetic fixture values. Test failures must not print credential values.
- Before a commit, run `python3 scripts/credential_check.py --staged`; before
  publication, run `python3 scripts/repository_check.py` on the prepared index.
  The publication check intentionally rejects unstaged changes to tracked files.
- Describe the user-visible problem, resulting behavior, compatibility impact,
  and relevant verification. Include actual rendered evidence for UI changes.
  Avoid bundling unrelated cleanup with a small behavioral fix.

Browser and MCP adapters live in `integrations/`. Browser script changes must
update both the app resource and adapter copy; the portable tests enforce parity.
