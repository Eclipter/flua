# Remaining work

Current capabilities and limitations are listed in [FEATURES.md](FEATURES.md). This plan contains only unresolved implementation and validation work. Remove completed tasks instead of keeping checked entries. Record verified capabilities and evidence in FEATURES.md and the relevant documentation.

Flua stores the library locally. It connects to wallpaper publishers for browsing and downloads, and to GitHub for Sparkle updates. Automatic update checks are enabled by default and can be turned off. Other network services, community features, profiles and additional third-party runtime dependencies remain out of scope.

## Audit follow-ups (2026-10-28)

Keep the audit numbers below when referring to these tasks. Native coordination reproductions used a stubbed OS boundary; they do not establish real-system behavior.

- **4. P2 — Verify native restoration after removal.** Verify OS restoration separately with disposable fixtures. Blocked on the current host: the prior Flua wallpaper provider ran from a deleted build path and has since exited; reliable restoration of that playback has not been established.
- **5. P2 — Verify native edit refresh after Quit.** Separately verify saved trim and cover settings in real native playback after Quit, using a disposable matching-catalog build and a reliably restorable system baseline. Blocked on the current host: the prior Flua wallpaper provider ran from a deleted build path and has since exited; reliable restoration of that playback has not been established.

## Audit remediation batch (Flua 0.1.8)

- **F01** Make Stop, Set Playlist, Previous and Next use the display selection and mirroring mode shown in the controls. Test both mode transitions and empty and single-display selections with a stub.
- **F04** Limit native refresh after removal in Per Display mode to affected active displays and displays with pending cleanup. Preserve Mirrored group behavior and test with an unrelated display whose choice has changed or whose file is missing.
- **F05** Retain queued Lock Screen cleanup after a Desktop-only Apply. Clear the pending marker after successfully restoring the affected surface and test the sequence with independent surfaces.
- **F06** Acknowledge native refresh work item by item after success. Retain failures for bounded retries and persist unfinished work or report it at Quit. Test recovery from catalog, assignment and edit failures.
- **F07** Roll back failed preference saves and apply UI changes only after the save succeeds. Commit Undo Import as a single mutation and keep it available after failure. Test failed saves for blocked tags, Dock visibility and multi-item undo.
- **F08** Stop accepting imports and package exports during Quit. Wait for active transfers to finish or cancel and clean up before exit. Test that interrupted transfers leave no uncommitted copies or staging files.
- **F09** Check whether the exact bundle being replaced is running and ask the user to quit it before retrying. Test that unrelated Flua copies stay running and a live target is never replaced.
- **F10** Track original catalog downloads separately from publisher credit. Deduplicate and repair only known originals, preserve edited variants and test libraries with legacy entries, missing files and both variants and originals.
- **F11** Validate staged package exports with the importer’s size and attribution checks before publishing them. Preserve credits, use the bundle version and test successful round trips and rejected exports at the limits.
- **F12** Validate thumbnail origins before showing catalog cards and fetch images through the bounded HTTPS policy. Test that initial requests and redirects stay within the publisher’s allowed hosts.
- **F13** Skip scheduled native Apply when the wallpaper and mode stay the same. Preserve playlist timing and manual reapply, and test repeated advancement with one eligible item.
- **F14** Assemble app and extension release bundles in fresh, build-owned directories and replace outputs after validation. Test that obsolete files from prior or failed builds stay out of the archive.
- **F15** Compare protected native store values during refresh verification and allow only expected system rewrites. Test that changed provider IDs, changed configuration values and missing fields fail verification.
- **F16** Keep lint and add a compatible Apple Silicon macOS CI job for `make test`, `make build` and `make wallpaper-test`. Record those checks locally before release until a suitable runner is available.
- **F17** Apply fit, speed and dimming drafts by wallpaper ID in a single pass. Test zero, one and several drafts in a large library and check that other fields are preserved.
- **F18** Move online movie preview file operations off the main actor. Preserve range limits, cancellation and temporary file cleanup. Verify UI responsiveness during slow file operations.
- **F19** Align the README and contributor guidance on local storage, online discovery and optional update checks. Update FEATURES.md to explain when Stop is disabled and verify the description with an empty display selection.
- **F20** Publish the catalog once per revision when its watcher reattaches. Preserve the initial publication and playback refresh, and test writes, atomic replacements and failed reattachment.

## Real-system validation

Use disposable libraries and matching catalog builds. Follow the [integration and rollback procedure](DEVELOPMENT.md#lock-screen-integration-checks); standalone tests and application smoke do not establish system playback behavior.

- Currently blocked: verify native fullscreen entry/exit pause and resume on multiple physical displays. A second physical display is unavailable; current evidence covers only the built-in display on one Mac.
- Currently blocked: verify independent and linked Desktop/Lock Screen choices, modes, Stop, restart and disconnect/reconnect with multiple physical displays. A second physical display is unavailable. Include automatic playlist advancement while another selected display remains stopped, Desktop assignment routing and restoration.
- Currently blocked: verify sleep/wake provider recovery. Active `PreventUserIdleSystemSleep` assertions from runningboardd, sharingd, powerd and ChatGPT prevented a safe sleep transition during the 2026-10-25 check; no power policy was changed. Visible provider output across two built-in Retina scaling modes passed; see the [recorded display results](../Sources/WallpaperExtension/README.md#retina-scaling-and-sleepwake-check).
- Currently blocked: verify HDR output on suitable hardware. A dedicated HDR display is unavailable; the built-in display's limited HDR capability is insufficient for full HDR validation.

Update capability claims only after the relevant checks pass. Keep untested OS versions and hardware explicitly unverified.

## Compatibility cleanup

- Retire the `.bdpkg` name across Discover and import UI, user documentation, file associations, package parsing and related tests. Preserve import support for existing valid archives by letting users rename them to `.zip` before importing; remove the extension-specific handling only as part of that coordinated change.
