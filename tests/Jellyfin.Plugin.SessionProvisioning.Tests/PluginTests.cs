using Jellyfin.Plugin.SessionProvisioning;
using MediaBrowser.Common.Configuration;
using NSubstitute;

namespace Jellyfin.Plugin.SessionProvisioning.Tests;

/// <summary>
/// The plugin has no configuration, so it does the attribute work that
/// <c>BasePlugin{T}</c> would otherwise do. These pin that work: without it Jellyfin's
/// plugin manager throws on <c>Version</c> and disables the plugin.
/// </summary>
public static class PluginTests
{
    private static Plugin Create(string pluginsPath)
    {
        var paths = Substitute.For<IApplicationPaths>();
        paths.PluginsPath.Returns(pluginsPath);
        return new Plugin(paths);
    }

    [Fact]
    public static void Constructor_SetsTheVersionTheAssemblyCarries()
    {
        var plugin = Create("/config/plugins");

        Assert.NotNull(plugin.Version);
        Assert.Equal(typeof(Plugin).Assembly.GetName().Version, plugin.Version);
        Assert.Equal(typeof(Plugin).Assembly.Location, plugin.AssemblyFilePath);
    }

    [Fact]
    public static void Constructor_PutsTheDataFolderInsideThePluginsPath()
    {
        var plugin = Create("/config/plugins");

        Assert.Equal(
            Path.Join("/config/plugins", "Jellyfin.Plugin.SessionProvisioning"),
            plugin.DataFolderPath);
    }

    [Fact]
    public static void Identity_IsTheCatalogueIdentity()
    {
        var plugin = Create("/config/plugins");

        Assert.Equal(Plugin.PluginId, plugin.Id);
        Assert.Equal("Session Provisioning", plugin.Name);
        Assert.False(string.IsNullOrWhiteSpace(plugin.Description));
    }
}
