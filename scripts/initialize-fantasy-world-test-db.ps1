[CmdletBinding()]
param(
    [string]$EnvFile = (Join-Path (Split-Path -Parent $PSScriptRoot) "..\Fantasy-World\.env"),
    [string]$SmokeTestApiUrl = "http://127.0.0.1:7181"
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$bootstrapProject = Join-Path $repoRoot "scripts/FantasyWorld.DatabaseBootstrap/FantasyWorld.DatabaseBootstrap.csproj"
$migration001 = Join-Path $repoRoot "src/FantasyWorld.Integration.Api/sql/001_identity_links.sql"
$migration002 = Join-Path $repoRoot "src/FantasyWorld.Integration.Api/sql/002_firebase_account_mapping.sql"
$smokeTest = Join-Path $repoRoot "scripts/test-fantasy-world-provisioning.ps1"

$oldConnection = $env:OCM_POSTGRESQL_CONNECTION_STRING
$oldPgPassword = $env:PGPASSWORD
$oldSslMode = $env:PGSSLMODE
$oldDbHost = $env:OCM_DB_HOST
$oldDbPort = $env:OCM_DB_PORT
$oldDbDatabase = $env:OCM_DB_DATABASE
$oldDbUsername = $env:OCM_DB_USERNAME
$oldDbPassword = $env:OCM_DB_PASSWORD
$oldDbSslMode = $env:OCM_DB_SSL_MODE

function Get-ConnectionValue {
    param(
        [hashtable]$Builder,
        [string[]]$Names,
        [bool]$Required = $true
    )

    # Use the builder's own key lookup instead of enumerating .Keys.
    # This avoids PowerShell 5.1 collection-adapter inconsistencies.
    foreach ($name in $Names) {
        $candidate = $name.Trim()
        if ($Builder.ContainsKey($candidate)) {
            return [string]$Builder[$candidate]
        }
    }

    if ($Required) {
        $available = @()
        foreach ($key in $Builder.Keys) { $available += [string]$key }
        throw ("Missing connection string field: " + ($Names -join " / ") +
            ". Parsed keys: " + ($available -join ", "))
    }
    return ""
}

try {
    if (!(Test-Path -LiteralPath $EnvFile)) {
        throw "Fantasy World .env file was not found."
    }

    $line = Get-Content -LiteralPath $EnvFile | Where-Object {
        $_ -match '^\s*OCM_POSTGRESQL_CONNECTION_STRING\s*='
    } | Select-Object -First 1
    if (!$line) {
        throw "OCM_POSTGRESQL_CONNECTION_STRING was not found in .env."
    }

    $connectionString = ($line -replace '^\s*OCM_POSTGRESQL_CONNECTION_STRING\s*=', '').Trim()
    $connectionString = $connectionString.Trim([char[]]@([char]34, [char]39))
    if ([string]::IsNullOrWhiteSpace($connectionString)) {
        throw "The OCM PostgreSQL connection string is empty."
    }

    # Parse into a plain hashtable. PowerShell 5.1 can adapt DbConnectionStringBuilder
    # property assignment as a single ConnectionString key instead of parsing pairs.
    $builder = @{}

    # Accept both Npgsql keyword strings and PostgreSQL URI forms.
    if ($connectionString -match '^postgres(?:ql)?://') {
        $pgUri = [System.Uri]::new($connectionString)
        if ([string]::IsNullOrWhiteSpace($pgUri.Host)) { throw "PostgreSQL URI is missing a host." }
        $pathDatabase = [System.Uri]::UnescapeDataString($pgUri.AbsolutePath.TrimStart('/'))
        if ([string]::IsNullOrWhiteSpace($pathDatabase)) { throw "PostgreSQL URI is missing a database name." }

        $builder["Host"] = $pgUri.Host
        if ($pgUri.Port -gt 0) { $builder["Port"] = $pgUri.Port }
        $builder["Database"] = $pathDatabase
        if (-not [string]::IsNullOrWhiteSpace($pgUri.UserInfo)) {
            $userInfo = $pgUri.UserInfo.Split(@(':'), 2)
            $builder["Username"] = [System.Uri]::UnescapeDataString($userInfo[0])
            if ($userInfo.Length -gt 1) { $builder["Password"] = [System.Uri]::UnescapeDataString($userInfo[1]) }
        }
        foreach ($pair in $pgUri.Query.TrimStart('?').Split('&')) {
            if ([string]::IsNullOrWhiteSpace($pair)) { continue }
            $parts = $pair.Split(@('='), 2)
            $key = [System.Uri]::UnescapeDataString($parts[0])
            $value = if ($parts.Length -gt 1) { [System.Uri]::UnescapeDataString($parts[1]) } else { "" }
            if ($key -ieq "sslmode") { $builder["SSL Mode"] = $value }
        }
    } else {
        foreach ($segment in ($connectionString -split ';')) {
            if ([string]::IsNullOrWhiteSpace($segment)) { continue }
            $equalsAt = $segment.IndexOf('=')
            if ($equalsAt -lt 1) { throw "Invalid PostgreSQL connection string segment (expected key=value)." }
            $key = $segment.Substring(0, $equalsAt).Trim()
            $value = $segment.Substring($equalsAt + 1).Trim()
            $value = $value.Trim([char[]]@([char]34, [char]39))
            $builder[$key] = $value
        }
    }

    $databaseName = Get-ConnectionValue -Builder $builder -Names @("Database", "Initial Catalog")
    if ($databaseName -notmatch "(?i)(test|dev)") {
        throw "Safety stop: database name must contain test or dev. No database changes were made."
    }

    $dbHost = Get-ConnectionValue -Builder $builder -Names @("Host", "Server", "Data Source")
    $dbPort = Get-ConnectionValue -Builder $builder -Names @("Port") -Required $false
    if ([string]::IsNullOrWhiteSpace($dbPort)) { $dbPort = "5432" }
    $dbUser = Get-ConnectionValue -Builder $builder -Names @("Username", "User ID", "User")
    $dbPassword = Get-ConnectionValue -Builder $builder -Names @("Password") -Required $false
    $sslMode = Get-ConnectionValue -Builder $builder -Names @("SSL Mode", "SslMode") -Required $false

    $psqlCommand = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($psqlCommand) {
        $psql = $psqlCommand.Source
    } else {
        $psql = Get-ChildItem "C:\Program Files\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if (!$psql) { throw "psql.exe was not found. Install PostgreSQL Command Line Tools." }

    if (!(Get-Command dotnet -ErrorAction SilentlyContinue)) { throw ".NET SDK was not found." }
    $sdk = (& dotnet --version).Trim()
    if ($LASTEXITCODE -ne 0 -or $sdk -notmatch '^10\.') {
        throw "The .NET 10 SDK is required."
    }

    if (!(Test-Path -LiteralPath $bootstrapProject)) { throw "Database bootstrap project is missing." }
    if (!(Test-Path -LiteralPath $migration001) -or !(Test-Path -LiteralPath $migration002)) {
        throw "One or more integration SQL migration files are missing."
    }
    if (!(Test-Path -LiteralPath $smokeTest)) { throw "Provisioning smoke test script is missing." }

    $env:OCM_POSTGRESQL_CONNECTION_STRING = $connectionString
    $env:OCM_DB_HOST = $dbHost
    $env:OCM_DB_PORT = $dbPort
    $env:OCM_DB_DATABASE = $databaseName
    $env:OCM_DB_USERNAME = $dbUser
    $env:OCM_DB_PASSWORD = $dbPassword
    $env:OCM_DB_SSL_MODE = $sslMode
    $env:PGPASSWORD = $dbPassword
    if ($sslMode) {
        $env:PGSSLMODE = switch -Regex ($sslMode) {
            "^Disable$" { "disable"; break }
            "^Prefer$" { "prefer"; break }
            "^Require$" { "require"; break }
            "^VerifyCA$" { "verify-ca"; break }
            "^VerifyFull$" { "verify-full"; break }
            default { $sslMode.ToLowerInvariant() }
        }
    }

    $psqlArgs = @("-X", "-h", $dbHost, "-p", $dbPort, "-U", $dbUser, "-d", $databaseName, "-v", "ON_ERROR_STOP=1")
    Write-Host "Checking isolated test database..."
    & $psql @psqlArgs -c "SELECT current_database(), current_user;"
    if ($LASTEXITCODE -ne 0) { throw "PostgreSQL connection failed. No database changes were made." }

    $tableCount = (& $psql @psqlArgs -t -A -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE';").Trim()
    if ($LASTEXITCODE -ne 0) { throw "Could not inspect database schema." }

    if ($tableCount -eq "0") {
        Write-Host "Empty database detected. Creating schema from the native OpenCoreMMO EF Core model..."
        & dotnet run --project $bootstrapProject --configuration Release
        if ($LASTEXITCODE -ne 0) { throw "Native OCM schema initialization failed. Migrations were not run." }
    } else {
        $requiredTables = (& $psql @psqlArgs -t -A -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('accounts','player','worlds');").Trim()
        if ($LASTEXITCODE -ne 0 -or $requiredTables -ne "3") {
            throw "Safety stop: existing schema is incomplete. No migrations or schema changes were attempted."
        }
        $worldExists = (& $psql @psqlArgs -t -A -c "SELECT EXISTS (SELECT 1 FROM public.worlds WHERE id = 1);").Trim()
        if ($LASTEXITCODE -ne 0 -or $worldExists -ne "t") {
            throw "Safety stop: worlds.id=1 is missing. No database changes were attempted."
        }
        Write-Host "OCM core tables and worlds.id=1 already exist. Skipping schema creation."
    }

    Write-Host "Applying Fantasy World identity migrations 001 and 002..."
    & $psql @psqlArgs -f $migration001
    if ($LASTEXITCODE -ne 0) { throw "Migration 001 failed." }
    & $psql @psqlArgs -f $migration002
    if ($LASTEXITCODE -ne 0) { throw "Migration 002 failed." }

    Write-Host "Running account/player provisioning and HMAC smoke tests..."
    & $smokeTest -ConnectionString $connectionString -ApiUrl $SmokeTestApiUrl
    if ($LASTEXITCODE -ne 0) { throw "OCM provisioning smoke test failed." }

    Write-Host ""
    Write-Host "SUCCESS: test database schema, world seed, and identity migrations are ready."
}
finally {
    if ($null -eq $oldConnection) { Remove-Item Env:OCM_POSTGRESQL_CONNECTION_STRING -ErrorAction SilentlyContinue } else { $env:OCM_POSTGRESQL_CONNECTION_STRING = $oldConnection }
    if ($null -eq $oldPgPassword) { Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue } else { $env:PGPASSWORD = $oldPgPassword }
    if ($null -eq $oldSslMode) { Remove-Item Env:PGSSLMODE -ErrorAction SilentlyContinue } else { $env:PGSSLMODE = $oldSslMode }
    if ($null -eq $oldDbHost) { Remove-Item Env:OCM_DB_HOST -ErrorAction SilentlyContinue } else { $env:OCM_DB_HOST = $oldDbHost }
    if ($null -eq $oldDbPort) { Remove-Item Env:OCM_DB_PORT -ErrorAction SilentlyContinue } else { $env:OCM_DB_PORT = $oldDbPort }
    if ($null -eq $oldDbDatabase) { Remove-Item Env:OCM_DB_DATABASE -ErrorAction SilentlyContinue } else { $env:OCM_DB_DATABASE = $oldDbDatabase }
    if ($null -eq $oldDbUsername) { Remove-Item Env:OCM_DB_USERNAME -ErrorAction SilentlyContinue } else { $env:OCM_DB_USERNAME = $oldDbUsername }
    if ($null -eq $oldDbPassword) { Remove-Item Env:OCM_DB_PASSWORD -ErrorAction SilentlyContinue } else { $env:OCM_DB_PASSWORD = $oldDbPassword }
    if ($null -eq $oldDbSslMode) { Remove-Item Env:OCM_DB_SSL_MODE -ErrorAction SilentlyContinue } else { $env:OCM_DB_SSL_MODE = $oldDbSslMode }
}
