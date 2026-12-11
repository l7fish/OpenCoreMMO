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

function Get-ConnectionValue([System.Data.Common.DbConnectionStringBuilder]$Builder, [string[]]$Names, [bool]$Required = $true) {
    foreach ($name in $Names) {
        foreach ($key in $Builder.Keys) {
            if ([string]$key -ieq $name) { return [string]$Builder[$key] }
        }
    }
    if ($Required) { throw "連線字串缺少欄位：$($Names -join ' / ')" }
    return ""
}

try {
    if (!(Test-Path -LiteralPath $EnvFile)) {
        throw "找不到 Fantasy World .env：$EnvFile"
    }

    $line = Get-Content -LiteralPath $EnvFile | Where-Object {
        $_ -match '^\s*OCM_POSTGRESQL_CONNECTION_STRING\s*='
    } | Select-Object -First 1
    if (!$line) { throw ".env 中找不到 OCM_POSTGRESQL_CONNECTION_STRING。" }

    $connectionString = ($line -replace '^\s*OCM_POSTGRESQL_CONNECTION_STRING\s*=', '').Trim()
    if (($connectionString.StartsWith('"') -and $connectionString.EndsWith('"')) -or
        ($connectionString.StartsWith("'") -and $connectionString.EndsWith("'"))) {
        $connectionString = $connectionString.Substring(1, $connectionString.Length - 2)
    }
    if ([string]::IsNullOrWhiteSpace($connectionString)) { throw "OCM PostgreSQL 連線字串是空白。" }

    $builder = [System.Data.Common.DbConnectionStringBuilder]::new()
    $builder.ConnectionString = $connectionString
    $databaseName = Get-ConnectionValue $builder @("Database", "Initial Catalog")
    if ($databaseName -notmatch "(?i)(test|dev)") {
        throw "安全停止：資料庫名稱 '$databaseName' 不含 test/dev。本修復工具只允許隔離測試資料庫。"
    }

    $dbHost = Get-ConnectionValue $builder @("Host", "Server", "Data Source")
    $dbPort = Get-ConnectionValue $builder @("Port") $false
    if ([string]::IsNullOrWhiteSpace($dbPort)) { $dbPort = "5432" }
    $dbUser = Get-ConnectionValue $builder @("Username", "User ID", "User")
    $dbPassword = Get-ConnectionValue $builder @("Password") $false
    $sslMode = Get-ConnectionValue $builder @("SSL Mode", "SslMode") $false

    $psqlCommand = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($psqlCommand) {
        $psql = $psqlCommand.Source
    } else {
        $psql = Get-ChildItem "C:\Program Files\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue |
            Sort-Object { [version]($_.Directory.Parent.Name -replace '[^0-9.]', '') } -Descending |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if (!$psql) { throw "找不到 psql.exe。請確認 PostgreSQL Command Line Tools 已安裝。" }

    if (!(Get-Command dotnet -ErrorAction SilentlyContinue)) { throw "找不到 .NET SDK。" }
    $sdk = (& dotnet --version).Trim()
    if ($LASTEXITCODE -ne 0 -or $sdk -notmatch '^10\.') { throw "需要 .NET 10 SDK，目前 dotnet --version：$sdk" }

    $env:OCM_POSTGRESQL_CONNECTION_STRING = $connectionString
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
    Write-Host "正在確認隔離測試資料庫..."
    & $psql @psqlArgs -c "SELECT current_database(), current_user;"
    if ($LASTEXITCODE -ne 0) { throw "無法連線 PostgreSQL；尚未修改資料庫。" }

    $tableCount = (& $psql @psqlArgs -t -A -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE';").Trim()
    if ($LASTEXITCODE -ne 0) { throw "無法讀取資料庫結構；尚未修改資料庫。" }

    if ($tableCount -eq "0") {
        Write-Host "資料庫是空的，使用 OpenCoreMMO 原生 EF Core NeoContext 建立完整 schema 與 id=1 world seed..."
        & dotnet run --project $bootstrapProject --configuration Release
        if ($LASTEXITCODE -ne 0) { throw "OCM 原生 schema 初始化失敗；停止後續 migration。" }
    } else {
        $requiredTables = (& $psql @psqlArgs -t -A -c "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public' AND table_name IN ('accounts','player','worlds');").Trim()
        if ($LASTEXITCODE -ne 0 -or $requiredTables -ne "3") {
            throw "安全停止：資料庫已有資料表但缺少 OCM 核心表。沒有執行 migration，也沒有刪改資料。"
        }
        $worldExists = (& $psql @psqlArgs -t -A -c "SELECT EXISTS (SELECT 1 FROM public.worlds WHERE id = 1);").Trim()
        if ($LASTEXITCODE -ne 0 -or $worldExists -ne "t") {
            throw "安全停止：已有 OCM schema，但 worlds.id=1 不存在。沒有新增或修改資料。"
        }
        Write-Host "OCM 核心 schema 與 worlds.id=1 已存在，略過 schema 建立。"
    }

    Write-Host "套用 Fantasy World OCM identity migrations 001/002..."
    & $psql @psqlArgs -f $migration001
    if ($LASTEXITCODE -ne 0) { throw "Migration 001 失敗。" }
    & $psql @psqlArgs -f $migration002
    if ($LASTEXITCODE -ne 0) { throw "Migration 002 失敗。" }

    Write-Host "執行 OCM account/player provisioning、冪等性、共用帳號、重名 rollback 與 HMAC 驗證..."
    & $smokeTest -ConnectionString $connectionString -ApiUrl $SmokeTestApiUrl
    if ($LASTEXITCODE -ne 0) { throw "OCM provisioning smoke test 失敗。" }

    Write-Host ""
    Write-Host "完成：測試資料庫已具備 OCM 核心 schema、worlds.id=1 及 Fantasy World identity migrations。"
    Write-Host "接著可啟動 OCM Integration API（7180）及 Fantasy World 服務。"
}
finally {
    $env:OCM_POSTGRESQL_CONNECTION_STRING = $oldConnection
    $env:PGPASSWORD = $oldPgPassword
    $env:PGSSLMODE = $oldSslMode
}
