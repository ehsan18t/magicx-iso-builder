# Cleanup-only Windows 11 Pro

This opt-in path takes a fresh Microsoft multi-edition x64 ISO with a single `sources/install.wim` and an English (United States) Pro index. It produces a **Pro-only** installer. Keep the original media and use the correct Pro license. This is not a general-purpose edition converter or language remover.

## Build

Use a fresh, elevated 64-bit Windows PowerShell 5.1 or PowerShell 7 session on a compatible Windows 11 machine with the inbox DISM and Storage modules. Use local NTFS paths. The output and working directory must be new and have existing parents on the same drive. Reserve at least the larger of 64 GiB or ten times the source ISO length; keep the work folder outside your checkout. The build retains intermediate WIMs and logs for inspection.

From the repository root, insert the SHA-256 published for the **exact** Microsoft source. Don't substitute a self-calculated value for source authentication.

```powershell
$build = @{
    SourceIso  = 'E:\ISOLab\Official.iso'
    Sha256     = '<64 hex characters from Microsoft>'
    WorkRoot   = 'E:\ISOLab\work-001'
    OutputPath = 'E:\ISOLab\Windows11-Pro-clean.iso'
    RemoveApp  = @('Clipchamp.Clipchamp', 'Microsoft.MicrosoftSolitaireCollection')
}
.\tools\cleanup\Build-CleanPro.ps1 @build
```

- Specify exact app IDs via `-RemoveApp`, or use `-AllOptionalApps` **instead** for the full curated list. To review it, import `./tools/cleanup/CleanupImage.psm1` and call `Get-CleanupAllowList`. The full list includes Teams, Outlook, Phone Link and Weather, so some linked experiences will no longer have their app. A stock image must contain at least one selected app. Missing selections are listed separately in `serviced.json`.
- Optional second step: add `-RemoveCapability` with one or more of `App.StepsRecorder~~~~0.0.1.0`, `MathRecognizer~~~~0.0.1.0` or `Microsoft.Wallpapers.Extended~~~~0.0.1.0`. This removes the corresponding recorder, handwritten math support, or extra wallpapers. This step also asks DISM to analyze the offline component store and runs `/StartComponentCleanup` only on a positive recommendation. It never uses `/ResetBase`. Unexpected package or feature changes block publication.
- Default output is a fresh maximum-compression WIM. The experimental compression option is not required or covered by the real-media WIM checks. If you specifically want that experiment, select `-Format Esd`: the native DISM command produces `sources/install.esd` and re-exports it into a fresh WIM for independent inspection. A failed round trip or non-smaller ESD stops the build. Retain the original WIM for future servicing. The whole ISO or individual files may still exceed FAT32 limits.
- Windows IMAPI creates UDF media with separate BIOS and EFI boot entries by default. To use an installed, Microsoft-signed ADK Oscdimg instead, pass `-OscdimgPath`. No ADK install is triggered.

## What the checks prove

The builder hashes the stock files, selects the actual Pro index by identity, verifies the app/feature/package changes on disk, compares the WinRE, Windows Update engine and Defender file hashes, and checks the final media against the source manifest with **only** the install payload replaced. It reopens the candidate, checks the Setup and Pro metadata, then moves it to the new output name without replacing existing files.

The app check verifies provisioning for new users, not what may be downloaded after setup. The result does **not** establish a successful boot, installation, update cycle or recovery session. The fixtures under `tests/cleanup` simulate Windows APIs and media; they do not establish those outcomes either. Do not use Setup `/Auto` as an unattended validation shortcut for an app-customized image.

The script never services the running installation, edits a service, loads a registry hive, injects answer files, or changes boot policy. It does not write a fresh activation key, delete the offline .NET installation source, or remove other languages. It does not consume or modify the legacy JSON config.

If a build fails, inspect that work directory and its private logs. Do not reuse its files as an accepted result. Check for its exact path in `Get-WindowsImage -Mounted` and ensure no images remain attached before removing that working directory. Never run a global mount cleanup on behalf of this tool.

Microsoft references: [offline cleanup](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/reduce-the-size-of-the-component-store-in-an-offline-windows-image?view=windows-11), [Setup media and ESD](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/windows-setup-command-line-options?view=windows-11#auto), [image export](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/dism-image-management-command-line-options-s14?view=windows-11#export-image), [dual boot image API](https://learn.microsoft.com/en-us/windows/win32/api/imapi2fs/nn-imapi2fs-ifilesystemimage2).
