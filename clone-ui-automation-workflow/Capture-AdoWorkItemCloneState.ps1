# Capture-AdoWorkItemCloneState.ps1
# Phase 1 for cloning an Azure DevOps work item.
# Fetches the source work item and writes clone-relevant state to a temp output folder.
#
# Usage:
#   .\Capture-AdoWorkItemCloneState.ps1 -WorkItemId 103506 -Organization https://dev.azure.com/your-org
#   .\Capture-AdoWorkItemCloneState.ps1 -WorkItemId 103506 -Organization https://dev.azure.com/your-org -Project "Your Project"

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$WorkItemId,

    [string]$Organization,

    [string]$Project,

    [string]$OutputDirectory = (Join-Path $env:TEMP "ado-workitem-dumps"),

    [switch]$SkipLoginCheck
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$adoApiPath = Join-Path $repoRoot "ado_workitem_api.ps1"

if (-not (Test-Path -LiteralPath $adoApiPath)) {
    throw "Could not find Azure DevOps API helper at: $adoApiPath"
}

. $adoApiPath

function Get-AzDevOpsConfigValue {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    try {
        $value = az devops configure --list --query $Name -o tsv 2>$null
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($value)) {
            return $value.Trim()
        }
    }
    catch {
        return $null
    }

    return $null
}

function Get-FieldValue {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Fields,

        [Parameter(Mandatory = $true)]
        [string[]]$Names
    )

    foreach ($name in $Names) {
        if ($Fields.PSObject.Properties.Name -contains $name) {
            return $Fields.$name
        }
    }

    return $null
}

function Get-FieldsByNamePattern {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Fields,

        [Parameter(Mandatory = $true)]
        [string[]]$Patterns
    )

    $matches = @{}

    foreach ($field in $Fields.PSObject.Properties) {
        foreach ($pattern in $Patterns) {
            if ($field.Name -like $pattern) {
                $matches[$field.Name] = $field.Value
                break
            }
        }
    }

    return $matches
}

function Get-RelatedWorkItemIdFromUrl {
    param([string]$Url)

    if ($Url -match '/workItems/(\d+)$') {
        return [int]$Matches[1]
    }

    return $null
}

if (-not $SkipLoginCheck) {
    Write-Host "Checking Azure CLI login status..." -ForegroundColor Yellow
    $accountInfo = az account show --output json 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($accountInfo)) {
        Write-Host "ERROR: The user must first login to Azure CLI manually." -ForegroundColor Red
        Write-Host "Run 'az login' before running this script." -ForegroundColor Red
        exit 1
    }

    $account = $accountInfo | ConvertFrom-Json
    Write-Host "OK: Azure CLI authenticated as: $($account.user.name)" -ForegroundColor Green
}

if ([string]::IsNullOrWhiteSpace($Organization)) {
    $Organization = Get-AzDevOpsConfigValue -Name "defaults.organization"
}

if ([string]::IsNullOrWhiteSpace($Organization)) {
    throw "Organization is required. Pass -Organization https://dev.azure.com/{organization}, or set it with 'az devops configure --defaults organization=...'."
}

if (-not (Test-Path -LiteralPath $OutputDirectory)) {
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    Write-Host "Created directory: $OutputDirectory" -ForegroundColor Green
}

$timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$outputPath = Join-Path $OutputDirectory "$WorkItemId`_$timestamp.json"

Write-Host "Fetching source work item #$WorkItemId..." -ForegroundColor Yellow
$workItem = Get-AdoWorkItem -WorkItemId $WorkItemId -Organization $Organization -Expand All

if (-not $workItem) {
    throw "No work item data was returned for #$WorkItemId."
}

if ([string]::IsNullOrWhiteSpace($Project)) {
    $Project = $workItem.fields.'System.TeamProject'
}

$comments = @()
if (-not [string]::IsNullOrWhiteSpace($Project)) {
    Write-Host "Fetching comments/original notes for work item #$WorkItemId..." -ForegroundColor Yellow
    try {
        $commentsResponse = Get-AdoWorkItemComments -WorkItemId $WorkItemId -Organization $Organization -Project $Project
        if ($commentsResponse.comments) {
            $comments = @($commentsResponse.comments)
        }

        Write-Host "OK: Comments fetched: $($comments.Count)" -ForegroundColor Green
    }
    catch {
        Write-Host "WARNING: Could not fetch comments/original notes: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}
else {
    Write-Host "WARNING: Project was not supplied and could not be inferred; comments were not fetched." -ForegroundColor Yellow
}

$fields = $workItem.fields

$descriptionFieldNames = @(
    "System.Description",
    "Microsoft.VSTS.TCM.ReproSteps"
)

$userValueSummaryFieldNames = @(
    "Custom.UserValueSummary",
    "Custom.UserValue",
    "Custom.ValueSummary",
    "Custom.BusinessValueSummary"
)

$businessDescriptionFieldNames = @(
    "Custom.BusinessDescription",
    "Custom.BusinessDescriptionHtml",
    "Custom.BusinessDescriptionText",
    "Microsoft.VSTS.Common.BusinessValue"
)

$originalNotesFieldNames = @(
    "Custom.OriginalNotes",
    "Custom.OriginalNote",
    "Custom.Notes",
    "System.History"
)

$relations = @()
$attachments = @()

if ($workItem.relations) {
    foreach ($relation in $workItem.relations) {
        $relationName = $null
        if ($relation.attributes -and $relation.attributes.name) {
            $relationName = $relation.attributes.name
        }

        $relationInfo = [ordered]@{
            rel = $relation.rel
            name = $relationName
            url = $relation.url
            targetWorkItemId = Get-RelatedWorkItemIdFromUrl -Url $relation.url
            attributes = $relation.attributes
        }

        $relations += [pscustomobject]$relationInfo

        if ($relation.rel -eq "AttachedFile") {
            $attachments += [pscustomobject][ordered]@{
                name = $relation.attributes.name
                url = $relation.url
                comment = $relation.attributes.comment
                resourceCreatedDate = $relation.attributes.resourceCreatedDate
                resourceModifiedDate = $relation.attributes.resourceModifiedDate
                attributes = $relation.attributes
            }
        }
    }
}

$cloneLinkNames = @(
    "Parent",
    "Predecessor",
    "Related",
    "Successor"
)

$cloneLinks = @($relations | Where-Object {
    $_.rel -like "System.LinkTypes.*" -and ($cloneLinkNames -contains $_.name)
})

$capture = [ordered]@{
    capturedAt = (Get-Date).ToString("o")
    source = [ordered]@{
        organization = $Organization
        project = $Project
        workItemId = $workItem.id
        rev = $workItem.rev
        url = $workItem.url
    }
    cloneState = [ordered]@{
        workItemType = $fields.'System.WorkItemType'
        title = $fields.'System.Title'
        tags = $fields.'System.Tags'
        description = Get-FieldValue -Fields $fields -Names $descriptionFieldNames
        areaPath = $fields.'System.AreaPath'
        iterationPath = $fields.'System.IterationPath'
        state = $fields.'System.State'
        userValueSummary = Get-FieldValue -Fields $fields -Names $userValueSummaryFieldNames
        businessDescription = Get-FieldValue -Fields $fields -Names $businessDescriptionFieldNames
        acceptanceCriteria = $fields.'Microsoft.VSTS.Common.AcceptanceCriteria'
        originalNotes = Get-FieldValue -Fields $fields -Names $originalNotesFieldNames
        cloneLinks = $cloneLinks
        attachments = $attachments
        comments = $comments
    }
    candidateFields = [ordered]@{
        userValueSummary = Get-FieldsByNamePattern -Fields $fields -Patterns @("*User*Value*Summary*", "*Value*Summary*")
        businessDescription = Get-FieldsByNamePattern -Fields $fields -Patterns @("*Business*Description*", "*BusinessDescription*")
        originalNotes = Get-FieldsByNamePattern -Fields $fields -Patterns @("*Original*Note*", "*Original*Notes*", "*Notes*")
    }
    allRelations = $relations
    rawWorkItem = $workItem
}

$capture | ConvertTo-Json -Depth 100 | Out-File -FilePath $outputPath -Encoding UTF8

Write-Host "OK: Clone source state captured." -ForegroundColor Green
Write-Host "Output: $outputPath" -ForegroundColor White
