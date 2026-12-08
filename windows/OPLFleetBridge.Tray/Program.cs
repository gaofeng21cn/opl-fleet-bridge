using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Win32;
using OPLFleetAgent.Core;
using OPLFleetAgent.WindowsApp;

namespace OPLFleetBridge.Tray;

internal static class Program
{
    private const string StartupValueName = "OPL Fleet Bridge";
    private const string UrlScheme = "opl-fleet-bridge";

    [STAThread]
    static void Main(string[] args)
    {
        var requestedTab = ParseRequestedTab(args);
        var paths = ResolvePaths();
        RegisterUrlProtocol();

        using var instance = new Mutex(true, @"Local\OPLFleetBridge.Tray", out var first);
        if (!first)
        {
            if (requestedTab.HasValue || !args.Contains("--background", StringComparer.OrdinalIgnoreCase))
            {
                EnqueueOpenAction(paths.ActionsDir, requestedTab ?? BridgeTab.Fuel);
            }
            return;
        }

        ApplicationConfiguration.Initialize();
        using var tray = new BridgeTray(paths, requestedTab, args.Contains("--show", StringComparer.OrdinalIgnoreCase));
        Application.Run(tray);
    }

    internal static BridgeTab? ParseRequestedTab(string[] args)
    {
        for (var i = 0; i < args.Length; i++)
        {
            var arg = args[i];
            if (arg.StartsWith($"{UrlScheme}://", StringComparison.OrdinalIgnoreCase))
            {
                var target = arg[(UrlScheme.Length + 3)..].Trim('/', ' ');
                return MapTab(target);
            }
            if (arg.Equals("--tab", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
            {
                return MapTab(args[i + 1]);
            }
        }
        return null;
    }

    internal static BridgeTab? MapTab(string? raw) => raw?.ToLowerInvariant() switch
    {
        "fuel" or "pulse" => BridgeTab.Fuel,
        "link" => BridgeTab.Link,
        "gateway" => BridgeTab.Gateway,
        "fleet" => BridgeTab.Fleet,
        "plugins" => BridgeTab.Plugins,
        _ => null,
    };

    private static BridgePaths ResolvePaths()
    {
        var root = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_ROOT")
            ?? FindRoot(AppContext.BaseDirectory);
        var localAppData = Environment.GetEnvironmentVariable("LOCALAPPDATA")
            ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Local");
        var defaultConfigDir = Path.Combine(localAppData, "OPLFleetBridge");
        var config = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_MODULES")
            ?? Path.Combine(defaultConfigDir, "modules.json");
        config = Path.GetFullPath(config, root);
        var stateDir = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_STATE_DIR")
            ?? Path.Combine(Path.GetDirectoryName(config)!, "state");
        Directory.CreateDirectory(Path.GetDirectoryName(config)!);
        Directory.CreateDirectory(Path.Combine(stateDir, "slots"));
        Directory.CreateDirectory(Path.Combine(stateDir, "actions"));
        return new BridgePaths(root, config, stateDir);
    }

    private static string FindRoot(string start)
    {
        for (var dir = new DirectoryInfo(start); dir is not null; dir = dir.Parent)
        {
            if (File.Exists(Path.Combine(dir.FullName, "scripts", "supervise-modules.mjs")))
            {
                return dir.FullName;
            }
        }
        throw new DirectoryNotFoundException("找不到 OPL Fleet Bridge 安装目录");
    }

    private static void EnqueueOpenAction(string actionsDir, BridgeTab tab)
    {
        try
        {
            Directory.CreateDirectory(actionsDir);
            var id = Guid.NewGuid().ToString("N");
            var path = Path.Combine(actionsDir, $"bridge-{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}-{id}.json");
            var payload = new
            {
                schema = "opl.fleet.bridge.action.v1",
                id,
                targetSlot = "bridge",
                action = "open_bridge_popover",
                arguments = new { tab = tab.ToString().ToLowerInvariant() },
                createdAt = DateTimeOffset.UtcNow.ToString("O"),
            };
            File.WriteAllText(path, JsonSerializer.Serialize(payload));
        }
        catch
        {
            // Non-fatal: second instance cannot signal UI.
        }
    }

    private static void RegisterUrlProtocol()
    {
        try
        {
            var exe = Environment.ProcessPath;
            if (string.IsNullOrWhiteSpace(exe)) return;
            using var rootKey = Registry.CurrentUser.CreateSubKey($@"Software\Classes\{UrlScheme}");
            rootKey.SetValue(string.Empty, "URL:OPL Fleet Bridge Protocol");
            rootKey.SetValue("URL Protocol", string.Empty);
            using var cmdKey = rootKey.CreateSubKey(@"shell\open\command");
            cmdKey.SetValue(string.Empty, $"\"{exe}\" \"%1\"");
        }
        catch
        {
            // Registry write is optional and fail-open.
        }
    }

    internal static (string Executable, bool IsElectron) ResolveNodeRuntime()
    {
        var explicitBin = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_NODE_BIN")
            ?? Environment.GetEnvironmentVariable("OPL_BRIDGE_NODE");
        var explicitElectron = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_NODE_IS_ELECTRON") == "1";
        if (!string.IsNullOrWhiteSpace(explicitBin) && File.Exists(explicitBin))
        {
            return (explicitBin, explicitElectron);
        }

        var localAppData = Environment.GetEnvironmentVariable("LOCALAPPDATA")
            ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Local");
        var oplAppExe = Path.Combine(localAppData, "Programs", "One Person Lab", "One Person Lab.exe");
        if (File.Exists(oplAppExe))
        {
            return (oplAppExe, true);
        }

        return ("node", false);
    }

    internal sealed class BridgeTray : ApplicationContext
    {
        private readonly BridgePaths paths;
        private readonly string version;
        private readonly SessionScanner scanner = new();
        private readonly BridgeUiPreferences uiPrefs;
        private readonly NotifyIcon trayIcon;
        private readonly ContextMenuStrip trayMenu;
        private readonly TaskbarReadoutForm taskbarReadout;
        private readonly BridgeDashboardForm dashboard;
        private readonly System.Windows.Forms.Timer pollTimer;
        private readonly System.Windows.Forms.Timer actionTimer;
        private readonly Process supervisor;
        private readonly Icon appIcon;
        private Icon? rateIcon;
        private UsageSnapshot lastSnapshot = UsageSnapshot.Empty(DateTimeOffset.Now, CollectionStatus.SessionsDirectoryMissing);
        private DateTimeOffset lastAgentSlotWrite = DateTimeOffset.MinValue;
        private bool exiting;

        public BridgeTray(BridgePaths paths, BridgeTab? initialTab, bool showInitial)
        {
            this.paths = paths;
            uiPrefs = LoadUiPreferences();
            using (var versionDoc = JsonDocument.Parse(File.ReadAllText(Path.Combine(paths.Root, "product-version.json"))))
            {
                version = versionDoc.RootElement.GetProperty("version").GetString() ?? "1.0.14";
            }

            supervisor = StartSupervisor();

            trayMenu = BuildTrayMenu();
            appIcon = AppIcons.CreateSmallIcon();
            trayIcon = new NotifyIcon
            {
                Text = "OPL Fleet Bridge",
                Icon = appIcon,
                ContextMenuStrip = trayMenu,
                Visible = true,
            };
            trayIcon.MouseClick += (_, args) =>
            {
                if (args.Button == MouseButtons.Left) ToggleOrShow(null);
            };
            trayIcon.DoubleClick += (_, _) => ToggleOrShow(null);

            taskbarReadout = new TaskbarReadoutForm(trayMenu);
            taskbarReadout.OpenRequested += (_, _) => ToggleOrShow(null);
            taskbarReadout.VisibilityStateChanged += (_, _) => UpdateTrayIcon();
            if (uiPrefs.TaskbarReadoutEnabled) taskbarReadout.Start();

            dashboard = CreateDashboard();

            pollTimer = new System.Windows.Forms.Timer { Interval = 2500 };
            pollTimer.Tick += async (_, _) => await RefreshAllAsync();
            pollTimer.Start();

            actionTimer = new System.Windows.Forms.Timer { Interval = 400 };
            actionTimer.Tick += (_, _) => ProcessBridgeActions();
            actionTimer.Start();

            _ = RefreshAllAsync();
            if (showInitial || initialTab.HasValue)
            {
                dashboard.ShowAtTray(initialTab ?? BridgeTab.Fuel);
            }
        }

        private Process StartSupervisor()
        {
            var (nodeExe, isElectron) = ResolveNodeRuntime();
            var start = new ProcessStartInfo(nodeExe)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardInput = true,
                WorkingDirectory = paths.Root,
            };
            if (isElectron)
            {
                start.Environment["ELECTRON_RUN_AS_NODE"] = "1";
                start.Environment["OPL_FLEET_BRIDGE_NODE_IS_ELECTRON"] = "1";
            }
            start.Environment["OPL_FLEET_BRIDGE_MODULES"] = paths.ConfigPath;
            start.Environment["OPL_FLEET_BRIDGE_STATE_DIR"] = paths.StateDir;
            start.Environment["OPL_FLEET_BRIDGE_INPROCESS_PULSE"] = "1";
            start.ArgumentList.Add(Path.Combine(paths.Root, "scripts", "supervise-modules.mjs"));
            start.ArgumentList.Add("--parent-stdin");
            return Process.Start(start) ?? throw new InvalidOperationException("无法启动 Fleet Bridge 服务");
        }

        private ContextMenuStrip BuildTrayMenu()
        {
            var menu = new ContextMenuStrip();
            menu.Items.Add("打开 OPL Fleet Bridge 面板", null, (_, _) => dashboard.ShowAtTray());
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("脉搏与燃料", null, (_, _) => dashboard.ShowAtTray(BridgeTab.Fuel));
            menu.Items.Add("手机远控 (OPL Link)", null, (_, _) => dashboard.ShowAtTray(BridgeTab.Link));
            menu.Items.Add("模型网关 (OPL Gateway)", null, (_, _) => dashboard.ShowAtTray(BridgeTab.Gateway));
            menu.Items.Add("多机舰队", null, (_, _) => dashboard.ShowAtTray(BridgeTab.Fleet));
            menu.Items.Add("插件中心", null, (_, _) => dashboard.ShowAtTray(BridgeTab.Plugins));
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("打开 One Person Lab", null, (_, _) => LaunchOplApp());
            menu.Items.Add("打开配置目录", null, (_, _) => OpenConfigDirectory());
            menu.Items.Add("退出", null, (_, _) => ExitThread());
            ModernContextMenu.Apply(menu);
            return menu;
        }

        private BridgeDashboardForm CreateDashboard()
        {
            var form = new BridgeDashboardForm(version);
            form.RefreshRequested += async (_, _) => await RefreshAllAsync();
            form.ModuleToggleRequested += SetModule;
            form.LinkActionRequested += (action, args) => EnqueueWorkerAction("link", action, args);
            form.GatewayActionRequested += action => EnqueueWorkerAction("gateway", action, new());
            form.TaskbarReadoutChanged += SetTaskbarReadoutEnabled;
            form.StartupChanged += enabled =>
            {
                try { StartupRegistration.SetEnabled(enabled, StartupValueName); }
                catch (Exception err) { trayIcon.ShowBalloonTip(3000, "开机自启设置失败", err.Message, ToolTipIcon.Warning); }
            };
            form.OpenOplAppRequested += LaunchOplApp;
            form.OpenConfigDirectoryRequested += OpenConfigDirectory;
            form.ExitRequested += ExitThread;
            return form;
        }

        private void ToggleOrShow(BridgeTab? tab)
        {
            if (exiting) return;
            if (dashboard.Visible && !tab.HasValue)
            {
                dashboard.Hide();
            }
            else
            {
                dashboard.ShowAtTray(tab);
            }
        }

        private async Task RefreshAllAsync()
        {
            if (exiting) return;
            var modules = ReadEnabledModules();
            if (modules.GetValueOrDefault("pulse-fuel", true))
            {
                lastSnapshot = await Task.Run(() => scanner.Refresh());
                if ((DateTimeOffset.UtcNow - lastAgentSlotWrite).TotalSeconds >= 2.5)
                {
                    WriteAgentSlot(lastSnapshot);
                }
            }
            if (exiting) return;

            var link = BridgeSlotReader.ReadSlotProperty<BridgeLinkPayload>(Path.Combine(paths.SlotsDir, "link.json"), "link", 60);
            var pairing = BridgeSlotReader.ReadSlotProperty<BridgeLinkPairingPayload>(Path.Combine(paths.SlotsDir, "link-pairing.json"), string.Empty, 300);
            var gateway = BridgeSlotReader.ReadSlotProperty<BridgeGatewayPayload>(Path.Combine(paths.SlotsDir, "gateway.json"), "gateway", 90);
            var host = BridgeSlotReader.ReadSlotProperty<BridgeHostPayload>(Path.Combine(paths.SlotsDir, "host.json"), "host", 90);
            string? actionError = null;
            var errFile = Path.Combine(paths.SlotsDir, "link-action-error.json");
            if (File.Exists(errFile))
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(errFile));
                    if (doc.RootElement.TryGetProperty("updatedAt", out var ts) &&
                        DateTimeOffset.TryParse(ts.GetString(), out var dt) &&
                        (DateTimeOffset.UtcNow - dt).TotalSeconds < 15 &&
                        doc.RootElement.TryGetProperty("message", out var msg))
                    {
                        actionError = msg.GetString();
                    }
                }
                catch { }
            }

            if (uiPrefs.TaskbarReadoutEnabled)
            {
                taskbarReadout.SetRate(lastSnapshot.Status == CollectionStatus.Ready ? lastSnapshot.OneMinute.TokensPerSecond : null);
            }
            UpdateTrayIcon();
            trayIcon.Text = lastSnapshot.Status == CollectionStatus.Ready
                ? $"OPL Fleet Bridge v{version} · {lastSnapshot.OneMinute.TokensPerSecond:0.0} t/s"
                : $"OPL Fleet Bridge v{version}";

            dashboard.UpdateState(new BridgeViewState
            {
                Version = version,
                Usage = lastSnapshot,
                EnabledModules = modules,
                Link = link,
                Pairing = pairing,
                Gateway = gateway,
                Host = host,
                ActionError = actionError,
                TaskbarReadoutEnabled = uiPrefs.TaskbarReadoutEnabled,
                StartupEnabled = SafeStartupEnabled(),
            });
        }

        private void UpdateTrayIcon()
        {
            if (uiPrefs.TaskbarReadoutEnabled && taskbarReadout.IsShowingOnTaskbar)
            {
                trayIcon.Icon = appIcon;
                return;
            }
            if (lastSnapshot.Status == CollectionStatus.Ready)
            {
                var next = TrayRateIcon.Create(lastSnapshot.OneMinute.TokensPerSecond);
                var prev = rateIcon;
                rateIcon = next;
                trayIcon.Icon = next;
                prev?.Dispose();
            }
            else
            {
                trayIcon.Icon = appIcon;
            }
        }

        private void ProcessBridgeActions()
        {
            if (exiting || !Directory.Exists(paths.ActionsDir)) return;
            foreach (var file in Directory.EnumerateFiles(paths.ActionsDir, "bridge-*.json").OrderBy(f => f, StringComparer.Ordinal))
            {
                try
                {
                    var text = File.ReadAllText(file);
                    File.Delete(file);
                    using var doc = JsonDocument.Parse(text);
                    if (doc.RootElement.TryGetProperty("action", out var act) && act.GetString() == "open_bridge_popover")
                    {
                        BridgeTab? tab = null;
                        if (doc.RootElement.TryGetProperty("arguments", out var argsEl) &&
                            argsEl.TryGetProperty("tab", out var tabEl))
                        {
                            tab = MapTab(tabEl.GetString());
                        }
                        dashboard.ShowAtTray(tab ?? BridgeTab.Link);
                    }
                }
                catch { }
            }
        }

        private Dictionary<string, bool> ReadEnabledModules()
        {
            var result = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase)
            {
                ["pulse-fuel"] = true,
                ["fleet-link"] = true,
                ["gateway"] = true,
                ["fleet-host"] = false,
            };
            try
            {
                if (!File.Exists(paths.ConfigPath)) return result;
                var obj = JsonNode.Parse(File.ReadAllText(paths.ConfigPath))?.AsObject();
                if (obj is null) return result;
                foreach (var key in result.Keys.ToList())
                {
                    if (obj[key] is JsonValue v && v.TryGetValue<bool>(out var b))
                    {
                        result[key] = b;
                    }
                }
            }
            catch { }
            return result;
        }

        private void SetModule(string id, bool enabled)
        {
            try
            {
                var current = ReadEnabledModules();
                current[id] = enabled;
                var obj = new JsonObject();
                foreach (var kv in current) obj[kv.Key] = kv.Value;
                var tmp = $"{paths.ConfigPath}.{Environment.ProcessId}.tmp";
                File.WriteAllText(tmp, obj.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
                File.Move(tmp, paths.ConfigPath, overwrite: true);
                _ = RefreshAllAsync();
            }
            catch (Exception error)
            {
                trayIcon.ShowBalloonTip(3000, "模块配置保存失败", error.Message, ToolTipIcon.Error);
            }
        }

        private void EnqueueWorkerAction(string targetSlot, string action, Dictionary<string, object?> arguments)
        {
            try
            {
                Directory.CreateDirectory(paths.ActionsDir);
                var id = Guid.NewGuid().ToString("N");
                var file = Path.Combine(paths.ActionsDir, $"{targetSlot}-{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}-{id}.json");
                var payload = new
                {
                    schema = "opl.fleet.bridge.action.v1",
                    id,
                    targetSlot,
                    action,
                    arguments,
                    createdAt = DateTimeOffset.UtcNow.ToString("O"),
                };
                File.WriteAllText(file, JsonSerializer.Serialize(payload));
            }
            catch (Exception error)
            {
                trayIcon.ShowBalloonTip(3000, "指令发送失败", error.Message, ToolTipIcon.Warning);
            }
        }

        private void WriteAgentSlot(UsageSnapshot snapshot)
        {
            try
            {
                lastAgentSlotWrite = DateTimeOffset.UtcNow;
                var slotFile = Path.Combine(paths.SlotsDir, "agent.json");
                var tmp = $"{slotFile}.{Environment.ProcessId}.tmp";
                var payload = new
                {
                    schema = "opl.fleet.bridge.slot.v1",
                    slotId = "agent",
                    pid = Environment.ProcessId,
                    priority = 80,
                    canLead = false,
                    appName = "OPL Fleet Bridge",
                    updatedAt = DateTimeOffset.UtcNow.ToString("O"),
                    agent = new
                    {
                        status = snapshot.Status.ToString(),
                        activeSessions = snapshot.ActiveSessions,
                        tokensPerSecond = snapshot.OneMinute.TokensPerSecond,
                        requestsPerMinute = snapshot.OneMinute.RequestsPerMinute,
                        cacheRatio = snapshot.OneMinute.CacheRatio,
                    },
                };
                File.WriteAllText(tmp, JsonSerializer.Serialize(payload));
                File.Move(tmp, slotFile, overwrite: true);
            }
            catch { }
        }

        private void SetTaskbarReadoutEnabled(bool enabled)
        {
            uiPrefs.TaskbarReadoutEnabled = enabled;
            SaveUiPreferences();
            if (enabled) taskbarReadout.Start();
            else taskbarReadout.Hide();
            UpdateTrayIcon();
        }

        private BridgeUiPreferences LoadUiPreferences()
        {
            try
            {
                if (File.Exists(paths.PreferencesPath))
                {
                    return JsonSerializer.Deserialize<BridgeUiPreferences>(File.ReadAllText(paths.PreferencesPath)) ?? new();
                }
            }
            catch { }
            return new();
        }

        private void SaveUiPreferences()
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(paths.PreferencesPath)!);
                File.WriteAllText(paths.PreferencesPath, JsonSerializer.Serialize(uiPrefs));
            }
            catch { }
        }

        private static bool SafeStartupEnabled()
        {
            try { return StartupRegistration.IsEnabled(StartupValueName); }
            catch { return false; }
        }

        private static void LaunchOplApp()
        {
            var localAppData = Environment.GetEnvironmentVariable("LOCALAPPDATA")
                ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Local");
            var oplExe = Path.Combine(localAppData, "Programs", "One Person Lab", "One Person Lab.exe");
            if (File.Exists(oplExe))
            {
                Process.Start(new ProcessStartInfo(oplExe) { UseShellExecute = true });
            }
        }

        private void OpenConfigDirectory()
        {
            Process.Start(new ProcessStartInfo
            {
                FileName = Path.GetDirectoryName(paths.ConfigPath)!,
                UseShellExecute = true,
            });
        }

        protected override void ExitThreadCore()
        {
            exiting = true;
            pollTimer.Stop();
            actionTimer.Stop();
            trayIcon.Visible = false;
            taskbarReadout.Dispose();
            if (!supervisor.HasExited)
            {
                try
                {
                    supervisor.StandardInput.WriteLine("quit");
                    supervisor.StandardInput.Close();
                    if (!supervisor.WaitForExit(10_000)) supervisor.Kill(entireProcessTree: true);
                }
                catch { }
            }
            dashboard.CloseForExit();
            dashboard.Dispose();
            rateIcon?.Dispose();
            appIcon.Dispose();
            trayIcon.Dispose();
            trayMenu.Dispose();
            supervisor.Dispose();
            base.ExitThreadCore();
        }
    }
}
