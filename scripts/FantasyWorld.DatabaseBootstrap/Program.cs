using Microsoft.EntityFrameworkCore;
using NeoServer.Data.Contexts;
using Serilog;

var connectionString = Environment.GetEnvironmentVariable("OCM_POSTGRESQL_CONNECTION_STRING");
if (string.IsNullOrWhiteSpace(connectionString))
{
    Console.Error.WriteLine("OCM_POSTGRESQL_CONNECTION_STRING is required.");
    return 2;
}

var options = new DbContextOptionsBuilder<NeoContext>()
    .UseNpgsql(connectionString)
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

    var hasAccountTable = await context.Database.CanConnectAsync()
        && await context.Accounts.AnyAsync();
    var hasWorld = await context.Worlds.AnyAsync(world => world.Id == 1);
    var hasPlayerTable = await context.Players.AnyAsync();

    if (!hasAccountTable || !hasPlayerTable || !hasWorld)
    {
        Console.Error.WriteLine("OCM schema creation finished, but required account/player/world seed verification failed.");
        return 5;
    }

    Console.WriteLine("PASS: OpenCoreMMO EF schema created and accounts/player/world id 1 verified.");
    Console.WriteLine("The database was initialized only because its public schema was empty.");
    return 0;
}
catch (Exception exception)
{
    Console.Error.WriteLine($"OCM schema initialization failed: {exception.GetType().Name}: {exception.Message}");
    return 10;
}
