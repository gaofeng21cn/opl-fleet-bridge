using System.Diagnostics;
using System.Runtime.InteropServices;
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
    private const string TrayMutexName = @"Local\OPLFleetBridge.Tray";
    private const string GuardianMutexName = @"Local\OPLFleetBridge.Guardian";
    private const string GuardianWatchFlag = "--guardian-watch";
    private const uint RestartNoPatchAndNoReboot = 0x0000000C; // RESTART_NO_PATCH (4) | RESTART_NO_REBOOT (8)
    private static readonly int[] RestartBackoffSeconds = [2, 5, 10, 20, 30];
    private const double StableUptimeSeconds = 60.0;
    private const long MaxGuardianLogBytes = 2 * 1024 * 1024;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern int RegisterApplicationRestart(string? pwzCommandline, uint dwFlags);

    [DllImport("kernel32.dll")]
    private static extern int UnregisterApplicationRestart();

    [STAThread]
    static void Main(string[] args)
    {
        var paths = ResolvePaths();
        var watchPid = ParseGuardianWatchPid(args);
        if (watchPid.HasValue)
        {
            RunGuardianWatchLoop(paths, watchPid.Value);
            return;
        }

        var requestedTab = ParseRequestedTab(args);
        RegisterUrlProtocol();

        using var instance = new Mutex(true, TrayMutexName, out var first);
        if (!first)
        {
            if (requestedTab.HasValue || !args.Contains("--background", StringComparer.OrdinalIgnoreCase))
            {
                EnqueueOpenAction(paths.ActionsDir, requestedTab ?? BridgeTab.Fuel);
            }
            return;
        }

        try { _ = RegisterApplicationRestart("--background", RestartNoPatchAndNoReboot); }
        catch { /* Best-effort WER registration */ }

        ApplicationConfiguration.Initialize();
        using var tray = new BridgeTray(paths, requestedTab, args.Contains("--show", StringComparer.OrdinalIgnoreCase));
        Application.Run(tray);
    }

    private static int? ParseGuardianWatchPid(string[] args)
    {
        for (var i = 0; i < args.Length - 1; i++)
        {
            if (args[i].Equals(GuardianWatchFlag, StringComparison.OrdinalIgnoreCase) &&
                int.TryParse(args[i + 1], out var pid) && pid > 0)
            {
                return pid;
            }
        }
        return null;
    }

    internal static double ComputeJitteredBackoffSeconds(int attempt)
    {
        var idx = Math.Clamp(attempt - 1, 0, RestartBackoffSeconds.Length - 1);
        var jitter = 0.75 + (Random.Shared.NextDouble() * 0.25);
        return RestartBackoffSeconds[idx] * jitter;
    }

    private static void RunGuardianWatchLoop(BridgePaths paths, int watchedPid)
    {
        using var guardianLock = new Mutex(true, GuardianMutexName, out var ownsGuardian);
        if (!ownsGuardian) return;

        try
        {
            try
            {
                using var proc = Process.GetProcessById(watchedPid);
                proc.WaitForExit();
            }
            catch (ArgumentException)
            {
                // Target process already exited before handle open.
            }

            var state = BridgeLifecycleStore.Read(paths.StateDir);
            if (state is null ||
                string.Equals(state.Phase, "stopped_by_user", StringComparison.Ordinal) ||
                (string.Equals(state.Phase, "updating", StringComparison.Ordinal) &&
                 state.UpdatingExpiresAt.HasValue &&
                 DateTimeOffset.UtcNow < state.UpdatingExpiresAt.Value))
            {
                return;
            }

            // If another tray instance already took over, yield cleanly.
            if (Mutex.TryOpenExisting(TrayMutexName, out var existingMutex))
            {
                existingMutex.Dispose();
                return;
            }

            var now = DateTimeOffset.UtcNow;
            var attempt = state.RestartAttempts + 1;
            if (state.ActiveSince.HasValue && (now - state.ActiveSince.Value).TotalSeconds >= StableUptimeSeconds)
            {
                attempt = 1;
            }
            var waitSeconds = ComputeJitteredBackoffSeconds(attempt);
            if (state.NextAllowedRestartAt.HasValue && state.NextAllowedRestartAt.Value > now)
            {
                var remaining = (state.NextAllowedRestartAt.Value - now).TotalSeconds;
                if (remaining > waitSeconds) waitSeconds = remaining;
            }

            Thread.Sleep(TimeSpan.FromSeconds(Math.Clamp(waitSeconds, 0.5, 35.0)));

            // Re-check state after backoff in case user or updater intervened.
            state = BridgeLifecycleStore.Read(paths.StateDir);
            if (state is null ||
                string.Equals(state.Phase, "stopped_by_user", StringComparison.Ordinal) ||
                (string.Equals(state.Phase, "updating", StringComparison.Ordinal) &&
                 state.UpdatingExpiresAt.HasValue &&
                 DateTimeOffset.UtcNow < state.UpdatingExpiresAt.Value))
            {
                return;
            }
            if (Mutex.TryOpenExisting(TrayMutexName, out var liveMutex))
            {
                liveMutex.Dispose();
                return;
            }

            var exe = Environment.ProcessPath;
            if (string.IsNullOrWhiteSpace(exe) || !File.Exists(exe)) return;

            var start = new ProcessStartInfo(exe)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = paths.Root,
            };
            start.ArgumentList.Add("--background");
            using var relaunched = Process.Start(start);

            // SM-R3: Confirm spawned process liveness readback before advancing recovery watermark.
            var recoveredPid = 0;
            if (relaunched is not null)
            {
                Thread.Sleep(400);
                if (!relaunched.HasExited)
                {
                    recoveredPid = relaunched.Id;
                }
            }

            var afterLaunch = DateTimeOffset.UtcNow;
            var nextDelay = ComputeJitteredBackoffSeconds(attempt);
            BridgeLifecycleStore.RecordRecoveryAttempt(
                paths.StateDir,
                recoveredPid: recoveredPid > 0 ? recoveredPid : null,
                attempt: attempt,
                nextAllowedAt: afterLaunch.AddSeconds(nextDelay),
                now: afterLaunch
            );
            AppendGuardianLog(
                paths.StateDir,
                recoveredPid > 0
                    ? $"recovered OPLFleetBridge.exe (pid={recoveredPid}, attempt={attempt}, backoff={nextDelay:0.0}s)"
                    : $"recovery launch readback failed (attempt={attempt}, nextRetry={nextDelay:0.0}s)"
            );
        }
        catch (Exception err)
        {
            AppendGuardianLog(paths.StateDir, $"guardian watch error: {err.Message}");
        }
    }

    internal static void AppendGuardianLog(string stateDir, string message)
    {
        try
        {
            Directory.CreateDirectory(stateDir);
            var logPath = Path.Combine(stateDir, "guardian.log");
            if (File.Exists(logPath) && new FileInfo(logPath).Length > MaxGuardianLogBytes)
            {
                var rotated = logPath + ".1";
                File.Move(logPath, rotated, overwrite: true);
            }
            File.AppendAllText(logPath, $"[{DateTimeOffset.UtcNow:O}] {message}{Environment.NewLine}");
        }
        catch
        {
            // Non-fatal logging path.
        }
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

    internal sealed class BridgeLifecycleRecord
    {
        public string Schema { get; set; } = "opl.fleet.bridge.lifecycle.v1";
        public string Phase { get; set; } = "active";
        public ulong Epoch { get; set; }
        public int? OwnerPid { get; set; }
        public string? AppVersion { get; set; }
        public DateTimeOffset? ActiveSince { get; set; }
        public DateTimeOffset? UpdatingExpiresAt { get; set; }
        public int RestartAttempts { get; set; }
        public DateTimeOffset? NextAllowedRestartAt { get; set; }
        public DateTimeOffset? LastRecoveryAt { get; set; }
        public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.UtcNow;
    }

    internal static class BridgeLifecycleStore
    {
        private static readonly JsonSerializerOptions JsonOptions = new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            WriteIndented = true,
        };

        private static string StatePath(string stateDir) => Path.Combine(stateDir, "lifecycle-state.json");
        private static string LockPath(string stateDir) => Path.Combine(stateDir, "lifecycle.lock");

        public static BridgeLifecycleRecord? Read(string stateDir)
        {
            try
            {
                var path = StatePath(stateDir);
                if (!File.Exists(path)) return null;
                return JsonSerializer.Deserialize<BridgeLifecycleRecord>(File.ReadAllText(path), JsonOptions);
            }
            catch
            {
                return null;
            }
        }

        public static ulong BeginActive(string stateDir, int pid, string version)
        {
            return Mutate(stateDir, current =>
            {
                var now = DateTimeOffset.UtcNow;
                var preserveBackoff = current is not null &&
                    !string.Equals(current.Phase, "stopped_by_user", StringComparison.Ordinal) &&
                    current.RestartAttempts > 0 &&
                    (!current.ActiveSince.HasValue || (now - current.ActiveSince.Value).TotalSeconds < StableUptimeSeconds);
                return new BridgeLifecycleRecord
                {
                    Phase = "active",
                    Epoch = (current?.Epoch ?? 0) + 1,
                    OwnerPid = pid,
                    AppVersion = version,
                    ActiveSince = now,
                    UpdatingExpiresAt = null,
                    RestartAttempts = preserveBackoff ? current!.RestartAttempts : 0,
                    NextAllowedRestartAt = preserveBackoff ? current!.NextAllowedRestartAt : null,
                    LastRecoveryAt = current?.LastRecoveryAt,
                    UpdatedAt = now,
                };
            })?.Epoch ?? 0;
        }

        public static void HeartbeatActive(string stateDir, int pid, ulong expectedEpoch)
        {
            _ = Mutate(stateDir, current =>
            {
                if (current is null ||
                    current.Epoch != expectedEpoch ||
                    !string.Equals(current.Phase, "active", StringComparison.Ordinal) ||
                    current.OwnerPid != pid)
                {
                    return current;
                }
                var now = DateTimeOffset.UtcNow;
                var activeStart = current.ActiveSince ?? current.UpdatedAt;
                if ((now - activeStart).TotalSeconds >= StableUptimeSeconds &&
                    (current.RestartAttempts > 0 || current.NextAllowedRestartAt.HasValue))
                {
                    current.RestartAttempts = 0;
                    current.NextAllowedRestartAt = null;
                }
                current.UpdatedAt = now;
                return current;
            });
        }

        public static void RecordStoppedByUser(string stateDir, ulong expectedEpoch)
        {
            _ = Mutate(stateDir, current =>
            {
                if (current is not null && expectedEpoch > 0 && expectedEpoch < current.Epoch)
                {
                    return current;
                }
                var now = DateTimeOffset.UtcNow;
                return new BridgeLifecycleRecord
                {
                    Phase = "stopped_by_user",
                    Epoch = (current?.Epoch ?? 0) + 1,
                    OwnerPid = null,
                    AppVersion = current?.AppVersion,
                    ActiveSince = null,
                    UpdatingExpiresAt = null,
                    RestartAttempts = 0,
                    NextAllowedRestartAt = null,
                    LastRecoveryAt = current?.LastRecoveryAt,
                    UpdatedAt = now,
                };
            });
        }

        public static void RecordRecoveryAttempt(
            string stateDir,
            int? recoveredPid,
            int attempt,
            DateTimeOffset nextAllowedAt,
            DateTimeOffset now)
        {
            _ = Mutate(stateDir, current =>
            {
                if (current is null || string.Equals(current.Phase, "stopped_by_user", StringComparison.Ordinal))
                {
                    return current;
                }
                current.RestartAttempts = attempt;
                current.NextAllowedRestartAt = nextAllowedAt;
                if (recoveredPid.HasValue && recoveredPid.Value > 0)
                {
                    current.Phase = "active";
                    current.UpdatingExpiresAt = null;
                    current.OwnerPid ??= recoveredPid.Value;
                    current.LastRecoveryAt = now;
                }
                current.UpdatedAt = now;
                return current;
            });
        }

        private static BridgeLifecycleRecord? Mutate(
            string stateDir,
            Func<BridgeLifecycleRecord?, BridgeLifecycleRecord?> transform)
        {
            try
            {
                Directory.CreateDirectory(stateDir);
                using var lockStream = OpenLockWithRetry(LockPath(stateDir));
                var current = Read(stateDir);
                var next = transform(current);
                if (next is null) return null;
                var target = StatePath(stateDir);
                var temp = $"{target}.{Environment.ProcessId}.{Guid.NewGuid():N}.tmp";
                var bytes = JsonSerializer.SerializeToUtf8Bytes(next, JsonOptions);
                using (var fs = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    fs.Write(bytes, 0, bytes.Length);
                    fs.Flush(flushToDisk: true);
                }
                File.Move(temp, target, overwrite: true);
                return next;
            }
            catch
            {
                return null;
            }
        }

        private static FileStream OpenLockWithRetry(string lockPath)
        {
            var deadline = DateTimeOffset.UtcNow.AddSeconds(3);
            while (true)
            {
                try
                {
                    return new FileStream(lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
                }
                catch (IOException) when (DateTimeOffset.UtcNow < deadline)
                {
                    Thread.Sleep(25);
                }
            }
        }
    }

    internal sealed class BridgeTray : ApplicationContext
    {
        private readonly BridgePaths paths;
        private readonly string version;
        private readonly ulong lifecycleEpoch;
        private readonly SessionScanner scanner = new();
        private readonly BridgeUiPreferences uiPrefs;
        private readonly NotifyIcon trayIcon;
        private readonly ContextMenuStrip trayMenu;
        private readonly TaskbarReadoutForm taskbarReadout;
        private readonly BridgeDashboardForm dashboard;
        private readonly System.Windows.Forms.Timer pollTimer;
        private readonly System.Windows.Forms.Timer actionTimer;
        private Process? supervisor;
        private DateTimeOffset supervisorStartedAt = DateTimeOffset.MinValue;
        private int supervisorRestartAttempt;
        private DateTimeOffset nextSupervisorRestartAt = DateTimeOffset.MinValue;
        private readonly Icon appIcon;
        private Icon? rateIcon;
        private UsageSnapshot lastSnapshot = UsageSnapshot.Empty(DateTimeOffset.Now, CollectionStatus.SessionsDirectoryMissing);
        private DateTimeOffset lastAgentSlotWrite = DateTimeOffset.MinValue;
        private DateTimeOffset lastLifecycleHeartbeatAt = DateTimeOffset.MinValue;
        private bool exiting;

        public BridgeTray(BridgePaths paths, BridgeTab? initialTab, bool showInitial)
        {
            this.paths = paths;
            uiPrefs = LoadUiPreferences();
            using (var versionDoc = JsonDocument.Parse(File.ReadAllText(Path.Combine(paths.Root, "product-version.json"))))
            {
                version = versionDoc.RootElement.GetProperty("version").GetString() ?? "1.2.17";
            }

            lifecycleEpoch = BridgeLifecycleStore.BeginActive(paths.StateDir, Environment.ProcessId, version);
            SpawnGuardianWatcher();
            EnsureSupervisorRunning();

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

        private void SpawnGuardianWatcher()
        {
            try
            {
                var exe = Environment.ProcessPath;
                if (string.IsNullOrWhiteSpace(exe) || !File.Exists(exe)) return;
                var start = new ProcessStartInfo(exe)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    WorkingDirectory = paths.Root,
                };
                start.ArgumentList.Add(GuardianWatchFlag);
                start.ArgumentList.Add(Environment.ProcessId.ToString());
                _ = Process.Start(start);
            }
            catch (Exception err)
            {
                AppendGuardianLog(paths.StateDir, $"failed to spawn guardian watcher: {err.Message}");
            }
        }

        private void EnsureSupervisorRunning()
        {
            if (exiting) return;
            var now = DateTimeOffset.UtcNow;
            if (supervisor is not null)
            {
                if (!supervisor.HasExited)
                {
                    if ((now - supervisorStartedAt).TotalSeconds >= StableUptimeSeconds && supervisorRestartAttempt > 0)
                    {
                        supervisorRestartAttempt = 0;
                        nextSupervisorRestartAt = DateTimeOffset.MinValue;
                    }
                    return;
                }
                var uptimeSec = (now - supervisorStartedAt).TotalSeconds;
                var exitCode = 0;
                try { exitCode = supervisor.ExitCode; } catch { }
                supervisor.Dispose();
                supervisor = null;

                supervisorRestartAttempt = uptimeSec >= StableUptimeSeconds ? 1 : supervisorRestartAttempt + 1;
                var backoff = ComputeJitteredBackoffSeconds(supervisorRestartAttempt);
                nextSupervisorRestartAt = now.AddSeconds(backoff);
                AppendGuardianLog(paths.StateDir, $"module supervisor exited (code={exitCode}), restarting in {backoff:0.1}s (attempt={supervisorRestartAttempt})");
            }

            if (now < nextSupervisorRestartAt) return;

            try
            {
                supervisor = StartSupervisor();
                supervisorStartedAt = now;
            }
            catch (Exception err)
            {
                supervisorRestartAttempt++;
                var backoff = ComputeJitteredBackoffSeconds(supervisorRestartAttempt);
                nextSupervisorRestartAt = now.AddSeconds(backoff);
                AppendGuardianLog(paths.StateDir, $"failed to start module supervisor: {err.Message}, retry in {backoff:0.1}s");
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
            menu.Items.Add("OPL Link 远控", null, (_, _) => dashboard.ShowAtTray(BridgeTab.Link));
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
            EnsureSupervisorRunning();
            if (lifecycleEpoch > 0 && (DateTimeOffset.UtcNow - lastLifecycleHeartbeatAt).TotalSeconds >= 10.0)
            {
                lastLifecycleHeartbeatAt = DateTimeOffset.UtcNow;
                BridgeLifecycleStore.HeartbeatActive(paths.StateDir, Environment.ProcessId, lifecycleEpoch);
            }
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
            BridgeLifecycleStore.RecordStoppedByUser(paths.StateDir, lifecycleEpoch);
            try { _ = UnregisterApplicationRestart(); } catch { }
            pollTimer.Stop();
            actionTimer.Stop();
            trayIcon.Visible = false;
            taskbarReadout.Dispose();
            if (supervisor is not null && !supervisor.HasExited)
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
            supervisor?.Dispose();
            supervisor = null;
            base.ExitThreadCore();
        }
    }
}
