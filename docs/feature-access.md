# Adding a macOS feature to Features & Permissions

Register the feature once in `AppModel.featureCatalog` in `Orvlet/Configuration/FeatureAccess.swift`. Supply a stable ID for UI automation, a symbol, a localized name and the information the user needs to decide. Explain any external recipient and when it receives data. Build entries from the active configuration, without requesting access or changing preferences.

- For an app preference, bind the existing persisted value and its setter. For a system-only feature, declare its system requirements without a switch. Use the same requirements for shared resources such as Accessibility. The catalog deduplicates them before requesting access.
- Entries default to advanced. Mark a feature `.everyday` only when the first-run action should also enable it. Keep its primary entry available during onboarding even if another setting is off. Use `prerequisite` to explain a disabled control. Opening the center or upgrading never applies the first-run action.
- A new macOS permission needs a `SystemAccess` adapter with a quiet check, an explicit request and a System Settings destination, plus any required purpose strings and entitlements. Check both the actual authorization and the target at execution. A saved preference cannot establish a macOS grant.
- The first-run action never authorizes takeover. For target-specific automation, the approved operation provides the actual target. Keep each takeover confirmation scoped to one operation.

Run the background `composer-input` check. Its fixtures exercise registration, shared permissions, restart, revocation, a missing Calendar grant, and takeover. The check uses simulated grants and offscreen windows. Never modify system privacy settings to run it.

## WebKit permission inventory

Settings → Data → Features & Permissions → System permissions lists both feature requirements and additional macOS resources. **Request all system permissions** walks registered feature requirements and every `MacPrivacy` entry with the `prompt` route. It leaves preferences for external services and desktop takeover alone. Opening the list, inspecting devices, and running generated-card probes must never show a permission dialog.

| Access path | Resources | What the app can establish |
|---|---|---|
| Native capture | Camera, microphone, screen and system audio | A visible project opens a native panel on a trusted click. The user chooses the source and starts capture. Photo, sound, screenshot and movie files go to a destination the user selects. System audio is opt-in. Local audio recording does not use the dictation service. |
| Feature-specific grants | Calendar data, Accessibility, Apple Events | Check Calendar automation and data access separately. Automation is specific to the receiving app. TextEdit draft creation and Calendar actions have separate sandbox targets. |
| Additional requests | Contacts, reminders, Photos, speech recognition, media library, notifications, location, Bluetooth, input monitoring | Inspect or request the platform grant. An approved grant alone does not provide a tool to enumerate records, read input, or send them to a model. |
| On use | Files, folders, removable and network volumes, local network, clipboard | Respect the selected file or folder, host operation and OS prompt for the current resource. |
| Signing and hardware | Network client/server, USB, printing, standard media and download directories | Check the signed entitlements. A declaration does not verify hardware availability or connectivity. |
| Managed by macOS | Full Disk Access, App Management, Developer Tools, HomeKit, Motion & Fitness, Focus, Remote Desktop, browser passkeys | Provide settings destinations. Eligibility, additional capabilities, hardware or administrator control may apply. Do not report these entries as granted. |

Use `SystemAccess` for requirements shared by registered features. Add other macOS resources to `MacPrivacy` with their actual access route. The UI, batch request and `device_capabilities` discovery derive their entries from these catalogs. Declare purpose strings in `scripts/WebKitPrivacy.plist` or the existing Xcode target settings and sandbox capabilities in `Orvlet/Orvlet.entitlements`. Review both architectures of the signed app. A working project action also needs an executable implementation, a discoverable binding and verification of its output.

Run `python3 scripts/check.py card-contracts core composer-input memory` in the background. The capture checks use synthetic frames and sound, temporary files and simulated grants. They cover cancellation, denial, stale controls, replay and file readback. Hardware, real consent prompts, the macOS sharing picker and live system audio still require a separate controlled-device test.
