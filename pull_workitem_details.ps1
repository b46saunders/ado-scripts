# pull_workitem_details.ps1
# PowerShell script to fetch Azure DevOps work item details and save to JSON file
# Usage: .\pull_workitem_details.ps1 -WorkItemId 99811
#        .\pull_workitem_details.ps1 -WorkItemId 99811 -SkipLoginCheck
#
# Auth: ADO REST via ado_workitem_api.ps1 (not az boards). Optional: AZURE_DEVOPS_EXT_PAT.

param(
    [Parameter(Mandatory=$true)]
    [int]$WorkItemId,
    
    [string]$Organization,
    [string]$Project,
    [string]$OutputDirectory = (Join-Path $env:TEMP "ado-workitem-dumps"),

    [switch]$SkipLoginCheck
)

. (Join-Path $PSScriptRoot "ado_workitem_api.ps1")

if (-not $SkipLoginCheck) {
    Write-Host "Checking Azure CLI login status..." -ForegroundColor Yellow
    try {
        $accountInfo = az account show --output json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $accountInfo) {
            Write-Host "ERROR: THE USER MUST FIRST LOGIN TO AZ CLI MANUALLY" -ForegroundColor Red
            Write-Host "Please run 'az login' to authenticate with Azure CLI before running this script." -ForegroundColor Red
            exit 1
        }
        $account = $accountInfo | ConvertFrom-Json
        Write-Host "OK: Azure CLI authenticated as: $($account.user.name)" -ForegroundColor Green
    }
    catch {
        Write-Host "ERROR: THE USER MUST FIRST LOGIN TO AZ CLI MANUALLY" -ForegroundColor Red
        Write-Host "Please run 'az login' to authenticate with Azure CLI before running this script." -ForegroundColor Red
        exit 1
    }
}

# Ensure the output directory exists
if (-not (Test-Path $OutputDirectory)) {
    New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
    Write-Host "Created directory: $OutputDirectory" -ForegroundColor Green
}

# Generate timestamp for filename
$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$filename = Join-Path $OutputDirectory "$WorkItemId`_$timestamp.json"

Write-Host "Fetching details for Work Item #$WorkItemId..." -ForegroundColor Yellow

try {
    $workItemJson = Get-AdoWorkItem -WorkItemId $WorkItemId -Organization $Organization -Expand All
    $workItemDetails = $workItemJson | ConvertTo-Json -Depth 100

    if ($workItemJson) {
        $workItemDetails | Out-File -FilePath $filename -Encoding UTF8

        $parsedFilename = $filename -replace '\.json$', '_parsed.json'
        $parsedData = @{
            Id = $workItemJson.id
            Title = $workItemJson.fields.'System.Title'
            Type = $workItemJson.fields.'System.WorkItemType'
            State = $workItemJson.fields.'System.State'
            AssignedTo = if ($workItemJson.fields.'System.AssignedTo') { $workItemJson.fields.'System.AssignedTo'.displayName } else { $null }
            CreatedBy = if ($workItemJson.fields.'System.CreatedBy') { $workItemJson.fields.'System.CreatedBy'.displayName } else { $null }
            CreatedDate = $workItemJson.fields.'System.CreatedDate'
            ChangedBy = if ($workItemJson.fields.'System.ChangedBy') { $workItemJson.fields.'System.ChangedBy'.displayName } else { $null }
            ChangedDate = $workItemJson.fields.'System.ChangedDate'
            AreaPath = $workItemJson.fields.'System.AreaPath'
            IterationPath = $workItemJson.fields.'System.IterationPath'
            Tags = $workItemJson.fields.'System.Tags'
            Priority = $workItemJson.fields.'Microsoft.VSTS.Common.Priority'
            Severity = $workItemJson.fields.'System.Severity'
            Effort = $workItemJson.fields.'Microsoft.VSTS.Scheduling.Effort'
            BusinessValue = $workItemJson.fields.'Microsoft.VSTS.Common.BusinessValue'
            Description = $workItemJson.fields.'System.Description'
            AcceptanceCriteria = $workItemJson.fields.'Microsoft.VSTS.Common.AcceptanceCriteria'
            History = $workItemJson.fields.'System.History'
            Relations = @()
            Attachments = @()
            CustomFields = @{}
        }
        
        # Extract relations
        if ($workItemJson.relations) {
            foreach ($relation in $workItemJson.relations) {
                $relationInfo = @{
                    Type = $relation.rel
                    Url = $relation.url
                    Attributes = $relation.attributes
                }
                $parsedData.Relations += $relationInfo
                
                # Check for attachments
                if ($relation.rel -eq "AttachedFile") {
                    $attachmentInfo = @{
                        Name = $relation.attributes.name
                        Url = $relation.url
                        CreatedDate = $relation.attributes.resourceCreatedDate
                    }
                    $parsedData.Attachments += $attachmentInfo
                }
            }
        }
        
        # Extract custom fields (non-System, non-Microsoft.VSTS fields)
        foreach ($field in $workItemJson.fields.PSObject.Properties) {
            if ($field.Name -notlike "System.*" -and $field.Name -notlike "Microsoft.VSTS.*") {
                $parsedData.CustomFields[$field.Name] = $field.Value
            }
        }
        
        Write-Host "Fetching comments..." -ForegroundColor Yellow
        try {
            $commentsResponse = Get-AdoWorkItemComments -WorkItemId $WorkItemId -Organization $Organization -Project $Project
            $parsedData.Comments = $commentsResponse.comments
            Write-Host "OK: Comments fetched: $($commentsResponse.totalCount) comments" -ForegroundColor Green
        }
        catch {
            Write-Host "WARNING: Could not fetch comments: $($_.Exception.Message)" -ForegroundColor Yellow
            $parsedData.Comments = @()
        }
        
        # Save parsed data to file
        $parsedData | ConvertTo-Json -Depth 10 | Out-File -FilePath $parsedFilename -Encoding UTF8
        
        # Save comments to separate file if they exist
        if ($parsedData.Comments -and $parsedData.Comments.Count -gt 0) {
            $commentsFilename = $filename -replace '\.json$', '_comments.json'
            $parsedData.Comments | ConvertTo-Json -Depth 10 | Out-File -FilePath $commentsFilename -Encoding UTF8
            Write-Host "OK: Comments saved to: $commentsFilename" -ForegroundColor Green
        }
        
        Write-Host "OK: Work Item details saved to: $filename" -ForegroundColor Green
        Write-Host "OK: Parsed data saved to: $parsedFilename" -ForegroundColor Green
        
        Write-Host "`nWork Item Summary:" -ForegroundColor Cyan
        Write-Host "ID: $($workItemJson.id)" -ForegroundColor White
        Write-Host "Title: $($workItemJson.fields.'System.Title')" -ForegroundColor White
        Write-Host "Type: $($workItemJson.fields.'System.WorkItemType')" -ForegroundColor White
        Write-Host "State: $($workItemJson.fields.'System.State')" -ForegroundColor White
        Write-Host "Assigned To: $($workItemJson.fields.'System.AssignedTo'.displayName)" -ForegroundColor White
        Write-Host "Created By: $($workItemJson.fields.'System.CreatedBy'.displayName)" -ForegroundColor White
        Write-Host "Created Date: $($workItemJson.fields.'System.CreatedDate')" -ForegroundColor White
        Write-Host "Area Path: $($workItemJson.fields.'System.AreaPath')" -ForegroundColor White
        Write-Host "Iteration Path: $($workItemJson.fields.'System.IterationPath')" -ForegroundColor White
        
        if ($workItemJson.fields.'System.Tags') {
            Write-Host "Tags: $($workItemJson.fields.'System.Tags')" -ForegroundColor White
        }
        
        if ($workItemJson.fields.'Microsoft.VSTS.Common.AcceptanceCriteria' -and $workItemJson.fields.'Microsoft.VSTS.Common.AcceptanceCriteria'.Trim() -ne "") {
            Write-Host "`nAcceptance Criteria:" -ForegroundColor Cyan
            $acceptanceCriteria = $workItemJson.fields.'Microsoft.VSTS.Common.AcceptanceCriteria'
            if ($acceptanceCriteria.Length -gt 1000) {
                $acceptanceCriteria = $acceptanceCriteria.Substring(0, 1000) + "..."
            }
            Write-Host $acceptanceCriteria -ForegroundColor White
        }
        
        if ($workItemJson.fields.'System.Description' -and $workItemJson.fields.'System.Description'.Trim() -ne "") {
            Write-Host "`nDescription:" -ForegroundColor Cyan
            $description = $workItemJson.fields.'System.Description'
            if ($description.Length -gt 500) {
                $description = $description.Substring(0, 500) + "..."
            }
            Write-Host $description -ForegroundColor White
        }
        
        if ($workItemJson.relations) {
            Write-Host "`nRelations: $($workItemJson.relations.Count) related items" -ForegroundColor White
        }
        
        if ($workItemJson.relations) {
            $attachments = $workItemJson.relations | Where-Object { $_.rel -eq "AttachedFile" }
            if ($attachments) {
                Write-Host "Attachments: $($attachments.Count) files" -ForegroundColor White
            }
        }
        
        if ($parsedData.Comments -and $parsedData.Comments.Count -gt 0) {
            Write-Host "`nComments: $($parsedData.Comments.Count) comments" -ForegroundColor White
            Write-Host "`nKey Comments Summary:" -ForegroundColor Cyan
            
            $sortedComments = $parsedData.Comments | Sort-Object { [DateTime]$_.createdDate } -Descending
            
            $commentCount = 0
            foreach ($comment in $sortedComments) {
                if ($commentCount -ge 5) { break }
                
                $author = $comment.createdBy.displayName
                $date = [DateTime]$comment.createdDate
                $formattedDate = $date.ToString("yyyy-MM-dd HH:mm")
                
                $cleanText = $comment.text -replace '<[^>]+>', ''
                $cleanText = $cleanText -replace '&nbsp;', ' '
                $cleanText = $cleanText -replace '&amp;', '&'
                $cleanText = $cleanText -replace '&lt;', '<'
                $cleanText = $cleanText -replace '&gt;', '>'
                if ($cleanText.Length -gt 200) {
                    $cleanText = $cleanText.Substring(0, 200) + "..."
                }
                
                Write-Host "  [$formattedDate] $author" -ForegroundColor Yellow
                Write-Host "    $cleanText" -ForegroundColor White
                Write-Host ""
                $commentCount++
            }
            
            if ($parsedData.Comments.Count -gt 5) {
                Write-Host "  ... and $($parsedData.Comments.Count - 5) more comments" -ForegroundColor Gray
            }
        }
        
        Write-Host "`nFiles created:" -ForegroundColor Green
        Write-Host "Raw data: $filename" -ForegroundColor White
        Write-Host "Parsed data: $parsedFilename" -ForegroundColor White
        if ($parsedData.Comments -and $parsedData.Comments.Count -gt 0) {
            $commentsFilename = $filename -replace '\.json$', '_comments.json'
            Write-Host "Comments: $commentsFilename" -ForegroundColor White
        }
    }
    else {
        Write-Host "Error fetching Work Item details. Please check if Work Item #$WorkItemId exists." -ForegroundColor Red
        exit 1
    }
}
catch {
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
