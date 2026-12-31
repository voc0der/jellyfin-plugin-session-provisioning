using Jellyfin.Plugin.SessionProvisioning;
using Jellyfin.Plugin.SessionProvisioning.Api;
using Jellyfin.Plugin.SessionProvisioning.Notifications;
using Jellyfin.Plugin.SessionProvisioning.Security;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Session;
using Microsoft.AspNetCore.Mvc;
using Microsoft.AspNetCore.Mvc.Filters;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using NSubstitute;

namespace Jellyfin.Plugin.SessionProvisioning.Tests;

public static class PluginServiceRegistratorTests
{
    private static ServiceProvider BuildProvider()
    {
        var services = new ServiceCollection();
        new PluginServiceRegistrator().RegisterServices(services, Substitute.For<IServerApplicationHost>());
        return services.BuildServiceProvider();
    }

    [Fact]
    public static void RegisterServices_RegistersTheControllerDependencies()
    {
        using var provider = BuildProvider();

        Assert.NotNull(provider.GetService<ProvisioningSecretSource>());
        Assert.NotNull(provider.GetService<MintRateLimiter>());
        Assert.NotNull(provider.GetService<MintSerializer>());
    }

    // Both are only meaningful if every request shares one instance: a per-request
    // limiter would never limit, and a per-request gate would never serialize.
    [Fact]
    public static void RegisterServices_RateLimiterIsASingleton()
    {
        using var provider = BuildProvider();

        Assert.Same(provider.GetRequiredService<MintRateLimiter>(), provider.GetRequiredService<MintRateLimiter>());
    }

    [Fact]
    public static void RegisterServices_SerializerIsASingleton()
    {
        using var provider = BuildProvider();

        Assert.Same(provider.GetRequiredService<MintSerializer>(), provider.GetRequiredService<MintSerializer>());
    }

    [Fact]
    public static void RegisterServices_OffersTheAlertOnWebhooksPage()
    {
        using var provider = BuildProvider();

        var filter = Assert.IsType<ServiceFilterAttribute>(Assert.Single(provider.GetRequiredService<IOptions<MvcOptions>>().Value.Filters));
        Assert.IsType<WebhookPageFilter>(filter.CreateInstance(provider));
    }

    /// <summary>
    /// Guards the wiring itself: if the controller gains a constructor parameter that
    /// nothing registers, Jellyfin fails to build it and every request 500s. This fails
    /// at build-a-controller time instead, in a unit test.
    /// </summary>
    [Fact]
    public static void Controller_IsConstructibleFromTheContainer()
    {
        var services = new ServiceCollection();
        new PluginServiceRegistrator().RegisterServices(services, Substitute.For<IServerApplicationHost>());

        // Stand-ins for the services Jellyfin itself provides.
        services.AddSingleton(Substitute.For<ISessionManager>());
        services.AddSingleton(Substitute.For<IUserManager>());
        services.AddSingleton(Substitute.For<IPluginManager>());
        services.AddSingleton(Substitute.For<IServerApplicationHost>());
        services.AddSingleton<ILogger<SessionProvisioningController>>(NullLogger<SessionProvisioningController>.Instance);
        services.AddSingleton<ILogger<MintAlerts>>(NullLogger<MintAlerts>.Instance);

        using var provider = services.BuildServiceProvider();

        var controller = ActivatorUtilities.CreateInstance<SessionProvisioningController>(provider);

        Assert.NotNull(controller);
    }
}
