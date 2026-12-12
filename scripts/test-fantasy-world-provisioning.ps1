[CmdletBinding()]
param(
    [string]$ConnectionString = $env:OCM_POSTGRESQL_CONNECTION_STRING,
    [string]$ApiUrl = "http://127.0.0.1:7181"
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$project = Join-Path $repoRoot "src/FantasyWorld.Integration.Api/FantasyWorld.Integration.Api.csproj"
$migration001 = Join-Path $repoRoot "src/FantasyWorld.Integration.Api/sql/001_identity_links.sql"
$migration002 = Join-Path $repoRoot "src/FantasyWorld.Integration.Api/sql/002_firebase_account_mapping.sql"

if ([string]::IsNullOrWhiteSpace($ConnectionString)) {
    throw "Set OCM_POSTGRESQL_CONNECTION_STRING to a disposable PostgreSQL database first."
}
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    throw ".NET SDK 10 is required."
}
$psqlCommand = Get-Command psql.exe -ErrorAction SilentlyContinue
if ($psqlCommand) {
    $psql = $psqlCommand.Source
} else {
    $psql = Get-ChildItem "C:\Program Files\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty FullName
}
if (-not $psql -or -not (Test-Path -LiteralPath $psql)) {
    throw "psql.exe was not found. Install PostgreSQL Command Line Tools or add its bin directory to PATH."
}

$builder = @{}
foreach ($segment in ($ConnectionString -split ';')) {
    if ([string]::IsNullOrWhiteSpace($segment)) { continue }
    $equalsAt = $segment.IndexOf('=')
    if ($equalsAt -lt 1) { throw "Invalid PostgreSQL connection string segment (expected key=value)." }
    $key = $segment.Substring(0, $equalsAt).Trim()
    $value = $segment.Substring($equalsAt + 1).Trim()
    $value = $value.Trim([char[]]@([char]34, [char]39))
    $builder[$key] = $value
}

function Get-ConnectionValue([string[]]$Names, [bool]$Required = $true) {
    foreach ($name in $Names) {
        $candidate = $name.Trim()
        if ($builder.ContainsKey($candidate)) {
            return [string]$builder[$candidate]
        }
    }
    if ($Required) { throw "Connection string is missing: $($Names -join ' / '). Parsed keys: $($builder.Keys -join ', ')" }
    return ""
}

$databaseName = Get-ConnectionValue -Names @("Database", "Initial Catalog")
if ($databaseName -notmatch "(?i)(test|dev)") {
    throw "Refusing to run provisioning smoke tests against database '$databaseName'. Use a disposable database with 'test' or 'dev' in its name."
}

$dbHost = Get-ConnectionValue -Names @("Host", "Server", "Data Source")
$dbPort = Get-ConnectionValue -Names @("Port") -Required $false
if ([string]::IsNullOrWhiteSpace($dbPort)) { $dbPort = "5432" }
$dbUser = Get-ConnectionValue -Names @("Username", "User ID", "User")
$dbPassword = Get-ConnectionValue -Names @("Password") -Required $false
$sslMode = Get-ConnectionValue -Names @("SSL Mode", "SslMode") -Required $false
$psqlArgs = @("-h", $dbHost, "-p", $dbPort, "-U", $dbUser, "-d", $databaseName)

$oldPgPassword = $env:PGPASSWORD
$oldSslMode = $env:PGSSLMODE
$oldConnection = $env:OCM_POSTGRESQL_CONNECTION_STRING
$oldDbHost = $env:OCM_DB_HOST
$oldDbPort = $env:OCM_DB_PORT
$oldDbDatabase = $env:OCM_DB_DATABASE
$oldDbUsername = $env:OCM_DB_USERNAME
$oldDbPassword = $env:OCM_DB_PASSWORD
$oldDbSslMode = $env:OCM_DB_SSL_MODE
$oldSecret = $env:FW_OCM_INTEGRATION_SECRET
$oldUrls = $env:ASPNETCORE_URLS
$apiProcess = $null
$testUids = @()

function ConvertTo-HexLower([byte[]]$Bytes) {
    return ([BitConverter]::ToString($Bytes)).Replace("-", "").ToLowerInvariant()
}

function New-RandomHex([int]$ByteCount) {
    $bytes = New-Object byte[] $ByteCount
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ConvertTo-HexLower $bytes
}

function New-SignedHeaders([string]$Path, [string]$Body, [string]$Secret) {
    $timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString()
    $nonce = New-RandomHex 16
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $bodyHash = ConvertTo-HexLower ($sha.ComputeHash($bodyBytes)) } finally { $sha.Dispose() }
    $canonical = @("POST", $Path, $timestamp, $nonce, $bodyHash) -join [char]10
    $keyBytes = [System.Text.Encoding]::UTF8.GetBytes($Secret)
    $hmac = [System.Security.Cryptography.HMACSHA256]::new($keyBytes)
    try { $signature = ConvertTo-HexLower ($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($canonical))) } finally { $hmac.Dispose() }

    return @{
        "X-FW-Timestamp" = $timestamp
        "X-FW-Nonce" = $nonce
        "X-FW-Signature" = $signature
    }
}

function Invoke-ProvisionRequest([string]$Body, [string]$Secret, [bool]$TamperSignature = $false) {
    $path = "/internal/v1/players/link"
    $headers = New-SignedHeaders -Path $path -Body $Body -Secret $Secret
    if ($TamperSignature) {
        $signature = [string]$headers["X-FW-Signature"]
        $replacement = if ($signature.Substring(0, 1) -eq "0") { "1" } else { "0" }
        $headers["X-FW-Signature"] = $replacement + $signature.Substring(1)
    }

    try {
        $data = Invoke-RestMethod -Uri ($ApiUrl.TrimEnd("/") + $path) -Method Post -Headers $headers -ContentType "application/json; charset=utf-8" -Body $Body -TimeoutSec 15
        return [pscustomobject]@{ StatusCode = 200; Data = $data }
    }
    catch {
        $statusCode = 0
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($statusCode -in @(401, 409)) {
            return [pscustomobject]@{ StatusCode = $statusCode; Data = $null }
        }
        throw
    }
}

try {
    $env:PGPASSWORD = $dbPassword
    if (-not [string]::IsNullOrWhiteSpace($sslMode)) {
        $env:PGSSLMODE = switch -Regex ($sslMode) {
            "^Disable$" { "disable"; break }
            "^Prefer$" { "prefer"; break }
            "^Require$" { "require"; break }
            "^VerifyCA$" { "verify-ca"; break }
            "^VerifyFull$" { "verify-full"; break }
            default { $sslMode.ToLowerInvariant() }
        }
    }

    Write-Host "Applying integration schema to disposable database '$databaseName'..."
    & $psql @psqlArgs -v ON_ERROR_STOP=1 -f $migration001
    if ($LASTEXITCODE -ne 0) { throw "Migration 001 failed." }
    & psql @psqlArgs -v ON_ERROR_STOP=1 -f $migration002
    if ($LASTEXITCODE -ne 0) { throw "Migration 002 failed." }

    Write-Host "Restoring and building the .NET 10 integration API..."
    & dotnet restore $project
    if ($LASTEXITCODE -ne 0) { throw "dotnet restore failed." }
    & dotnet build $project --configuration Release --no-restore
    if ($LASTEXITCODE -ne 0) { throw "dotnet build failed." }

    $secret = New-RandomHex 48
    $env:OCM_POSTGRESQL_CONNECTION_STRING = $ConnectionString
    $env:OCM_DB_HOST = $dbHost
    $env:OCM_DB_PORT = $dbPort
    $env:OCM_DB_DATABASE = $databaseName
    $env:OCM_DB_USERNAME = $dbUser
    $env:OCM_DB_PASSWORD = $dbPassword
    $env:OCM_DB_SSL_MODE = $sslMode
    $env:FW_OCM_INTEGRATION_SECRET = $secret
    $env:ASPNETCORE_URLS = $ApiUrl
    $stdout = Join-Path $env:TEMP "ocm-fw-provisioning-smoke.stdout.log"
    $stderr = Join-Path $env:TEMP "ocm-fw-provisioning-smoke.stderr.log"
    $apiProcess = Start-Process -FilePath "dotnet" -ArgumentList @(
        "run", "--configuration", "Release", "--no-build", "--project", $project, "--no-launch-profile"
    ) -WorkingDirectory $repoRoot -PassThru -NoNewWindow -RedirectStandardOutput $stdout -RedirectStandardError $stderr

    $healthy = $false
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        if ($apiProcess.HasExited) {
            throw "Integration API exited during startup. See $stderr"
        }
        try {
            $health = Invoke-RestMethod -Uri ($ApiUrl.TrimEnd("/") + "/health") -TimeoutSec 2
            if ($health.status -eq "ok") { $healthy = $true; break }
        } catch {
            Start-Sleep -Seconds 1
        }
    }
    if (-not $healthy) { throw "Integration API did not become healthy. See $stdout and $stderr" }

    $suffix = New-RandomHex 4
    $uidA = "fw-smoke-$suffix-a"
    $uidB = "fw-smoke-$suffix-b"
    $uidC = "fw-smoke-$suffix-c"
    $testUids = @($uidA, $uidB, $uidC)
    $nameA = "FW" + $suffix
    $nameB = "ALT" + $suffix

    $baseCharacter = @{
        firebaseUid = $uidA
        fantasyCharacterId = "smoke-character-1"
        name = $nameA
        gender = "male"
        race = "human"
        job = "warrior"
        level = 1
        experience = 0
        unspentAttributePoints = 0
        unspentSkillPoints = 0
        appearance = @{ hairStyle = "messy"; hairColor = "chestnut"; outfit = "adventurer"; outfitColor = "cream" }
        attributes = @{ STR = 1; AGI = 1; VIT = 1; INT = 1; DEX = 1; LUK = 1 }
    }
    $body1 = ConvertTo-Json -InputObject $baseCharacter -Depth 8 -Compress

    Write-Host "Test 1/5: create first OCM account and player..."
    $first = Invoke-ProvisionRequest -Body $body1 -Secret $secret
    if ($first.StatusCode -ne 200 -or -not $first.Data.created -or -not $first.Data.player.id) {
        throw "First provisioning request did not create a player."
    }
    $playerId = [int]$first.Data.player.id

    Write-Host "Test 2/5: retry is idempotent..."
    $retry = Invoke-ProvisionRequest -Body $body1 -Secret $secret
    if ($retry.StatusCode -ne 200 -or $retry.Data.created -or [int]$retry.Data.player.id -ne $playerId) {
        throw "Repeated provisioning did not return the existing player."
    }

    Write-Host "Test 3/5: a second character reuses the same OCM account..."
    $secondCharacter = $baseCharacter.Clone()
    $secondCharacter.fantasyCharacterId = "smoke-character-2"
    $secondCharacter.name = $nameB
    $body2 = ConvertTo-Json -InputObject $secondCharacter -Depth 8 -Compress
    $second = Invoke-ProvisionRequest -Body $body2 -Secret $secret
    if ($second.StatusCode -ne 200 -or -not $second.Data.created) {
        throw "Second character provisioning failed."
    }

    $uidLiteral = $uidA.Replace("'", "''")
    $accountCount = (& psql @psqlArgs -t -A -v ON_ERROR_STOP=1 -c "SELECT COUNT(*) FROM fantasy_world_accounts WHERE firebase_uid = '$uidLiteral';").Trim()
    $linkCount = (& psql @psqlArgs -t -A -v ON_ERROR_STOP=1 -c "SELECT COUNT(*) FROM fantasy_world_identity_links WHERE firebase_uid = '$uidLiteral';").Trim()
    $accountIds = (& psql @psqlArgs -t -A -v ON_ERROR_STOP=1 -c "SELECT COUNT(DISTINCT ocm_account_id) FROM fantasy_world_identity_links WHERE firebase_uid = '$uidLiteral';").Trim()
    if ($LASTEXITCODE -ne 0 -or $accountCount -ne "1" -or $linkCount -ne "2" -or $accountIds -ne "1") {
        throw "One-Firebase-UID-to-one-OCM-account constraint was not satisfied."
    }

    Write-Host "Test 4/5: another Firebase identity cannot claim the same global OCM name..."
    $conflictCharacter = $baseCharacter.Clone()
    $conflictCharacter.firebaseUid = $uidB
    $conflictCharacter.fantasyCharacterId = "smoke-character-3"
    $conflictBody = ConvertTo-Json -InputObject $conflictCharacter -Depth 8 -Compress
    $conflict = Invoke-ProvisionRequest -Body $conflictBody -Secret $secret
    if ($conflict.StatusCode -ne 409) {
        throw "Expected HTTP 409 for a duplicate OCM player name; received $($conflict.StatusCode)."
    }
    $uidBLiteral = $uidB.Replace("'", "''")
    $conflictAccountCount = (& psql @psqlArgs -t -A -v ON_ERROR_STOP=1 -c "SELECT COUNT(*) FROM fantasy_world_accounts WHERE firebase_uid = '$uidBLiteral';").Trim()
    if ($LASTEXITCODE -ne 0 -or $conflictAccountCount -ne "0") {
        throw "Failed provisioning transaction left an orphan OCM account mapping."
    }

    Write-Host "Test 5/5: invalid HMAC signature is rejected..."
    $unauthorizedCharacter = $baseCharacter.Clone()
    $unauthorizedCharacter.firebaseUid = $uidC
    $unauthorizedCharacter.fantasyCharacterId = "smoke-character-4"
    $unauthorizedBody = ConvertTo-Json -InputObject $unauthorizedCharacter -Depth 8 -Compress
    $unauthorized = Invoke-ProvisionRequest -Body $unauthorizedBody -Secret $secret -TamperSignature $true
    if ($unauthorized.StatusCode -ne 401) {
        throw "Expected HTTP 401 for an invalid HMAC signature; received $($unauthorized.StatusCode)."
    }
    $uidCLiteral = $uidC.Replace("'", "''")
    $unauthorizedAccountCount = (& psql @psqlArgs -t -A -v ON_ERROR_STOP=1 -c "SELECT COUNT(*) FROM fantasy_world_accounts WHERE firebase_uid = '$uidCLiteral';").Trim()
    if ($LASTEXITCODE -ne 0 -or $unauthorizedAccountCount -ne "0") {
        throw "An invalid HMAC request created an OCM account mapping."
    }

    Write-Host "PASS: OCM provisioning, idempotency, account reuse, transaction rollback, duplicate-name protection and HMAC rejection."
}
finally {
    if ($apiProcess -and -not $apiProcess.HasExited) {
        Stop-Process -Id $apiProcess.Id -Force -ErrorAction SilentlyContinue
    }

    if ($testUids.Count -gt 0 -and (Get-Command psql -ErrorAction SilentlyContinue)) {
        try {
            $uidList = ($testUids | ForEach-Object { "'" + $_.Replace("'", "''") + "'" }) -join ","
            $cleanupSql = @"
DELETE FROM player
WHERE account_id IN (
    SELECT ocm_account_id
    FROM fantasy_world_accounts
    WHERE firebase_uid IN ($uidList)
);
DELETE FROM accounts
WHERE id IN (
    SELECT ocm_account_id
    FROM fantasy_world_accounts
    WHERE firebase_uid IN ($uidList)
);
"@
            & psql @psqlArgs -v ON_ERROR_STOP=1 -c $cleanupSql
            if ($LASTEXITCODE -ne 0) { Write-Warning "Smoke-test cleanup failed; remove rows for Firebase UIDs: $($testUids -join ', ')" }
        } catch {
            Write-Warning "Smoke-test cleanup failed; remove rows for Firebase UIDs: $($testUids -join ', ')"
        }
    }

    $env:PGPASSWORD = $oldPgPassword
    $env:PGSSLMODE = $oldSslMode
    $env:OCM_POSTGRESQL_CONNECTION_STRING = $oldConnection
    $env:OCM_DB_HOST = $oldDbHost
    $env:OCM_DB_PORT = $oldDbPort
    $env:OCM_DB_DATABASE = $oldDbDatabase
    $env:OCM_DB_USERNAME = $oldDbUsername
    $env:OCM_DB_PASSWORD = $oldDbPassword
    $env:OCM_DB_SSL_MODE = $oldDbSslMode
    $env:FW_OCM_INTEGRATION_SECRET = $oldSecret
    $env:ASPNETCORE_URLS = $oldUrls
}
