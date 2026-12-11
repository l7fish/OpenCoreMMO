using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Npgsql;

var builder = WebApplication.CreateBuilder(args);
var connectionString = Environment.GetEnvironmentVariable("OCM_POSTGRESQL_CONNECTION_STRING")
    ?? builder.Configuration.GetConnectionString("OpenCoreMMO");

// The test bootstrap supplies discrete fields so credentials containing reserved
// connection-string characters are safely escaped by NpgsqlConnectionStringBuilder.
var dbHost = Environment.GetEnvironmentVariable("OCM_DB_HOST");
var dbDatabase = Environment.GetEnvironmentVariable("OCM_DB_DATABASE");
var dbUsername = Environment.GetEnvironmentVariable("OCM_DB_USERNAME");
var dbPassword = Environment.GetEnvironmentVariable("OCM_DB_PASSWORD");
var dbPortText = Environment.GetEnvironmentVariable("OCM_DB_PORT");
if (!string.IsNullOrWhiteSpace(dbHost) && !string.IsNullOrWhiteSpace(dbDatabase)
    && !string.IsNullOrWhiteSpace(dbUsername) && int.TryParse(dbPortText, out var dbPort))
{
    var safeConnection = new NpgsqlConnectionStringBuilder
    {
        Host = dbHost,
        Port = dbPort,
        Database = dbDatabase,
        Username = dbUsername,
        Password = dbPassword ?? string.Empty
    };
    var dbSslMode = Environment.GetEnvironmentVariable("OCM_DB_SSL_MODE");
    if (!string.IsNullOrWhiteSpace(dbSslMode))
        safeConnection["SSL Mode"] = dbSslMode;
    connectionString = safeConnection.ConnectionString;
}
var sharedSecret = Environment.GetEnvironmentVariable("FW_OCM_INTEGRATION_SECRET");

if (string.IsNullOrWhiteSpace(connectionString))
    throw new InvalidOperationException("OCM_POSTGRESQL_CONNECTION_STRING is required.");
if (string.IsNullOrWhiteSpace(sharedSecret) || Encoding.UTF8.GetByteCount(sharedSecret) < 32)
    throw new InvalidOperationException("FW_OCM_INTEGRATION_SECRET must contain at least 32 UTF-8 bytes.");

var app = builder.Build();
var usedNonces = new ConcurrentDictionary<string, DateTimeOffset>(StringComparer.Ordinal);
var secretBytes = Encoding.UTF8.GetBytes(sharedSecret);
var namePattern = new Regex(@"^[\p{L}\p{N}_]{2,16}$", RegexOptions.Compiled | RegexOptions.CultureInvariant);

app.MapGet("/health", () => Results.Ok(new { status = "ok", service = "opencoremmo-fantasy-world-integration" }));

app.Use(async (context, next) =>
{
    if (!context.Request.Path.StartsWithSegments("/internal"))
    {
        await next();
        return;
    }

    if (!HttpMethods.IsGet(context.Request.Method) && !HttpMethods.IsPost(context.Request.Method))
    {
        context.Response.StatusCode = StatusCodes.Status405MethodNotAllowed;
        return;
    }

    context.Request.EnableBuffering();
    using var bodyBuffer = new MemoryStream();
    var chunk = new byte[8192];
    while (true)
    {
        var read = await context.Request.Body.ReadAsync(chunk, 0, chunk.Length, context.RequestAborted);
        if (read == 0) break;
        if (bodyBuffer.Length + read > 16 * 1024)
        {
            context.Response.StatusCode = StatusCodes.Status413PayloadTooLarge;
            return;
        }
        bodyBuffer.Write(chunk, 0, read);
    }
    context.Request.Body.Position = 0;

    var timestamp = context.Request.Headers["X-FW-Timestamp"].ToString();
    var nonce = context.Request.Headers["X-FW-Nonce"].ToString();
    var signature = context.Request.Headers["X-FW-Signature"].ToString();

    if (!long.TryParse(timestamp, out var unixSeconds)
        || string.IsNullOrWhiteSpace(nonce) || nonce.Length is < 16 or > 128
        || signature.Length != 64)
    {
        context.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }

    var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
    if (unixSeconds < now - 60 || unixSeconds > now + 60)
    {
        context.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }

    var target = context.Request.Path.ToUriComponent() + context.Request.QueryString.ToUriComponent();
    var bodyHash = Convert.ToHexString(SHA256.HashData(bodyBuffer.ToArray())).ToLowerInvariant();
    var canonical = string.Join("\n",
        context.Request.Method.ToUpperInvariant(),
        target,
        timestamp,
        nonce,
        bodyHash);
    var expected = HMACSHA256.HashData(secretBytes, Encoding.UTF8.GetBytes(canonical));
    byte[] supplied;
    try { supplied = Convert.FromHexString(signature); }
    catch (FormatException)
    {
        context.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }

    if (!CryptographicOperations.FixedTimeEquals(expected, supplied))
    {
        context.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }

    var nonceKey = $"{timestamp}:{nonce}";
    if (!usedNonces.TryAdd(nonceKey, DateTimeOffset.UtcNow))
    {
        context.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }

    if (usedNonces.Count > 10_000)
    {
        var cutoff = DateTimeOffset.UtcNow.AddMinutes(-2);
        foreach (var item in usedNonces)
            if (item.Value < cutoff) usedNonces.TryRemove(item.Key, out _);
    }

    await next();
});

app.MapPost("/internal/v1/players/link", async Task<IResult> (LinkPlayerRequest request, CancellationToken cancellationToken) =>
{
    if (string.IsNullOrWhiteSpace(request.FirebaseUid) || request.FirebaseUid.Length > 128
        || string.IsNullOrWhiteSpace(request.FantasyCharacterId) || request.FantasyCharacterId.Length > 128
        || request.FantasyCharacterId.Contains('/')
        || string.IsNullOrWhiteSpace(request.Name) || !namePattern.IsMatch(request.Name)
        || request.Gender is not ("male" or "female")
        || request.Race is not ("human" or "fairy" or "dwarf" or "beastkin" or "half_dragon" or "goblin")
        || request.Job is not ("civilian" or "warrior" or "mage" or "priest" or "thief" or "merchant")
        || request.Level is < 1 or > ushort.MaxValue
        || !double.IsFinite(request.Experience) || request.Experience < 0
        || request.UnspentAttributePoints < 0 || request.UnspentSkillPoints < 0
        || request.Appearance.ValueKind != JsonValueKind.Object
        || !IsValidAttributes(request.Attributes))
        return Results.BadRequest(new { error = "INVALID_CHARACTER_PROFILE" });

    try
    {
        await using var connection = new NpgsqlConnection(connectionString);
        await connection.OpenAsync(cancellationToken);
        await using var transaction = await connection.BeginTransactionAsync(cancellationToken);

        // Serialize provisioning for this Firebase identity. The operation is also idempotent
        // by the (firebase_uid, fantasy_character_id) primary key.
        await using (var lockCommand = new NpgsqlCommand(
            "SELECT pg_advisory_xact_lock(hashtextextended($1, 0));", connection, transaction))
        {
            lockCommand.Parameters.AddWithValue(request.FirebaseUid);
            await lockCommand.ExecuteNonQueryAsync(cancellationToken);
        }

        await using (var existingCommand = new NpgsqlCommand("""
            SELECT p.id, p.name, p.level, p.experience, p.health, p.max_health,
                   p.mana, p.max_mana, p.vocation, p.gender, p.online
            FROM fantasy_world_identity_links AS link
            INNER JOIN player AS p
              ON p.id = link.ocm_player_id
             AND p.account_id = link.ocm_account_id
            WHERE link.firebase_uid = $1
              AND link.fantasy_character_id = $2
            LIMIT 1;
            """, connection, transaction))
        {
            existingCommand.Parameters.AddWithValue(request.FirebaseUid);
            existingCommand.Parameters.AddWithValue(request.FantasyCharacterId);
            await using var existingReader = await existingCommand.ExecuteReaderAsync(cancellationToken);
            if (await existingReader.ReadAsync(cancellationToken))
            {
                var existing = ReadPlayerProjection(existingReader);
                await existingReader.CloseAsync();
                await transaction.CommitAsync(cancellationToken);
                return Results.Ok(new { created = false, player = existing });
            }
        }

        int accountId;
        await using (var accountLookup = new NpgsqlCommand(
            "SELECT ocm_account_id FROM fantasy_world_accounts WHERE firebase_uid = $1 FOR UPDATE;",
            connection, transaction))
        {
            accountLookup.Parameters.AddWithValue(request.FirebaseUid);
            var value = await accountLookup.ExecuteScalarAsync(cancellationToken);
            if (value is not null && value is not DBNull)
            {
                accountId = Convert.ToInt32(value);
            }
            else
            {
                var uidHash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(request.FirebaseUid))).ToLowerInvariant();
                var accountName = "fw_" + uidHash[..24];
                var emailAddress = $"fw+{uidHash[..32]}@accounts.fantasy-world.invalid";
                // OCM's legacy account schema requires a 20-character password. This
                // cryptographically random credential is never returned to the browser.
                var opaquePassword = Convert.ToHexString(RandomNumberGenerator.GetBytes(10)).ToLowerInvariant();

                await using var accountInsert = new NpgsqlCommand("""
                    INSERT INTO accounts (account_name, email_address, password, allow_many_online, created_at)
                    VALUES ($1, $2, $3, false, $4)
                    RETURNING id;
                    """, connection, transaction);
                accountInsert.Parameters.AddWithValue(accountName);
                accountInsert.Parameters.AddWithValue(emailAddress);
                accountInsert.Parameters.AddWithValue(opaquePassword);
                accountInsert.Parameters.AddWithValue(DateTime.UtcNow);
                accountId = Convert.ToInt32(await accountInsert.ExecuteScalarAsync(cancellationToken));

                await using var accountLinkInsert = new NpgsqlCommand("""
                    INSERT INTO fantasy_world_accounts (firebase_uid, ocm_account_id)
                    VALUES ($1, $2);
                    """, connection, transaction);
                accountLinkInsert.Parameters.AddWithValue(request.FirebaseUid);
                accountLinkInsert.Parameters.AddWithValue(accountId);
                await accountLinkInsert.ExecuteNonQueryAsync(cancellationToken);
            }
        }

        await using (var worldCheck = new NpgsqlCommand("SELECT EXISTS (SELECT 1 FROM worlds WHERE id = 1);", connection, transaction))
        {
            if (!Convert.ToBoolean(await worldCheck.ExecuteScalarAsync(cancellationToken)))
                return Results.Problem("OpenCoreMMO world id 1 is not initialized.", statusCode: StatusCodes.Status503ServiceUnavailable);
        }

        var gender = request.Gender == "male" ? 1 : 0;
        // Fantasy World jobs and races are not equivalent to OCM's Tibia vocations.
        // Keep OCM vocation 0 until an explicit Phase 3 mapping is implemented.
        var lookType = request.Gender == "male" ? 136 : 128;
        int playerId;
        await using (var playerInsert = new NpgsqlCommand("""
            INSERT INTO player (
                account_id, town_id, name, "group", capacity, level, mana, max_mana, mana_spent,
                health, max_health, soul, max_soul, stamina_minutes, online, light_level, light_color,
                look_addons, look_body, look_feet, look_head, look_legs, look_type,
                pos_x, pos_y, pos_z,
                skill_fist, skill_fist_tries, skill_club, skill_club_tries,
                skill_sword, skill_sword_tries, skill_axe, skill_axe_tries,
                skill_dist, skill_dist_tries, skill_shielding, skill_shielding_tries,
                skill_fishing, skill_fishing_tries, magic_level, magic_level_tries,
                experience, bank_amount, chase_mode, fight_mode, gender, vocation, skull, world_id
            )
            VALUES (
                $1, 1, $2, 1, 5390, $3, 0, 0, 0,
                150, 150, 100, 100, 2520, false, 0, 0,
                0, 0, 0, 0, 0, $4,
                0, 0, 0,
                10, 0, 10, 0,
                10, 0, 10, 0,
                10, 0, 10, 0,
                10, 0, 0, 0,
                $5, 0, 0, 1, $6, 0, 0, 1
            )
            RETURNING id;
            """, connection, transaction))
        {
            playerInsert.Parameters.AddWithValue(accountId);
            playerInsert.Parameters.AddWithValue(request.Name);
            playerInsert.Parameters.AddWithValue(request.Level);
            playerInsert.Parameters.AddWithValue(lookType);
            playerInsert.Parameters.AddWithValue(request.Experience);
            playerInsert.Parameters.AddWithValue(gender);
            playerId = Convert.ToInt32(await playerInsert.ExecuteScalarAsync(cancellationToken));
        }

        await using (var linkInsert = new NpgsqlCommand("""
            INSERT INTO fantasy_world_identity_links (
                firebase_uid, fantasy_character_id, ocm_account_id, ocm_player_id,
                fantasy_job, fantasy_race, fantasy_gender, fantasy_appearance, fantasy_attributes,
                fantasy_level, fantasy_experience, unspent_attribute_points, unspent_skill_points
            )
            VALUES ($1, $2, $3, $4, $5, $6, $7, $8::jsonb, $9::jsonb, $10, $11, $12, $13);
            """, connection, transaction))
        {
            linkInsert.Parameters.AddWithValue(request.FirebaseUid);
            linkInsert.Parameters.AddWithValue(request.FantasyCharacterId);
            linkInsert.Parameters.AddWithValue(accountId);
            linkInsert.Parameters.AddWithValue(playerId);
            linkInsert.Parameters.AddWithValue(request.Job);
            linkInsert.Parameters.AddWithValue(request.Race);
            linkInsert.Parameters.AddWithValue(request.Gender);
            linkInsert.Parameters.AddWithValue(request.Appearance.GetRawText());
            linkInsert.Parameters.AddWithValue(request.Attributes.GetRawText());
            linkInsert.Parameters.AddWithValue(request.Level);
            linkInsert.Parameters.AddWithValue(request.Experience);
            linkInsert.Parameters.AddWithValue(request.UnspentAttributePoints);
            linkInsert.Parameters.AddWithValue(request.UnspentSkillPoints);
            await linkInsert.ExecuteNonQueryAsync(cancellationToken);
        }

        await using var playerRead = new NpgsqlCommand("""
            SELECT id, name, level, experience, health, max_health, mana, max_mana, vocation, gender, online
            FROM player WHERE id = $1;
            """, connection, transaction);
        playerRead.Parameters.AddWithValue(playerId);
        await using var playerReader = await playerRead.ExecuteReaderAsync(cancellationToken);
        await playerReader.ReadAsync(cancellationToken);
        var projection = ReadPlayerProjection(playerReader);
        await playerReader.CloseAsync();

        await transaction.CommitAsync(cancellationToken);
        return Results.Ok(new { created = true, player = projection });
    }
    catch (PostgresException exception) when (exception.SqlState == PostgresErrorCodes.UniqueViolation)
    {
        return Results.Conflict(new { error = "OCM_IDENTITY_CONFLICT", message = "這個角色名稱已被 OpenCoreMMO 中的其他玩家使用，請先更換角色名稱。" });
    }
    catch (Exception exception)
    {
        app.Logger.LogError(exception, "OpenCoreMMO player provisioning failed for Firebase identity.");
        return Results.Problem("OpenCoreMMO provisioning is temporarily unavailable.", statusCode: StatusCodes.Status503ServiceUnavailable);
    }
});

app.MapGet("/internal/v1/players/{fantasyCharacterId}", async Task<IResult> (
    string fantasyCharacterId,
    string firebaseUid,
    CancellationToken cancellationToken) =>
{
    if (string.IsNullOrWhiteSpace(firebaseUid) || firebaseUid.Length > 128
        || string.IsNullOrWhiteSpace(fantasyCharacterId) || fantasyCharacterId.Length > 128
        || fantasyCharacterId.Contains('/'))
        return Results.BadRequest(new { error = "INVALID_IDENTITY" });

    await using var connection = new NpgsqlConnection(connectionString);
    await connection.OpenAsync(cancellationToken);

    const string sql = """
        SELECT p.id, p.name, p.health, p.max_health, p.mana, p.max_mana,
               p.level, p.experience, p.vocation, p.look_type, p.gender,
               p.pos_x, p.pos_y, p.pos_z, p.online
        FROM fantasy_world_identity_links AS link
        INNER JOIN player AS p
          ON p.id = link.ocm_player_id
         AND p.account_id = link.ocm_account_id
        WHERE link.firebase_uid = $1
          AND link.fantasy_character_id = $2
        LIMIT 1;
        """;

    await using var command = new NpgsqlCommand(sql, connection);
    command.Parameters.AddWithValue(firebaseUid);
    command.Parameters.AddWithValue(fantasyCharacterId);
    await using var reader = await command.ExecuteReaderAsync(cancellationToken);

    if (!await reader.ReadAsync(cancellationToken))
        return Results.NotFound(new { error = "CHARACTER_NOT_LINKED" });

    var projection = new
    {
        id = reader.GetInt32(0),
        name = reader.GetString(1),
        health = Convert.ToInt64(reader.GetValue(2)),
        maxHealth = Convert.ToInt64(reader.GetValue(3)),
        mana = Convert.ToInt64(reader.GetValue(4)),
        maxMana = Convert.ToInt64(reader.GetValue(5)),
        level = Convert.ToInt32(reader.GetValue(6)),
        experience = Convert.ToDouble(reader.GetValue(7)),
        vocation = Convert.ToInt32(reader.GetValue(8)),
        lookType = Convert.ToInt32(reader.GetValue(9)),
        gender = Convert.ToInt32(reader.GetValue(10)),
        position = new
        {
            x = Convert.ToInt32(reader.GetValue(11)),
            y = Convert.ToInt32(reader.GetValue(12)),
            z = Convert.ToInt32(reader.GetValue(13))
        },
        online = reader.GetBoolean(14)
    };

    return Results.Ok(projection);
});

app.Run();

static object ReadPlayerProjection(NpgsqlDataReader reader) => new
{
    id = reader.GetInt32(0),
    name = reader.GetString(1),
    level = Convert.ToInt32(reader.GetValue(2)),
    experience = Convert.ToDouble(reader.GetValue(3)),
    health = Convert.ToInt64(reader.GetValue(4)),
    maxHealth = Convert.ToInt64(reader.GetValue(5)),
    mana = Convert.ToInt64(reader.GetValue(6)),
    maxMana = Convert.ToInt64(reader.GetValue(7)),
    vocation = Convert.ToInt32(reader.GetValue(8)),
    gender = Convert.ToInt32(reader.GetValue(9)),
    online = reader.GetBoolean(10)
};

static bool IsValidAttributes(JsonElement attributes)
{
    if (attributes.ValueKind != JsonValueKind.Object) return false;
    var keys = new[] { "STR", "AGI", "VIT", "INT", "DEX", "LUK" };
    foreach (var key in keys)
    {
        if (!attributes.TryGetProperty(key, out var value)
            || value.ValueKind != JsonValueKind.Number
            || !value.TryGetInt32(out var number)
            || number is < 1 or > 99)
            return false;
    }
    return attributes.EnumerateObject().Count() == keys.Length;
}

sealed record LinkPlayerRequest(
    string FirebaseUid,
    string FantasyCharacterId,
    string Name,
    string Gender,
    string Race,
    string Job,
    int Level,
    double Experience,
    int UnspentAttributePoints,
    int UnspentSkillPoints,
    JsonElement Appearance,
    JsonElement Attributes);
