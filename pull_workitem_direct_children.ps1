# pull_workitem_direct_children.ps1
# Fetch Azure DevOps work item details for direct children of one or more root work items.
# Skips items that already have a dump in the output folder (unless -Force).
#
# Usage:
#   .\pull_workitem_direct_children.ps1 -RootWorkItemIds 102452,101732 `
#       -OutputDirectory "C:\temp\my-dump"
#
#   .\pull_workitem_direct_children.ps1 -RootWorkItemIds 102452 -IncludeRoots
#   .\pull_workitem_direct_children.ps1 -RootWorkItemIds 102452,101732 -OutputDirectory "...\dump" -ParallelCount 5
#
# Auth: uses ADO REST + az account get-access-token (not az boards / keyring).
#       Optional: $env:AZURE_DEVOPS_EXT_PAT = '<pat>'

param(
    [Parameter(Mandatory = $true)]
    [int[]]$RootWorkItemIds,

    [Parameter(Mandatory = $true)]
    [string]$OutputDirectory,

    [string]$Organization = "https://dev.azure.com/<org>",

    [string]$Project = "Project",

    [string]$WorkItemEditUrlBase = "https://dev.azure.com/<org>/<Project>/_workitems/edit",

    [string]$PullDetailsScriptPath = (Join-Path $PSScriptRoot "pull_workitem_details.ps1"),

    [string]$IndexFileName = "workitems_index.md",

    [switch]$IncludeRoots,

    [switch]$Force,

    [switch]$SkipIndex,

    [int]$ParallelCount = 3
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "ado_workitem_api.ps1")

function Assert-AzCliLoggedIn {
    Write-Host "Checking Azure CLI login status..." -ForegroundColor Yellow
    $accountInfo = az account show --output json 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $accountInfo) {
        Write-Host "ERROR: Run 'az login' before using this script." -ForegroundColor Red
        exit 1
    }
    $account = $accountInfo | ConvertFrom-Json
    Write-Host "OK: Azure CLI authenticated as: $($account.user.name)" -ForegroundColor Green
}

function Escape-MarkdownTableCell {
    param([string]$Value)
    if ($null -eq $Value) { return "" }
    $text = $Value -replace "`r?`n", " "
    return $text -replace "\|", "\|"
}

function Get-WorkItemSummary {
    param(
        [int]$WorkItemId
    )

    $workItem = Get-AdoWorkItem -WorkItemId $WorkItemId -Organization $Organization -Expand Relations
    $childIds = New-Object System.Collections.Generic.List[int]

    if ($workItem.relations) {
        foreach ($relation in $workItem.relations) {
            if ($relation.rel -eq "System.LinkTypes.Hierarchy-Forward" -and $relation.url -match '/workItems/(\d+)$') {
                $childIds.Add([int]$matches[1]) | Out-Null
            }
        }
    }

    return [pscustomobject]@{
        Id = $workItem.id
        Title = $workItem.fields.'System.Title'
        State = $workItem.fields.'System.State'
        Type = $workItem.fields.'System.WorkItemType'
        ChildIds = $childIds | Sort-Object -Unique
    }
}

function Test-WorkItemDumpExists {
    param(
        [int]$WorkItemId,
        [string]$Directory
    )

    $existing = Get-ChildItem -Path $Directory -Filter "${WorkItemId}_*_parsed.json" -ErrorAction SilentlyContinue
    return ($null -ne $existing -and $existing.Count -gt 0)
}

function Write-WorkItemsIndex {
    param(
        [string]$Directory,
        [string]$IndexPath,
        [array]$RootSummaries,
        [hashtable]$ChildToParentRoots,
        [hashtable]$PullResults,
        [int]$ParallelCount
    )

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("# Work Items Dump Index")
    $lines.Add("")
    $lines.Add("**Generated**: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
    $lines.Add("**Output directory**: $Directory")
    $lines.Add("**Scope**: Direct children only (one hierarchy level under each root).")
    if ($ParallelCount -gt 0) {
        $lines.Add("**Parallel pull count**: $ParallelCount")
    }
    $lines.Add("")

    $lines.Add("## Root work items")
    $lines.Add("")
    $lines.Add("| ID | Type | Title | State | Azure DevOps |")
    $lines.Add("|---|---|---|---|---|")

    foreach ($root in ($RootSummaries | Sort-Object Id)) {
        $url = "$WorkItemEditUrlBase/$($root.Id)"
        $lines.Add("| [$($root.Id)]($url) | $(Escape-MarkdownTableCell $root.Type) | $(Escape-MarkdownTableCell $root.Title) | $(Escape-MarkdownTableCell $root.State) | [open]($url) |")
    }

    $lines.Add("")
    $lines.Add("## Direct children")
    $lines.Add("")
    $lines.Add("| Work Item | Parent root(s) | Type | Title | State | Action | Raw JSON | Parsed JSON | Comments JSON |")
    $lines.Add("|---|---|---|---|---|---|---|---|---|")

    foreach ($childId in ($ChildToParentRoots.Keys | Sort-Object { [int]$_ })) {
        $parentRoots = $ChildToParentRoots[$childId] | Sort-Object -Unique
        $parentCell = ($parentRoots | ForEach-Object { "#$_" }) -join ", "

        $result = $PullResults[$childId]
        $url = "$WorkItemEditUrlBase/$childId"
        $idLink = "[$childId]($url)"

        $typeCell = ""
        $titleCell = ""
        $stateCell = ""
        $rawCell = ""
        $parsedCell = ""
        $commentsCell = ""
        $actionCell = ""

        if ($result) {
            $actionCell = Escape-MarkdownTableCell $result.Action
            $typeCell = Escape-MarkdownTableCell $result.Type
            $titleCell = Escape-MarkdownTableCell $result.Title
            $stateCell = Escape-MarkdownTableCell $result.State

            if ($result.RawPath) { $rawCell = Escape-MarkdownTableCell $result.RawPath }
            if ($result.ParsedPath) { $parsedCell = Escape-MarkdownTableCell $result.ParsedPath }
            if ($result.CommentsPath) { $commentsCell = Escape-MarkdownTableCell $result.CommentsPath }
        }

        $lines.Add("| $idLink | $parentCell | $typeCell | $titleCell | $stateCell | $actionCell | $rawCell | $parsedCell | $commentsCell |")
    }

    if ($IncludeRoots) {
        $lines.Add("")
        $lines.Add("## Root dumps (included via -IncludeRoots)")
        $lines.Add("")
        $lines.Add("| Work Item | Type | Title | State | Action | Raw JSON | Parsed JSON | Comments JSON |")
        $lines.Add("|---|---|---|---|---|---|---|---|")

        foreach ($root in ($RootSummaries | Sort-Object Id)) {
            $result = $PullResults[$root.Id]
            if (-not $result) { continue }

            $url = "$WorkItemEditUrlBase/$($root.Id)"
            $idLink = "[$($root.Id)]($url)"
            $lines.Add("| $idLink | $(Escape-MarkdownTableCell $result.Type) | $(Escape-MarkdownTableCell $result.Title) | $(Escape-MarkdownTableCell $result.State) | $(Escape-MarkdownTableCell $result.Action) | $(Escape-MarkdownTableCell $result.RawPath) | $(Escape-MarkdownTableCell $result.ParsedPath) | $(Escape-MarkdownTableCell $result.CommentsPath) |")
        }
    }

    $pulledCount = @($PullResults.Values | Where-Object { $_.Action -eq "pulled" }).Count
    $skippedCount = @($PullResults.Values | Where-Object { $_.Action -eq "skipped (existing dump)" }).Count
    $failedCount = @($PullResults.Values | Where-Object { $_.Action -like "failed*" }).Count

    $lines.Add("")
    $lines.Add("## Summary")
    $lines.Add("")
    $lines.Add("- Roots processed: $($RootSummaries.Count)")
    $lines.Add("- Unique direct children: $($ChildToParentRoots.Count)")
    $lines.Add("- Pulled: $pulledCount")
    $lines.Add("- Skipped (existing): $skippedCount")
    $lines.Add("- Failed: $failedCount")
    $lines.Add("")
    $lines.Add("_Generated by pull_workitem_direct_children.ps1_")

    $content = [string]::Join([Environment]::NewLine, $lines)
    Set-Content -Path $IndexPath -Value $content -Encoding UTF8
    Write-Host "Index written: $IndexPath" -ForegroundColor Green
}

function New-PullResultFromDumpFiles {
    param(
        [int]$WorkItemId,
        [string]$Action,
        [string]$Directory
    )

    $parsedFiles = Get-ChildItem -Path $Directory -Filter "${WorkItemId}_*_parsed.json" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending

    if (-not $parsedFiles -or $parsedFiles.Count -eq 0) {
        throw "Expected parsed dump for work item #$WorkItemId after pull"
    }

    $parsedPath = $parsedFiles[0].FullName
    $rawPath = $parsedPath -replace '_parsed\.json$', '.json'
    $commentsPath = $parsedPath -replace '_parsed\.json$', '_comments.json'
    $parsedJson = Get-Content -Path $parsedPath -Raw | ConvertFrom-Json

    return [pscustomobject]@{
        Id = $WorkItemId
        Type = $parsedJson.Type
        Title = $parsedJson.Title
        State = $parsedJson.State
        Action = $Action
        RawPath = if (Test-Path $rawPath) { $rawPath } else { $null }
        ParsedPath = $parsedPath
        CommentsPath = if (Test-Path $commentsPath) { $commentsPath } else { $null }
    }
}

Assert-AzCliLoggedIn

if ($ParallelCount -lt 1) {
    Write-Host "ERROR: ParallelCount must be at least 1." -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $PullDetailsScriptPath)) {
    Write-Host "ERROR: Missing dependency script: $PullDetailsScriptPath" -ForegroundColor Red
    exit 1
}

if (-not (Test-Path $OutputDirectory)) {
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    Write-Host "Created directory: $OutputDirectory" -ForegroundColor Green
}

$rootSummaries = New-Object System.Collections.Generic.List[object]
$childToParentRoots = @{}
$workItemIdsToPull = New-Object System.Collections.Generic.List[int]

Write-Host ""
Write-Host "Resolving direct children for $($RootWorkItemIds.Count) root work item(s)..." -ForegroundColor Green

foreach ($rootId in ($RootWorkItemIds | Sort-Object -Unique)) {
    Write-Host "  Root #$rootId..." -ForegroundColor Cyan
    $summary = Get-WorkItemSummary -WorkItemId $rootId
    $rootSummaries.Add($summary) | Out-Null

    Write-Host "    $($summary.Type) - $($summary.Title)" -ForegroundColor Gray
    Write-Host "    State: $($summary.State) | Direct children: $($summary.ChildIds.Count)" -ForegroundColor Gray

    if ($IncludeRoots) {
        if ($workItemIdsToPull -notcontains $rootId) {
            $workItemIdsToPull.Add($rootId) | Out-Null
        }
    }

    foreach ($childId in $summary.ChildIds) {
        if (-not $childToParentRoots.ContainsKey($childId)) {
            $childToParentRoots[$childId] = New-Object System.Collections.Generic.List[int]
        }
        if ($childToParentRoots[$childId] -notcontains $rootId) {
            $childToParentRoots[$childId].Add($rootId) | Out-Null
        }
        if ($workItemIdsToPull -notcontains $childId) {
            $workItemIdsToPull.Add($childId) | Out-Null
        }
    }
}

$uniqueChildCount = @($childToParentRoots.Keys).Count
Write-Host ""
Write-Host "Unique direct children: $uniqueChildCount" -ForegroundColor Green
Write-Host "Work items queued (children$(if ($IncludeRoots) { ' + roots' })): $($workItemIdsToPull.Count)" -ForegroundColor Green

$pullResults = @{}
$workItemIdsToPullNow = New-Object System.Collections.Generic.List[int]

Write-Host ""
Write-Host "Checking for existing dumps..." -ForegroundColor Green

foreach ($workItemId in ($workItemIdsToPull | Sort-Object)) {
    $alreadyExists = (Test-WorkItemDumpExists -WorkItemId $workItemId -Directory $OutputDirectory)

    if ($alreadyExists -and -not $Force) {
        Write-Host "  SKIP #$workItemId (dump already exists)" -ForegroundColor Yellow
        $pullResults[$workItemId] = New-PullResultFromDumpFiles `
            -WorkItemId $workItemId `
            -Action "skipped (existing dump)" `
            -Directory $OutputDirectory
        continue
    }

    if ($alreadyExists -and $Force) {
        Write-Host "  QUEUE #$workItemId (force re-pull)" -ForegroundColor Magenta
    }
    else {
        Write-Host "  QUEUE #$workItemId" -ForegroundColor Cyan
    }

    $workItemIdsToPullNow.Add($workItemId) | Out-Null
}

if ($workItemIdsToPullNow.Count -gt 0) {
    Write-Host ""
    Write-Host "Pulling $($workItemIdsToPullNow.Count) work item(s) with ParallelCount=$ParallelCount..." -ForegroundColor Green

    $parallelResults = $workItemIdsToPullNow | ForEach-Object -Parallel {
        $workItemId = $_
        $outputDirectory = $using:OutputDirectory
        $pullDetailsScriptPath = $using:PullDetailsScriptPath
        $organization = $using:Organization
        $project = $using:Project
        $forcePull = $using:Force

        $actionLabel = if ($forcePull) { "pulled (forced)" } else { "pulled" }

        try {
            if (-not (Test-Path $pullDetailsScriptPath)) {
                throw "pull_workitem_details.ps1 not found at: $pullDetailsScriptPath"
            }

            & $pullDetailsScriptPath `
                -WorkItemId $workItemId `
                -Organization $organization `
                -Project $project `
                -OutputDirectory $outputDirectory `
                -SkipLoginCheck

            if ($LASTEXITCODE -ne 0) {
                throw "pull_workitem_details.ps1 exited with code $LASTEXITCODE"
            }

            $parsedFiles = Get-ChildItem -Path $outputDirectory -Filter "${workItemId}_*_parsed.json" -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending

            if (-not $parsedFiles -or $parsedFiles.Count -eq 0) {
                throw "No parsed dump file found after pull"
            }

            $parsedPath = $parsedFiles[0].FullName
            $rawPath = $parsedPath -replace '_parsed\.json$', '.json'
            $commentsPath = $parsedPath -replace '_parsed\.json$', '_comments.json'
            $parsedJson = Get-Content -Path $parsedPath -Raw | ConvertFrom-Json

            [pscustomobject]@{
                Id = $workItemId
                Type = $parsedJson.Type
                Title = $parsedJson.Title
                State = $parsedJson.State
                Action = $actionLabel
                RawPath = if (Test-Path $rawPath) { $rawPath } else { $null }
                ParsedPath = $parsedPath
                CommentsPath = if (Test-Path $commentsPath) { $commentsPath } else { $null }
                Error = $null
            }
        }
        catch {
            [pscustomobject]@{
                Id = $workItemId
                Type = $null
                Title = $null
                State = $null
                Action = "failed: $($_.Exception.Message)"
                RawPath = $null
                ParsedPath = $null
                CommentsPath = $null
                Error = $_.Exception.Message
            }
        }
    } -ThrottleLimit $ParallelCount

    foreach ($result in $parallelResults) {
        $pullResults[$result.Id] = $result
        if ($result.Error) {
            Write-Host "  FAILED #$($result.Id): $($result.Error)" -ForegroundColor Red
        }
        else {
            Write-Host "  OK #$($result.Id) - $($result.Title)" -ForegroundColor Green
        }
    }
}
else {
    Write-Host ""
    Write-Host "Nothing to pull (all skipped or no children)." -ForegroundColor Green
}

if (-not $SkipIndex) {
    $indexPath = Join-Path $OutputDirectory $IndexFileName
    Write-WorkItemsIndex `
        -Directory $OutputDirectory `
        -IndexPath $indexPath `
        -RootSummaries $rootSummaries `
        -ChildToParentRoots $childToParentRoots `
        -PullResults $pullResults `
        -ParallelCount $ParallelCount
}

Write-Host ""
Write-Host "Done." -ForegroundColor Green
