using System;
using System.Collections.Generic;
using System.Linq;
using System.Security.Claims;
using System.Threading.Tasks;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Session;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.SessionProvisioning.Notifications;

/// <summary>
/// Tells the Webhook plugin about each provisioned session, on servers that have it.
/// </summary>
/// <remarks>
/// <para>
/// Jellyfin keeps plugins apart, so Webhook's types can only be found by name. Its event types
/// are a fixed list, and it loses all its settings if they name one it does not have. This uses
/// the one that Webhook has but neither sends nor offers: a destination that still has it after
/// this plugin is removed is only never sent anything for it.
/// </para>
/// <para>
/// The access token is not passed to this class, so it cannot end up in a message.
/// </para>
/// </remarks>
public class MintAlerts
{
    /// <summary>
    /// What Webhook calls the event type.
    /// </summary>
    internal const string EventType = "Generic";

    private const string IsApiKeyClaim = "Jellyfin-IsApiKey";
    private const string ClientClaim = "Jellyfin-Client";

    private readonly IPluginManager _pluginManager;
    private readonly IServerApplicationHost _server;
    private readonly IServiceScopeFactory _scopes;
    private readonly TimeProvider _clock;
    private readonly ILogger<MintAlerts> _logger;

    /// <summary>
    /// Initializes a new instance of the <see cref="MintAlerts"/> class.
    /// </summary>
    /// <param name="pluginManager">Instance of the <see cref="IPluginManager"/> interface.</param>
    /// <param name="server">Says which server the session is on.</param>
    /// <param name="scopes">Makes Webhook's sender.</param>
    /// <param name="logger">Instance of the <see cref="ILogger{TCategoryName}"/> interface.</param>
    /// <param name="clock">The time, or null for the system's.</param>
    public MintAlerts(
        IPluginManager pluginManager,
        IServerApplicationHost server,
        IServiceScopeFactory scopes,
        ILogger<MintAlerts> logger,
        TimeProvider? clock = null)
    {
        _pluginManager = pluginManager;
        _server = server;
        _scopes = scopes;
        _logger = logger;
        _clock = clock ?? TimeProvider.System;
    }

    /// <summary>
    /// Gets Webhook's permanent unique ID.
    /// </summary>
    public static Guid WebhookId { get; } = Guid.Parse("71552a5a-5c5c-4350-a2ae-ebe451a30173");

    /// <summary>
    /// Has Webhook send a message to every destination with the event type ticked. Never throws, so
    /// that whoever provisions a session need not wait for it.
    /// </summary>
    /// <param name="session">What Jellyfin was asked for.</param>
    /// <param name="username">Whose session it is.</param>
    /// <param name="caller">Who asked for it.</param>
    /// <returns>A task that ends when Webhook has sent it.</returns>
    public async Task SendAsync(AuthenticationRequest session, string username, ClaimsPrincipal caller)
    {
        ArgumentNullException.ThrowIfNull(session);
        ArgumentNullException.ThrowIfNull(caller);

        try
        {
            if (_pluginManager.GetPlugin(WebhookId)?.Instance is not { } webhook)
            {
                return;
            }

            var message = Message(session, username, caller);

            // The rest is not for whoever provisions a session to wait for.
            await Task.Yield();
            await SendAsync(webhook, message).ConfigureAwait(false);
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            _logger.LogWarning(exception, "Could not send an alert about a provisioned session through the Webhook plugin");
        }
    }

    private async Task SendAsync(IPlugin webhook, Dictionary<string, object> message)
    {
        var assembly = webhook.GetType().Assembly;
        var scope = _scopes.CreateAsyncScope();
        await using (scope.ConfigureAwait(false))
        {
            if (assembly.GetType("Jellyfin.Plugin.Webhook.IWebhookSender") is not { } contract
                || assembly.GetType("Jellyfin.Plugin.Webhook.Destinations.NotificationType") is not { IsEnum: true } types
                || !Enum.TryParse(types, EventType, out var type)
                || contract.GetMethod("SendNotification", [types, typeof(Dictionary<string, object>), typeof(Type)]) is not { } send
                || scope.ServiceProvider.GetService(contract) is not { } sender
                || send.Invoke(sender, [type, message, null]) is not Task sending)
            {
                throw new InvalidOperationException("This version of the Webhook plugin cannot be used by Session Provisioning.");
            }

            await sending.ConfigureAwait(false);
        }
    }

    // Named as Webhook names the same things in its own events, where it has them.
    private Dictionary<string, object> Message(AuthenticationRequest session, string username, ClaimsPrincipal caller)
    {
        var now = _clock.GetUtcNow();
        var user = Text(username);
        var device = Text(session.DeviceName);
        var address = Text(session.RemoteEndPoint);
        var isApiKey = string.Equals(caller.FindFirstValue(IsApiKeyClaim), bool.TrueString, StringComparison.OrdinalIgnoreCase);
        var requester = isApiKey
            ? $"the API key {Text(caller.FindFirstValue(ClientClaim))}"
            : Text(caller.FindFirstValue(ClaimTypes.Name));
        return new Dictionary<string, object>(StringComparer.OrdinalIgnoreCase)
        {
            ["NotificationType"] = "SessionProvisioned",
            ["ServerId"] = _server.SystemId,
            ["ServerName"] = Text(_server.FriendlyName),
            ["ServerVersion"] = _server.ApplicationVersionString,
            ["Timestamp"] = now.LocalDateTime,
            ["UtcTimestamp"] = now.UtcDateTime,
            ["Level"] = "Information",
            ["Name"] = "Session provisioned",
            ["Description"] = $"{user} is now signed in on {device} ({session.App} {session.AppVersion}). Requested by {requester} at {address}.",
            ["NotificationUsername"] = user,
            ["UserId"] = session.UserId,
            ["DeviceName"] = device,
            ["DeviceId"] = Text(session.DeviceId),
            ["ClientName"] = Text(session.App),
            ["RemoteEndPoint"] = address,
            ["RequestedBy"] = requester
        };
    }

    // Templates put these between quotes, in JSON.
    private static string Text(string? text)
        => string.IsNullOrEmpty(text)
            ? "(unknown)"
            : string.Concat(text.Select(letter => letter switch
            {
                '"' => '\'',
                '\\' => '/',
                _ => char.IsControl(letter) ? ' ' : letter
            }));
}
