using System.Text.Json;
using System.Text.Json.Serialization;
using OPLFleetAgent.Core;

namespace OPLFleetBridge.Tray;

internal enum BridgeTab
{
    Fuel,
    Link,
    Gateway,
    Fleet,
    Plugins,
}

internal sealed class BridgePaths
{
    public BridgePaths(string root, string configPath, string stateDir)
    {
        Root = root;
        ConfigPath = configPath;
        StateDir = stateDir;
        SlotsDir = Path.Combine(stateDir, "slots");
        ActionsDir = Path.Combine(stateDir, "actions");
        PreferencesPath = Path.Combine(Path.GetDirectoryName(configPath)!, "tray-preferences.json");
    }

    public string Root { get; }
    public string ConfigPath { get; }
    public string StateDir { get; }
    public string SlotsDir { get; }
    public string ActionsDir { get; }
    public string PreferencesPath { get; }
}

internal sealed class BridgeUiPreferences
{
    public bool TaskbarReadoutEnabled { get; set; } = true;
    public int SelectedWindowSeconds { get; set; } = 60;
}

internal sealed class BridgeLinkDeviceItem
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("lastSeenAt")]
    public string? LastSeenAt { get; set; }
}

internal sealed class BridgeLinkHarnessItem
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("kind")]
    public string? Kind { get; set; }

    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("online")]
    public bool Online { get; set; }

    [JsonPropertyName("mode")]
    public string? Mode { get; set; }
}

internal sealed class BridgeLinkRelayItem
{
    [JsonPropertyName("status")]
    public string? Status { get; set; }

    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("reasonCode")]
    public string? ReasonCode { get; set; }
}

internal sealed class BridgeLinkAccountItem
{
    [JsonPropertyName("signedIn")]
    public bool SignedIn { get; set; }

    [JsonPropertyName("email")]
    public string? Email { get; set; }
}

internal sealed class BridgeLinkCrossDeskItem
{
    [JsonPropertyName("installed")]
    public bool Installed { get; set; }

    [JsonPropertyName("managed")]
    public bool Managed { get; set; }

    [JsonPropertyName("running")]
    public bool Running { get; set; }

    [JsonPropertyName("connected")]
    public bool Connected { get; set; }

    [JsonPropertyName("legacyPreserved")]
    public bool LegacyPreserved { get; set; }

    [JsonPropertyName("unattendedService")]
    public bool UnattendedService { get; set; }

    [JsonPropertyName("installState")]
    public string? InstallState { get; set; }

    [JsonPropertyName("installProgress")]
    public int? InstallProgress { get; set; }

    [JsonPropertyName("installError")]
    public string? InstallError { get; set; }

    [JsonPropertyName("deviceId")]
    public string? DeviceId { get; set; }

    [JsonPropertyName("serverHost")]
    public string? ServerHost { get; set; }
}

internal sealed class BridgeLinkDesktopItem
{
    [JsonPropertyName("available")]
    public bool Available { get; set; }

    [JsonPropertyName("deviceId")]
    public string? DeviceId { get; set; }

    [JsonPropertyName("crossdesk")]
    public BridgeLinkCrossDeskItem? CrossDesk { get; set; }
}

internal sealed class BridgeLinkPayload
{
    [JsonPropertyName("running")]
    public bool Running { get; set; }

    [JsonPropertyName("ready")]
    public bool Ready { get; set; }

    [JsonPropertyName("hostName")]
    public string? HostName { get; set; }

    [JsonPropertyName("remoteEnabled")]
    public bool RemoteEnabled { get; set; }

    [JsonPropertyName("relay")]
    public BridgeLinkRelayItem? Relay { get; set; }

    [JsonPropertyName("account")]
    public BridgeLinkAccountItem? Account { get; set; }

    [JsonPropertyName("pairedDevices")]
    public int PairedDevices { get; set; }

    [JsonPropertyName("devices")]
    public List<BridgeLinkDeviceItem> Devices { get; set; } = [];

    [JsonPropertyName("harnesses")]
    public List<BridgeLinkHarnessItem> Harnesses { get; set; } = [];

    [JsonPropertyName("desktop")]
    public BridgeLinkDesktopItem? Desktop { get; set; }
}

internal sealed class BridgeLinkPairingPayload
{
    [JsonPropertyName("pairingURL")]
    public string? PairingUrl { get; set; }

    [JsonPropertyName("hostFingerprint")]
    public string? HostFingerprint { get; set; }

    [JsonPropertyName("expiresAt")]
    public string? ExpiresAt { get; set; }
}

internal sealed class BridgeGatewayPayload
{
    [JsonPropertyName("source")]
    public string? Source { get; set; }

    [JsonPropertyName("status")]
    public string? Status { get; set; }

    [JsonPropertyName("signedIn")]
    public bool SignedIn { get; set; }

    [JsonPropertyName("email")]
    public string? Email { get; set; }

    [JsonPropertyName("displayName")]
    public string? DisplayName { get; set; }

    [JsonPropertyName("balanceText")]
    public string? BalanceText { get; set; }

    [JsonPropertyName("groups")]
    public List<string> Groups { get; set; } = [];

    [JsonPropertyName("routingTargets")]
    public List<string> RoutingTargets { get; set; } = [];

    [JsonPropertyName("lastError")]
    public string? LastError { get; set; }
}

internal sealed class BridgeNodeItem
{
    [JsonPropertyName("node_id")]
    public string NodeId { get; set; } = string.Empty;

    [JsonPropertyName("display_name")]
    public string DisplayName { get; set; } = string.Empty;

    [JsonPropertyName("live_state")]
    public string LiveState { get; set; } = "offline";

    [JsonPropertyName("hardware_summary")]
    public string? HardwareSummary { get; set; }

    [JsonPropertyName("gpu_summary")]
    public string? GpuSummary { get; set; }
}

internal sealed class BridgeHostPayload
{
    [JsonPropertyName("nodes")]
    public List<BridgeNodeItem> Nodes { get; set; } = [];

    [JsonPropertyName("online_count")]
    public int? OnlineCount { get; set; }

    [JsonPropertyName("total_count")]
    public int? TotalCount { get; set; }
}

internal sealed class BridgeViewState
{
    public string Version { get; init; } = "1.2.10";
    public UsageSnapshot Usage { get; init; } = UsageSnapshot.Empty(DateTimeOffset.Now, CollectionStatus.SessionsDirectoryMissing);
    public Dictionary<string, bool> EnabledModules { get; init; } = new(StringComparer.OrdinalIgnoreCase);
    public BridgeLinkPayload? Link { get; init; }
    public BridgeLinkPairingPayload? Pairing { get; init; }
    public BridgeGatewayPayload? Gateway { get; init; }
    public BridgeHostPayload? Host { get; init; }
    public string? ActionError { get; init; }
    public bool TaskbarReadoutEnabled { get; init; } = true;
    public bool StartupEnabled { get; init; }
}

internal static class BridgeSlotReader
{
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    public static T? ReadSlotProperty<T>(string slotFile, string propertyName, int maxAgeSeconds = 45)
        where T : class
    {
        try
        {
            if (!File.Exists(slotFile)) return null;
            using var doc = JsonDocument.Parse(File.ReadAllText(slotFile));
            var root = doc.RootElement;
            if (maxAgeSeconds > 0 &&
                root.TryGetProperty("updatedAt", out var updatedElement) &&
                DateTimeOffset.TryParse(updatedElement.GetString(), out var updatedAt) &&
                Math.Abs((DateTimeOffset.UtcNow - updatedAt).TotalSeconds) > maxAgeSeconds)
            {
                return null;
            }
            if (!string.IsNullOrEmpty(propertyName))
            {
                if (!root.TryGetProperty(propertyName, out var inner)) return null;
                return inner.Deserialize<T>(JsonOptions);
            }
            return root.Deserialize<T>(JsonOptions);
        }
        catch
        {
            return null;
        }
    }
}
