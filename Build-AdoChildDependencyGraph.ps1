<#
.SYNOPSIS
Pulls the direct children of an Azure DevOps parent work item, then builds a
predecessor/successor dependency graph from the dumped work item JSON files.

.DESCRIPTION
This is a phase/workflow script. It does not pull child work items itself.
Instead, it invokes the existing repository script:

    pull_workitem_direct_children.ps1

The child pull is always invoked with:

    -ParallelCount 5

After the child dumps are created in a temporary working directory, this script
reads every parsed work item dump file and extracts dependency links:

    System.LinkTypes.Dependency-Forward
    System.LinkTypes.Dependency-Reverse

Those Azure DevOps dependency links are normalized into graph edges where:

    predecessor -> successor

The script writes two graph artifacts:

    1. JSON graph data for later automation
    2. Markdown graph summary for human inspection

Each graph node includes enough file information to retrieve the full work item
dump again:

    filePrefix
    timestamp
    rawPath
    parsedPath
    commentsPath

The parser supports the normal dump naming style produced by
pull_workitem_details.ps1:

    103506_20260605_110607.json
    103506_20260605_110607_parsed.json
    103506_20260605_110607_comments.json

It also supports the schema-only example style:

    103506_20260602_110607_schema-only.json
    103506_20260602_110607_parsed_schema-only.json

.OUTPUTS
Creates a new working directory under:

    $env:TEMP\ado-workitem-dumps\<ParentWorkItemId>_<yyyyMMdd_HHmmss>_dependency_graph

Inside that directory, the existing child-pull script writes work item dumps.
This script then writes:

    <ParentWorkItemId>_<yyyyMMdd_HHmmss>_predecessor_successor_graph.json
    <ParentWorkItemId>_<yyyyMMdd_HHmmss>_predecessor_successor_graph.md

.EXAMPLE
.\Build-AdoChildDependencyGraph.ps1 `
    -ParentWorkItemId 103506 `
    -Organization https://dev.azure.com/your-org `
    -Project "Your Project"

Pulls the direct children of work item 103506 into a new temporary working
directory, using ParallelCount=5, then emits JSON and Markdown dependency graph
artifacts.

.EXAMPLE
.\Build-AdoChildDependencyGraph.ps1 `
    -ParentWorkItemId 103506 `
    -Organization https://dev.azure.com/your-org `
    -Project "Your Project" `
    -IncludeParent

Includes the parent work item itself in the downloaded dumps, in addition to its
direct children. This is useful when the parent might also participate in
predecessor/successor dependency links.

.EXAMPLE
.\Build-AdoChildDependencyGraph.ps1 `
    -ParentWorkItemId 103506 `
    -Organization https://dev.azure.com/your-org `
    -Project "Your Project" `
    -BaseWorkingDirectory "$env:TEMP\ado-workitem-dumps" `
    -Force

Uses a specific base temp directory and asks the underlying pull script to
re-pull work item dumps rather than reusing existing ones in the new run folder.

.NOTES
Assumptions:

    - You have already run az login.
    - The Azure DevOps REST helper scripts in the repository are available.
    - pull_workitem_direct_children.ps1 remains responsible for discovering and
      dumping the direct child work items.
    - This script only builds the dependency graph after those dumps exist.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [int]$ParentWorkItemId,

    [string]$Organization = "https://dev.azure.com/<org>",

    [string]$Project = "Project",

    [string]$WorkItemEditUrlBase = "https://dev.azure.com/<org>/<Project>/_workitems/edit",

    [string]$BaseWorkingDirectory = (Join-Path $env:TEMP "ado-workitem-dumps"),

    [string]$PullDirectChildrenScriptPath = (Join-Path $PSScriptRoot "pull_workitem_direct_children.ps1"),

    [switch]$IncludeParent,

    [switch]$Force
)

$ErrorActionPreference = "Stop"

function Get-WorkItemIdFromRelationUrl {
    param([string]$Url)

    if ($Url -match '/workItems/(\d+)$') {
        return [int]$Matches[1]
    }

    return $null
}

function Escape-MarkdownTableCell {
    param([string]$Value)

    if ($null -eq $Value) {
        return ""
    }

    $text = $Value -replace "`r?`n", " "
    return $text -replace "\|", "\|"
}

function Get-DumpFileParts {
    param(
        [Parameter(Mandatory = $true)]
        [System.IO.FileInfo]$ParsedFile
    )

    $name = $ParsedFile.Name
    if ($name -match '^(\d+)_(.+)_parsed(.*)\.json$') {
        $workItemId = [int]$Matches[1]
        $stamp = $Matches[2]
        $suffix = $Matches[3]
        $rawPath = Join-Path $ParsedFile.DirectoryName "$workItemId`_$stamp$suffix.json"
        $commentsPath = Join-Path $ParsedFile.DirectoryName "$workItemId`_$stamp$suffix`_comments.json"

        return [pscustomobject]@{
            WorkItemId = $workItemId
            FilePrefix = "$workItemId`_$stamp"
            Timestamp = $stamp
            ParsedPath = $ParsedFile.FullName
            RawPath = if (Test-Path -LiteralPath $rawPath) { $rawPath } else { $null }
            CommentsPath = if (Test-Path -LiteralPath $commentsPath) { $commentsPath } else { $null }
        }
    }

    throw "Parsed dump file name does not match expected pattern '<id>_<timestamp>_parsed.json': $($ParsedFile.FullName)"
}

function New-ExternalNode {
    param(
        [int]$WorkItemId,
        [string]$Relationship
    )

    return [pscustomobject][ordered]@{
        id = $WorkItemId
        title = "[external work item not present in dump]"
        type = $null
        state = $null
        source = "external"
        relationship = $Relationship
        azureDevOpsUrl = "$WorkItemEditUrlBase/$WorkItemId"
        files = [ordered]@{
            filePrefix = $null
            timestamp = $null
            rawPath = $null
            parsedPath = $null
            commentsPath = $null
        }
    }
}

function ConvertTo-HierarchyNode {
    param(
        [Parameter(Mandatory = $true)]
        [int]$NodeId,

        [Parameter(Mandatory = $true)]
        [hashtable]$NodesById,

        [Parameter(Mandatory = $true)]
        [hashtable]$SuccessorsById,

        [string[]]$Path = @()
    )

    $node = $NodesById[$NodeId]
    $pathKey = [string]$NodeId
    $isCycle = $Path -contains $pathKey

    $children = @()
    if (-not $isCycle -and $SuccessorsById.ContainsKey($NodeId)) {
        foreach ($successorId in ($SuccessorsById[$NodeId] | Sort-Object -Unique)) {
            $children += ConvertTo-HierarchyNode `
                -NodeId $successorId `
                -NodesById $NodesById `
                -SuccessorsById $SuccessorsById `
                -Path ($Path + $pathKey)
        }
    }

    return [pscustomobject][ordered]@{
        id = $node.id
        title = $node.title
        type = $node.type
        state = $node.state
        source = $node.source
        azureDevOpsUrl = $node.azureDevOpsUrl
        files = $node.files
        cycleDetected = $isCycle
        successors = $children
    }
}

function Add-IndentedHierarchyLines {
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IList]$Lines,

        [Parameter(Mandatory = $true)]
        [object]$Node,

        [int]$Depth = 0
    )

    $indent = "  " * $Depth
    $fileHint = if ($Node.files.parsedPath) { " | parsed: $($Node.files.parsedPath)" } else { "" }
    $cycleHint = if ($Node.cycleDetected) { " | cycle detected" } else { "" }
    $Lines.Add("$indent- #$($Node.id) $($Node.title) [$($Node.type); $($Node.state)]$cycleHint$fileHint")

    foreach ($successor in $Node.successors) {
        Add-IndentedHierarchyLines -Lines $Lines -Node $successor -Depth ($Depth + 1)
    }
}

if (-not (Test-Path -LiteralPath $PullDirectChildrenScriptPath)) {
    throw "Missing dependency script: $PullDirectChildrenScriptPath"
}

if (-not (Test-Path -LiteralPath $BaseWorkingDirectory)) {
    New-Item -ItemType Directory -Force -Path $BaseWorkingDirectory | Out-Null
}

$runTimestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$workingDirectory = Join-Path $BaseWorkingDirectory "$ParentWorkItemId`_$runTimestamp`_dependency_graph"
New-Item -ItemType Directory -Force -Path $workingDirectory | Out-Null

Write-Host "Working directory: $workingDirectory" -ForegroundColor Green
Write-Host "Pulling direct children for parent #$ParentWorkItemId with ParallelCount=5..." -ForegroundColor Yellow

$pullArgs = @{
    RootWorkItemIds = @($ParentWorkItemId)
    OutputDirectory = $workingDirectory
    Organization = $Organization
    Project = $Project
    WorkItemEditUrlBase = $WorkItemEditUrlBase
    ParallelCount = 5
}

if ($IncludeParent) {
    $pullArgs["IncludeRoots"] = $true
}

if ($Force) {
    $pullArgs["Force"] = $true
}

& $PullDirectChildrenScriptPath @pullArgs

if ($LASTEXITCODE -ne 0) {
    throw "pull_workitem_direct_children.ps1 exited with code $LASTEXITCODE"
}

$parsedFiles = Get-ChildItem -LiteralPath $workingDirectory -Filter "*_parsed.json" -File |
    Sort-Object Name

if (-not $parsedFiles -or $parsedFiles.Count -eq 0) {
    throw "No parsed work item dump files were found in: $workingDirectory"
}

Write-Host "Building predecessor/successor graph from $($parsedFiles.Count) parsed dump file(s)..." -ForegroundColor Yellow

$nodesById = @{}
$edges = New-Object System.Collections.Generic.List[object]
$successorsById = @{}
$predecessorsById = @{}

foreach ($parsedFile in $parsedFiles) {
    $fileParts = Get-DumpFileParts -ParsedFile $parsedFile
    $parsed = Get-Content -LiteralPath $parsedFile.FullName -Raw | ConvertFrom-Json
    $id = [int]$parsed.Id

    $nodesById[$id] = [pscustomobject][ordered]@{
        id = $id
        title = $parsed.Title
        type = $parsed.Type
        state = $parsed.State
        source = "dump"
        azureDevOpsUrl = "$WorkItemEditUrlBase/$id"
        files = [ordered]@{
            filePrefix = $fileParts.FilePrefix
            timestamp = $fileParts.Timestamp
            rawPath = $fileParts.RawPath
            parsedPath = $fileParts.ParsedPath
            commentsPath = $fileParts.CommentsPath
        }
    }
}

foreach ($parsedFile in $parsedFiles) {
    $parsed = Get-Content -LiteralPath $parsedFile.FullName -Raw | ConvertFrom-Json
    $sourceId = [int]$parsed.Id

    if (-not $parsed.Relations) {
        continue
    }

    foreach ($relation in $parsed.Relations) {
        if ($relation.Type -ne "System.LinkTypes.Dependency-Forward" -and $relation.Type -ne "System.LinkTypes.Dependency-Reverse") {
            continue
        }

        $targetId = Get-WorkItemIdFromRelationUrl -Url $relation.Url
        if (-not $targetId) {
            continue
        }

        if ($relation.Type -eq "System.LinkTypes.Dependency-Forward") {
            $predecessorId = $sourceId
            $successorId = $targetId
            $linkName = "Successor"
        }
        else {
            $predecessorId = $targetId
            $successorId = $sourceId
            $linkName = "Predecessor"
        }

        if (-not $nodesById.ContainsKey($predecessorId)) {
            $nodesById[$predecessorId] = New-ExternalNode -WorkItemId $predecessorId -Relationship "predecessor"
        }

        if (-not $nodesById.ContainsKey($successorId)) {
            $nodesById[$successorId] = New-ExternalNode -WorkItemId $successorId -Relationship "successor"
        }

        $edgeKey = "$predecessorId->$successorId"
        if (-not ($edges | Where-Object { $_.key -eq $edgeKey })) {
            $edges.Add([pscustomobject][ordered]@{
                key = $edgeKey
                predecessorId = $predecessorId
                successorId = $successorId
                sourceWorkItemId = $sourceId
                relationType = $relation.Type
                relationName = $linkName
                attributes = $relation.Attributes
            }) | Out-Null
        }

        if (-not $successorsById.ContainsKey($predecessorId)) {
            $successorsById[$predecessorId] = New-Object System.Collections.Generic.List[int]
        }
        if ($successorsById[$predecessorId] -notcontains $successorId) {
            $successorsById[$predecessorId].Add($successorId) | Out-Null
        }

        if (-not $predecessorsById.ContainsKey($successorId)) {
            $predecessorsById[$successorId] = New-Object System.Collections.Generic.List[int]
        }
        if ($predecessorsById[$successorId] -notcontains $predecessorId) {
            $predecessorsById[$successorId].Add($predecessorId) | Out-Null
        }
    }
}

$rootIds = @(
    $nodesById.Keys |
        ForEach-Object { [int]$_ } |
        Where-Object { -not $predecessorsById.ContainsKey($_) } |
        Sort-Object
)

if ($rootIds.Count -eq 0 -and $nodesById.Count -gt 0) {
    $rootIds = @($nodesById.Keys | ForEach-Object { [int]$_ } | Sort-Object)
}

$hierarchy = @()
foreach ($rootId in $rootIds) {
    $hierarchy += ConvertTo-HierarchyNode `
        -NodeId $rootId `
        -NodesById $nodesById `
        -SuccessorsById $successorsById
}

$jsonPath = Join-Path $workingDirectory "$ParentWorkItemId`_$runTimestamp`_predecessor_successor_graph.json"
$markdownPath = Join-Path $workingDirectory "$ParentWorkItemId`_$runTimestamp`_predecessor_successor_graph.md"

$graph = [ordered]@{
    generatedAt = (Get-Date).ToString("o")
    parentWorkItemId = $ParentWorkItemId
    workingDirectory = $workingDirectory
    pull = [ordered]@{
        scriptPath = $PullDirectChildrenScriptPath
        parallelCount = 5
        includeParent = [bool]$IncludeParent
        force = [bool]$Force
    }
    nodeCount = $nodesById.Count
    edgeCount = $edges.Count
    nodes = @($nodesById.Values | Sort-Object id)
    edges = @($edges | Sort-Object predecessorId, successorId)
    hierarchyRoots = $rootIds
    hierarchy = $hierarchy
}

$graph | ConvertTo-Json -Depth 100 | Out-File -FilePath $jsonPath -Encoding UTF8

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("# Predecessor/Successor Graph")
$lines.Add("")
$lines.Add("**Generated**: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
$lines.Add("**Parent work item**: #$ParentWorkItemId")
$lines.Add("**Working directory**: $workingDirectory")
$lines.Add("**Pull script**: $PullDirectChildrenScriptPath")
$lines.Add("**Parallel count**: 5")
$lines.Add("")
$lines.Add("## Summary")
$lines.Add("")
$lines.Add("- Nodes: $($nodesById.Count)")
$lines.Add("- Edges: $($edges.Count)")
$lines.Add("- Hierarchy roots: $($rootIds.Count)")
$lines.Add("")
$lines.Add("## Hierarchy")
$lines.Add("")

if ($hierarchy.Count -eq 0) {
    $lines.Add("_No predecessor/successor links were found in the dumped work items._")
}
else {
    foreach ($root in $hierarchy) {
        Add-IndentedHierarchyLines -Lines $lines -Node $root
    }
}

$lines.Add("")
$lines.Add("## Edges")
$lines.Add("")
$lines.Add("| Predecessor | Successor | Source dump | Relation |")
$lines.Add("|---|---|---|---|")

foreach ($edge in ($edges | Sort-Object predecessorId, successorId)) {
    $predecessor = $nodesById[$edge.predecessorId]
    $successor = $nodesById[$edge.successorId]
    $source = $nodesById[$edge.sourceWorkItemId]
    $sourcePath = if ($source -and $source.files.parsedPath) { $source.files.parsedPath } else { "" }
    $lines.Add("| #$($edge.predecessorId) $(Escape-MarkdownTableCell $predecessor.title) | #$($edge.successorId) $(Escape-MarkdownTableCell $successor.title) | $(Escape-MarkdownTableCell $sourcePath) | $(Escape-MarkdownTableCell $edge.relationType) |")
}

$lines.Add("")
$lines.Add("## Nodes")
$lines.Add("")
$lines.Add("| ID | Type | State | Title | Parsed JSON | Raw JSON | Comments JSON |")
$lines.Add("|---|---|---|---|---|---|---|")

foreach ($node in ($nodesById.Values | Sort-Object id)) {
    $lines.Add("| #$($node.id) | $(Escape-MarkdownTableCell $node.type) | $(Escape-MarkdownTableCell $node.state) | $(Escape-MarkdownTableCell $node.title) | $(Escape-MarkdownTableCell $node.files.parsedPath) | $(Escape-MarkdownTableCell $node.files.rawPath) | $(Escape-MarkdownTableCell $node.files.commentsPath) |")
}

[string]::Join([Environment]::NewLine, $lines) | Out-File -FilePath $markdownPath -Encoding UTF8

Write-Host "OK: Graph JSON written: $jsonPath" -ForegroundColor Green
Write-Host "OK: Graph markdown written: $markdownPath" -ForegroundColor Green
