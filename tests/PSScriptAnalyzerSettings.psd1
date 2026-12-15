@{
    Severity     = @('Error', 'Warning')

    ExcludeRules = @(
        # The builder is a console tool; progress output to the host is the interface,
        # not a debugging leftover.
        'PSAvoidUsingWriteHost',

        # Nearly every stage function changes system state by design. Adding ShouldProcess
        # to all of them would add a -WhatIf that cannot be honoured halfway through a
        # mounted image, which is worse than not offering it.
        'PSUseShouldProcessForStateChangingFunctions',

        # Select-CatalogEntries and friends genuinely return collections.
        'PSUseSingularNouns',

        # Pester's BeforeAll/It scoping defeats this rule.
        'PSUseDeclaredVarsMoreThanAssignments'
    )

    Rules        = @{
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1')
        }
    }
}
