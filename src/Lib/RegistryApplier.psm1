<#
.SYNOPSIS
    Applies registry and service catalog entries to a mounted offline image.

.DESCRIPTION
    The contract that makes the builder version-agnostic lives here: a target that does not
    exist in this image is reported as skipped-not-applicable and the build carries on. Only
    a target that exists and could not be changed counts as a failure.

    One entry failing never stops the pass. A catalog is hundreds of entries and aborting the
    whole build because one of them hit a permissions problem would waste the forty minutes
    already spent, so each entry is recorded and the loop continues. The build's exit status
    still reflects the failures, through the report.

    The single exception is a protected service. Import-Catalog already rejects those, so one
    arriving here means the guard was bypassed, and the cost of being wrong is an image that
    does not boot. That throws.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'OfflineHive.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Report.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Catalog.psm1') -DisableNameChecking

function Get-EntryField {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Entry,
        [Parameter(Mandatory)] [string] $Name,
        [AllowNull()] $Default = $null
    )

    if ($Entry -is [System.Collections.IDictionary] -and $Entry.Contains($Name) -and $null -ne $Entry[$Name]) {
        return $Entry[$Name]
    }
    return $Default
}

function Invoke-RegistryEntries {
    <#
    .SYNOPSIS
        Applies registry catalog entries into the mounted hives.

    .PARAMETER HiveMounts
        Maps a catalog hive name (SOFTWARE, SYSTEM, DEFAULT, DEFAULTUSER) to the mount name
        it is currently loaded under. An entry naming a hive that is not in this map is
        skipped, which is how a pass over one hive ignores entries meant for another.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [hashtable] $HiveMounts,
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Edition
    )

    foreach ($entry in $Entries) {
        $id = [string](Get-EntryField -Entry $entry -Name 'id' -Default '<no id>')
        $hive = [string](Get-EntryField -Entry $entry -Name 'hive')
        $key = [string](Get-EntryField -Entry $entry -Name 'key')
        $action = [string](Get-EntryField -Entry $entry -Name 'action' -Default 'set')
        $valueName = [string](Get-EntryField -Entry $entry -Name 'value' -Default '')

        if (-not $HiveMounts.ContainsKey($hive)) {
            Add-EntryOutcome -Report $Report -Id $id -Type 'registry' -Status 'skipped-not-applicable' `
                -Edition $Edition -Detail "Hive $hive is not mounted in this pass."
            continue
        }

        $mount = [string]$HiveMounts[$hive]

        try {
            if ($action -eq 'delete') {
                if ($valueName) {
                    $existing = Get-OfflineRegistryValue -MountName $mount -Key $key -Name $valueName
                    if ($null -eq $existing) {
                        Add-EntryOutcome -Report $Report -Id $id -Type 'registry' -Status 'skipped-not-applicable' `
                            -Edition $Edition -Detail "Value $hive\$key\$valueName is not present in this image."
                        continue
                    }
                    Remove-OfflineRegistryValue -MountName $mount -Key $key -Name $valueName
                }
                else {
                    if (-not (Test-OfflineRegistryKey -MountName $mount -Key $key)) {
                        Add-EntryOutcome -Report $Report -Id $id -Type 'registry' -Status 'skipped-not-applicable' `
                            -Edition $Edition -Detail "Key $hive\$key is not present in this image."
                        continue
                    }
                    Remove-OfflineRegistryKey -MountName $mount -Key $key
                }

                Add-EntryOutcome -Report $Report -Id $id -Type 'registry' -Status 'applied' `
                    -Edition $Edition -Detail "Deleted $hive\$key$(if ($valueName) { "\$valueName" })"
            }
            else {
                $kind = [string](Get-EntryField -Entry $entry -Name 'kind' -Default 'dword')
                $data = Get-EntryField -Entry $entry -Name 'data'

                Set-OfflineRegistryValue -MountName $mount -Key $key -Name $valueName -Kind $kind -Data $data

                Add-EntryOutcome -Report $Report -Id $id -Type 'registry' -Status 'applied' `
                    -Edition $Edition -Detail "Set $hive\$key\$valueName"
            }
        }
        catch {
            Add-EntryOutcome -Report $Report -Id $id -Type 'registry' -Status 'failed' `
                -Edition $Edition -Detail $_.Exception.Message
        }
    }
}

function Invoke-ServiceEntries {
    <#
    .SYNOPSIS
        Sets service start types in the mounted SYSTEM hive.

    .DESCRIPTION
        Writes to ControlSet001 only. The other control sets are previous-boot copies that
        the running system rebuilds, so changing them achieves nothing and risks confusing
        anyone reading the image later.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Entries,
        [Parameter(Mandatory)] [string] $SystemMountName,
        [Parameter(Mandatory)] $Report,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Edition
    )

    foreach ($entry in $Entries) {
        $id = [string](Get-EntryField -Entry $entry -Name 'id' -Default '<no id>')
        $name = [string](Get-EntryField -Entry $entry -Name 'name')
        $start = [int](Get-EntryField -Entry $entry -Name 'start' -Default 3)

        # Deliberately outside the try: this is not an entry-level failure to record and
        # move past, it means a guard failed and the build must stop.
        if (Test-ProtectedService -Name $name) {
            throw ("Catalog entry '$id' reached the applier targeting the protected service '$name'. " +
                'Import-Catalog should have rejected it. Refusing to change a boot-critical or ' +
                'servicing-critical service.')
        }

        $key = "ControlSet001\Services\$name"

        try {
            if (-not (Test-OfflineRegistryKey -MountName $SystemMountName -Key $key)) {
                Add-EntryOutcome -Report $Report -Id $id -Type 'service' -Status 'skipped-not-applicable' `
                    -Edition $Edition -Detail "Service $name does not exist in this image."
                continue
            }

            Set-OfflineRegistryValue -MountName $SystemMountName -Key $key -Name 'Start' -Kind 'dword' -Data $start

            Add-EntryOutcome -Report $Report -Id $id -Type 'service' -Status 'applied' `
                -Edition $Edition -Detail "Set $name Start=$start"
        }
        catch {
            Add-EntryOutcome -Report $Report -Id $id -Type 'service' -Status 'failed' `
                -Edition $Edition -Detail $_.Exception.Message
        }
    }
}

Export-ModuleMember -Function @(
    'Invoke-RegistryEntries',
    'Invoke-ServiceEntries'
)
