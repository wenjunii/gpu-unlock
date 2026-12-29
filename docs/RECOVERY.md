# Recovery for the tested laptop

## Stock startup

Press **F11** at power-on and choose **Windows Boot Manager**. A different measured boot path may request the BitLocker recovery key. Use the existing key privately; do not paste it into chat, issues, files in this repository, or logs.

To keep stock startup, enter BIOS with **Delete**, put Windows Boot Manager first under **Boot / UEFI Hard Disk Drive BBS Priorities** (wording varies), and save. Secure Boot can remain enabled.

## Check recent BitLocker startups

Run `.\scripts\Get-StartupStatus.ps1` from the project directory. The `current_boot` section shows Windows' reported startup time and the TPM v2 or recovery-password event that matches it. The script looks for a single event in the first minute after that time. Missing or ambiguous protector evidence appears as `null`.

The `bitlocker_boot_history` section counts recorded startups and gives the most recent time for each protector. It uses a 14-day window by default. A recovery screen that was dismissed before Windows started may leave no recovery-password startup record. The `bitlocker_protection` field comes from a live query that requires Administrator access.

Use `tpm_v2_starts_after_latest_recovery` to check whether Windows has since recorded a TPM startup. The count includes only TPM events strictly later than the newest recovery-password event in the window. It is zero if none followed, and `null` if there was no recovery event to count from. This history cannot predict the next boot.

`pcr_mismatch_events` counts individual mismatch records independently of startup counts. `latest_pcr_mismatch_utc` gives the most recent event time. If two events share that time or the newest record has missing or invalid fields, `latest_pcr_mismatch` stays `null`. The diagnostic never substitutes an older mismatch or includes the raw event XML.

### When a startup path changes

This laptop prompted for recovery when switching to stock and again when returning to the normal unlocker path. PCR 2 showed a different count of measured startup events in each direction. BitLocker subsequently recorded resealing to the TPM. Secure Boot and BitLocker protection were on after both boots. A changed count alone cannot identify the responsible component or predict the next startup.

- `current_boot.pcr_mismatch` reports the register index and expected and observed event counts from a unique BitLocker driver event 24706 or 24707.
- `current_boot.bitlocker_input_ms` reports the time Windows Boot Manager waited for input from Kernel-Boot event 32. It does not contain the input itself.
- Missing, malformed or ambiguous evidence leaves the corresponding field null. The script does not publish raw event data, protector identifiers or recovery keys.

Check these fields separately from the GPU loader log. [Microsoft describes the TPM measurements used during startup](https://learn.microsoft.com/en-us/windows/security/operating-system-security/data-protection/bitlocker/configure#configure-tpm-platform-validation-profile-for-native-uefi-firmware-configurations).

## Local rollback

The local, ignored `test-v2.1.11/STARTUP-UNLOCK-RECOVERY.txt` contains the exact recovery and Administrator-shell rollback command for this PC. Its ownership record is kept locally under ProgramData, alongside a verified backup of the original EFI files and an exported BCD store in the private workspace.

The guarded local rollback helper removes only its owned boot entry and hash-matching task files, preserves the current recognized loader log, and restores the earlier Fast Startup setting if still at the value it set. It uses a one-reboot BitLocker suspension for the return to the stock path. Restart afterward and verify protection is On.

The public repository intentionally omits that machine-specific installer, ownership data, backup, and certificate. Do not substitute another machine's identifiers or signing materials.

## MOK trust

File/entry rollback leaves the public MOK enrollment in place. Removing that enrollment is a separate, certificate-specific procedure with physical confirmation. Avoid resetting firmware PK/KEK/db or deleting unrelated certificates. The private signing key used for this installation was deleted after signing.

## If performance returns to stock

Check MSI Center is still in Discrete Graphics Mode, Fast Startup is disabled, and the BIOS still selects NV Unlock GP76 first. Sleep, hibernation or GPU power-off can clear the volatile state; restart through the configured entry. Revalidate after driver or boot/firmware updates rather than assuming the earlier result still applies.
