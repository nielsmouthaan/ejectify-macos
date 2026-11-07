# Changelog

## Unreleased

- Allow up to 60 seconds for a slow mount after wake before checking whether the volume still needs recovery.

- Changed eject mode to use the same volume list and saved selections as unmount mode. Selecting one volume can eject unchecked sibling volumes on the same disk.
- Improved operation timing by using Disk Arbitration directly for mount, unmount, and eject workflows, while retaining `diskutil` only for encrypted APFS recovery.
- Changed encrypted APFS recovery to check lock state after each failed mount, unlock and mount confirmed locked volumes immediately, and retry other failures normally.
- Fixed stable volume identification and reconnect handling when Disk Arbitration supplies Core Foundation UUID values.
- Improved privileged-helper validation and updates so incompatible installed helpers are replaced before disk operations, while keeping ejected volumes excluded from automatic remounting.

## 2.1.0

- Added an opt-in whole-disk eject mode for automatically and manually ejecting selected devices without attempting to remount them, including forced-unmount preparation when Force Unmount is enabled.
- Added native-first unlocking and remounting of encrypted APFS volumes, with an optional Ejectify Keychain password fallback that can be disabled from the menu.
- Improved automatic remount reliability for volumes that take time to become available or unmount later than expected around sleep and wake.
- Improved diagnostics reports with clearer app, privileged helper, and macOS disk-operation logs.
- Improved menu reliability when managed volumes mount, unmount, or are renamed.

## 2.0.6

- Fixed discovery of mounted volumes whose Disk Arbitration metadata does not provide a volume name.

## 2.0.5

- Added raw mounted volume discovery metadata to diagnostics reports to help troubleshoot volumes missing from Ejectify.

## 2.0.4

- Added the ability to export a diagnostics report for troubleshooting.
- Aligned menu item capitalization to match Apple system style.

## 2.0.3

- Restored automatic unmount triggers for when the screen is locked or the screen saver starts.
- Expanded and refined localizations for the restored trigger labels.

## 2.0.2

- Cleared stale remount candidates when managed volumes remount outside Ejectify's own mount flow, preventing redundant remount attempts and improving resolved-disk logging.

## 2.0.1

- Added external non-ejectable volumes to the discovery list so more removable media is surfaced consistently.

## 2.0.0

- Added a first-launch onboarding flow with improved presentation, localized copy, and clearer elevated-permissions guidance.
- Introduced privileged helper routing and refined disk operation handling, remount retries, sleep/wake behavior, and logging.
- Added a global shortcut for `Unmount all`.
- Improved packaging, notarization, Sparkle update handling, and release tooling.
- Expanded and corrected localizations, including alignment with Apple system wording for disk ejection strings.

## 1.2.2

- Added support for internal but ejectable volumes such as SD cards.
- Fixed a code signing issue in the release process.
- Added Turkish and Brazilian Portuguese localizations and updated German translations.
- Cleaned up warnings, versioning, and documentation updates around the release.

## 1.2.1

- Fixed a build issue affecting the release.
- Restricted the volume list to external volumes.
- Added extra logging to help debug disk and sleep behavior.
- Added an FAQ section and enabled Italian translations.
- Updated French and Spanish localizations and refreshed the README.

## 1.2.0

- Added `Unmount all`.
- Added a forced unmount option for managed volumes.
- Added a delay before remounting volumes.
- Expanded the app's localization coverage, including Arabic.

## 1.1.0

- Updated Hindi translations.

## 1.0.0

- Initial release of Ejectify.
