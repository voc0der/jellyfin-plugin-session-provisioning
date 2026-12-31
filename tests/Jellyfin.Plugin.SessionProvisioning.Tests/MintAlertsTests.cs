using System.Security.Claims;
using Jellyfin.Plugin.SessionProvisioning.Notifications;
using Jellyfin.Plugin.Webhook;
using Jellyfin.Plugin.Webhook.Destinations;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Session;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using NSubstitute;

namespace Jellyfin.Plugin.SessionProvisioning.Tests;

/// <summary>
/// What the Webhook plugin is told about a provisioned session, and what happens when it cannot be.
/// </summary>
public sealed class MintAlertsTests
{
    private static readonly DateTimeOffset _now = new(2026, 12, 31, 12, 0, 0, TimeSpan.Zero);

    private readonly IWebhookSender _sender = Substitute.For<IWebhookSender>();
    private readonly IPluginManager _plugins = Substitute.For<IPluginManager>();
    private readonly IServerApplicationHost _server = Substitute.For<IServerApplicationHost>();
    private readonly RecordingLogger _log = new();

    private readonly AuthenticationRequest _session = new()
    {
        UserId = Guid.Parse("11111111-2222-3333-4444-555555555555"),
        App = "Jellyfin MPV Shim",
        AppVersion = "3.0.0",
        DeviceId = "living-room-1",
        DeviceName = "Living Room",
        RemoteEndPoint = "192.168.1.5"
    };

    public MintAlertsTests()
    {
        _server.SystemId.Returns("server-id");
        _server.FriendlyName.Returns("Home");
        _server.ApplicationVersionString.Returns("12.4.0");
        Install(new WebhookPlugin());
    }

    private void Install(IPlugin? webhook)
        => _plugins.GetPlugin(MintAlerts.WebhookId).Returns(webhook is null ? null : new LocalPlugin("/plugins/webhook", true, new PluginManifest()) { Instance = webhook });

    private MintAlerts Alerts(bool withSender = true)
    {
        var services = new ServiceCollection();
        if (withSender)
        {
            services.AddScoped(_ => _sender);
        }

        var clock = Substitute.For<TimeProvider>();
        clock.GetUtcNow().Returns(_now);
        clock.LocalTimeZone.Returns(TimeZoneInfo.Utc);
        return new MintAlerts(_plugins, _server, services.BuildServiceProvider().GetRequiredService<IServiceScopeFactory>(), _log, clock);
    }

    private static ClaimsPrincipal Caller(params (string Type, string Value)[] claims)
        => new(new ClaimsIdentity(claims.Select(claim => new Claim(claim.Type, claim.Value))));

    private static ClaimsPrincipal Admin() => Caller((ClaimTypes.Name, "alice"), ("Jellyfin-Client", "Jellyfin Web"), ("Jellyfin-IsApiKey", "False"));

    private Dictionary<string, object> Sent()
    {
        var call = Assert.Single(_sender.ReceivedCalls());
        Assert.Equal(NotificationType.Generic, call.GetArguments()[0]);
        Assert.Null(call.GetArguments()[2]);
        return Assert.IsType<Dictionary<string, object>>(call.GetArguments()[1]);
    }

    [Fact]
    public async Task SendAsync_SaysWhoseSessionItIsAndWhoAskedForIt()
    {
        await Alerts().SendAsync(_session, "bob", Admin());

        Assert.Equal(
            new Dictionary<string, object>
            {
                ["NotificationType"] = "SessionProvisioned",
                ["ServerId"] = "server-id",
                ["ServerName"] = "Home",
                ["ServerVersion"] = "12.4.0",
                ["Timestamp"] = _now.LocalDateTime,
                ["UtcTimestamp"] = _now.UtcDateTime,
                ["Level"] = "Information",
                ["Name"] = "Session provisioned",
                ["Description"] = "bob is now signed in on Living Room (Jellyfin MPV Shim 3.0.0). Requested by alice at 192.168.1.5.",
                ["NotificationUsername"] = "bob",
                ["UserId"] = _session.UserId,
                ["DeviceName"] = "Living Room",
                ["DeviceId"] = "living-room-1",
                ["ClientName"] = "Jellyfin MPV Shim",
                ["RemoteEndPoint"] = "192.168.1.5",
                ["RequestedBy"] = "alice"
            },
            Sent());
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task SendAsync_NamesTheApiKey()
    {
        await Alerts().SendAsync(_session, "bob", Caller((ClaimTypes.Name, string.Empty), ("Jellyfin-Client", "provisioner"), ("Jellyfin-IsApiKey", "True")));

        Assert.Equal("the API key provisioner", Sent()["RequestedBy"]);
    }

    // Templates put the values between quotes, in JSON.
    [Fact]
    public async Task SendAsync_KeepsTemplatesValid()
    {
        _session.DeviceName = "Bob's \"den\" \\ TV\n\U0001F4FA";
        _session.RemoteEndPoint = null;

        await Alerts().SendAsync(_session, "bob", new ClaimsPrincipal());

        Assert.Equal("Bob's 'den' / TV \U0001F4FA", Sent()["DeviceName"]);
        Assert.Equal("(unknown)", Sent()["RemoteEndPoint"]);
        Assert.Equal("(unknown)", Sent()["RequestedBy"]);
    }

    [Fact]
    public async Task SendAsync_WithoutWebhook_DoesNothing()
    {
        Install(null);

        await Alerts().SendAsync(_session, "bob", Admin());

        Assert.Empty(_sender.ReceivedCalls());
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task SendAsync_WebhookWithoutASender_IsLogged()
    {
        await Alerts(withSender: false).SendAsync(_session, "bob", Admin());

        Assert.IsType<InvalidOperationException>(Assert.Single(_log.Entries));
    }

    [Fact]
    public async Task SendAsync_AnotherVersionOfWebhook_IsLogged()
    {
        var other = Substitute.For<IPlugin>(); // from an assembly with none of Webhook's types
        Install(other);

        await Alerts().SendAsync(_session, "bob", Admin());

        Assert.IsType<InvalidOperationException>(Assert.Single(_log.Entries));
    }

    [Fact]
    public async Task SendAsync_ThatFails_IsLogged()
    {
        _sender.SendNotification(default, default!, default).ReturnsForAnyArgs(Task.FromException(new HttpRequestException("No route")));

        await Alerts().SendAsync(_session, "bob", Admin());

        Assert.IsType<HttpRequestException>(Assert.Single(_log.Entries));
    }

    private sealed class RecordingLogger : ILogger<MintAlerts>
    {
        public List<Exception?> Entries { get; } = [];

        public IDisposable? BeginScope<TState>(TState state)
            where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            Assert.Equal(LogLevel.Warning, logLevel);
            Assert.Equal("Could not send an alert about a provisioned session through the Webhook plugin", formatter(state, exception));
            Entries.Add(exception);
        }
    }
}
