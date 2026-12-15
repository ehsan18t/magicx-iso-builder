# MagicX ISO Builder

MagicX is a configurable Windows 11 ISO builder. The JSON build config and catalog describe the desired edition, apps, updates, settings, and output. Those modules and choices remain in the project.

**Safety checkpoint:** this branch enables only a no-change repack. Custom builds and resume stop before mounting or writing anything. That is temporary while the custom stages, their config switches and their verification are repaired. A successful no-change repack neither applies the catalog nor demonstrates that the custom build works.

## Check an unchanged repack

Use a disposable Windows x64 VM, Windows PowerShell 5.1, and the patched [ADK Deployment Tools compatible with Windows 11 26H2](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install). The control expects an official x64 ISO with BIOS and UEFI boot entries, one WIM or ESD install payload, and enough guest disk space for staged media and the output. It does not split installation files or convert their format.

Copy the official source ISO into the VM and compare its SHA-256 with [Microsoft's download verification listing](https://www.microsoft.com/en-us/software-download/windows11). In a fresh copy of the example config, set `source.isoPath`, `source.sha256`, `build.workDirectory`, `output.directory`, and `output.isoName`. The config's `output.volumeLabel` labels the repack; paths are relative to the config file unless specified as absolute paths. If needed set `build.adkPath` to the trusted Deployment Tools location in that guest.

```powershell
Copy-Item .\config.example.json .\repack-test.json
# Edit the settings above, then run the read-only check first.
.\Build-Iso.ps1 -Config .\repack-test.json -RepackOnly -PreflightOnly
.\Build-Iso.ps1 -Config .\repack-test.json -RepackOnly
```

Repack preflight checks the specified source hash, paths, new output destination, disk-space estimates and Oscdimg location. It does not create a workspace, mount a disk, change host DISM state, inspect the edition list or validate boot behavior. Without `-RepackOnly`, preflight resolves configuration and catalog choices only; see **Custom config preview** below.

The repack mounts the source read-only, checks copied files against the source, masters to a private candidate, and checks both its boot catalog and the repacked file inventory, lengths, and SHA-256 hashes. It publishes only after these checks pass and never replaces an existing output. An unchanged payload is not a bit-for-bit identical ISO: the container is mastered anew. Changes to editions, provisioning, Windows servicing, and Setup are deliberately not applied in this mode and are reported as such.

Boot the untouched ISO and the repack in the same disposable UEFI guest with Secure Boot and TPM 2.0. Verify Setup reaches the expected edition/disk selection and then boots a clean installation before trusting the repack. A boot catalog is not a successful boot test. Do not use this branch as proof of an installable custom image.

## Custom config preview

```powershell
.\Build-Iso.ps1 -Config .\config.json -PreflightOnly
.\Build-Iso.ps1 -Config .\config.json -PreflightOnly -PlanJson
```

The preview reads your config and lists the keys that used defaults. Profile tiers are defaults; profile include/exclude choices override tiers, and explicit config choices override the profile. Unknown IDs, repeat IDs, or contradictory choices in the same list layer stop the preview. An explicit empty profile tier list selects no tier automatically; explicit IDs can still be selected.

`planned` means selected by configuration, not applicable or applied. `skipped` includes the selection reason. Unsupported customization groups are marked `unavailable`. The report contains no unattended credentials, raw catalog commands or registry values. It does not mount media, write an ISO, verify the installed languages or claim that any change was applied.

Before restoring custom writes, check the target edition, exact package identities, package applicability, supported option direction and the image's configured default UI language. This checkpoint rejects a language plan that would leave none of the recognized client language packs and never interprets an optional feature operation as capability removal.

## Customization status

The config schema, catalogs and stages retain the project’s intended customization. The separate servicing work still needs to verify one explicitly selected edition and provisioned consumer app, then validate the remaining settings and modes individually. In particular, this checkpoint does **not** enable custom updates or checkpoint selection, registry/service changes, language pruning, WinRE/Setup refresh, unattended actions, component cleanup, ESD output, or FAT32 splitting. Resume stays unavailable until the staged inputs, completion markers and report restoration are safe.

## Tests

```powershell
.\tests\Invoke-Gates.ps1
```

Run these gates in a disposable Windows environment using Windows PowerShell 5.1, Pester 5+, and PSScriptAnalyzer obtained from trusted sources. The offline registry tests in the old suite use temporary test hives; do not use a production machine for the full run.

This branch includes synthetic controls for path collisions, SHA-256, file-by-file verification, candidate publication and test gate errors. Passing those tests does not prove that a real ADK can master, service or boot a particular ISO. Until a supported Windows/ADK and VM run succeeds, treat the new path as an unverified integration checkpoint.
