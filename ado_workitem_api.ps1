# ado_workitem_api.ps1
# Shared Azure DevOps work item REST helpers.
# Uses "az account get-access-token" (AAD) instead of "az boards" (azure-devops extension / keyring).

$script:AdoResourceId = "499b84ef-69e7-393c-7c92-4f9b4c8d6b88"

function Get-AdoOrganizationBaseUrl {
    param([string]$Organization)
    return $Organization.TrimEnd('/')
}

function Get-AdoAccessToken {
    $resources = @(
        $script:AdoResourceId,
        "https://app.vssps.visualstudio.com"
    )

    foreach ($resource in $resources) {
        $token = az account get-access-token --resource $resource --query accessToken -o tsv 2>$null
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($token)) {
            return $token.Trim()
        }
    }

    throw @"
Failed to get Azure DevOps access token.
- Run 'az login' (subscription login is not enough if token acquisition fails).
- Or set AZURE_DEVOPS_EXT_PAT to a DevOps PAT with Work Items (Read) scope.
- If you see keyring Permission denied errors, this REST path avoids 'az boards' entirely.
"@
}

function Get-AdoRestHeaders {
    $pat = $env:AZURE_DEVOPS_EXT_PAT
    if (-not [string]::IsNullOrWhiteSpace($pat)) {
        $credentials = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$pat"))
        return @{ Authorization = "Basic $credentials" }
    }

    $token = Get-AdoAccessToken
    return @{ Authorization = "Bearer $token" }
}

function Get-AdoWorkItem {
    param(
        [Parameter(Mandatory = $true)]
        [int]$WorkItemId,

        [Parameter(Mandatory = $true)]
        [string]$Organization,

        [ValidateSet("None", "Relations", "Fields", "Links", "All")]
        [string]$Expand = "All"
    )

    $baseUrl = Get-AdoOrganizationBaseUrl -Organization $Organization
    $uri = "$baseUrl/_apis/wit/workitems/$WorkItemId" + "?`$expand=$Expand&api-version=7.1"
    $headers = Get-AdoRestHeaders

    try {
        return Invoke-RestMethod -Uri $uri -Headers $headers -Method Get
    }
    catch {
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        $statusText = if ($statusCode) { "HTTP $statusCode" } else { "request failed" }
        throw "Failed to fetch work item #$WorkItemId ($statusText): $($_.Exception.Message)"
    }
}

function Get-AdoWorkItemComments {
    param(
        [Parameter(Mandatory = $true)]
        [int]$WorkItemId,

        [Parameter(Mandatory = $true)]
        [string]$Organization,

        [Parameter(Mandatory = $true)]
        [string]$Project
    )

    $baseUrl = Get-AdoOrganizationBaseUrl -Organization $Organization
    $uri = "$baseUrl/$Project/_apis/wit/workItems/$WorkItemId/comments?api-version=7.0-preview.3"
    $headers = Get-AdoRestHeaders

    try {
        return Invoke-RestMethod -Uri $uri -Headers $headers -Method Get
    }
    catch {
        throw "Failed to fetch comments for work item #$WorkItemId : $($_.Exception.Message)"
    }
}
