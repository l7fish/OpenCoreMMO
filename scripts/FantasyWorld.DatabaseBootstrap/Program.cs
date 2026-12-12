using Microsoft.EntityFrameworkCore;
using NeoServer.Data.Contexts;
using Serilog;
using Npgsql;

var host = Environment.GetEnvironmentVariable("OCM_DB_HOST");
var database = Environment.GetEnvironmentVariable("OCM_DB_DATABASE");
var username = Environment.GetEnvironmentVariable("OCM_DB_USERNAME");
var password = Environment.GetEnvironmentVariable("OCM_DB_PASSWORD");
var portText = Environment.GetEnvironmentVariable("OCM_DB_PORT");
if (string.IsNullOrWhiteSpace(host) || string.IsNullOrWhiteSpace(database)
    || string.IsNullOrWhiteSpace(username) || string.IsNullOrWhiteSpace(portText)
    || !int.TryParse(portText, out var port))
{
    Console.Error.WriteLine("Parsed OCM database connection fields are incomplete.");
    return 2;
}

// Assign values as properties so reserved characters in credentials are escaped
// by Npgsql instead of being reinterpreted as connection-string delimiters.
var connectionBuilder = new NpgsqlConnectionStringBuilder
{
    Host = host,
    Port = port,
    Database = database,
    Username = username,
    Password = password ?? string.Empty
};
var sslMode = Environment.GetEnvironmentVariable("OCM_DB_SSL_MODE");
if (!string.IsNullOrWhiteSpace(sslMode))
    connectionBuilder["SSL Mode"] = sslMode;

var options = new DbContextOptionsBuilder<NeoContext>()
    .UseNpgsql(connectionBuilder.ConnectionString)
    .Options;

await using var context = new NeoContext(options, Log.Logger);

try
{
    await context.Database.OpenConnectionAsync();
    await using (var command = context.Database.GetDbConnection().CreateCommand())
    {
        command.CommandText = """
            SELECT COUNT(*)
            FROM information_schema.tables
            WHERE table_schema = 'public'
              AND table_type = 'BASE TABLE';
            """;
        var tableCount = Convert.ToInt32(await command.ExecuteScalarAsync());
        if (tableCount != 0)
        {
            Console.Error.WriteLine($"Refusing to initialize: public schema already contains {tableCount} table(s). No schema changes were made.");
            return 3;
        }
    }
    await context.Database.CloseConnectionAsync();

    var created = await context.Database.EnsureCreatedAsync();
    if (!created)
    {
        Console.Error.WriteLine("EF Core did not create the OCM schema. No further changes were attempted.");
        return 4;
    }

    await context.Database.OpenConnectionAsync();
    await using var verify = context.Database.GetDbConnection().CreateCommand();
    verify.CommandText = """
        SELECT
            (SELECT COUNT(*) FROM information_schema.tables
             WHERE table_schema = 'public'
               AND table_name IN ('accounts', 'player', 'worlds')) AS required_tables,
            EXISTS (SELECT 1 FROM public.worlds WHERE id = 1) AS world_seed_exists;
        """;
    await using var reader = await verify.ExecuteReaderAsync();
    if (!await reader.ReadAsync())
    {
        Console.Error.WriteLine("Could not read schema verification result.");
        return 5;
    }

    var requiredTables = reader.GetInt64(0);
    var worldSeedExists = reader.GetBoolean(1);
    if (requiredTables != 3 || !worldSeedExists)
    {
        Console.Error.WriteLine("OCM schema creation finished, but required tables or worlds.id=1 verification failed.");
        return 5;
    }

    Console.WriteLine("PASS: OpenCoreMMO EF schema created; accounts/player/world tables and worlds.id=1 verified.");
    Console.WriteLine("The database was initialized only because its public schema was empty.");
    return 0;
}
catch (Exception exception)
{
    Console.Error.WriteLine($"OCM schema initialization failed: {exception.GetType().Name}: {exception.Message}");
    return 10;
}
