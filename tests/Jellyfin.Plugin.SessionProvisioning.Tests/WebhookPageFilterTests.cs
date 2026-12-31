using System.Text;
using Jellyfin.Plugin.SessionProvisioning.Notifications;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Controllers;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.AspNetCore.Routing;

namespace Jellyfin.Plugin.SessionProvisioning.Tests;

/// <summary>
/// The event on the Webhook plugin's settings page.
/// </summary>
public static class WebhookPageFilterTests
{
    private const string Script = "notificationType: { values: { \"ItemAdded\": \"Item Added\" } }";
    private const string WithEvent = "notificationType: { values: { \"Generic\": \"Plugin Alerts\", \"ItemAdded\": \"Item Added\" } }";

    private static async Task<IActionResult> Answer(string page, string action = "GetDashboardConfigurationPage", IActionResult? result = null)
    {
        var http = new DefaultHttpContext();
        http.Request.QueryString = new QueryString("?name=" + page);
        var descriptor = new ControllerActionDescriptor { ControllerName = "Dashboard", ActionName = action };
        var context = new ResultExecutingContext(
            new ActionContext(http, new RouteData(), descriptor),
            [],
            result ?? new FileStreamResult(new MemoryStream(Encoding.UTF8.GetBytes(Script)), "application/x-javascript"),
            new object());
        var went = false;
        await new WebhookPageFilter().OnResultExecutionAsync(context, () =>
        {
            went = true;
            return Task.FromResult<ResultExecutedContext>(null!);
        });
        Assert.True(went);
        return context.Result;
    }

    [Fact]
    public static async Task WebhooksScript_GetsTheEvent()
    {
        var answer = Assert.IsType<ContentResult>(await Answer("webhook.js"));

        Assert.Equal(WithEvent, answer.Content);
        Assert.Equal("application/x-javascript", answer.ContentType);
    }

    [Fact]
    public static async Task AnyOtherAnswer_StaysAsItIs()
    {
        Assert.IsType<FileStreamResult>(await Answer("Webhook"));
        Assert.IsType<FileStreamResult>(await Answer("Webhook.js", action: "GetConfigurationPages"));
        Assert.IsType<NotFoundResult>(await Answer("Webhook.js", result: new NotFoundResult()));
    }

    // Another plugin that uses the event may have been first, and a later Webhook may be different.
    [Theory]
    [InlineData(WithEvent)]
    [InlineData("something else")]
    [InlineData("")]
    public static void AddEvent_LeavesOtherScriptsAlone(string script) => Assert.Equal(script, WebhookPageFilter.AddEvent(script));
}
