# magicx-iso-builder

For a single **Windows 11 Pro x64 en-US** image with optional apps removed, use the [standalone cleanup workflow](tools/cleanup/README.md). It leaves the stock boot files and recovery image in place, uses built-in Windows tooling by default, and does not run Setup, apply tweaks or use ResetBase.

The remaining sections describe the separate legacy `Build-Iso.ps1` flow, driven by JSON configuration and catalogs. It can change registry, services, recovery and setup behavior. It is **not** the cleanup-only workflow.

## What it does

1. Extracts the source ISO and trims it to the editions you name.
2. Integrates a cumulative update, resolving its checkpoint chain.
3. Removes provisioned apps, Features on Demand and language packs offline.
4. Applies registry tweaks and service start types offline, into the image's own hives.
5. Injects a post-install payload and generates `Autounattend.xml`.
6. Services and cleans WinRE, then runs component cleanup with `/ResetBase`.
7. Exports at maximum compression, splits for FAT32 if needed, and builds a bootable ISO.
8. Re-mounts the result and asserts that every change actually landed.

## Prerequisites

| What | How |
| --- | --- |
| Windows 11 x64, running as Administrator | Offline servicing has no cross-platform path, and `reg load` needs elevation |
| Windows ADK, **Deployment Tools feature only** | https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install . Uncheck everything else and the install drops from about 7 GB to about 1 GB |
| Roughly 60 GB free on the work drive | Preflight checks this and refuses to start without it |
| Pester 5+ and PSScriptAnalyzer, only to run the tests | `Install-Module Pester -MinimumVersion 5.5.0 -Force -SkipPublisherCheck -Scope CurrentUser` and `Install-Module PSScriptAnalyzer -Scope CurrentUser -Force` |

Windows PowerShell 5.1 is the runtime and ships with Windows. Nothing else needs installing.

## Quick start

```powershell
Copy-Item .\config.example.json .\config.json
# edit config.json: at minimum source.isoPath and editions.keep

# Validate everything without touching an image. Safe to run any time.
.\Build-Iso.ps1 -Config .\config.json -PreflightOnly

# Put the target cumulative update .msu (and any checkpoint .msu files) in .\updates
# Then build.
.\Build-Iso.ps1 -Config .\config.json
```

`-PreflightOnly` validates the config against its schema, loads and validates all 142 catalog entries, enforces the boot-critical service deny-list, locates `oscdimg`, and checks free disk space. It mounts nothing. Run it first, every time.

## Where the size goes

A build reports each step's contribution separately, because one total number tells you nothing about what to change:

```
  source-iso                    8.12 GB  (    0.00 GB,   0.0% total)
  after-edition-trim            5.04 GB  (   -3.08 GB,  37.9% total)
  after-updates                 5.61 GB  (    0.57 GB,  30.9% total)
  after-catalog-and-cleanup     3.44 GB  (   -2.17 GB,  57.6% total)
  output-iso                    3.51 GB  (    0.07 GB,  56.8% total)
```

The cumulative update makes the image bigger, then `/StartComponentCleanup /ResetBase` removes every superseded component it created. That ordering is the whole trick, and it is why cleanup runs after the update rather than before it.

## Configuration

`config.example.json` is fully populated and every field is documented in `schema/config.schema.json`, which your editor will use for completion and validation. The settings worth knowing:

- `editions.keep` names editions exactly as `Get-WindowsImage` reports them, for example `"Windows 11 Pro"`. Preflight lists what the image actually has if one is not found.
- `catalog.profile` picks a risk tier set: `safe`, `balanced` (the default) or `aggressive`. Individual entries can be forced on or off by id with `catalog.include` and `catalog.exclude`.
- `packaging.mode` defaults to `wim-max`, which keeps the result mountable so it can be inspected and re-serviced. `esd` is smaller but can never be mounted again by anyone.
- `unattend.bypassHardwareChecks` is off by default. It is a support-posture choice, not a debloat one.
- `cleanup.resetBase` is on. It is where most of the size reduction comes from, and it means integrated updates cannot be uninstalled on the target. Future updates are unaffected.

## The catalog

142 entries across `catalog/appx.json`, `catalog/registry.json` and `catalog/services.json`. Every entry carries an id, a risk tier, a one-line reason and its applicability filters, and the schema rejects one that does not.

Tiers mean something specific:

- **safe**: reversible from Settings or one registry write, and cannot affect boot, servicing or the Store.
- **moderate**: a behaviour change a user would notice. The reason field says what breaks.
- **aggressive**: can break a feature. Off in every shipped profile. Do not ship an ISO built with these without running the VM test first.

An entry whose target does not exist in your image is reported as `skipped-not-applicable` and the build carries on. That is the mechanism that makes one catalog work across Windows releases, so a build that reports forty skipped entries is working correctly, not failing quietly.

Microsoft Store, App Installer (winget), Windows Security and every framework package are deliberately absent from the catalog. A hardcoded deny-list in `src/Lib/Catalog.psm1` additionally prevents any entry from touching a boot-critical or servicing-critical service, at any tier, and it cannot be overridden from config.

## Resume

A build is 40 to 60 minutes. Stages record a hash of their real inputs, so re-running skips whatever has not changed. Editing the catalog re-runs from stage 40 and leaves the extract, edition trim and update integration alone, which is what makes iterating on the catalog practical. `-NoResume` forces everything.

Large inputs are fingerprinted by size and timestamp rather than content hash: SHA256 over an 8 GB ISO on every run would cost more than the stage it skips.

## Tests

```powershell
.\tests\Invoke-Gates.ps1
```

Three gates run: a Windows PowerShell 5.1 parse check over every script (development may happen under PowerShell 7, and this catches 7-only syntax), PSScriptAnalyzer, and Pester. The offline registry tests load a real hive and need an elevated session; they skip rather than fail without one.

## Known limitations

- **Package classification is unverified.** Mapping an update file to its role and version was written without real `.msu` and `.cab` files to test against. If a package is misclassified, `src/Stages/UpdateStages.psm1` is the first place to look, and the build report records what it decided.
- **Checkpoint completeness cannot be proven offline.** Which checkpoint updates exist for a release lives in the Microsoft Update Catalog, not in the files on disk. The builder enforces what is checkable (architecture, parseable versions, one unambiguous target, the isolated-folder rule) and lets DISM fail loudly on a genuinely broken chain.
- **Edge removal is not permanent.** Cumulative updates have historically reinstated it, and the post-install channel that would re-remove it is unreliable under an OEM product key.
- **Offline service editing is not a documented Microsoft procedure.** It is standard practice and it works, but the deny-list, the offline assertions and the VM test are what stand behind it, not a specification.
- **No build has been run end to end.** The engine and its planners are covered by 258 passing tests, but no real ISO has been through the pipeline yet. The stage code is verified by the parse and lint gates only.
