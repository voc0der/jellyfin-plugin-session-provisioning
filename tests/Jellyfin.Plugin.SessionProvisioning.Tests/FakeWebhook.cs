// What the plugin looks for in the Webhook plugin, under the names it has there. Not Webhook's code.

using Jellyfin.Plugin.Webhook.Destinations;
using MediaBrowser.Model.Plugins;

namespace Jellyfin.Plugin.Webhook
{
    public interface IWebhookSender
    {
        Task SendNotification(NotificationType notificationType, Dictionary<string, object> itemData, Type? itemType = null);
    }

    public sealed class WebhookPlugin : MediaBrowser.Common.Plugins.IPlugin
    {
        public string Name => "Webhook";

        public string Description => string.Empty;

        public Guid Id => SessionProvisioning.Notifications.MintAlerts.WebhookId;

        public Version Version => new(22, 0, 0, 0);

        public string AssemblyFilePath => string.Empty;

        public bool CanUninstall => true;

        public string DataFolderPath => string.Empty;

        public PluginInfo GetPluginInfo() => new(Name, Version, Description, Id, CanUninstall);

        public void OnUninstalling()
        {
        }
    }
}

namespace Jellyfin.Plugin.Webhook.Destinations
{
    public enum NotificationType
    {
        None = 0,
        ItemAdded = 1,
        Generic = 2
    }
}
