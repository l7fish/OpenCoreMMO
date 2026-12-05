using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Npgsql;

var builder = WebApplication.CreateBuilder(args);
var connectionString = Environment.GetEnvironmentVariable("OCM_POSTGRESQL_CONNECTION_STRING")
    ?? builder.Configuration.GetConnectionString("OpenCoreMMO");
var sharedSecret = Environment.GetEnvironmentVariable("FW_OCM_INTEGRATION_SECRET");

if (string.IsNullOrWhiteSpace(connectionString))
    throw new InvalidOperationException("OCM_POSTGRESQL_CONNECTION_STRING is required.");
if (string.IsNullOrWhiteSpace(sharedSecret) || Encoding.UTF8.GetByteCount(sharedSecret) < 32)
    throw new InvalidOperationException("FW_OCM_INTEGRATION_SECRET must contain at least 32 UTF-8 bytes.");

var app = builder.Build();
var usedNonces = new ConcurrentDictionary<string, DateTimeOffset>(StringComparer.Ordinal);
var secretBytes = Encoding.UTF8.GetBytes(sharedSecret);
var emptyBodyHash = Convert.ToHexString(SHA256.HashData(Array.Empty<byte>())).ToLowerInvariant();

app.MapGet("/health", () => Results.Ok(new { status = "ok", service = "opencoremmo-fantasy-world-integration" }));

app.Use(async (context, next) =>
{
    if (!context.Request.Path.StartsWithSegments("/internal"))
    {
        await next();
        return;
    }

    if (!HttpMethods.IsGet(context.Request.Method))
    {
        context.Response.StatusCode = StatusCodes.Status405MethodNotAllowed;
        return;
    }

    var timestamp = context.Request.Headers["X-FW-Timestamp"].ToString();
    var nonce = context.Request.Headers["X-FW-Nonce"].ToString();
    var signature = context.Request.Headers["X-FW-Signature"].ToString();

    if (!long.TryParse(timestamp, out var unixSeconds)
        || string.IsNullOrWhiteSpace(nonce) || nonce.Length is < 16 or > 128
        || signature.Length != 64
        || !DateTimeOffset.TryParse("1970-01-01T00:00:00Z", out _))
    {
        context.Response.StatusCode = StatusCodes.Status401Unauthorized;
        return;
    }

    var requestTime = DateTimeOffset.FromUnixTimeSeconds(unixSeconds);
    if (Math.Abs((DateTimeOffset.UtcNow - requestTime).TotalSeconds) > 60)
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

    var canonical = string.Join("\n",
        context.Request.Method.ToUpperInvariant(),
        context.Request.Path + context.Request.QueryString,
        timestamp,
        nonce,
        emptyBodyHash);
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

    await next();
});

app.MapGet("/internal/v1/players/{fantasyCharacterId}", async (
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
        INNER JOIN players AS p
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
