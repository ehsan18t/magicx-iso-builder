# magicx-iso-builder: build plan

A PowerShell 5.1 build pipeline that consumes an official Windows 11 ISO plus a JSON config and a JSON catalog, and emits a debloated, updated, size-reduced ISO. Version-agnostic by design: no build number, edition name, KB or package name appears in code.

This document is the spec. It is written against decisions D1 to D12 in the task ledger, and against facts F1 to F10 sourced from Microsoft documentation (links at the end).

## 1. What the tool is

Five capability groups, as requested, plus the machinery that makes them repeatable.

| Group | Where it runs | Why there |
| --- | --- | --- |
| Registry tweaks | Offline into the mounted image's hives, except entries explicitly marked post-install | Offline is deterministic and fails on your machine, not the target |
| Service start types | Offline, `SYSTEM` hive, `ControlSet001\Services\<name>\Start` | Same, plus it applies before Setup ever starts the service |
| Pre-installed app removal | Offline, `Remove-WindowsPackage` / `Remove-AppxProvisionedPackage` | Offline deprovisioning clears provisioning for all users; online clears it only for new ones (F6) |
| Cumulative update integration | Offline, `Add-WindowsPackage` on an isolated package folder | Checkpoint resolution requires the isolated-folder rule (F2) |
| Size reduction | Edition trim, removals, then `/StartComponentCleanup /ResetBase`, then `/Export-Image` | Cleanup after the update is what purges what the update superseded (F3, F4) |

### Two corrections to the original plan

**App and service changes moved from post-install to offline.** Your reason for post-install was that pre-install registry tweaks can break Setup. That is true for registry, and the phase split survives for registry. It is not true for appx deprovisioning or service start values, and the post-install channel is actively worse for them: `SetupComplete.cmd` is disabled when an OEM product key is used, except on Enterprise editions (F7), so anything that must happen cannot ride on it. Offline removal also avoids the `0x80073cf2` sysprep failure class that per-user removal produces.

**WinSxS cleanup moved from before the update to after it.** Your reasoning holds on a running system, where files are locked. Offline nothing is locked. Microsoft's documented install.wim sequence puts the cumulative update at step 13 and cleanup at step 14 (F3), and that order is where the size win is: cleaning after the LCU purges the components the LCU just superseded. Cleaning before it purges only what the base image superseded, and the LCU then adds a fresh generation with nothing to collapse against.

## 2. Repository layout

```
magicx-iso-builder/
  Build-Iso.ps1                    entry point
  config.example.json
  src/
    Stages/                          grouped, not one file per stage (see note below)
    Lib/
      StageRunner.psm1             stage definition, input hashing, resume state
      Catalog.psm1                 load, schema-validate, filter by profile/build/edition
      OfflineHive.psm1             reg load/unload with verified release
      Dism.psm1                    thin DISM wrappers, error-code mapping
      Report.psm1                  per-entry outcome record, size accounting
    Stages/
      00-Preflight.ps1
      10-ExtractIso.ps1
      20-SelectEditions.ps1
      30-MountImage.ps1
      40-ApplyUpdates.ps1
      50-ApplyRemovals.ps1
      60-ApplyRegistry.ps1
      70-ApplyServices.ps1
      80-InjectPostInstall.ps1
      85-ServiceWinRe.ps1
      88-CleanupComponents.ps1
      90-UnmountExport.ps1
      95-ComposeMedia.ps1
      97-BuildIso.ps1
      99-VerifyOffline.ps1
  catalog/
    registry.json  services.json  appx.json  features.json  languages.json
  profiles/
    safe.json  balanced.json  aggressive.json
  schema/
    catalog.schema.json  config.schema.json
  tools/
    Test-BuiltIso.ps1              opt-in Hyper-V install test
  updates/                         drop folder, gitignored
  work/                            staging and resume state, gitignored
  out/                             finished ISO and build report, gitignored
```

## 3. Stage pipeline

Every stage declares its inputs and outputs. `StageRunner` hashes the declared inputs (source ISO, config, catalog files, updates folder contents), compares against `work/.state/<id>.json`, and skips the stage when the hash matches and its outputs exist. A changed catalog re-runs from stage 50 onward; a changed config may re-run from stage 20.

| Id | Stage | Does |
| --- | --- | --- |
| 00 | Preflight | Elevation, ADK + oscdimg + DISM discovery, free-space check, mount-point reconciliation, config and catalog schema validation, update-package classification and checkpoint chain validation. Nothing is mounted until all of this passes. |
| 10 | ExtractIso | Mount the source ISO read-only, copy the media tree to `work/media`, dismount, clear read-only attributes. |
| 20 | SelectEditions | Enumerate indices, map config edition names to indices, `Export-Image` the kept ones into a fresh `install.wim`. An `install.esd` source is exported to WIM here first, because ESD is not a mountable format (F5). |
| 30 | MountImage | `Mount-WindowsImage` on each kept index in turn. Stages 40 to 88 run per mounted edition. |
| 40 | ApplyUpdates | Stage the target LCU and its checkpoints into an isolated folder, `Add-WindowsPackage` on the target only, then the .NET CU. |
| 50 | ApplyRemovals | Appx deprovisioning, then capabilities and Features on Demand, then language packs outside the keep-list, then Edge (WebView2 retained). |
| 60 | ApplyRegistry | Load `SOFTWARE`, `SYSTEM`, `DEFAULT` and `Users\Default\NTUSER.DAT` under temporary keys, apply catalog entries marked `phase: offline`, unload with verified release. |
| 70 | ApplyServices | `SYSTEM` hive, `ControlSet001\Services\<name>\Start`, guarded by the boot-critical deny-list. |
| 80 | InjectPostInstall | Write the post-install payload and its catalog subset into `Windows\Setup\Scripts\`. Must happen before unmount. |
| 85 | ServiceWinRe | Extract `winre.wim`, mount, apply the Safe OS dynamic update, `/StartComponentCleanup /ResetBase /Defer`, unmount, export back into the image. |
| 88 | CleanupComponents | `/Cleanup-Image /StartComponentCleanup /ResetBase` on the main image. Runs after 40 and after 50, so it purges both what the LCU superseded and what the removals orphaned. |
| 90 | UnmountExport | `Dismount-WindowsImage -Save`, then `Export-Image` with `/Compress:max` (or `recovery` for ESD), then `/Split-Image` to `.swm` at `/FileSize:4700` when the result exceeds 4 GB. |
| 95 | ComposeMedia | Write `Autounattend.xml` to the media root, apply the Setup dynamic update to `media\sources`, place the final image. |
| 97 | BuildIso | `oscdimg -m -o -u2 -udfver102 -bootdata:2#p0,e,b<etfsboot.com>#pEF,e,b<efisys.bin> <media> <iso>` (F8). |
| 99 | VerifyOffline | Re-mount the exported image read-only, assert every applied registry value, absent appx and service start value, write the build report. |

## 4. Catalog design

The catalog is data; the engine has no knowledge of any specific tweak. Your two-phase registry model becomes a field, not a code path.

```json
{
  "id": "reg-telemetry-allow-0",
  "type": "registry",
  "phase": "offline",
  "tier": "safe",
  "reason": "Sets the Allow Telemetry policy to Off. Not exposed in Settings on Pro.",
  "hive": "SOFTWARE",
  "key": "Policies\\Microsoft\\Windows\\DataCollection",
  "value": "AllowTelemetry",
  "kind": "dword",
  "data": 0,
  "applies": { "minBuild": 22000, "maxBuild": null, "editions": ["*"] }
}
```

Shared fields on every entry: `id`, `type`, `phase`, `tier`, `reason`, `applies`. Type-specific bodies:

- `registry`: `hive` (`SOFTWARE` / `SYSTEM` / `DEFAULT` / `DEFAULTUSER`), `key`, `value`, `kind`, `data`, or `action: delete`.
- `service`: `name`, `start` (2 automatic, 3 manual, 4 disabled).
- `appx`: `packageFamily`, wildcard allowed.
- `capability` / `feature`: `name`, wildcard allowed.
- `language`: handled as a keep-list in config rather than per-entry removal.

**Tiers.** `safe` is reversible from the Settings UI or a single registry write, and cannot affect boot or servicing. `moderate` changes behaviour a normal user would notice. `aggressive` can break a feature; these ship disabled in the `safe` and `balanced` profiles and are not claimed to work until the VM test has run them.

**Profiles** are named sets: which tiers are enabled, plus explicit include and exclude lists by id. Config picks a profile and may override individual entries.

**Missing targets are not errors.** A registry key, appx package or service that does not exist in this image is recorded as `skipped-not-applicable` in the report. This is what makes the version-agnostic requirement real. A malformed entry, by contrast, fails at preflight before anything is mounted.

**Deny-list guardrail.** A hardcoded set of boot-critical and servicing-critical services cannot be disabled by any catalog entry, at any tier. An entry that names one fails validation at preflight with the service named. This exists because offline service editing is not a documented Microsoft procedure (F10) and a mistake here produces an unbootable image with no error at build time.

## 5. Post-install channel

`Autounattend.xml` is generated from config and written to the ISO root. It covers locale, keyboard, timezone, local account creation, skipping the privacy and OneDrive OOBE pages, and suppressing the Content Delivery Manager re-download that otherwise reinstalls removed apps at first logon. It deliberately omits `DiskConfiguration`, so Setup still shows the disk picker and cannot silently destroy a disk.

`FirstLogonCommands` invokes the injected post-install payload. This is the primary post-install channel because, unlike `SetupComplete.cmd`, it is not disabled by the OEM product key rule. `SetupComplete.cmd` is also written, as a secondary path for images installed without the unattend file, but nothing load-bearing depends on it.

The payload applies only catalog entries marked `phase: postinstall`, and writes a result log to a fixed path on the installed system.

## 6. Risks, stated up front

| Id | Risk | Handling |
| --- | --- | --- |
| R1 | Cumulative updates have historically reinstalled Edge, and the channel that would re-remove it is the unreliable one | Accepted. Document it; do not claim permanence |
| R2 | `/ResetBase` makes already-integrated updates non-uninstallable on the target | Accepted in D4 in exchange for the size win. Future updates remain uninstallable-able |
| R3 | Offline service start editing has no primary Microsoft documentation (F10) | Deny-list, offline assertion in stage 99, Hyper-V test |
| R4 | Removing Features on Demand and language packs makes re-adding them later require the full checkpoint chain plus the target CU | Documented in the config comments next to the keep-lists |
| R5 | A hive that fails to unload keeps a lock and breaks the unmount, leaving a wedged mount point | `OfflineHive.psm1` forces collection, retries the unload, verifies release, and stage 00 reconciles orphans on every run |
| R6 | Aggressive-tier entries are the ones most likely to break OOBE | Off by default in every shipped profile until the VM test covers them |
| R7 | Microsoft says to use the ADK DISM matching the target OS (F1); a newer image with an older ADK is unvalidated | Preflight logs both versions and warns on a mismatch rather than guessing |
| R8 | You named 26H2 / build 26300; my research found 26H1 at build 28000 and no 26300 | Harmless by design. Preflight detects and logs the image build and asserts nothing about it |

## 7. Build order

1. Skeleton, stage runner, preflight.
2. Catalog subsystem: schema, loader, profile filter, deny-list.
3. Media and edition pipeline.
4. Update integration.
5. Offline appliers: removals, registry, services.
6. Cleanup, WinRE, export.
7. Media compose and ISO build.
8. Verification, offline and Hyper-V.
9. Catalog content. The bulk of the work, and the only step that needs the Hyper-V test to stand behind it.

Steps 1 to 8 produce a working engine with a near-empty catalog, which is deliberately the point at which the whole pipeline can be proved on a real ISO before a single tweak is written.

### Codebase conventions

**Never wrap a `System.Collections.Generic.List` in the array subexpression operator.** `@($list)` throws `System.ArgumentException: Argument types do not match` on some hosts, reproducibly, on both Windows PowerShell 5.1 and PowerShell 7, whether the list is empty or not. Use `.ToArray()`, `[object[]]$list`, or `@() + $list` instead, all of which are verified to work. Wrapping a *pipeline* is fine (`@($list | Where-Object ...)`), because by then the value is already a plain array. Every module here returns `.ToArray()` from its collecting functions for this reason.

**Assume the pipeline will unroll any array you let it touch.** This is one root cause wearing three faces, and it has cost time in all three: `@($list)` above; `return , $array` from a recursive function, which makes every caller see exactly one element regardless of the real count; and `$typed = switch (...) { ... [string[]]$x ... }`, where the switch emits through the pipeline and hands back `object[]`, so a registry MultiString or Binary write is rejected as the wrong type. Scalars survive all three, so the bug only shows up for collections. Assign inside branches, return `.ToArray()`, and never route a typed array through a pipeline you did not intend.

**Wrap function results that a caller will index or count.** PowerShell unrolls a single-element result into a bare scalar, so `$entries = Import-Catalog ...` on a one-entry catalog yields a hashtable rather than an array, and `$entries[0]` then indexes it by the key `0` and returns null. Call sites use `@(Import-Catalog ...)`.

**Stage actions take their data from `$Context`, never from a closure.** `GetNewClosure()` rebinds a scriptblock to a fresh module scope, so `$script:` inside it resolves somewhere unexpected and nested closures do not propagate captures at all.

## 8. Sources

All facts marked F are from primary Microsoft documentation, checked 2026-09-16.

- F1 supported versions and ADK matching: `learn.microsoft.com/windows/release-health/supported-versions-windows-client`, `learn.microsoft.com/windows-hardware/get-started/adk-install`
- F2 checkpoint cumulative updates, isolated-folder rule: `learn.microsoft.com/windows/deployment/update/catalog-checkpoint-cumulative-updates`
- F3 documented install.wim servicing sequence, combined SSU+LCU: `learn.microsoft.com/windows/deployment/update/media-dynamic-update`
- F4 `/ResetBase` semantics and offline support: `learn.microsoft.com/windows-hardware/manufacture/desktop/clean-up-the-winsxs-folder`
- F5 mountable formats, ESD export: `learn.microsoft.com/windows-hardware/manufacture/desktop/dism-image-management-command-line-options-s14`
- F6 offline vs online deprovisioning, sysprep `0x80073cf2`: `learn.microsoft.com/windows/application-management/remove-provisioned-apps-during-update`, KB 2769827
- F7 `SetupComplete.cmd` timing, context, OEM key rule: `learn.microsoft.com/windows-hardware/manufacture/desktop/add-a-custom-script-to-windows-setup`
- F8 oscdimg dual-boot command: KB 947024, `learn.microsoft.com/windows-hardware/manufacture/desktop/oscdimg-command-line-options`
- F9 FAT32 4 GB limit and `/Split-Image`: `learn.microsoft.com/windows-hardware/manufacture/desktop/split-a-windows-image--wim--file-to-span-across-multiple-dvds`
- F10 no primary documentation exists for offline service start editing; only the generic offline registry library is documented
