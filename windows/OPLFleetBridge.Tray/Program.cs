using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace OPLFleetBridge.Tray;

internal static class Program
{
    [STAThread]
    static void Main()
    {
        using var instance = new Mutex(true, @"Local\OPLFleetBridge.Tray", out var first);
        if (!first) return;
        ApplicationConfiguration.Initialize();
        using var tray = new BridgeTray();
        Application.Run(tray);
    }
}

internal sealed class BridgeTray : ApplicationContext
{
    private static readonly (string ID, string Title)[] Plugins =
    [
        ("pulse-fuel", "脉搏与燃料"),
        ("fleet-link", "手机远控"),
        ("gateway", "模型网关"),
        ("fleet-host", "算力宿主（WSL）"),
    ];

    private readonly string root;
    private readonly string config;
    private readonly NotifyIcon icon;
    private readonly Process supervisor;
    private readonly Dictionary<string, ToolStripMenuItem> toggles = new();

    public BridgeTray()
    {
        root = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_ROOT")
            ?? FindRoot(AppContext.BaseDirectory);
        config = Environment.GetEnvironmentVariable("OPL_FLEET_BRIDGE_MODULES")
            ?? Path.Combine(Environment.GetEnvironmentVariable("LOCALAPPDATA") ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                "OPLFleetBridge", "modules.json");
        config = Path.GetFullPath(config, root);
        Directory.CreateDirectory(Path.GetDirectoryName(config)!);

        var start = SupervisorStartInfo("--parent-stdin");
        start.RedirectStandardInput = true;
        supervisor = Process.Start(start) ?? throw new InvalidOperationException("无法启动 Fleet Bridge 服务");

        using var versionFile = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "product-version.json")));
        var version = versionFile.RootElement.GetProperty("version").GetString();
        var menu = new ContextMenuStrip();
        menu.Items.Add(new ToolStripMenuItem($"OPL Fleet Bridge v{version}") { Enabled = false });
        menu.Items.Add(new ToolStripSeparator());
        foreach (var (id, title) in Plugins)
        {
            var item = new ToolStripMenuItem(title);
            item.Click += (_, _) => SetModule(id, !item.Checked);
            toggles.Add(id, item);
            menu.Items.Add(item);
        }
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("插件配置目录", null, (_, _) => Process.Start(new ProcessStartInfo
        {
            FileName = Path.GetDirectoryName(config)!,
            UseShellExecute = true,
        }));
        menu.Items.Add("退出", null, (_, _) => ExitThread());
        menu.Opening += (_, _) => ReadToggles();

        icon = new NotifyIcon { Text = "OPL Fleet Bridge", Icon = SystemIcons.Application, ContextMenuStrip = menu, Visible = true };
    }

    private static string FindRoot(string start)
    {
        for (var dir = new DirectoryInfo(start); dir is not null; dir = dir.Parent)
            if (File.Exists(Path.Combine(dir.FullName, "scripts", "supervise-modules.mjs"))) return dir.FullName;
        throw new DirectoryNotFoundException("找不到 OPL Fleet Bridge 安装目录");
    }

    private ProcessStartInfo SupervisorStartInfo(string argument)
    {
        var start = new ProcessStartInfo(Environment.GetEnvironmentVariable("OPL_BRIDGE_NODE") ?? "node")
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            WorkingDirectory = root,
        };
        start.Environment["OPL_FLEET_BRIDGE_MODULES"] = config;
        start.ArgumentList.Add(Path.Combine(root, "scripts", "supervise-modules.mjs"));
        start.ArgumentList.Add(argument);
        return start;
    }

    private JsonObject ReadConfig()
    {
        if (File.Exists(config)) return JsonNode.Parse(File.ReadAllText(config))?.AsObject() ?? new JsonObject();

        var start = SupervisorStartInfo("--status");
        start.RedirectStandardOutput = true;
        using var status = Process.Start(start) ?? throw new InvalidOperationException("无法读取 Fleet Bridge 插件默认值");
        var json = JsonNode.Parse(status.StandardOutput.ReadToEnd());
        if (json?["enabled"] is JsonObject enabled) return enabled;
        throw new InvalidOperationException("无法读取 Fleet Bridge 插件默认值");
    }

    private void ReadToggles()
    {
        try
        {
            var settings = ReadConfig();
            foreach (var (id, item) in toggles)
                item.Checked = settings[id] is JsonValue value && value.TryGetValue<bool>(out var enabled) ? enabled : true;
        }
        catch (Exception error) when (error is IOException or JsonException or InvalidOperationException)
        {
            icon.ShowBalloonTip(3000, "插件配置读取失败", error.Message, ToolTipIcon.Warning);
        }
    }

    private void SetModule(string id, bool enabled)
    {
        var staging = config + ".tmp";
        try
        {
            var settings = ReadConfig();
            settings[id] = enabled;
            File.WriteAllText(staging, settings.ToJsonString(new JsonSerializerOptions { WriteIndented = true }));
            File.Move(staging, config, overwrite: true);
            ReadToggles();
        }
        catch (Exception error) when (error is IOException or JsonException or InvalidOperationException)
        {
            icon.ShowBalloonTip(3000, "插件配置保存失败", error.Message, ToolTipIcon.Error);
        }
    }

    protected override void ExitThreadCore()
    {
        icon.Visible = false;
        if (!supervisor.HasExited)
        {
            try
            {
                supervisor.StandardInput.WriteLine("quit");
                supervisor.StandardInput.Close();
                if (!supervisor.WaitForExit(12000)) supervisor.Kill(entireProcessTree: true);
            }
            catch (InvalidOperationException) { }
            catch (IOException) { }
        }
        icon.Dispose();
        supervisor.Dispose();
        base.ExitThreadCore();
    }
}
