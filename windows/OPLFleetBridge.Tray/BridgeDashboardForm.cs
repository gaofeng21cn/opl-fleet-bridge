using System.Diagnostics;
using System.Drawing.Drawing2D;
using System.Globalization;
using System.Text.Json;
using OPLFleetAgent.Core;
using OPLFleetAgent.WindowsApp;
using QRCoder;

namespace OPLFleetBridge.Tray;

internal sealed class BridgeDashboardForm : RoundedPopupForm
{
    private const int FormWidth = 480;
    private const int FormHeight = 588;
    private const int WindowMargin = 12;

    private static readonly Color Bg = Color.White;
    private static readonly Color SurfaceMuted = Color.FromArgb(245, 247, 250);
    private static readonly Color Primary = Color.FromArgb(24, 26, 32);
    private static readonly Color Secondary = Color.FromArgb(110, 115, 126);
    private static readonly Color Tertiary = Color.FromArgb(156, 162, 174);
    private static readonly Color BorderColor = Color.FromArgb(226, 229, 236);
    private static readonly Color Accent = Color.FromArgb(3, 105, 161);
    private static readonly Color Success = Color.FromArgb(52, 199, 89);
    private static readonly Color Warning = Color.FromArgb(255, 149, 0);
    private static readonly Color Danger = Color.FromArgb(255, 59, 48);
    private static readonly Color InputAccent = Color.FromArgb(0, 122, 255);
    private static readonly Color CacheAccent = Color.FromArgb(13, 148, 136);
    private static readonly Color OutputAccent = Color.FromArgb(245, 158, 11);
    private static readonly Color ReasoningAccent = Color.FromArgb(168, 85, 247);

    private readonly Image applicationImage;
    private readonly ToolTip toolTip = new();
    private readonly StatusDotControl headerDot = new(Success, 7);
    private readonly Label headerSubtitle = LabelText(8.75f, Secondary);
    private readonly Label footerStatus = LabelText(8.5f, Secondary);

    private readonly Dictionary<BridgeTab, TabPillButton> tabButtons = new();
    private readonly Panel contentHost = new()
    {
        Dock = DockStyle.Fill,
        BackColor = Bg,
        AutoScroll = true,
        Padding = new Padding(14, 10, 14, 10),
    };

    private readonly Panel fuelPanel = SectionPanel();
    private readonly Panel linkPanel = SectionPanel();
    private readonly Panel gatewayPanel = SectionPanel();
    private readonly Panel fleetPanel = SectionPanel();
    private readonly Panel pluginsPanel = SectionPanel();

    // Fuel controls
    private readonly MetricWindowSelector windowSelector = new();
    private readonly HeroMetricsControl heroMetrics = new();
    private readonly Label inputRate = MetricLabel();
    private readonly Label cacheRate = MetricLabel();
    private readonly Label outputRate = MetricLabel();
    private readonly Label reasoningRate = MetricLabel();
    private readonly Label sessionSummary = LabelText(8.75f, Secondary);
    private readonly Label cacheRatioSummary = LabelText(8.75f, Secondary);
    private readonly Label fuelGatewayBanner = LabelText(8.75f, Secondary);
    private readonly ToggleSwitch readoutToggle = new();

    // Link controls
    private readonly StatusDotControl linkDot = new(Tertiary, 7);
    private readonly Label linkStatusLabel = LabelText(9.5f, Primary, FontStyle.Bold);
    private readonly Label linkAccountLabel = LabelText(8.5f, Secondary);
    private readonly Button linkToggleBtn = PrimaryButton("开启手机访问");
    private readonly Button linkReconnectBtn = SecondaryButton("重连");
    private readonly Button linkPairBtn = SecondaryButton("生成扫码连接");
    private readonly Panel pairingBox = CardPanel();
    private readonly PictureBox qrPicture = new()
    {
        Size = new Size(124, 124),
        SizeMode = PictureBoxSizeMode.Zoom,
        BackColor = Color.White,
    };
    private readonly Label pairingCountdown = LabelText(8.5f, Primary, FontStyle.Bold);
    private readonly Label pairingFingerprint = LabelText(8f, Secondary);
    private readonly Button pairingCopyBtn = SecondaryButton("复制链接");
    private readonly Label crossdeskStatusLabel = LabelText(8.75f, Primary, FontStyle.Bold);
    private readonly Label crossdeskDetailLabel = LabelText(8f, Secondary);
    private readonly Button crossdeskActionBtn = SecondaryButton("开启远程桌面");
    private readonly FlowLayoutPanel harnessesList = VerticalList();
    private readonly FlowLayoutPanel devicesList = VerticalList();
    private readonly Label devicesEmptyLabel = LabelText(8.5f, Tertiary, text: "尚未连接手机或平板，点击上方“生成扫码连接”在 OPL Link App 中扫码。");

    // Gateway controls
    private readonly StatusDotControl gatewayDot = new(Tertiary, 7);
    private readonly Label gatewayStatusLabel = LabelText(9.5f, Primary, FontStyle.Bold);
    private readonly Label gatewayAccountLabel = LabelText(8.5f, Secondary);
    private readonly Label gatewayBalanceLabel = LabelText(13f, Primary, FontStyle.Bold, "Segoe UI Semibold");
    private readonly Label gatewayTargetsLabel = LabelText(8.5f, Secondary);
    private readonly Label gatewayErrorLabel = LabelText(8.5f, Danger);
    private readonly Button gatewaySyncBtn = PrimaryButton("立即同步");
    private readonly Button gatewayOpenBtn = SecondaryButton("打开账号与密钥设置");

    // Fleet controls
    private readonly StatusDotControl fleetDot = new(Tertiary, 7);
    private readonly Label fleetStatusLabel = LabelText(9.5f, Primary, FontStyle.Bold);
    private readonly Label fleetSummaryLabel = LabelText(8.5f, Secondary);
    private readonly ToggleSwitch fleetModuleToggle = new();
    private readonly FlowLayoutPanel fleetNodesList = VerticalList();

    // Plugins & Footer
    private readonly Dictionary<string, ToggleSwitch> moduleToggles = new(StringComparer.OrdinalIgnoreCase);
    private readonly ToggleSwitch startupToggle = new();

    private readonly float layoutScale;
    private BridgeViewState? lastState;
    private BridgeTab activeTab = BridgeTab.Fuel;
    private bool suppressEvents;
    private bool allowClose;
    private string? lastRenderedPairingUrl;

    public BridgeDashboardForm(string version)
    {
        Text = "OPL Fleet Bridge";
        AccessibleName = "OPL Fleet Bridge";
        BackColor = Bg;
        ForeColor = Primary;
        Font = new Font(UiFonts.UiTextFamily, 9f);
        ClientSize = new Size(FormWidth, FormHeight);
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        KeyPreview = true;

        using var iconStream = typeof(BridgeDashboardForm).Assembly.GetManifestResourceStream(
            "OPLFleetAgent.AppIcon.png") ?? throw new InvalidOperationException("App icon resource is missing.");
        using var srcImg = Image.FromStream(iconStream);
        applicationImage = new Bitmap(srcImg);
        Icon = AppIcons.CreateWindowIcon();

        var root = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 1,
            RowCount = 7,
            BackColor = Bg,
            Margin = Padding.Empty,
        };
        root.RowStyles.Add(new RowStyle(SizeType.Absolute, 68));
        root.RowStyles.Add(new RowStyle(SizeType.Absolute, 1));
        root.RowStyles.Add(new RowStyle(SizeType.Absolute, 48));
        root.RowStyles.Add(new RowStyle(SizeType.Absolute, 1));
        root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        root.RowStyles.Add(new RowStyle(SizeType.Absolute, 1));
        root.RowStyles.Add(new RowStyle(SizeType.Absolute, 46));
        Controls.Add(root);

        root.Controls.Add(BuildHeader(version), 0, 0);
        root.Controls.Add(Separator(), 0, 1);
        root.Controls.Add(BuildTabBar(), 0, 2);
        root.Controls.Add(Separator(), 0, 3);
        root.Controls.Add(BuildBody(), 0, 4);
        root.Controls.Add(Separator(), 0, 5);
        root.Controls.Add(BuildFooter(), 0, 6);

        FormClosing += (_, args) =>
        {
            if (!allowClose && args.CloseReason == CloseReason.UserClosing)
            {
                args.Cancel = true;
                HideToTray();
            }
        };
        KeyDown += (_, args) =>
        {
            if (args.KeyCode == Keys.Escape)
            {
                HideToTray();
                args.Handled = true;
            }
        };

        _ = Handle;
        SelectTab(BridgeTab.Fuel);
        var workingArea = Screen.FromPoint(Cursor.Position).WorkingArea;
        layoutScale = ApplyInitialDpiScale(CalculateScale(workingArea.Size, DeviceDpi / 96f));
    }

    public event EventHandler? RefreshRequested;
    public event Action<string, bool>? ModuleToggleRequested;
    public event Action<string, Dictionary<string, object?>>? LinkActionRequested;
    public event Action<string>? GatewayActionRequested;
    public event Action<bool>? TaskbarReadoutChanged;
    public event Action<bool>? StartupChanged;
    public event Action? OpenOplAppRequested;
    public event Action? OpenConfigDirectoryRequested;
    public event Action? ExitRequested;

    public void SelectTab(BridgeTab tab)
    {
        activeTab = tab;
        fuelPanel.Visible = tab == BridgeTab.Fuel;
        linkPanel.Visible = tab == BridgeTab.Link;
        gatewayPanel.Visible = tab == BridgeTab.Gateway;
        fleetPanel.Visible = tab == BridgeTab.Fleet;
        pluginsPanel.Visible = tab == BridgeTab.Plugins;
        foreach (var (id, button) in tabButtons)
        {
            var selected = id == tab;
            button.Selected = selected;
            button.Invalidate();
        }
    }

    public void ShowAtTray(BridgeTab? tab = null)
    {
        if (tab.HasValue)
        {
            SelectTab(tab.Value);
        }
        WindowState = FormWindowState.Normal;
        if (!Visible)
        {
            Show();
        }
        var workingArea = Screen.FromPoint(Cursor.Position).WorkingArea;
        Location = new Point(
            Math.Max(workingArea.Left + WindowMargin, workingArea.Right - Width - WindowMargin),
            Math.Max(workingArea.Top + WindowMargin, workingArea.Bottom - Height - WindowMargin));
        BringToFront();
        Activate();
    }

    public void CloseForExit()
    {
        allowClose = true;
        Close();
    }

    public void UpdateState(BridgeViewState state)
    {
        lastState = state;
        suppressEvents = true;
        try
        {
            UpdateFuelView(state);
            UpdateLinkView(state);
            UpdateGatewayView(state);
            UpdateFleetView(state);
            UpdatePluginsView(state);
            startupToggle.Checked = state.StartupEnabled;

            var linkReady = state.Link?.RemoteEnabled == true &&
                string.Equals(state.Link.Relay?.Status, "ready", StringComparison.OrdinalIgnoreCase);
            var activePlugins = state.EnabledModules.Count(kv => kv.Value);
            var rateText = state.Usage.Status == CollectionStatus.Ready
                ? $"{FormatDetailed(state.Usage.OneMinute.TokensPerSecond)} t/s"
                : "待命中";
            headerDot.DotColor = linkReady ? Accent : state.Usage.Status == CollectionStatus.Ready ? Accent : Warning;
            headerSubtitle.Text = linkReady
                ? $"OPL Link 在线 · {rateText} · {activePlugins} 项模块开启"
                : $"{rateText} · {activePlugins} 项模块开启";
            footerStatus.Text = string.IsNullOrWhiteSpace(state.ActionError)
                ? $"v{state.Version} · {(state.Gateway?.SignedIn == true ? state.Gateway.Email ?? "Gateway 已登录" : "本地工作台")}"
                : state.ActionError;
            footerStatus.ForeColor = string.IsNullOrWhiteSpace(state.ActionError) ? Secondary : Danger;
        }
        finally
        {
            suppressEvents = false;
        }
    }

    protected override void OnDeactivate(EventArgs eventArgs)
    {
        base.OnDeactivate(eventArgs);
        if (!allowClose && Visible)
        {
            HideToTray();
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            applicationImage.Dispose();
            qrPicture.Image?.Dispose();
            toolTip.Dispose();
        }
        base.Dispose(disposing);
    }

    private void HideToTray()
    {
        Hide();
        WindowState = FormWindowState.Normal;
    }

    private int S(int logical) => (int)Math.Round(logical * layoutScale, MidpointRounding.AwayFromZero);
    private Size SSize(int width, int height) => new(S(width), S(height));
    private Padding SPad(int left, int top, int right, int bottom) => new(S(left), S(top), S(right), S(bottom));

    private static float CalculateScale(Size workingArea, float nativeScale)
    {
        var availW = Math.Max(1, workingArea.Width - (WindowMargin * 2));
        var availH = Math.Max(1, workingArea.Height - (WindowMargin * 2));
        return Math.Max(0.5f, Math.Min(nativeScale, Math.Min(availW / (float)FormWidth, availH / (float)FormHeight)));
    }

    private Control BuildHeader(string version)
    {
        var header = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 3,
            BackColor = Bg,
            Padding = new Padding(14, 8, 10, 8),
            Margin = Padding.Empty,
        };
        header.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 42));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        header.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 120));

        var logo = new AppLogoControl(applicationImage) { Anchor = AnchorStyles.Left, Margin = Padding.Empty };
        header.Controls.Add(logo, 0, 0);

        var titles = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            RowCount = 2,
            ColumnCount = 1,
            BackColor = Bg,
            Margin = Padding.Empty,
            Padding = Padding.Empty,
        };
        titles.RowStyles.Add(new RowStyle(SizeType.Absolute, 26));
        titles.RowStyles.Add(new RowStyle(SizeType.Absolute, 24));
        var title = LabelText(10f, Primary, FontStyle.Bold, "Segoe UI Semibold", $"OPL Fleet Bridge");
        title.Dock = DockStyle.Fill;
        title.AutoSize = false;
        title.TextAlign = ContentAlignment.BottomLeft;
        titles.Controls.Add(title, 0, 0);

        var subRow = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 2,
            BackColor = Bg,
            Margin = Padding.Empty,
            Padding = Padding.Empty,
        };
        subRow.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 12));
        subRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        headerDot.Anchor = AnchorStyles.Left;
        headerSubtitle.Font = new Font(UiFonts.UiTextFamily, 8.25f);
        headerSubtitle.Dock = DockStyle.Fill;
        headerSubtitle.AutoSize = false;
        headerSubtitle.TextAlign = ContentAlignment.MiddleLeft;
        headerSubtitle.AutoEllipsis = true;
        subRow.Controls.Add(headerDot, 0, 0);
        subRow.Controls.Add(headerSubtitle, 1, 0);
        titles.Controls.Add(subRow, 0, 1);
        header.Controls.Add(titles, 1, 0);

        var actions = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill,
            FlowDirection = FlowDirection.LeftToRight,
            WrapContents = false,
            BackColor = Bg,
            Margin = new Padding(0, 4, 0, 0),
        };
        var refreshBtn = HeaderIcon("\uE72C", "立即刷新");
        refreshBtn.Click += (_, _) => RefreshRequested?.Invoke(this, EventArgs.Empty);
        var pluginsBtn = HeaderIcon("\uE713", "插件中心");
        pluginsBtn.Click += (_, _) => SelectTab(activeTab == BridgeTab.Plugins ? BridgeTab.Fuel : BridgeTab.Plugins);
        var openAppBtn = HeaderIcon("\uE8A7", "打开 One Person Lab");
        openAppBtn.Click += (_, _) => OpenOplAppRequested?.Invoke();
        var hideBtn = HeaderIcon("\uE921", "收起到托盘");
        hideBtn.Click += (_, _) => HideToTray();

        toolTip.SetToolTip(refreshBtn, "立即刷新状态");
        toolTip.SetToolTip(pluginsBtn, "插件中心与模块开关");
        toolTip.SetToolTip(openAppBtn, "打开 One Person Lab");
        toolTip.SetToolTip(hideBtn, "收起到托盘 (Esc)");

        actions.Controls.Add(refreshBtn);
        actions.Controls.Add(pluginsBtn);
        actions.Controls.Add(openAppBtn);
        actions.Controls.Add(hideBtn);
        header.Controls.Add(actions, 2, 0);

        EnableWindowDrag(header);
        EnableWindowDrag(logo);
        EnableWindowDrag(titles);
        EnableWindowDrag(title);
        EnableWindowDrag(subRow);
        EnableWindowDrag(headerSubtitle);
        return header;
    }

    private Control BuildTabBar()
    {
        var barWrap = new Panel
        {
            Dock = DockStyle.Fill,
            BackColor = Bg,
            Padding = new Padding(14, 6, 14, 6),
        };
        var pill = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 5,
            RowCount = 1,
            BackColor = SurfaceMuted,
            Padding = new Padding(3),
            Margin = Padding.Empty,
        };
        var defs = new (BridgeTab Tab, string Title)[]
        {
            (BridgeTab.Fuel, "脉搏燃料"),
            (BridgeTab.Link, "OPL Link"),
            (BridgeTab.Gateway, "模型网关"),
            (BridgeTab.Fleet, "多机舰队"),
            (BridgeTab.Plugins, "插件中心"),
        };
        for (var i = 0; i < defs.Length; i++)
        {
            pill.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 20));
            var (tab, label) = defs[i];
            var btn = new TabPillButton(label)
            {
                Dock = DockStyle.Fill,
            };
            btn.Click += (_, _) => SelectTab(tab);
            tabButtons[tab] = btn;
            pill.Controls.Add(btn, i, 0);
        }
        barWrap.Controls.Add(pill);
        return barWrap;
    }

    private Control BuildBody()
    {
        BuildFuelTab();
        BuildLinkTab();
        BuildGatewayTab();
        BuildFleetTab();
        BuildPluginsTab();
        contentHost.Controls.Add(fuelPanel);
        contentHost.Controls.Add(linkPanel);
        contentHost.Controls.Add(gatewayPanel);
        contentHost.Controls.Add(fleetPanel);
        contentHost.Controls.Add(pluginsPanel);
        return contentHost;
    }

    private void BuildFuelTab()
    {
        windowSelector.Dock = DockStyle.Top;
        windowSelector.SelectedSecondsChanged += seconds =>
        {
            windowSelector.SelectedSeconds = seconds;
            if (lastState is not null) UpdateFuelView(lastState);
        };

        var heroBox = new Panel { Dock = DockStyle.Top, Height = 68, BackColor = Bg, Padding = new Padding(0, 8, 0, 4) };
        heroMetrics.Dock = DockStyle.Fill;
        heroBox.Controls.Add(heroMetrics);

        var metrics = new TableLayoutPanel
        {
            Dock = DockStyle.Top,
            Height = 64,
            ColumnCount = 4,
            BackColor = Bg,
            Padding = new Padding(0, 6, 0, 6),
        };
        for (var i = 0; i < 4; i++) metrics.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 25));
        metrics.Controls.Add(MetricColumn("输入", inputRate, InputAccent), 0, 0);
        metrics.Controls.Add(MetricColumn("缓存", cacheRate, CacheAccent), 1, 0);
        metrics.Controls.Add(MetricColumn("输出", outputRate, OutputAccent), 2, 0);
        metrics.Controls.Add(MetricColumn("推理", reasoningRate, ReasoningAccent), 3, 0);

        var summaryRow = new TableLayoutPanel
        {
            Dock = DockStyle.Top,
            Height = 28,
            ColumnCount = 2,
            BackColor = Bg,
        };
        summaryRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 55));
        summaryRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 45));
        sessionSummary.Anchor = AnchorStyles.Left;
        cacheRatioSummary.Anchor = AnchorStyles.Right;
        summaryRow.Controls.Add(sessionSummary, 0, 0);
        summaryRow.Controls.Add(cacheRatioSummary, 1, 0);

        var readoutCard = CardPanel();
        readoutCard.Height = 48;
        readoutCard.Padding = new Padding(12, 8, 12, 8);
        var readoutRow = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, BackColor = SurfaceMuted };
        readoutRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        readoutRow.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 48));
        var readoutLabel = LabelText(9f, Primary, text: "任务栏常驻速率读数 (t/s)");
        readoutLabel.Anchor = AnchorStyles.Left;
        readoutToggle.Anchor = AnchorStyles.Right;
        readoutToggle.CheckedChanged += (_, _) =>
        {
            if (!suppressEvents) TaskbarReadoutChanged?.Invoke(readoutToggle.Checked);
        };
        readoutRow.Controls.Add(readoutLabel, 0, 0);
        readoutRow.Controls.Add(readoutToggle, 1, 0);
        readoutCard.Controls.Add(readoutRow);

        var gatewayBannerCard = CardPanel();
        gatewayBannerCard.Height = 46;
        gatewayBannerCard.Padding = new Padding(12, 8, 12, 8);
        fuelGatewayBanner.Dock = DockStyle.Fill;
        fuelGatewayBanner.AutoSize = false;
        fuelGatewayBanner.TextAlign = ContentAlignment.MiddleLeft;
        fuelGatewayBanner.AutoEllipsis = true;
        gatewayBannerCard.Controls.Add(fuelGatewayBanner);

        // WinForms Dock=Top adds bottom-to-top, so add in reverse visual order.
        fuelPanel.Controls.Add(gatewayBannerCard);
        fuelPanel.Controls.Add(Spacer(8));
        fuelPanel.Controls.Add(readoutCard);
        fuelPanel.Controls.Add(Spacer(8));
        fuelPanel.Controls.Add(summaryRow);
        fuelPanel.Controls.Add(metrics);
        fuelPanel.Controls.Add(heroBox);
        fuelPanel.Controls.Add(windowSelector);
    }

    private void BuildLinkTab()
    {
        var hero = CardPanel();
        hero.Height = 118;
        var heroLayout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 3, ColumnCount = 1, BackColor = SurfaceMuted };
        heroLayout.RowStyles.Add(new RowStyle(SizeType.Absolute, 26));
        heroLayout.RowStyles.Add(new RowStyle(SizeType.Absolute, 22));
        heroLayout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));

        var statusRow = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, BackColor = SurfaceMuted };
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 14));
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        linkDot.Anchor = AnchorStyles.Left;
        linkStatusLabel.Dock = DockStyle.Fill;
        linkStatusLabel.AutoSize = false;
        linkStatusLabel.TextAlign = ContentAlignment.MiddleLeft;
        linkStatusLabel.AutoEllipsis = true;
        statusRow.Controls.Add(linkDot, 0, 0);
        statusRow.Controls.Add(linkStatusLabel, 1, 0);
        heroLayout.Controls.Add(statusRow, 0, 0);

        linkAccountLabel.Dock = DockStyle.Fill;
        linkAccountLabel.AutoSize = false;
        linkAccountLabel.TextAlign = ContentAlignment.MiddleLeft;
        linkAccountLabel.AutoEllipsis = true;
        heroLayout.Controls.Add(linkAccountLabel, 0, 1);

        var btnRow = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill,
            FlowDirection = FlowDirection.LeftToRight,
            WrapContents = false,
            BackColor = SurfaceMuted,
            Margin = new Padding(0, 4, 0, 0),
            Padding = Padding.Empty,
        };
        linkToggleBtn.Click += (_, _) =>
        {
            var isEnabled = lastState?.Link?.RemoteEnabled == true;
            var moduleEnabled = lastState?.EnabledModules.GetValueOrDefault("fleet-link", true) ?? true;
            if (!moduleEnabled)
            {
                ModuleToggleRequested?.Invoke("fleet-link", true);
                return;
            }
            LinkActionRequested?.Invoke(isEnabled ? "disable_remote" : "enable_remote", new());
        };
        linkReconnectBtn.Click += (_, _) => LinkActionRequested?.Invoke("reconnect_remote", new());
        linkPairBtn.Click += (_, _) => LinkActionRequested?.Invoke("pair", new());
        btnRow.Controls.Add(linkToggleBtn);
        btnRow.Controls.Add(linkReconnectBtn);
        btnRow.Controls.Add(linkPairBtn);
        heroLayout.Controls.Add(btnRow, 0, 2);
        hero.Controls.Add(heroLayout);

        pairingBox.Height = 156;
        pairingBox.Visible = false;
        var pairGrid = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, BackColor = SurfaceMuted };
        pairGrid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 134));
        pairGrid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        pairGrid.Controls.Add(qrPicture, 0, 0);

        var pairMeta = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, BackColor = SurfaceMuted, Padding = new Padding(6, 4, 0, 0) };
        var pairTitle = LabelText(8.75f, Primary, FontStyle.Bold, text: "用 OPL Link 客户端扫码连接");
        pairingCopyBtn.Click += (_, _) =>
        {
            var url = lastState?.Pairing?.PairingUrl;
            if (!string.IsNullOrEmpty(url))
            {
                Clipboard.SetText(url);
                pairingCopyBtn.Text = "已复制";
            }
        };
        pairMeta.Controls.Add(pairTitle);
        pairMeta.Controls.Add(pairingCountdown);
        pairMeta.Controls.Add(pairingFingerprint);
        pairMeta.Controls.Add(pairingCopyBtn);
        pairGrid.Controls.Add(pairMeta, 1, 0);
        pairingBox.Controls.Add(pairGrid);

        var desktopCard = CardPanel();
        desktopCard.Height = 62;
        var desktopGrid = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 2, BackColor = SurfaceMuted };
        desktopGrid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        desktopGrid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 96));
        desktopGrid.RowStyles.Add(new RowStyle(SizeType.Absolute, 22));
        desktopGrid.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        crossdeskStatusLabel.Dock = DockStyle.Fill;
        crossdeskStatusLabel.AutoSize = false;
        crossdeskStatusLabel.TextAlign = ContentAlignment.MiddleLeft;
        crossdeskStatusLabel.AutoEllipsis = true;
        crossdeskDetailLabel.Dock = DockStyle.Fill;
        crossdeskDetailLabel.AutoSize = false;
        crossdeskDetailLabel.TextAlign = ContentAlignment.MiddleLeft;
        crossdeskDetailLabel.AutoEllipsis = true;
        crossdeskActionBtn.Anchor = AnchorStyles.Right;
        crossdeskActionBtn.MinimumSize = new Size(88, 28);
        crossdeskActionBtn.Margin = Padding.Empty;
        crossdeskActionBtn.Click += (_, _) =>
        {
            var cd = lastState?.Link?.Desktop?.CrossDesk;
            var installing = cd?.InstallState is "downloading" or "verifying";
            var running = cd?.Running == true && !cd.UnattendedService && !cd.LegacyPreserved;
            LinkActionRequested?.Invoke((installing || running) ? "disable_crossdesk" : "enable_crossdesk", new());
        };
        desktopGrid.Controls.Add(crossdeskStatusLabel, 0, 0);
        desktopGrid.Controls.Add(crossdeskDetailLabel, 0, 1);
        desktopGrid.Controls.Add(crossdeskActionBtn, 1, 0);
        desktopGrid.SetRowSpan(crossdeskActionBtn, 2);
        desktopCard.Controls.Add(desktopGrid);

        var harnessesHeader = SectionCaption("可远程控制的 AI 工具");
        var devicesHeader = SectionCaption("已配对手机与平板");
        devicesEmptyLabel.Dock = DockStyle.Top;
        devicesEmptyLabel.Padding = new Padding(2, 4, 2, 6);
        devicesEmptyLabel.MaximumSize = new Size(FormWidth - 46, 0);

        linkPanel.Controls.Add(devicesEmptyLabel);
        linkPanel.Controls.Add(devicesList);
        linkPanel.Controls.Add(devicesHeader);
        linkPanel.Controls.Add(Spacer(6));
        linkPanel.Controls.Add(harnessesList);
        linkPanel.Controls.Add(harnessesHeader);
        linkPanel.Controls.Add(Spacer(6));
        linkPanel.Controls.Add(desktopCard);
        linkPanel.Controls.Add(Spacer(6));
        linkPanel.Controls.Add(pairingBox);
        linkPanel.Controls.Add(Spacer(6));
        linkPanel.Controls.Add(hero);
    }

    private void BuildGatewayTab()
    {
        var hero = CardPanel();
        hero.Height = 166;
        var layout = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 5, BackColor = SurfaceMuted };
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 26));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 22));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 32));
        layout.RowStyles.Add(new RowStyle(SizeType.Absolute, 22));
        layout.RowStyles.Add(new RowStyle(SizeType.Percent, 100));

        var statusRow = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, BackColor = SurfaceMuted };
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 14));
        statusRow.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        gatewayDot.Anchor = AnchorStyles.Left;
        gatewayStatusLabel.Dock = DockStyle.Fill;
        gatewayStatusLabel.AutoSize = false;
        gatewayStatusLabel.TextAlign = ContentAlignment.MiddleLeft;
        gatewayStatusLabel.AutoEllipsis = true;
        statusRow.Controls.Add(gatewayDot, 0, 0);
        statusRow.Controls.Add(gatewayStatusLabel, 1, 0);
        layout.Controls.Add(statusRow, 0, 0);

        gatewayAccountLabel.Dock = DockStyle.Fill;
        gatewayAccountLabel.AutoSize = false;
        gatewayAccountLabel.TextAlign = ContentAlignment.MiddleLeft;
        gatewayAccountLabel.AutoEllipsis = true;
        gatewayBalanceLabel.Dock = DockStyle.Fill;
        gatewayBalanceLabel.AutoSize = false;
        gatewayBalanceLabel.TextAlign = ContentAlignment.MiddleLeft;
        gatewayBalanceLabel.AutoEllipsis = true;
        gatewayTargetsLabel.Dock = DockStyle.Fill;
        gatewayTargetsLabel.AutoSize = false;
        gatewayTargetsLabel.TextAlign = ContentAlignment.MiddleLeft;
        gatewayTargetsLabel.AutoEllipsis = true;
        layout.Controls.Add(gatewayAccountLabel, 0, 1);
        layout.Controls.Add(gatewayBalanceLabel, 0, 2);
        layout.Controls.Add(gatewayTargetsLabel, 0, 3);

        var actions = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.LeftToRight, WrapContents = false, BackColor = SurfaceMuted };
        gatewaySyncBtn.Click += (_, _) => GatewayActionRequested?.Invoke("sync");
        gatewayOpenBtn.Click += (_, _) => OpenOplAppRequested?.Invoke();
        actions.Controls.Add(gatewaySyncBtn);
        actions.Controls.Add(gatewayOpenBtn);
        layout.Controls.Add(actions, 0, 4);
        hero.Controls.Add(layout);

        gatewayErrorLabel.Dock = DockStyle.Top;
        gatewayErrorLabel.MaximumSize = new Size(FormWidth - 46, 0);
        gatewayErrorLabel.Visible = false;

        var tip = LabelText(8.5f, Secondary, text: "说明：Windows 版通过 OPL-Linux 受管环境复用同一个 OPL Gateway 账号与配额，免去在宿主机额外维护 Python 环境。");
        tip.Dock = DockStyle.Top;
        tip.MaximumSize = new Size(FormWidth - 46, 0);
        tip.Padding = new Padding(0, 8, 0, 0);

        gatewayPanel.Controls.Add(tip);
        gatewayPanel.Controls.Add(gatewayErrorLabel);
        gatewayPanel.Controls.Add(hero);
    }

    private void BuildFleetTab()
    {
        var hero = CardPanel();
        hero.Height = 88;
        var row = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 2, BackColor = SurfaceMuted };
        row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        row.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 52));
        row.RowStyles.Add(new RowStyle(SizeType.Absolute, 28));
        row.RowStyles.Add(new RowStyle(SizeType.Percent, 100));

        var head = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, BackColor = SurfaceMuted };
        head.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 14));
        head.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        fleetDot.Anchor = AnchorStyles.Left;
        fleetStatusLabel.Dock = DockStyle.Fill;
        fleetStatusLabel.AutoSize = false;
        fleetStatusLabel.TextAlign = ContentAlignment.MiddleLeft;
        fleetStatusLabel.AutoEllipsis = true;
        head.Controls.Add(fleetDot, 0, 0);
        head.Controls.Add(fleetStatusLabel, 1, 0);
        row.Controls.Add(head, 0, 0);

        fleetModuleToggle.Anchor = AnchorStyles.Right;
        fleetModuleToggle.CheckedChanged += (_, _) =>
        {
            if (!suppressEvents) ModuleToggleRequested?.Invoke("fleet-host", fleetModuleToggle.Checked);
        };
        row.Controls.Add(fleetModuleToggle, 1, 0);
        fleetSummaryLabel.Anchor = AnchorStyles.Left;
        fleetSummaryLabel.MaximumSize = new Size(FormWidth - 68, 0);
        row.Controls.Add(fleetSummaryLabel, 0, 1);
        row.SetColumnSpan(fleetSummaryLabel, 2);
        hero.Controls.Add(row);

        var nodesTitle = SectionCaption("舰队节点与算力状态");
        fleetPanel.Controls.Add(fleetNodesList);
        fleetPanel.Controls.Add(nodesTitle);
        fleetPanel.Controls.Add(Spacer(8));
        fleetPanel.Controls.Add(hero);
    }

    private void BuildPluginsTab()
    {
        var defs = new (string Id, string Title, string Desc)[]
        {
            ("pulse-fuel", "脉搏与燃料", "实时统计 Windows 与 OPL-Linux 双端 Token 吞吐及缓存命中"),
            ("fleet-link", "OPL Link 远控", "通过端到端加密通道连接手机、平板或网页端 OPL Link 遥控 Codex 与 AGY"),
            ("gateway", "模型网关 (OPL Gateway)", "同步账号状态、余额与工具默认路由配置"),
            ("fleet-host", "算力宿主 (WSL2 Daemon)", "按需接入 OPL Fleet 多机算力调度网络（普通单机可按需开关）"),
        };

        for (var i = defs.Length - 1; i >= 0; i--)
        {
            var (id, title, desc) = defs[i];
            var card = CardPanel();
            card.Height = 74;
            var grid = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 2, BackColor = SurfaceMuted };
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 52));
            grid.RowStyles.Add(new RowStyle(SizeType.Absolute, 24));
            grid.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            var titleLbl = LabelText(9.25f, Primary, FontStyle.Bold, text: title);
            var descLbl = LabelText(8f, Secondary, text: desc);
            descLbl.MaximumSize = new Size(FormWidth - 116, 0);
            var toggle = new ToggleSwitch { Anchor = AnchorStyles.Right };
            toggle.CheckedChanged += (_, _) =>
            {
                if (!suppressEvents) ModuleToggleRequested?.Invoke(id, toggle.Checked);
            };
            moduleToggles[id] = toggle;
            grid.Controls.Add(titleLbl, 0, 0);
            grid.Controls.Add(toggle, 1, 0);
            grid.SetRowSpan(toggle, 2);
            grid.Controls.Add(descLbl, 0, 1);
            card.Controls.Add(grid);
            pluginsPanel.Controls.Add(card);
            pluginsPanel.Controls.Add(Spacer(6));
        }

        var heading = SectionCaption("插件管理中心（开关即时生效并写入 modules.json）");
        pluginsPanel.Controls.Add(heading);
    }

    private Control BuildFooter()
    {
        var footer = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 5,
            BackColor = Bg,
            Padding = new Padding(14, 6, 10, 6),
            Margin = Padding.Empty,
        };
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 52));
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 30));
        footer.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 30));

        footerStatus.Dock = DockStyle.Fill;
        footerStatus.TextAlign = ContentAlignment.MiddleLeft;
        footerStatus.AutoEllipsis = true;
        footer.Controls.Add(footerStatus, 0, 0);

        var startupLbl = LabelText(8.75f, Primary, text: "开机自启");
        startupLbl.Anchor = AnchorStyles.Right;
        startupLbl.Margin = new Padding(4, 0, 6, 0);
        footer.Controls.Add(startupLbl, 1, 0);

        startupToggle.Anchor = AnchorStyles.Left;
        startupToggle.CheckedChanged += (_, _) =>
        {
            if (!suppressEvents) StartupChanged?.Invoke(startupToggle.Checked);
        };
        footer.Controls.Add(startupToggle, 2, 0);

        var folderBtn = HeaderIcon("\uE8B7", "打开配置目录");
        folderBtn.Click += (_, _) => OpenConfigDirectoryRequested?.Invoke();
        toolTip.SetToolTip(folderBtn, "打开配置与日志目录");
        footer.Controls.Add(folderBtn, 3, 0);

        var exitBtn = HeaderIcon("\uE7E8", "退出 OPL Fleet Bridge");
        exitBtn.Click += (_, _) => ExitRequested?.Invoke();
        toolTip.SetToolTip(exitBtn, "退出 OPL Fleet Bridge");
        footer.Controls.Add(exitBtn, 4, 0);
        return footer;
    }

    private void UpdateFuelView(BridgeViewState state)
    {
        var metrics = windowSelector.SelectedSeconds switch
        {
            300 => state.Usage.FiveMinutes,
            1_800 => state.Usage.ThirtyMinutes,
            3_600 => state.Usage.OneHour,
            _ => state.Usage.OneMinute,
        };
        var rate = state.Usage.Status == CollectionStatus.Ready
            ? FormatDetailed(metrics.TokensPerSecond)
            : "--";
        heroMetrics.SetValues(rate, metrics.RequestsPerMinute.ToString("0.0", CultureInfo.CurrentCulture));
        inputRate.Text = FormatCompact(metrics.InputTokensPerSecond);
        cacheRate.Text = FormatCompact(metrics.CachedInputTokensPerSecond);
        outputRate.Text = FormatCompact(metrics.OutputTokensPerSecond);
        reasoningRate.Text = FormatCompact(metrics.ReasoningTokensPerSecond);
        sessionSummary.Text = $"{state.Usage.ActiveSessions} 个活跃会话";
        cacheRatioSummary.Text = $"缓存占比 {metrics.CacheRatio:P0}";
        readoutToggle.Checked = state.TaskbarReadoutEnabled;

        if (state.Gateway?.SignedIn == true)
        {
            var email = state.Gateway.Email ?? "已登录";
            var bal = string.IsNullOrWhiteSpace(state.Gateway.BalanceText) ? string.Empty : $" · 余额 {state.Gateway.BalanceText}";
            fuelGatewayBanner.Text = $"OPL Gateway · {email}{bal}";
        }
        else
        {
            fuelGatewayBanner.Text = "OPL Gateway · 未登录（登录 OPL 账号后自动同步额度）";
        }
    }

    private void UpdateLinkView(BridgeViewState state)
    {
        var moduleEnabled = state.EnabledModules.GetValueOrDefault("fleet-link", true);
        var link = state.Link;
        var relayStatus = link?.Relay?.Status ?? "disabled";
        var isReady = moduleEnabled && link?.RemoteEnabled == true && relayStatus == "ready";

        if (!moduleEnabled)
        {
            linkDot.DotColor = Tertiary;
            linkStatusLabel.Text = "OPL Link 插件已停用";
            linkAccountLabel.Text = "点击下方按钮或前往插件中心开启";
            linkToggleBtn.Text = "启用 OPL Link";
        }
        else if (link is null || !link.Running)
        {
            linkDot.DotColor = Warning;
            linkStatusLabel.Text = "OPL Link 正在启动…";
            linkAccountLabel.Text = "正在连接本地或 WSL 运行环境";
            linkToggleBtn.Text = "开启远程访问";
        }
        else if (isReady)
        {
            linkDot.DotColor = Accent;
            linkStatusLabel.Text = "OPL Link 已就绪";
            linkAccountLabel.Text = link.Account?.SignedIn == true && !string.IsNullOrEmpty(link.Account.Email)
                ? $"已绑定账号：{link.Account.Email}"
                : "同账号登录 OPL Link 可直接发现本机";
            linkToggleBtn.Text = "关闭远程访问";
        }
        else if (relayStatus == "account_required")
        {
            linkDot.DotColor = Warning;
            linkStatusLabel.Text = "请先在 One Person Lab 登录 OPL Cloud 账号";
            linkAccountLabel.Text = "登录后自动打通远程加密中继";
            linkToggleBtn.Text = "开启远程访问";
        }
        else if (link.RemoteEnabled)
        {
            linkDot.DotColor = Warning;
            linkStatusLabel.Text = $"远控状态：{relayStatus}";
            linkAccountLabel.Text = link.Account?.Email is { Length: > 0 } e ? $"账号：{e}" : "正在建立连接";
            linkToggleBtn.Text = "关闭手机访问";
        }
        else
        {
            linkDot.DotColor = Tertiary;
            linkStatusLabel.Text = "手机访问已关闭";
            linkAccountLabel.Text = link.Account?.Email is { Length: > 0 } e ? $"可用账号：{e}" : "开启后可从 iPhone / iPad 远程操控";
            linkToggleBtn.Text = "开启手机访问";
        }

        linkReconnectBtn.Visible = moduleEnabled && link?.Running == true && link.RemoteEnabled && relayStatus != "ready";
        linkPairBtn.Enabled = moduleEnabled && link?.Running == true && link.RemoteEnabled;

        var cd = link?.Desktop?.CrossDesk;
        var cdState = cd?.InstallState ?? (cd?.Installed == true ? "installed" : "not_installed");
        if (cdState == "downloading" || cdState == "verifying")
        {
            var pctText = cd?.InstallProgress is int pct ? $" ({pct}%)" : string.Empty;
            crossdeskStatusLabel.Text = cdState == "verifying" ? "远程桌面 · 正在校验组件" : $"远程桌面 · 正在下载{pctText}";
            crossdeskDetailLabel.Text = "正在从 dl.medopl.com 按需校验下载 CrossDesk 组件…";
            crossdeskActionBtn.Text = "取消";
            crossdeskActionBtn.Enabled = moduleEnabled && link?.Running == true;
        }
        else if (cdState == "failed")
        {
            crossdeskStatusLabel.Text = "远程桌面 · 组件下载失败";
            crossdeskDetailLabel.Text = string.IsNullOrWhiteSpace(cd?.InstallError) ? "请检查网络后重试" : cd.InstallError;
            crossdeskActionBtn.Text = "重试下载";
            crossdeskActionBtn.Enabled = moduleEnabled && link?.Running == true;
        }
        else if (cd?.Connected == true)
        {
            crossdeskStatusLabel.Text = string.IsNullOrWhiteSpace(cd.DeviceId) ? "远程桌面 · 已在线" : $"远程桌面 · ID {cd.DeviceId}";
            crossdeskDetailLabel.Text = cd.UnattendedService ? "Windows 无人值守服务运行中" : $"已连接 {cd.ServerHost ?? "desk.medopl.com"}";
            crossdeskActionBtn.Text = cd.UnattendedService ? "服务托管" : "关闭";
            crossdeskActionBtn.Enabled = moduleEnabled && link?.Running == true && !cd.UnattendedService;
        }
        else if (cd?.Installed == true && cd.LegacyPreserved)
        {
            crossdeskStatusLabel.Text = "远程桌面 · 独立版已保留";
            crossdeskDetailLabel.Text = "检测到现有 CrossDesk 安装，保持不覆盖";
            crossdeskActionBtn.Text = "独立运行";
            crossdeskActionBtn.Enabled = false;
        }
        else if (cd?.Installed == true && cd.Running)
        {
            crossdeskStatusLabel.Text = "远程桌面 · 连接中…";
            crossdeskDetailLabel.Text = $"正在连接 {cd.ServerHost ?? "desk.medopl.com"}";
            crossdeskActionBtn.Text = "关闭";
            crossdeskActionBtn.Enabled = moduleEnabled && link?.Running == true && !cd.UnattendedService;
        }
        else
        {
            crossdeskStatusLabel.Text = "CrossDesk 远程桌面";
            crossdeskDetailLabel.Text = cd?.Installed == true ? "组件已就绪，点击启动远程桌面" : "首次开启时从 dl.medopl.com 按需校验下载";
            crossdeskActionBtn.Text = cd?.Installed == true ? "启动桌面" : "开启桌面";
            crossdeskActionBtn.Enabled = moduleEnabled && link?.Running == true;
        }

        // Pairing QR Card
        var pairing = state.Pairing;
        var hasValidPairing = isReady && !string.IsNullOrWhiteSpace(pairing?.PairingUrl) &&
            DateTimeOffset.TryParse(pairing.ExpiresAt, out var expires) && expires > DateTimeOffset.UtcNow;
        pairingBox.Visible = hasValidPairing;
        if (hasValidPairing && pairing is not null)
        {
            if (DateTimeOffset.TryParse(pairing.ExpiresAt, out var exp))
            {
                var secs = Math.Max(0, (int)Math.Ceiling((exp - DateTimeOffset.UtcNow).TotalSeconds));
                pairingCountdown.Text = $"{secs} 秒后过期";
            }
            pairingFingerprint.Text = string.IsNullOrWhiteSpace(pairing.HostFingerprint) ? "" : $"指纹：{pairing.HostFingerprint}";
            if (!string.Equals(lastRenderedPairingUrl, pairing.PairingUrl, StringComparison.Ordinal))
            {
                lastRenderedPairingUrl = pairing.PairingUrl;
                pairingCopyBtn.Text = "复制链接";
                using var generator = new QRCodeGenerator();
                using var data = generator.CreateQrCode(pairing.PairingUrl!, QRCodeGenerator.ECCLevel.M);
                using var code = new QRCode(data);
                qrPicture.Image?.Dispose();
                qrPicture.Image = code.GetGraphic(6);
            }
        }

        // Harnesses list
        var rowWidth = S(FormWidth - 46);
        harnessesList.SuspendLayout();
        harnessesList.Controls.Clear();
        if (link?.Harnesses.Count > 0)
        {
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var h in link.Harnesses)
            {
                var groupKey = h.Id.StartsWith("antigravity", StringComparison.OrdinalIgnoreCase) ? "antigravity" : h.Id;
                if (!seen.Add(groupKey)) continue;
                var label = groupKey switch
                {
                    "codex" => "Codex CLI",
                    "antigravity" => "Antigravity (AGY)",
                    "dsh" => "协作工作台 (DSH)",
                    "claude" => "Claude Code",
                    _ => h.Name,
                };
                var row = new TableLayoutPanel
                {
                    Width = rowWidth,
                    Height = S(36),
                    ColumnCount = 2,
                    BackColor = SurfaceMuted,
                    Padding = SPad(10, 4, 10, 4),
                    Margin = SPad(0, 0, 0, 5),
                };
                row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
                row.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, S(54)));
                var textLbl = LabelText(8.75f, Primary, text: $"{label} · {(h.Online ? "在线" : h.Enabled ? "已开启" : "已停用")}");
                textLbl.Dock = DockStyle.Fill;
                textLbl.AutoSize = false;
                textLbl.TextAlign = ContentAlignment.MiddleLeft;
                textLbl.AutoEllipsis = true;
                var sw = new ToggleSwitch { Checked = h.Enabled, Size = SSize(44, 22), Anchor = AnchorStyles.Right };
                var targetGroup = groupKey;
                sw.CheckedChanged += (_, _) =>
                {
                    if (suppressEvents || lastState?.Link is null) return;
                    var nextIds = lastState.Link.Harnesses
                        .Where(item => (item.Id.StartsWith("antigravity", StringComparison.OrdinalIgnoreCase) ? "antigravity" : item.Id) == targetGroup ? sw.Checked : item.Enabled)
                        .Select(item => item.Id)
                        .ToList();
                    LinkActionRequested?.Invoke("set_harnesses", new() { ["harnesses"] = nextIds });
                };
                row.Controls.Add(textLbl, 0, 0);
                row.Controls.Add(sw, 1, 0);
                harnessesList.Controls.Add(row);
            }
        }
        harnessesList.ResumeLayout();

        // Devices list
        devicesList.SuspendLayout();
        devicesList.Controls.Clear();
        var devs = link?.Devices ?? [];
        devicesEmptyLabel.Visible = devs.Count == 0;
        foreach (var dev in devs)
        {
            var row = new TableLayoutPanel
            {
                Width = rowWidth,
                Height = S(40),
                ColumnCount = 2,
                BackColor = SurfaceMuted,
                Padding = SPad(10, 4, 10, 4),
                Margin = SPad(0, 0, 0, 5),
            };
            row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            row.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, S(66)));
            var lbl = LabelText(8.75f, Primary, text: string.IsNullOrWhiteSpace(dev.Name) ? dev.Id : dev.Name);
            lbl.Dock = DockStyle.Fill;
            lbl.AutoSize = false;
            lbl.TextAlign = ContentAlignment.MiddleLeft;
            lbl.AutoEllipsis = true;
            var revokeBtn = SecondaryButton("断开");
            revokeBtn.MinimumSize = SSize(56, 26);
            revokeBtn.Padding = SPad(8, 2, 8, 2);
            revokeBtn.Margin = Padding.Empty;
            revokeBtn.Anchor = AnchorStyles.Right;
            var deviceId = dev.Id;
            revokeBtn.Click += (_, _) => LinkActionRequested?.Invoke("revoke", new() { ["id"] = deviceId });
            row.Controls.Add(lbl, 0, 0);
            row.Controls.Add(revokeBtn, 1, 0);
            devicesList.Controls.Add(row);
        }
        devicesList.ResumeLayout();
    }

    private void UpdateGatewayView(BridgeViewState state)
    {
        var gw = state.Gateway;
        if (gw is null)
        {
            gatewayDot.DotColor = Tertiary;
            gatewayStatusLabel.Text = "正在读取模型网关状态…";
            gatewayAccountLabel.Text = "";
            gatewayBalanceLabel.Text = "--";
            gatewayTargetsLabel.Text = "";
            gatewayErrorLabel.Visible = false;
            return;
        }
        gatewayDot.DotColor = gw.SignedIn ? Success : gw.Status == "waiting" ? Tertiary : Warning;
        gatewayStatusLabel.Text = gw.SignedIn ? "OPL Gateway 已连接" : "尚未登录 OPL Gateway";
        gatewayAccountLabel.Text = gw.SignedIn
            ? $"账号：{gw.Email ?? gw.DisplayName ?? "当前账号"}"
            : "在 One Person Lab 登录账号后即可同步分组与密钥";
        gatewayBalanceLabel.Text = string.IsNullOrWhiteSpace(gw.BalanceText) ? (gw.SignedIn ? "已激活" : "--") : $"余额 {gw.BalanceText}";
        gatewayTargetsLabel.Text = gw.RoutingTargets.Count > 0
            ? $"已配置路由：{string.Join(" / ", gw.RoutingTargets)}"
            : "等待路由分发";
        gatewayErrorLabel.Visible = !string.IsNullOrWhiteSpace(gw.LastError);
        gatewayErrorLabel.Text = gw.LastError ?? string.Empty;
    }

    private void UpdateFleetView(BridgeViewState state)
    {
        var enabled = state.EnabledModules.GetValueOrDefault("fleet-host", false);
        fleetModuleToggle.Checked = enabled;
        fleetDot.DotColor = enabled ? (state.Host is not null ? Success : Accent) : Tertiary;
        fleetStatusLabel.Text = enabled ? "算力宿主已启用 (OPL-Linux)" : "算力宿主处于待命状态";
        var online = state.Host?.OnlineCount ?? state.Host?.Nodes.Count(n => n.LiveState.StartsWith("ready", StringComparison.OrdinalIgnoreCase)) ?? 0;
        var total = state.Host?.TotalCount ?? state.Host?.Nodes.Count ?? 0;
        fleetSummaryLabel.Text = enabled
            ? (total > 0 ? $"在线节点 {online} / {total}" : "已接入本地 WSL2 算力守护")
            : "单机默认关闭以节省后台资源；开启后即可参与多机算力调度。";

        var rowWidth = S(FormWidth - 46);
        fleetNodesList.SuspendLayout();
        fleetNodesList.Controls.Clear();
        if (state.Host?.Nodes is { Count: > 0 } nodes)
        {
            foreach (var n in nodes)
            {
                var row = new TableLayoutPanel
                {
                    Width = rowWidth,
                    Height = S(46),
                    ColumnCount = 2,
                    BackColor = SurfaceMuted,
                    Padding = SPad(10, 4, 10, 4),
                    Margin = SPad(0, 0, 0, 5),
                };
                row.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
                row.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, S(90)));
                var name = LabelText(8.75f, Primary, FontStyle.Bold, text: $"{(string.IsNullOrWhiteSpace(n.DisplayName) ? n.NodeId : n.DisplayName)} · {n.GpuSummary ?? n.HardwareSummary ?? ""}");
                name.Dock = DockStyle.Fill;
                name.AutoSize = false;
                name.TextAlign = ContentAlignment.MiddleLeft;
                name.AutoEllipsis = true;
                var badge = LabelText(8.25f, n.LiveState.StartsWith("ready", StringComparison.OrdinalIgnoreCase) ? CacheAccent : Secondary, text: n.LiveState);
                badge.Anchor = AnchorStyles.Right;
                row.Controls.Add(name, 0, 0);
                row.Controls.Add(badge, 1, 0);
                fleetNodesList.Controls.Add(row);
            }
        }
        fleetNodesList.ResumeLayout();
    }

    private void UpdatePluginsView(BridgeViewState state)
    {
        foreach (var (id, toggle) in moduleToggles)
        {
            toggle.Checked = state.EnabledModules.GetValueOrDefault(id, id != "fleet-host");
        }
    }

    private static Panel SectionPanel() => new() { Dock = DockStyle.Top, AutoSize = true, BackColor = Bg, Visible = false };
    private static Panel CardPanel() => new() { Dock = DockStyle.Top, BackColor = SurfaceMuted, Padding = new Padding(12, 10, 12, 10), Margin = Padding.Empty };
    private static FlowLayoutPanel VerticalList() => new() { Dock = DockStyle.Top, AutoSize = true, FlowDirection = FlowDirection.TopDown, WrapContents = false, BackColor = Bg };
    private static Panel Spacer(int height) => new() { Dock = DockStyle.Top, Height = height, BackColor = Bg };
    private static Panel Separator() => new() { Dock = DockStyle.Fill, BackColor = BorderColor, Margin = Padding.Empty };
    private static Label SectionCaption(string text)
    {
        var l = LabelText(8.25f, Secondary, FontStyle.Bold, text: text);
        l.Dock = DockStyle.Top;
        l.Padding = new Padding(0, 2, 0, 4);
        return l;
    }

    private static Label LabelText(float size, Color color, FontStyle style = FontStyle.Regular, string? family = null, string text = "") => new()
    {
        Text = text,
        AutoSize = true,
        ForeColor = color,
        BackColor = Color.Transparent,
        Font = new Font(family ?? UiFonts.UiTextFamily, size, style),
        Margin = Padding.Empty,
    };

    private static Label MetricLabel() => LabelText(10.5f, Primary, FontStyle.Bold, "Segoe UI Semibold");

    private static Control MetricColumn(string title, Label value, Color accent)
    {
        var panel = new TableLayoutPanel { Dock = DockStyle.Fill, RowCount = 2, BackColor = Bg, Margin = Padding.Empty };
        panel.RowStyles.Add(new RowStyle(SizeType.Absolute, 18));
        panel.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        var heading = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.LeftToRight, WrapContents = false, BackColor = Bg, Margin = Padding.Empty };
        var dot = new StatusDotControl(accent, 6) { Margin = new Padding(0, 5, 4, 0) };
        var lbl = LabelText(8.25f, Secondary, text: title);
        heading.Controls.Add(dot);
        heading.Controls.Add(lbl);
        panel.Controls.Add(heading, 0, 0);
        panel.Controls.Add(value, 0, 1);
        return panel;
    }

    private static Button HeaderIcon(string glyph, string name)
    {
        var btn = new MacIconButton
        {
            Text = glyph,
            AccessibleName = name,
            Size = new Size(27, 27),
            FlatStyle = FlatStyle.Flat,
            Font = new Font(UiFonts.IconGlyphFamily, 11f),
            ForeColor = Secondary,
            BackColor = Bg,
            Cursor = Cursors.Hand,
            Margin = Padding.Empty,
        };
        btn.FlatAppearance.BorderSize = 0;
        btn.FlatAppearance.MouseOverBackColor = Color.FromArgb(240, 242, 246);
        return btn;
    }

    private static Button PrimaryButton(string text)
    {
        var btn = new Button
        {
            Text = text,
            AutoSize = true,
            MinimumSize = new Size(88, 28),
            FlatStyle = FlatStyle.Flat,
            Font = new Font(UiFonts.UiTextFamily, 8.5f, FontStyle.Bold),
            ForeColor = Color.White,
            BackColor = Accent,
            Cursor = Cursors.Hand,
            Padding = new Padding(10, 4, 10, 4),
            Margin = new Padding(0, 0, 6, 0),
        };
        btn.FlatAppearance.BorderSize = 0;
        return btn;
    }

    private static Button SecondaryButton(string text)
    {
        var btn = new Button
        {
            Text = text,
            AutoSize = true,
            MinimumSize = new Size(56, 28),
            FlatStyle = FlatStyle.Flat,
            Font = new Font(UiFonts.UiTextFamily, 8.5f, FontStyle.Regular),
            ForeColor = Primary,
            BackColor = Color.White,
            Cursor = Cursors.Hand,
            Padding = new Padding(8, 4, 8, 4),
            Margin = new Padding(0, 0, 6, 0),
        };
        btn.FlatAppearance.BorderColor = BorderColor;
        btn.FlatAppearance.BorderSize = 1;
        return btn;
    }

    private static string FormatDetailed(double value) => Math.Abs(value) >= 1_000
        ? value.ToString("#,##0", CultureInfo.CurrentCulture)
        : value.ToString("0.0", CultureInfo.CurrentCulture);

    private static string FormatCompact(double value) => Math.Abs(value) switch
    {
        >= 1_000_000 => $"{value / 1_000_000:0.0}M",
        >= 1_000 => $"{value / 1_000:0.0}k",
        >= 10 => $"{value:0}",
        _ => $"{value:0.0}",
    };

    private sealed class TabPillButton : Button
    {
        private bool hovered;

        public TabPillButton(string text)
        {
            Text = text;
            AccessibleName = text;
            DoubleBuffered = true;
            Font = new Font(UiFonts.UiTextFamily, 8.5f, FontStyle.Regular);
            FlatStyle = FlatStyle.Flat;
            Cursor = Cursors.Hand;
            Margin = new Padding(1);
            Padding = Padding.Empty;
            FlatAppearance.BorderSize = 0;
        }

        protected override bool ShowFocusCues => false;

        public bool Selected { get; set; }

        protected override void OnMouseEnter(EventArgs e)
        {
            base.OnMouseEnter(e);
            hovered = true;
            Invalidate();
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            base.OnMouseLeave(e);
            hovered = false;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            var g = e.Graphics;
            g.Clear(Parent?.BackColor ?? SurfaceMuted);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            var rect = new Rectangle(1, 1, Math.Max(4, Width - 3), Math.Max(4, Height - 3));
            if (Selected)
            {
                using var path = RoundedPopupForm.RoundedRectangle(rect, 6f);
                using var fill = new SolidBrush(Color.White);
                using var border = new Pen(Color.FromArgb(214, 220, 230));
                g.FillPath(fill, path);
                g.DrawPath(border, path);
            }
            else if (hovered)
            {
                using var path = RoundedPopupForm.RoundedRectangle(rect, 6f);
                using var fill = new SolidBrush(Color.FromArgb(236, 239, 244));
                g.FillPath(fill, path);
            }

            using var drawFont = new Font(Font.FontFamily, Font.Size, Selected ? FontStyle.Bold : FontStyle.Regular, Font.Unit);
            TextRenderer.DrawText(
                g,
                Text,
                drawFont,
                ClientRectangle,
                Selected ? Accent : Secondary,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
        }
    }
}
