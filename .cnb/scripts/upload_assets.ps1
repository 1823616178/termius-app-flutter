# Upload build artifacts from a self-hosted Windows runner (no Docker there, so the
# attachments plugin is unavailable) through the CNB OpenAPI:
#   - with -Tag: upload to that tag's release (create the release if missing)
#   - without -Tag: upload as commit assets of the current commit
param(
    [Parameter(Mandatory = $true)][string[]]$Pattern,
    [string]$Tag,
    [int]$Ttl = 0
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 defaults to TLS 1.0 on older hosts.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$api = $env:CNB_API_ENDPOINT
$slug = $env:CNB_REPO_SLUG
$token = $env:CNB_TOKEN
if (-not $api -or -not $slug -or -not $token) {
    throw 'CNB_API_ENDPOINT / CNB_REPO_SLUG / CNB_TOKEN are required'
}

$headers = @{
    Authorization = "Bearer $token"
    Accept        = 'application/json'
}
$json = 'application/json'

function Send-Json {
    param([string]$Method, [string]$Uri, $Body)
    $payload = $Body | ConvertTo-Json -Compress -Depth 5
    return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ContentType $json -Body $payload
}

function Get-ReleaseId {
    param([string]$Name)
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $release = Invoke-RestMethod -Method Get -Uri "$api/$slug/-/releases/tags/$Name" -Headers $headers
            return $release.id
        } catch {
            $status = $_.Exception.Response.StatusCode.value__
            if ($status -ne 404) { throw }
        }
        # Title uses code points so this file stays pure ASCII for Windows PowerShell 5.1.
        $title = "$([char]0x5251)$([char]0x6765) $Name"
        try {
            $created = Send-Json -Method Post -Uri "$api/$slug/-/releases" -Body @{
                tag_name         = $Name
                name             = $title
                target_commitish = $env:CNB_COMMIT
            }
            return $created.id
        } catch {
            # Another pipeline may have created the release concurrently; retry the GET.
            Start-Sleep -Seconds 2
        }
    }
    throw "Unable to resolve release for tag $Name"
}

function Send-Asset {
    param([string]$UploadUrl, [string]$VerifyUrl, [string]$File)
    Invoke-WebRequest -Method Put -Uri $UploadUrl -InFile $File -UseBasicParsing | Out-Null
    Invoke-RestMethod -Method Post -Uri $VerifyUrl -Headers $headers -ContentType $json | Out-Null
}

$files = @()
foreach ($p in $Pattern) {
    $files += Get-ChildItem -Path $p -File -ErrorAction SilentlyContinue
}
if ($files.Count -eq 0) { throw "No files matched: $($Pattern -join ', ')" }

if ($Tag) {
    $releaseId = Get-ReleaseId -Name $Tag
    foreach ($f in $files) {
        $resp = Send-Json -Method Post -Uri "$api/$slug/-/releases/$releaseId/asset-upload-url" -Body @{
            asset_name = $f.Name
            size       = $f.Length
            overwrite  = $true
        }
        Send-Asset -UploadUrl $resp.upload_url -VerifyUrl $resp.verify_url -File $f.FullName
        Write-Host "Uploaded release asset: $($f.Name) ($($f.Length) bytes)"
    }
} else {
    $sha = $env:CNB_COMMIT
    foreach ($f in $files) {
        $resp = Send-Json -Method Post -Uri "$api/$slug/-/git/commit-assets/$sha/asset-upload-url" -Body @{
            asset_name = $f.Name
            size       = $f.Length
            ttl        = $Ttl
        }
        Send-Asset -UploadUrl $resp.upload_url -VerifyUrl $resp.verify_url -File $f.FullName
        Write-Host "Uploaded commit asset: $($f.Name) ($($f.Length) bytes)"
    }
}
