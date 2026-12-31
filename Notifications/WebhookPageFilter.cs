using System;
using System.IO;
using System.Threading.Tasks;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Controllers;
using Microsoft.AspNetCore.Mvc.Filters;

namespace Jellyfin.Plugin.SessionProvisioning.Notifications;

/// <summary>
/// Offers <see cref="MintAlerts"/> on the Webhook plugin's settings page, whose list of events is in
/// its script. The name is not this plugin's own: Webhook has one event type to spare, and other
/// plugins, such as Lockdown, use it too.
/// </summary>
public class WebhookPageFilter : IAsyncResultFilter
{
    private const string Script = "Webhook.js";
    private const string FirstEvent = "\"ItemAdded\":";
    private const string OurEvent = $"\"{MintAlerts.EventType}\":";

    /// <summary>
    /// Adds the event to the script.
    /// </summary>
    /// <param name="script">Webhook's script.</param>
    /// <returns>The script, unchanged if it is not the one this plugin knows, or already has the event.</returns>
    public static string AddEvent(string script)
    {
        ArgumentNullException.ThrowIfNull(script);
        var place = script.IndexOf(FirstEvent, StringComparison.Ordinal);
        return place < 0 || script.Contains(OurEvent, StringComparison.Ordinal)
            ? script
            : script.Insert(place, $"{OurEvent} \"Plugin Alerts\", ");
    }

    /// <inheritdoc />
    public async Task OnResultExecutionAsync(ResultExecutingContext context, ResultExecutionDelegate next)
    {
        ArgumentNullException.ThrowIfNull(context);
        ArgumentNullException.ThrowIfNull(next);
        if (context.ActionDescriptor is ControllerActionDescriptor { ControllerName: "Dashboard", ActionName: "GetDashboardConfigurationPage" }
            && string.Equals(context.HttpContext.Request.Query["name"], Script, StringComparison.OrdinalIgnoreCase)
            && context.Result is FileStreamResult page)
        {
            using var reader = new StreamReader(page.FileStream);
            context.Result = new ContentResult
            {
                Content = AddEvent(await reader.ReadToEndAsync(context.HttpContext.RequestAborted).ConfigureAwait(false)),
                ContentType = page.ContentType
            };
        }

        await next().ConfigureAwait(false);
    }
}
