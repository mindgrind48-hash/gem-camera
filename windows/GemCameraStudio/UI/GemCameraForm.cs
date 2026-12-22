using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using GemCameraStudio.Media;
using GemCameraStudio.Network;
using GemCameraStudio.Protocol;

namespace GemCameraStudio.UI;

internal sealed class GemCameraForm : Form
{
    private sealed record ResolutionChoice(int Width, int Height)
    {
        public override string ToString() => $"{Width}×{Height}";
    }

    // Connection & Discovery bar
    private readonly ComboBox _discoveredBox = Combo(new[] { "Searching Wi-Fi (_gemcamera._tcp)…" }, 220);
    private readonly Button _refreshDiscovery = new() { Text = "Scan", Width = 62 };
    private readonly TextBox _ip = new() { Text = "192.168.1.100", Width = 140 };
    private readonly NumericUpDown _port = new() { Minimum = 1, Maximum = 65535, Value = GemProtocolConstants.DefaultTcpPort, Width = 78 };
    private readonly Button _connect = new() { Text = "Connect", Width = 100 };
    private readonly Label _connection = new() { Text = "Disconnected", AutoSize = true, ForeColor = Color.Silver };

    // Read-only live status labels (confirmed device state only)
    private readonly Label _device = ValueLabel("Waiting for iPhone");
    private readonly Label _modeState = ValueLabel("—");
    private readonly Label _formatState = ValueLabel("—");
    private readonly Label _codecState = ValueLabel("—");
    private readonly Label _lensState = ValueLabel("—");
    private readonly Label _apertureState = ValueLabel("—");
    private readonly Label _exposureState = ValueLabel("—");
    private readonly Label _audioState = ValueLabel("—");
    private readonly Label _recordState = ValueLabel("Idle");
    private readonly Label _telemetryState = ValueLabel("—");
    private readonly Label _commandState = ValueLabel("Ready");
    private readonly Label _capabilityState = ValueLabel("Not received");
    private readonly Label _previewState = ValueLabel("Waiting for video");

    // Controls
    private readonly ComboBox _cameraBox = Combo(new[] { "Waiting for camera list" }, 250);
    private readonly Button _applyCameraBtn;

    private readonly ComboBox _modeBox = Combo(new[] { "standard", "cinematic", "depth" }, 140);
    private readonly Button _applyModeBtn;
    private readonly ComboBox _resolutionBox = Combo(new[] { "1920×1080" }, 140);
    private readonly ComboBox _fpsBox = Combo(new[] { "30" }, 85);
    private readonly Button _applyFormatBtn;

    private readonly ComboBox _codecBox = Combo(new[] { "hevc", "h264" }, 90);
    private readonly NumericUpDown _bitrate = Number(2000, 100000, 20000, 0, 110);
    private readonly Button _applyCodecBtn;
    private readonly Button _requestKeyframeBtn;

    private readonly NumericUpDown _zoom = Number(0.5m, 15, 1, 2, 95);
    private readonly Button _applyZoomBtn;

    private readonly ComboBox _focusMode = Combo(new[] { "continuousAuto", "locked" }, 140);
    private readonly NumericUpDown _lensPosition = Number(0, 1, 0.5m, 2, 90);
    private readonly NumericUpDown _focusPointX = Number(0, 1, 0.5m, 2, 72);
    private readonly NumericUpDown _focusPointY = Number(0, 1, 0.5m, 2, 72);
    private readonly CheckBox _useFocusPoint = new() { Text = "Use tap point (X/Y)", AutoSize = true };
    private readonly ComboBox _cinematicFocusStyle = Combo(new[] { "trackingStrong", "trackingWeak", "fixedStrong", "fixedWeak" }, 140);
    private readonly Button _applyFocusBtn;

    private readonly ComboBox _exposureMode = Combo(new[] { "continuousAuto", "custom", "locked" }, 140);
    private readonly NumericUpDown _iso = Number(25, 100000, 100, 0, 95);
    private readonly NumericUpDown _shutter = Number(0.00005m, 1, 0.01667m, 5, 105);
    private readonly NumericUpDown _exposureBias = Number(-4, 4, 0, 1, 80);
    private readonly Button _applyExposureBtn;

    private readonly ComboBox _wbMode = Combo(new[] { "continuousAuto", "locked" }, 140);
    private readonly NumericUpDown _kelvin = Number(2500, 10000, 5600, 0, 95);
    private readonly NumericUpDown _tint = Number(-150, 150, 0, 1, 80);
    private readonly Button _applyWbBtn;

    private readonly NumericUpDown _aperture = Number(1.4m, 22, 2.8m, 1, 90);
    private readonly Button _applyApertureBtn;
    private readonly ComboBox _stabilization = Combo(new[] { "off", "standard" }, 175);
    private readonly Button _applyStabilizationBtn;
    private readonly ComboBox _orientationBox = Combo(new[] { "0", "90", "180", "270" }, 90);
    private readonly Button _applyOrientationBtn;
    private readonly CheckBox _torch = new() { Text = "Torch enabled", AutoSize = true };
    private readonly NumericUpDown _torchLevel = Number(0.05m, 1.0m, 1.0m, 2, 80);
    private readonly Button _applyTorchBtn;

    private readonly ComboBox _micBox = Combo(new[] { "Waiting for microphone list" }, 250);
    private readonly Button _applyMicBtn;

    private readonly CheckBox _previewEnabled = new() { Text = "Open live video preview window (FFplay)", Checked = true, AutoSize = true };
    private readonly Button _remoteRecord = new() { Text = "Start iPhone recording", Width = 200 };
    private readonly Button _pcRecord = new() { Text = "Start PC recording", Width = 200 };
    private readonly Button _openCaptures = new() { Text = "Open captures folder", Width = 200 };
    private readonly TextBox _log = new()
    {
        Multiline = true,
        ReadOnly = true,
        ScrollBars = ScrollBars.Vertical,
        Dock = DockStyle.Fill,
        BackColor = Color.FromArgb(18, 21, 27),
        ForeColor = Color.Gainsboro,
        BorderStyle = BorderStyle.FixedSingle,
        Font = new Font("Consolas", 9)
    };

    private SplitContainer? _split;

    // Owned subsystems
    private readonly MdnsDiscoveryBrowser _discovery = new();
    private readonly VideoPreviewPlayer _preview = new();
    private readonly object _stateGate = new();
    private readonly object _recorderGate = new();

    private GemCameraClient? _client;
    private CancellationTokenSource? _connectCts;
    private PcCaptureRecorder? _recorder;

    // Thread-safe runtime state
    private CapabilityManifest? _manifest;
    private StateSnapshot? _lastConfirmedState;
    private VideoConfigMessage? _lastVideoConfig;
    private ulong _stateRevision;
    private WireVideoCodec _streamCodec = WireVideoCodec.Hevc;
    private int _streamWidth;
    private int _streamHeight;
    private int _streamFps = 30;
    private double _audioSampleRate = 48_000;
    private int _audioChannels = 2;
    private long _receivedVideoBytes;
    private long _receivedDepthFrames;
    private volatile bool _previewOn = true;
    private volatile bool _isClosing;
    private bool _isPhoneRecordingConfirmed;
    private bool _syncingControls;

    private readonly string _captureDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyVideos),
        "Gem Camera Captures");

    public GemCameraForm()
    {
        Text = "Gem Camera Studio";
        AutoScaleMode = AutoScaleMode.Dpi;
        MinimumSize = new Size(860, 560);

        Rectangle workArea = Screen.PrimaryScreen?.WorkingArea ?? new Rectangle(0, 0, 1280, 760);
        int initialW = Math.Clamp(1260, MinimumSize.Width, Math.Max(MinimumSize.Width, workArea.Width - 20));
        int initialH = Math.Clamp(860, MinimumSize.Height, Math.Max(MinimumSize.Height, workArea.Height - 20));
        Size = new Size(initialW, initialH);

        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Color.FromArgb(27, 31, 39);
        ForeColor = Color.Gainsboro;
        Font = new Font("Segoe UI", 9F);

        _applyCameraBtn = MakeButton("Select camera", ApplyCameraAsync);
        _applyModeBtn = MakeButton("Apply mode", ApplyModeAsync);
        _applyFormatBtn = MakeButton("Apply format", ApplyFormatAsync);
        _applyCodecBtn = MakeButton("Apply codec / bitrate", ApplyCodecAsync);
        _requestKeyframeBtn = MakeButton("Request keyframe", RequestKeyframeAsync);
        _applyZoomBtn = MakeButton("Apply zoom", ApplyZoomAsync);
        _applyFocusBtn = MakeButton("Apply focus", ApplyFocusAsync);
        _applyExposureBtn = MakeButton("Apply exposure", ApplyExposureAsync);
        _applyWbBtn = MakeButton("Apply white balance", ApplyWhiteBalanceAsync);
        _applyApertureBtn = MakeButton("Apply simulated aperture", ApplyApertureAsync);
        _applyStabilizationBtn = MakeButton("Apply stabilization", ApplyStabilizationAsync);
        _applyOrientationBtn = MakeButton("Apply orientation", ApplyOrientationAsync);
        _applyTorchBtn = MakeButton("Apply torch", ApplyTorchAsync);
        _applyMicBtn = MakeButton("Select microphone", ApplyMicrophoneAsync);

        _orientationBox.SelectedItem = "90";

        BuildLayout();
        WireEvents();
        SetConnectedControlsEnabled(false);

        AddLog("Gem Camera Studio ready. Connect your iPhone and PC to the same Wi-Fi network (or use 127.0.0.1 over USB tunnel).");
        AddLog("Logs: " + AppLogging.SessionLogPath);
        ReportBundledToolStatus();
    }

    private void WireEvents()
    {
        _connect.Click += async (_, _) =>
        {
            try { await ToggleConnectionAsync(); }
            catch (Exception ex) { AddLog("Connection action error: " + ex.Message); }
        };
        _refreshDiscovery.Click += async (_, _) =>
        {
            try { await _discovery.RefreshNowAsync(); }
            catch (Exception ex) { AddLog("Scan error: " + ex.Message); }
        };
        _discoveredBox.SelectedIndexChanged += (_, _) =>
        {
            if (_discoveredBox.SelectedItem is DiscoveredCameraEndpoint endpoint)
            {
                _ip.Text = endpoint.Host;
                SetNumericSafe(_port, endpoint.Port);
            }
        };

        _remoteRecord.Click += async (_, _) =>
        {
            try { await TogglePhoneRecordingAsync(); }
            catch (Exception ex)
            {
                AddLog("iPhone recording toggle failed: " + ex.Message);
                _remoteRecord.Enabled = _client is { IsConnected: true };
                _remoteRecord.Text = _isPhoneRecordingConfirmed ? "Stop iPhone recording" : "Start iPhone recording";
            }
        };
        _pcRecord.Click += async (_, _) =>
        {
            try { await TogglePcRecordingAsync(); }
            catch (Exception ex) { AddLog("PC recording toggle failed: " + ex.Message); }
        };
        _openCaptures.Click += (_, _) => OpenCapturesFolder();

        _previewEnabled.CheckedChanged += (_, _) =>
        {
            _previewOn = _previewEnabled.Checked;
            if (!_previewOn)
                _preview.ResetSession();
            else
                _ = RequestKeyframeSilentlyAsync();
        };

        _modeBox.SelectedIndexChanged += (_, _) =>
        {
            if (!_syncingControls) RefreshFormatsForSelectedCameraAndMode();
        };
        _resolutionBox.SelectedIndexChanged += (_, _) =>
        {
            if (!_syncingControls) RefreshFpsForSelectedResolution();
        };

        _discovery.EndpointsChanged += endpoints => Ui(() => UpdateDiscoveredEndpoints(endpoints));
        _discovery.DiagnosticMessage += msg => AddLog(msg);

        _preview.DiagnosticMessage += msg => AddLog(msg);
        _preview.KeyframeRecoveryRequested += () => _ = RequestKeyframeSilentlyAsync();

        Shown += (_, _) =>
        {
            ApplySplitLayout();
            _discovery.Start();
        };
        Resize += (_, _) => ApplySplitLayout();
        FormClosing += OnFormClosing;
    }

    private void BuildLayout()
    {
        var top = new FlowLayoutPanel
        {
            Dock = DockStyle.Top,
            Height = 62,
            Padding = new Padding(10, 12, 10, 6),
            BackColor = Color.FromArgb(36, 42, 52),
            WrapContents = false,
            AutoScroll = true
        };
        top.Controls.Add(new Label { Text = "Discovered", AutoSize = true, Margin = new Padding(0, 8, 5, 0) });
        top.Controls.Add(_discoveredBox);
        top.Controls.Add(_refreshDiscovery);
        top.Controls.Add(new Label { Text = "IP", AutoSize = true, Margin = new Padding(10, 8, 5, 0) });
        top.Controls.Add(_ip);
        top.Controls.Add(new Label { Text = "Port", AutoSize = true, Margin = new Padding(8, 8, 5, 0) });
        top.Controls.Add(_port);
        top.Controls.Add(_connect);
        _connection.Margin = new Padding(12, 8, 0, 0);
        top.Controls.Add(_connection);
        Controls.Add(top);

        var split = new SplitContainer
        {
            Dock = DockStyle.Fill,
            BackColor = BackColor,
            FixedPanel = FixedPanel.Panel2
        };
        _split = split;
        Controls.Add(split);
        split.BringToFront();

        var settings = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill,
            AutoScroll = true,
            FlowDirection = FlowDirection.TopDown,
            WrapContents = false,
            Padding = new Padding(12),
            BackColor = Color.FromArgb(27, 31, 39)
        };
        split.Panel1.Controls.Add(settings);

        AddSection(settings, "CONFIRMED IPHONE STATUS");
        AddReadRow(settings, "Device", _device);
        AddReadRow(settings, "Capture mode", _modeState);
        AddReadRow(settings, "Format", _formatState);
        AddReadRow(settings, "Codec / bitrate", _codecState);
        AddReadRow(settings, "Zoom / focus", _lensState);
        AddReadRow(settings, "Aperture", _apertureState);
        AddReadRow(settings, "Exposure / WB", _exposureState);
        AddReadRow(settings, "Audio", _audioState);
        AddReadRow(settings, "Recording", _recordState);
        AddReadRow(settings, "Telemetry", _telemetryState);
        AddReadRow(settings, "Last command", _commandState);
        AddReadRow(settings, "Capabilities", _capabilityState);
        AddReadRow(settings, "Live stream", _previewState);

        AddSection(settings, "CAMERA SELECTION");
        AddRow(settings, "Camera", _cameraBox);
        AddRow(settings, "", _applyCameraBtn);

        AddSection(settings, "CAPTURE MODE & FORMAT");
        AddRow(settings, "Mode", _modeBox);
        AddRow(settings, "", _applyModeBtn);
        var formatPanel = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0) };
        formatPanel.Controls.Add(_resolutionBox);
        formatPanel.Controls.Add(new Label { Text = "FPS", AutoSize = true, Margin = new Padding(8, 7, 4, 0) });
        formatPanel.Controls.Add(_fpsBox);
        AddRow(settings, "Resolution", formatPanel);
        AddRow(settings, "", _applyFormatBtn);

        AddSection(settings, "VIDEO ENCODING");
        AddRow(settings, "Codec", _codecBox);
        AddRow(settings, "Bitrate (kbps)", _bitrate);
        var codecBtnPanel = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0) };
        codecBtnPanel.Controls.Add(_applyCodecBtn);
        codecBtnPanel.Controls.Add(_requestKeyframeBtn);
        AddRow(settings, "", codecBtnPanel);

        AddSection(settings, "LENS & FOCUS");
        AddRow(settings, "Zoom factor", _zoom);
        AddRow(settings, "", _applyZoomBtn);
        AddRow(settings, "Focus mode", _focusMode);
        AddRow(settings, "Lens position (0–1)", _lensPosition);
        AddRow(settings, "", _useFocusPoint);
        var poiPanel = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0) };
        poiPanel.Controls.Add(new Label { Text = "X", AutoSize = true, Margin = new Padding(0, 7, 3, 0) });
        poiPanel.Controls.Add(_focusPointX);
        poiPanel.Controls.Add(new Label { Text = "Y", AutoSize = true, Margin = new Padding(8, 7, 3, 0) });
        poiPanel.Controls.Add(_focusPointY);
        AddRow(settings, "Tap point (0–1)", poiPanel);
        AddRow(settings, "Cinematic focus", _cinematicFocusStyle);
        AddRow(settings, "", _applyFocusBtn);

        AddSection(settings, "EXPOSURE");
        AddRow(settings, "Exposure mode", _exposureMode);
        AddRow(settings, "ISO", _iso);
        AddRow(settings, "Shutter (sec)", _shutter);
        AddRow(settings, "Auto EV bias", _exposureBias);
        AddRow(settings, "", _applyExposureBtn);

        AddSection(settings, "WHITE BALANCE, CINEMATIC & HARDWARE");
        AddRow(settings, "White balance", _wbMode);
        AddRow(settings, "Temperature (K)", _kelvin);
        AddRow(settings, "Tint", _tint);
        AddRow(settings, "", _applyWbBtn);
        AddRow(settings, "Simulated f-stop", _aperture);
        AddRow(settings, "", _applyApertureBtn);
        AddRow(settings, "Stabilization", _stabilization);
        AddRow(settings, "", _applyStabilizationBtn);
        AddRow(settings, "Orientation (°)", _orientationBox);
        AddRow(settings, "", _applyOrientationBtn);
        var torchPanel = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0) };
        torchPanel.Controls.Add(_torch);
        torchPanel.Controls.Add(new Label { Text = "Level", AutoSize = true, Margin = new Padding(10, 5, 4, 0) });
        torchPanel.Controls.Add(_torchLevel);
        AddRow(settings, "Torch", torchPanel);
        AddRow(settings, "", _applyTorchBtn);

        AddSection(settings, "MICROPHONE");
        AddRow(settings, "Input", _micBox);
        AddRow(settings, "", _applyMicBtn);

        AddSection(settings, "RECORDING & PREVIEW");
        AddRow(settings, "", _previewEnabled);
        AddRow(settings, "", _remoteRecord);
        AddRow(settings, "", _pcRecord);
        AddRow(settings, "", _openCaptures);

        var right = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            ColumnCount = 1,
            RowCount = 3,
            Padding = new Padding(12),
            BackColor = Color.FromArgb(23, 27, 34)
        };
        right.RowStyles.Add(new RowStyle(SizeType.Absolute, 44));
        right.RowStyles.Add(new RowStyle(SizeType.Absolute, 155));
        right.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        right.Controls.Add(new Label
        {
            Text = "GEM CAMERA STUDIO · GEM1 LINK",
            Font = new Font("Segoe UI Semibold", 13),
            ForeColor = Color.White,
            Dock = DockStyle.Fill,
            TextAlign = ContentAlignment.MiddleLeft
        }, 0, 0);
        right.Controls.Add(new Label
        {
            Dock = DockStyle.Fill,
            ForeColor = Color.Silver,
            Text =
                "1. Connect iPhone and Windows PC to the same Wi-Fi network.\r\n" +
                "2. Open Gem Camera on the iPhone and keep it in the foreground.\r\n" +
                "3. Select your iPhone from Discovered (Bonjour _gemcamera._tcp) or type its local IP.\r\n" +
                "4. Live video preview uses FFplay (video-only). PC recordings capture video + PCM audio and mux to MP4 when FFmpeg is available.\r\n" +
                "5. All controls enforce hardware capabilities reported by your iPhone and wait for confirmed ACK/state updates.",
            AutoSize = false
        }, 0, 1);
        right.Controls.Add(_log, 0, 2);
        split.Panel2.Controls.Add(right);
    }

    private void ApplySplitLayout()
    {
        if (_split is null || _split.IsDisposed || WindowState == FormWindowState.Minimized)
            return;

        try
        {
            int usable = _split.ClientSize.Width - _split.SplitterWidth;
            if (usable <= 100) return;

            int min1 = Math.Min(420, usable / 2);
            int min2 = Math.Min(280, Math.Max(120, usable - min1 - 20));
            if (min1 + min2 >= usable) return;

            if (_split.Panel1MinSize != min1) _split.Panel1MinSize = min1;
            if (_split.Panel2MinSize != min2) _split.Panel2MinSize = min2;

            int desired = Math.Clamp((int)(usable * 0.54), min1, usable - min2);
            if (_split.SplitterDistance != desired)
                _split.SplitterDistance = desired;
        }
        catch
        {
            // Never allow transient WinForms resize/DPI states to crash layout.
        }
    }

    private void ReportBundledToolStatus()
    {
        string? ffplay = ToolLocator.FindExecutable("ffplay.exe");
        string? ffmpeg = ToolLocator.FindExecutable("ffmpeg.exe");
        AddLog(ffplay is not null
            ? $"Live preview ready (ffplay found at {ffplay})."
            : "Note: ffplay.exe not found — live video preview window will be skipped, while controls and capture still work.");
        AddLog(ffmpeg is not null
            ? $"MP4 muxer ready (ffmpeg found at {ffmpeg})."
            : "Note: ffmpeg.exe not found — PC recordings will save raw H.264/HEVC + PCM files without MP4 muxing.");
    }

    // MARK: - Connection Lifecycle

    private async Task ToggleConnectionAsync()
    {
        if (_connectCts is not null)
        {
            _connectCts.Cancel();
            return;
        }

        if (_client is not null)
        {
            await DisconnectAsync(isClosing: false);
            return;
        }

        string host = _ip.Text.Trim();
        int port = (int)_port.Value;
        if (string.IsNullOrWhiteSpace(host))
        {
            AddLog("Enter an iPhone IP address or select a discovered device first.");
            return;
        }

        var client = new GemCameraClient();
        client.PacketReceived += packet => HandlePacket(client, packet);
        client.LatencyMeasuredMs += rtt => Ui(() =>
        {
            if (_client == client && !_isClosing)
                _connection.Text = $"Connected ({rtt:0} ms)";
        });
        client.CommandTimedOut += entry => Ui(() =>
        {
            if (_client != client || _isClosing) return;
            _commandState.Text = $"{entry.Action}: timed out";
            AddLog($"Command '{entry.Action}' timed out waiting for ACK from iPhone.");
            if (entry.Action == "setRecording")
            {
                _remoteRecord.Enabled = true;
                _remoteRecord.Text = _isPhoneRecordingConfirmed ? "Stop iPhone recording" : "Start iPhone recording";
            }
        });
        client.Disconnected += reason => Ui(() =>
        {
            if (_client == client)
            {
                _client = null;
                ResetDisconnectedUi(reason);
            }
        });

        _connectCts = new CancellationTokenSource();
        _connect.Text = "Cancel";
        _connection.Text = "Connecting…";
        _connection.ForeColor = Color.Khaki;
        _ip.Enabled = false;
        _port.Enabled = false;

        try
        {
            await client.ConnectAsync(host, port, _connectCts.Token);
            _client = client;
            lock (_stateGate)
            {
                _stateRevision = 0;
                _receivedVideoBytes = 0;
                _receivedDepthFrames = 0;
                _lastVideoConfig = null;
            }
            _connect.Text = "Disconnect";
            _connection.Text = "Connected";
            _connection.ForeColor = Color.LightGreen;
            SetConnectedControlsEnabled(true);
            AddLog($"Connected to {host}:{port}. Waiting for iPhone handshake, capabilities, and state snapshot…");
        }
        catch (OperationCanceledException)
        {
            client.Dispose();
            _connect.Text = "Connect";
            _connection.Text = "Canceled";
            _connection.ForeColor = Color.Silver;
            _ip.Enabled = true;
            _port.Enabled = true;
            AddLog("Connection attempt canceled.");
        }
        catch (Exception ex)
        {
            client.Dispose();
            _connect.Text = "Connect";
            _connection.Text = "Connection failed";
            _connection.ForeColor = Color.OrangeRed;
            _ip.Enabled = true;
            _port.Enabled = true;
            AddLog($"Connect failed ({host}:{port}): {ex.Message}");
        }
        finally
        {
            _connectCts?.Dispose();
            _connectCts = null;
        }
    }

    private async Task DisconnectAsync(bool isClosing)
    {
        try { _connectCts?.Cancel(); } catch { }

        var client = _client;
        _client = null;
        client?.Dispose();

        _preview.ResetSession();

        PcCaptureRecorder? recorderToStop;
        lock (_recorderGate)
        {
            recorderToStop = _recorder;
            _recorder = null;
        }

        if (recorderToStop is not null)
        {
            try
            {
                if (!isClosing)
                {
                    string result = await recorderToStop.StopAsync();
                    AddLog(result);
                }
            }
            catch (Exception ex)
            {
                AppLogging.WriteError("Disconnect stop recorder", ex);
            }
            finally
            {
                recorderToStop.Dispose();
            }
        }

        if (!isClosing)
        {
            ResetDisconnectedUi("Disconnected.");
        }
    }

    private void ResetDisconnectedUi(string reason)
    {
        if (_isClosing || IsDisposed) return;

        _preview.ResetSession();
        _connect.Text = "Connect";
        _connection.Text = "Disconnected";
        _connection.ForeColor = Color.Silver;
        _ip.Enabled = true;
        _port.Enabled = true;
        _isPhoneRecordingConfirmed = false;
        _remoteRecord.Text = "Start iPhone recording";
        _pcRecord.Text = "Start PC recording";
        _recordState.Text = "Idle";
        _previewState.Text = "Waiting for video";
        SetConnectedControlsEnabled(false);
        AddLog("Connection closed: " + reason);
    }

    private void OnFormClosing(object? sender, FormClosingEventArgs e)
    {
        _isClosing = true;
        try { _connectCts?.Cancel(); } catch { }
        try { _client?.Dispose(); } catch { }
        _client = null;
        try { _discovery.Dispose(); } catch { }
        try { _preview.Dispose(); } catch { }
        lock (_recorderGate)
        {
            try { _recorder?.Dispose(); } catch { }
            _recorder = null;
        }
    }

    // MARK: - Command Senders (Validated Before Sending; No Optimistic Fake Success)

    private async Task<bool> SendCommandAsync(string action, Dictionary<string, object?> parameters)
    {
        var client = _client;
        if (client is null || !client.IsConnected)
        {
            AddLog($"Not connected; '{action}' was not sent.");
            return false;
        }

        ulong baseRev;
        lock (_stateGate) baseRev = _stateRevision;

        _commandState.Text = $"Pending: {action}…";
        string cmdId = await client.SendCommandAsync(action, parameters, baseRev);
        AddLog($"Sent {action} (id {cmdId[..8]}, baseRev {baseRev}). Awaiting iPhone confirmation…");
        return true;
    }

    private async Task RequestKeyframeSilentlyAsync()
    {
        var client = _client;
        if (client is null || !client.IsConnected) return;
        try
        {
            ulong rev;
            lock (_stateGate) rev = _stateRevision;
            await client.SendCommandAsync("requestKeyframe", new Dictionary<string, object?>(), rev);
        }
        catch { }
    }

    private async Task ApplyCameraAsync()
    {
        if (_cameraBox.SelectedItem is not CameraCapability cam)
        {
            AddLog("Wait for iPhone camera capabilities before selecting a camera.");
            return;
        }
        await SendCommandAsync("selectCamera", new Dictionary<string, object?> { ["cameraId"] = cam.Id });
    }

    private async Task ApplyModeAsync()
    {
        string mode = _modeBox.Text;
        if (mode is not ("standard" or "cinematic" or "depth"))
        {
            AddLog("Select a valid capture mode.");
            return;
        }
        await SendCommandAsync("setCaptureMode", new Dictionary<string, object?> { ["mode"] = mode });
    }

    private async Task ApplyFormatAsync()
    {
        if (_resolutionBox.SelectedItem is not ResolutionChoice res)
        {
            AddLog("Select a supported resolution from the list.");
            return;
        }
        if (!int.TryParse(_fpsBox.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out int fps) || fps <= 0)
        {
            AddLog("Select a supported frame rate from the list.");
            return;
        }
        await SendCommandAsync("setFormat", new Dictionary<string, object?>
        {
            ["width"] = res.Width,
            ["height"] = res.Height,
            ["fps"] = fps
        });
    }

    private async Task ApplyCodecAsync()
    {
        string codec = _codecBox.Text.ToLowerInvariant();
        if (codec is not ("hevc" or "h264"))
        {
            AddLog("Select either hevc or h264.");
            return;
        }
        int bitrate = Math.Clamp((int)_bitrate.Value, 2000, 100000);
        await SendCommandAsync("setCodecAndBitrate", new Dictionary<string, object?>
        {
            ["codec"] = codec,
            ["bitrateKbps"] = bitrate
        });
    }

    private Task RequestKeyframeAsync()
        => SendCommandAsync("requestKeyframe", new Dictionary<string, object?>());

    private Task ApplyZoomAsync()
        => SendCommandAsync("setZoom", new Dictionary<string, object?> { ["zoomFactor"] = (double)_zoom.Value });

    private async Task ApplyFocusAsync()
    {
        bool isCinematic = string.Equals(_lastConfirmedState?.CaptureMode, "cinematic", StringComparison.OrdinalIgnoreCase);
        var parameters = new Dictionary<string, object?>();

        if (isCinematic)
        {
            parameters["mode"] = "continuousAuto";
            parameters["pointX"] = (double)_focusPointX.Value;
            parameters["pointY"] = (double)_focusPointY.Value;
            parameters["cinematicFocusStyle"] = _cinematicFocusStyle.Text;
        }
        else
        {
            string mode = _focusMode.Text;
            parameters["mode"] = mode;
            if (mode == "locked")
            {
                parameters["lensPosition"] = (double)_lensPosition.Value;
            }
            if (_useFocusPoint.Checked)
            {
                parameters["pointX"] = (double)_focusPointX.Value;
                parameters["pointY"] = (double)_focusPointY.Value;
            }
        }

        await SendCommandAsync("setFocus", parameters);
    }

    private async Task ApplyExposureAsync()
    {
        string mode = _exposureMode.Text;
        var parameters = new Dictionary<string, object?> { ["mode"] = mode };
        if (mode == "custom")
        {
            parameters["iso"] = (double)_iso.Value;
            parameters["exposureDurationSeconds"] = (double)_shutter.Value;
        }
        else if (mode == "continuousAuto")
        {
            parameters["exposureBias"] = (double)_exposureBias.Value;
        }
        await SendCommandAsync("setExposure", parameters);
    }

    private async Task ApplyWhiteBalanceAsync()
    {
        string mode = _wbMode.Text;
        var parameters = new Dictionary<string, object?> { ["mode"] = mode };
        if (mode == "locked")
        {
            parameters["temperatureKelvin"] = (double)_kelvin.Value;
            parameters["tint"] = (double)_tint.Value;
        }
        await SendCommandAsync("setWhiteBalance", parameters);
    }

    private Task ApplyApertureAsync()
        => SendCommandAsync("setSimulatedAperture", new Dictionary<string, object?> { ["simulatedAperture"] = (double)_aperture.Value });

    private Task ApplyStabilizationAsync()
        => SendCommandAsync("setStabilization", new Dictionary<string, object?> { ["mode"] = _stabilization.Text });

    private async Task ApplyOrientationAsync()
    {
        if (!int.TryParse(_orientationBox.Text, NumberStyles.Integer, CultureInfo.InvariantCulture, out int deg))
            return;
        await SendCommandAsync("setOrientation", new Dictionary<string, object?> { ["degrees"] = deg });
    }

    private Task ApplyTorchAsync()
        => SendCommandAsync("setTorch", new Dictionary<string, object?>
        {
            ["enabled"] = _torch.Checked,
            ["level"] = (double)_torchLevel.Value
        });

    private async Task ApplyMicrophoneAsync()
    {
        if (_micBox.SelectedItem is not AudioInputCapability mic)
        {
            AddLog("Wait for iPhone microphone list before selecting a microphone.");
            return;
        }
        await SendCommandAsync("setMicrophone", new Dictionary<string, object?> { ["microphoneId"] = mic.Id });
    }

    private async Task TogglePhoneRecordingAsync()
    {
        bool requestedStart = !_isPhoneRecordingConfirmed;
        _remoteRecord.Enabled = false;
        _remoteRecord.Text = requestedStart ? "Starting iPhone recording…" : "Stopping iPhone recording…";
        bool sent = await SendCommandAsync("setRecording", new Dictionary<string, object?> { ["recording"] = requestedStart });
        if (!sent)
        {
            _remoteRecord.Enabled = _client is { IsConnected: true };
            _remoteRecord.Text = _isPhoneRecordingConfirmed ? "Stop iPhone recording" : "Start iPhone recording";
        }
    }

    private async Task TogglePcRecordingAsync()
    {
        PcCaptureRecorder? activeRecorder;
        lock (_recorderGate) activeRecorder = _recorder;

        if (activeRecorder is null)
        {
            WireVideoCodec codec;
            int fps;
            double sr;
            int ch;
            IReadOnlyList<string>? paramSets;
            lock (_stateGate)
            {
                codec = _streamCodec;
                fps = _streamFps > 0 ? _streamFps : 30;
                sr = _audioSampleRate > 0 ? _audioSampleRate : 48_000;
                ch = _audioChannels > 0 ? _audioChannels : 2;
                paramSets = _lastVideoConfig?.ParameterSetsBase64;
            }

            var recorder = new PcCaptureRecorder();
            recorder.DiagnosticMessage += msg => AddLog(msg);
            try
            {
                string folder = recorder.Start(_captureDirectory, codec, fps, sr, ch, paramSets);
                lock (_recorderGate) _recorder = recorder;
                _pcRecord.Text = "Stop PC recording";
                UpdateRecordingStatusLabel();
                AddLog($"PC capture started ({codec}, waiting for IDR keyframe): {folder}");
                await RequestKeyframeSilentlyAsync();
            }
            catch (Exception ex)
            {
                recorder.Dispose();
                AddLog("Could not start PC recording: " + ex.Message);
            }
        }
        else
        {
            lock (_recorderGate) _recorder = null;
            _pcRecord.Text = "Finalizing MP4…";
            _pcRecord.Enabled = false;
            try
            {
                string result = await activeRecorder.StopAsync();
                AddLog(result);
            }
            catch (Exception ex)
            {
                AddLog("PC capture finalization failed: " + ex.Message);
            }
            finally
            {
                activeRecorder.Dispose();
                if (!_isClosing && !IsDisposed)
                {
                    _pcRecord.Text = "Start PC recording";
                    _pcRecord.Enabled = true;
                    UpdateRecordingStatusLabel();
                }
            }
        }
    }

    private void OpenCapturesFolder()
    {
        try
        {
            Directory.CreateDirectory(_captureDirectory);
            Process.Start(new ProcessStartInfo("explorer.exe", _captureDirectory) { UseShellExecute = true });
        }
        catch (Exception ex)
        {
            AddLog("Could not open captures folder: " + ex.Message);
        }
    }

    // MARK: - Incoming GEM1 Packet Dispatch

    private void HandlePacket(GemCameraClient sourceClient, GemPacket packet)
    {
        if (_isClosing || _client != sourceClient) return;

        try
        {
            switch (packet.Header.PacketType)
            {
                case GemPacketType.Hello:
                    HandleHello(packet.Payload);
                    break;
                case GemPacketType.CapabilityManifest:
                    HandleCapabilityManifest(packet.Payload);
                    break;
                case GemPacketType.StateSnapshot:
                    HandleStateSnapshot(packet.Payload);
                    break;
                case GemPacketType.CommandAck:
                    HandleCommandAck(sourceClient, packet.Payload);
                    break;
                case GemPacketType.VideoConfig:
                    HandleVideoConfig(packet.Payload);
                    break;
                case GemPacketType.VideoFrame:
                    HandleVideoFrame(packet.Payload);
                    break;
                case GemPacketType.DepthFrame:
                    HandleDepthFrame(packet.Payload);
                    break;
                case GemPacketType.AudioConfig:
                    HandleAudioConfig(packet.Payload);
                    break;
                case GemPacketType.AudioFrame:
                    HandleAudioFrame(packet.Payload);
                    break;
                case GemPacketType.Telemetry:
                    HandleTelemetry(packet.Payload);
                    break;
                case GemPacketType.ErrorReport:
                    HandleErrorReport(packet.Payload);
                    break;
                default:
                    AddLog($"Ignored unexpected packet type {packet.Header.PacketType}.");
                    break;
            }
        }
        catch (Exception ex)
        {
            AppLogging.WriteError($"HandlePacket({packet.Header.PacketType})", ex);
            AddLog($"Packet handling error ({packet.Header.PacketType}): {ex.Message}");
        }
    }

    private void HandleHello(byte[] payload)
    {
        var hello = JsonSerializer.Deserialize<HelloMessage>(payload, GemProtocolConstants.JsonOptions);
        if (hello is null) return;
        Ui(() => _device.Text = $"{hello.AppName} {hello.AppVersion} · {hello.DeviceName} (iOS {hello.OsVersion})");
        AddLog($"Handshake: {hello.AppName} on {hello.DeviceName} ({hello.DeviceModel}, iOS {hello.OsVersion}).");
    }

    private void HandleCapabilityManifest(byte[] payload)
    {
        var manifest = JsonSerializer.Deserialize<CapabilityManifest>(payload, GemProtocolConstants.JsonOptions);
        if (manifest is null) return;

        lock (_stateGate) _manifest = manifest;

        Ui(() =>
        {
            _syncingControls = true;
            try
            {
                string? currentCamId = _lastConfirmedState?.CameraId;
                _cameraBox.Items.Clear();
                int camCount = 0;
                if (manifest.Cameras is not null)
                {
                    foreach (var cam in manifest.Cameras)
                    {
                        _cameraBox.Items.Add(cam);
                        camCount++;
                    }
                }
                SelectCameraInBox(currentCamId);

                string? currentMicId = _lastConfirmedState?.MicrophoneId;
                _micBox.Items.Clear();
                int micCount = 0;
                if (manifest.AudioInputs is not null)
                {
                    foreach (var mic in manifest.AudioInputs)
                    {
                        _micBox.Items.Add(mic);
                        micCount++;
                    }
                }
                SelectMicrophoneInBox(currentMicId);

                _capabilityState.Text = $"{camCount} camera(s), {micCount} mic(s)";
                RefreshCapabilitiesForActiveCamera();
            }
            finally
            {
                _syncingControls = false;
            }
        });
        AddLog($"Capabilities received: {manifest.Cameras?.Count ?? 0} camera(s), {manifest.AudioInputs?.Count ?? 0} audio input(s).");
    }

    private void HandleStateSnapshot(byte[] payload)
    {
        var snap = JsonSerializer.Deserialize<StateSnapshot>(payload, GemProtocolConstants.JsonOptions);
        if (snap is null) return;

        lock (_stateGate)
        {
            if (snap.StateRevision < _stateRevision)
                return;
            _stateRevision = snap.StateRevision;
            _lastConfirmedState = snap;
            if (snap.Width > 0 && snap.Height > 0)
            {
                _streamWidth = snap.Width;
                _streamHeight = snap.Height;
            }
            if (snap.Fps > 0) _streamFps = snap.Fps;
            if (string.Equals(snap.Codec, "h264", StringComparison.OrdinalIgnoreCase))
                _streamCodec = WireVideoCodec.H264;
            else if (string.Equals(snap.Codec, "hevc", StringComparison.OrdinalIgnoreCase))
                _streamCodec = WireVideoCodec.Hevc;
        }

        Ui(() => ApplyConfirmedStateToUi(snap));
    }

    private void HandleCommandAck(GemCameraClient sourceClient, byte[] payload)
    {
        var ack = JsonSerializer.Deserialize<CommandAck>(payload, GemProtocolConstants.JsonOptions);
        if (ack is null) return;

        lock (_stateGate)
        {
            if (ack.NewRevision > _stateRevision)
                _stateRevision = ack.NewRevision;
        }

        sourceClient.TryCompletePendingCommand(ack.CommandId, out var pending);
        string actionName = pending?.Action ?? "command";
        string detail = string.IsNullOrWhiteSpace(ack.Reason) ? string.Empty : $" — {ack.Reason}";

        Ui(() =>
        {
            _commandState.Text = $"{actionName}: {ack.Status} (rev {ack.NewRevision})";
            if (actionName == "setRecording")
            {
                _remoteRecord.Enabled = _client is { IsConnected: true };
                _remoteRecord.Text = _isPhoneRecordingConfirmed ? "Stop iPhone recording" : "Start iPhone recording";
            }
        });
        AddLog($"ACK [{ack.Status}] {actionName} (rev {ack.NewRevision}){detail}");
    }

    private void HandleVideoConfig(byte[] payload)
    {
        var cfg = JsonSerializer.Deserialize<VideoConfigMessage>(payload, GemProtocolConstants.JsonOptions);
        if (cfg is null) return;

        WireVideoCodec codec = string.Equals(cfg.Codec, "h264", StringComparison.OrdinalIgnoreCase)
            ? WireVideoCodec.H264
            : WireVideoCodec.Hevc;
        int fps = (int)Math.Round(cfg.Fps);

        lock (_stateGate)
        {
            _lastVideoConfig = cfg;
            _streamCodec = codec;
            if (cfg.Width > 0) _streamWidth = cfg.Width;
            if (cfg.Height > 0) _streamHeight = cfg.Height;
            if (fps > 0) _streamFps = fps;
        }

        _preview.UpdateVideoConfig(cfg);
        lock (_recorderGate) _recorder?.UpdateParameterSets(cfg.ParameterSetsBase64);

        Ui(() =>
        {
            _previewState.Text = $"{cfg.Width}×{cfg.Height} @ {cfg.Fps:0.#} FPS · {cfg.Codec.ToUpperInvariant()}";
            _codecState.Text = $"{cfg.Codec.ToUpperInvariant()} · {cfg.BitrateKbps:N0} kbps";
        });
        AddLog($"Video config: {cfg.Codec.ToUpperInvariant()} {cfg.Width}×{cfg.Height} @ {cfg.Fps:0.#} FPS, {cfg.BitrateKbps:N0} kbps ({cfg.ParameterSetsBase64?.Count ?? 0} param sets).");
    }

    private void HandleVideoFrame(byte[] payload)
    {
        if (!VideoFrameHeader.TryDecode(payload, out var hdr, out string error))
        {
            AddLog("Invalid video frame dropped: " + error);
            return;
        }

        int nalLength = payload.Length - GemProtocolConstants.VideoFrameHeaderByteCount;
        if (nalLength <= 0) return;

        byte[] annexB = new byte[nalLength];
        Buffer.BlockCopy(payload, GemProtocolConstants.VideoFrameHeaderByteCount, annexB, 0, nalLength);

        int width, height, fps;
        long totalVideoBytes, depthFrames;
        lock (_stateGate)
        {
            _streamCodec = hdr.Codec;
            _receivedVideoBytes += nalLength;
            totalVideoBytes = _receivedVideoBytes;
            depthFrames = _receivedDepthFrames;
            width = _streamWidth;
            height = _streamHeight;
            fps = _streamFps > 0 ? _streamFps : 30;
        }

        lock (_recorderGate)
        {
            _recorder?.EnqueueVideo(hdr.Codec, annexB, hdr.PtsMicroseconds, hdr.IsKeyframe, hdr.ParameterSetsIncluded);
        }

        if (_previewOn)
        {
            _preview.Enqueue(new PreviewFrameItem(
                Codec: hdr.Codec,
                AnnexBData: annexB,
                IsKeyframe: hdr.IsKeyframe,
                ParameterSetsIncluded: hdr.ParameterSetsIncluded,
                IsDiscontinuity: hdr.IsDiscontinuity,
                Width: width,
                Height: height,
                Fps: fps));
        }

        if (totalVideoBytes % (4 * 1024 * 1024) < nalLength)
        {
            string depthSuffix = depthFrames > 0 ? $" · {depthFrames} depth pkts (ignored for video)" : string.Empty;
            Ui(() => _previewState.Text = $"{width}×{height} · {FormatBytes(totalVideoBytes)} video{depthSuffix}");
        }
    }

    private void HandleDepthFrame(byte[] payload)
    {
        long count;
        lock (_stateGate)
        {
            _receivedDepthFrames++;
            count = _receivedDepthFrames;
        }
        if (count == 1)
        {
            AddLog("Received depthFrame packet (type 12). Depth map visualization is not rendered on Windows; keeping color video decoder isolated.");
        }
    }

    private void HandleAudioConfig(byte[] payload)
    {
        var cfg = JsonSerializer.Deserialize<AudioConfigMessage>(payload, GemProtocolConstants.JsonOptions);
        if (cfg is null) return;

        lock (_stateGate)
        {
            if (cfg.SampleRate > 0) _audioSampleRate = cfg.SampleRate;
            if (cfg.Channels > 0) _audioChannels = cfg.Channels;
        }
        AddLog($"Audio config: {cfg.SampleRate:N0} Hz, {cfg.Channels} ch, {cfg.Codec} ({cfg.BitsPerSample}-bit).");
    }

    private void HandleAudioFrame(byte[] payload)
    {
        if (!AudioFrameHeader.TryDecode(payload, out var hdr, out string error))
        {
            AddLog("Invalid audio frame dropped: " + error);
            return;
        }

        if (hdr.Codec != WireAudioCodec.PcmF32LE) return;

        int pcmLength = payload.Length - GemProtocolConstants.AudioFrameHeaderByteCount;
        int expectedMinBytes = hdr.SampleCount * hdr.Channels * sizeof(float);
        if (pcmLength <= 0 || (expectedMinBytes > 0 && pcmLength < expectedMinBytes))
            return;

        byte[] pcm = new byte[pcmLength];
        Buffer.BlockCopy(payload, GemProtocolConstants.AudioFrameHeaderByteCount, pcm, 0, pcmLength);

        double sampleRate;
        lock (_stateGate)
        {
            sampleRate = _audioSampleRate;
        }

        lock (_recorderGate)
        {
            _recorder?.EnqueueAudio(pcm, hdr.PtsMicroseconds, sampleRate, hdr.Channels);
        }
    }

    private void HandleTelemetry(byte[] payload)
    {
        var t = JsonSerializer.Deserialize<TelemetryMessage>(payload, GemProtocolConstants.JsonOptions);
        if (t is null) return;

        int batteryPct = (int)Math.Round(Math.Clamp(t.BatteryLevel, 0f, 1f) * 100f);
        Ui(() =>
        {
            _telemetryState.Text =
                $"{t.ActualFps:0.0} FPS · {t.EncodedBitrateKbps:N0} kbps · {t.ThermalState} · Bat {batteryPct}% · Drops {t.DroppedFrames} · L {t.LeftRmsDbfs:0} / R {t.RightRmsDbfs:0} dBFS";
        });
    }

    private void HandleErrorReport(byte[] payload)
    {
        var err = JsonSerializer.Deserialize<ErrorReportMessage>(payload, GemProtocolConstants.JsonOptions);
        if (err is null) return;
        AddLog($"iPhone [{err.Severity}/{err.Code}]: {err.Message}");
    }

    // MARK: - Capability-Driven UI Synchronization

    private void ApplyConfirmedStateToUi(StateSnapshot snap)
    {
        _syncingControls = true;
        try
        {
            _modeState.Text = snap.CaptureMode + (snap.IsCinematicMetadataRecording ? " (Editable Metadata)" : string.Empty);
            _formatState.Text = $"{snap.Width}×{snap.Height} @ {snap.Fps} FPS · {snap.OrientationDegrees}°";
            _codecState.Text = $"{snap.Codec.ToUpperInvariant()} · {snap.BitrateKbps:N0} kbps";
            _lensState.Text = $"{snap.ZoomFactor:0.00}× · {snap.FocusMode}" + (snap.FocusMode == "locked" ? $" ({snap.LensPosition:0.00})" : string.Empty);

            _apertureState.Text = snap.IsSimulatedApertureSupported && snap.SimulatedAperture.HasValue
                ? $"Simulated f/{snap.SimulatedAperture.Value:0.1} (Optical fixed f/{snap.PhysicalLensAperture:0.2})"
                : $"Optical f/{snap.PhysicalLensAperture:0.2} (Hardware fixed)";

            _exposureState.Text = $"{snap.ExposureMode} · ISO {snap.Iso:0} · {FormatShutter(snap.ExposureDurationSeconds)} · WB {snap.WhiteBalanceMode} ({snap.TemperatureKelvin:0}K)";

            _audioState.Text = snap.IsAudioAttached
                ? $"Attached ({(string.IsNullOrWhiteSpace(snap.MicrophoneId) ? "Default" : snap.MicrophoneId)})"
                : $"Video-only ({snap.AudioErrorMessage ?? "No mic"})";

            _isPhoneRecordingConfirmed = snap.IsRecordingLocal;
            _remoteRecord.Enabled = _client is { IsConnected: true };
            _remoteRecord.Text = snap.IsRecordingLocal ? "Stop iPhone recording" : "Start iPhone recording";
            UpdateRecordingStatusLabel();

            SelectCameraInBox(snap.CameraId);
            SelectMicrophoneInBox(snap.MicrophoneId);

            if (_modeBox.Items.Contains(snap.CaptureMode))
                _modeBox.SelectedItem = snap.CaptureMode;

            RefreshCapabilitiesForActiveCamera();

            SelectResolutionInBox(snap.Width, snap.Height);
            RefreshFpsForSelectedResolution();
            string fpsText = snap.Fps.ToString(CultureInfo.InvariantCulture);
            if (_fpsBox.Items.Contains(fpsText))
                _fpsBox.SelectedItem = fpsText;

            if (_codecBox.Items.Contains(snap.Codec.ToLowerInvariant()))
                _codecBox.SelectedItem = snap.Codec.ToLowerInvariant();
            SetNumericSafe(_bitrate, snap.BitrateKbps);
            SetNumericSafe(_zoom, SafeDecimal(snap.ZoomFactor, 1m));

            if (_focusMode.Items.Contains(snap.FocusMode))
                _focusMode.SelectedItem = snap.FocusMode;
            SetNumericSafe(_lensPosition, SafeDecimal(snap.LensPosition, 0.5m));

            if (_exposureMode.Items.Contains(snap.ExposureMode))
                _exposureMode.SelectedItem = snap.ExposureMode;
            SetNumericSafe(_iso, SafeDecimal(snap.Iso, 100m));
            if (snap.ExposureDurationSeconds > 0)
                SetNumericSafe(_shutter, SafeDecimal(snap.ExposureDurationSeconds, 0.01667m));
            SetNumericSafe(_exposureBias, SafeDecimal(snap.ExposureBias, 0m));

            if (_wbMode.Items.Contains(snap.WhiteBalanceMode))
                _wbMode.SelectedItem = snap.WhiteBalanceMode;
            SetNumericSafe(_kelvin, SafeDecimal(snap.TemperatureKelvin, 5600m));
            SetNumericSafe(_tint, SafeDecimal(snap.Tint, 0m));

            if (snap.SimulatedAperture.HasValue)
                SetNumericSafe(_aperture, SafeDecimal(snap.SimulatedAperture.Value, 2.8m));

            if (_stabilization.Items.Contains(snap.StabilizationMode))
                _stabilization.SelectedItem = snap.StabilizationMode;

            string orientText = snap.OrientationDegrees.ToString(CultureInfo.InvariantCulture);
            if (_orientationBox.Items.Contains(orientText))
                _orientationBox.SelectedItem = orientText;

            _torch.Checked = snap.TorchEnabled;
            SetNumericSafe(_torchLevel, SafeDecimal(snap.TorchLevel, 1m));

            if (!string.IsNullOrWhiteSpace(snap.WarningMessage))
                AddLog("iPhone warning: " + snap.WarningMessage);
        }
        finally
        {
            _syncingControls = false;
        }
    }

    private void RefreshCapabilitiesForActiveCamera()
    {
        bool connected = _client is { IsConnected: true };
        var cam = GetActiveCameraCapability();
        var state = _lastConfirmedState;
        bool isRecording = state?.IsRecordingLocal == true;
        bool isCinematic = string.Equals(state?.CaptureMode, "cinematic", StringComparison.OrdinalIgnoreCase);

        _cameraBox.Enabled = connected && !isRecording && _cameraBox.Items.Count > 0;
        _applyCameraBtn.Enabled = connected && !isRecording && _cameraBox.SelectedItem is CameraCapability;
        _modeBox.Enabled = connected && !isRecording;
        _applyModeBtn.Enabled = connected && !isRecording;
        _resolutionBox.Enabled = connected && !isRecording;
        _fpsBox.Enabled = connected && !isRecording;
        _applyFormatBtn.Enabled = connected && !isRecording;

        if (cam is not null)
        {
            bool supportsCinematic = cam.Formats?.Any(f => f.SupportsCinematic && (f.CinematicFps?.Count ?? 0) > 0) == true;
            bool supportsDepth = cam.Formats?.Any(f => f.SupportsDepth) == true;

            string? currentMode = _modeBox.SelectedItem as string;
            _modeBox.Items.Clear();
            _modeBox.Items.Add("standard");
            if (supportsCinematic) _modeBox.Items.Add("cinematic");
            if (supportsDepth) _modeBox.Items.Add("depth");
            if (currentMode is not null && _modeBox.Items.Contains(currentMode))
                _modeBox.SelectedItem = currentMode;
            else
                _modeBox.SelectedIndex = 0;

            var activeFormat = FindMatchingFormat(cam, state?.Width ?? 0, state?.Height ?? 0, state?.CaptureMode ?? "standard");

            decimal minZ = SafeDecimal(Math.Max(0.1, cam.MinimumZoom), 1m);
            decimal maxZ = SafeDecimal(Math.Max((double)minZ, cam.MaximumZoom), Math.Max(minZ, 15m));
            if (isCinematic && activeFormat?.CinematicMinZoom is double cMin && activeFormat.CinematicMaxZoom is double cMax &&
                double.IsFinite(cMin) && double.IsFinite(cMax) && cMax >= cMin && cMin > 0)
            {
                minZ = SafeDecimal(cMin, minZ);
                maxZ = SafeDecimal(cMax, maxZ);
            }
            SetNumericBoundsSafe(_zoom, minZ, maxZ);

            if (activeFormat is not null)
            {
                decimal minIso = SafeDecimal(Math.Max(1, activeFormat.MinISO), 25m);
                decimal maxIso = SafeDecimal(Math.Max(activeFormat.MinISO + 1, activeFormat.MaxISO), Math.Max(minIso + 1m, 3200m));
                SetNumericBoundsSafe(_iso, minIso, maxIso);

                double clampedMinExp = double.IsFinite(activeFormat.MinExposureDurationSeconds)
                    ? Math.Clamp(activeFormat.MinExposureDurationSeconds, 0.00001, 1.0)
                    : 0.00005;
                double clampedMaxExp = double.IsFinite(activeFormat.MaxExposureDurationSeconds)
                    ? Math.Clamp(Math.Max(clampedMinExp * 1.1, activeFormat.MaxExposureDurationSeconds), clampedMinExp, 10.0)
                    : Math.Max(clampedMinExp * 1.1, 1.0);
                SetNumericBoundsSafe(_shutter, SafeDecimal(clampedMinExp, 0.00005m), SafeDecimal(clampedMaxExp, 1m));

                string? prevStab = _stabilization.SelectedItem as string;
                _stabilization.Items.Clear();
                var stabModes = activeFormat.StabilizationModes is { Count: > 0 } ? activeFormat.StabilizationModes : new[] { "off" };
                foreach (string m in stabModes) _stabilization.Items.Add(m);
                if (prevStab is not null && _stabilization.Items.Contains(prevStab))
                    _stabilization.SelectedItem = prevStab;
                else if (_stabilization.Items.Count > 0)
                    _stabilization.SelectedIndex = 0;
            }

            bool manualFocusAllowed = connected && cam.SupportsManualFocus && !isCinematic;
            _focusMode.Enabled = manualFocusAllowed;
            _lensPosition.Enabled = manualFocusAllowed;
            _useFocusPoint.Enabled = connected && !isCinematic;
            _focusPointX.Enabled = connected;
            _focusPointY.Enabled = connected;
            _cinematicFocusStyle.Enabled = connected && isCinematic;

            _iso.Enabled = connected && cam.SupportsCustomExposure;
            _shutter.Enabled = connected && cam.SupportsCustomExposure;
            _kelvin.Enabled = connected && cam.SupportsLockedWhiteBalance;
            _tint.Enabled = connected && cam.SupportsLockedWhiteBalance;

            bool simAllowed = connected && !isRecording && state?.IsSimulatedApertureSupported == true;
            if (activeFormat?.MinSimulatedAperture is float minAp && activeFormat.MaxSimulatedAperture is float maxAp &&
                float.IsFinite(minAp) && float.IsFinite(maxAp) && minAp > 0 && maxAp >= minAp)
            {
                SetNumericBoundsSafe(_aperture, SafeDecimal(minAp, 1.4m), SafeDecimal(maxAp, 16m));
            }
            _aperture.Enabled = simAllowed;
            _applyApertureBtn.Enabled = simAllowed;

            _torch.Enabled = connected && cam.HasTorch;
            _torchLevel.Enabled = connected && cam.HasTorch;
            _applyTorchBtn.Enabled = connected && cam.HasTorch;

            RefreshFormatsForSelectedCameraAndMode();
        }
    }

    private void RefreshFormatsForSelectedCameraAndMode()
    {
        var cam = GetActiveCameraCapability();
        if (cam?.Formats is null || cam.Formats.Count == 0) return;

        string mode = _modeBox.SelectedItem as string ?? "standard";
        var matching = cam.Formats.Where(f =>
            mode == "cinematic" ? (f.SupportsCinematic && (f.CinematicFps?.Count ?? 0) > 0)
            : mode == "depth" ? f.SupportsDepth
            : (f.Fps?.Count ?? 0) > 0).ToList();

        var uniqueRes = matching
            .Select(f => new ResolutionChoice(f.Width, f.Height))
            .Distinct()
            .OrderByDescending(r => r.Width * r.Height)
            .ToList();

        var previous = _resolutionBox.SelectedItem as ResolutionChoice;
        _resolutionBox.Items.Clear();
        foreach (var r in uniqueRes) _resolutionBox.Items.Add(r);

        if (previous is not null && _resolutionBox.Items.Contains(previous))
            _resolutionBox.SelectedItem = previous;
        else if (_resolutionBox.Items.Count > 0)
            _resolutionBox.SelectedIndex = 0;

        RefreshFpsForSelectedResolution();
    }

    private void RefreshFpsForSelectedResolution()
    {
        var cam = GetActiveCameraCapability();
        if (cam?.Formats is null || _resolutionBox.SelectedItem is not ResolutionChoice res) return;

        string mode = _modeBox.SelectedItem as string ?? "standard";
        var rates = new SortedSet<int>();
        foreach (var f in cam.Formats)
        {
            if (f.Width != res.Width || f.Height != res.Height) continue;
            if (mode == "cinematic")
            {
                if (f.SupportsCinematic && f.CinematicFps is not null)
                    foreach (int r in f.CinematicFps) rates.Add(r);
            }
            else if (mode == "depth")
            {
                if (f.SupportsDepth && f.Fps is not null)
                    foreach (int r in f.Fps) rates.Add(r);
            }
            else
            {
                if (f.Fps is not null)
                    foreach (int r in f.Fps) rates.Add(r);
            }
        }

        string? prev = _fpsBox.SelectedItem as string;
        _fpsBox.Items.Clear();
        foreach (int r in rates) _fpsBox.Items.Add(r.ToString(CultureInfo.InvariantCulture));
        if (prev is not null && _fpsBox.Items.Contains(prev))
            _fpsBox.SelectedItem = prev;
        else if (_fpsBox.Items.Count > 0)
            _fpsBox.SelectedIndex = _fpsBox.Items.Count - 1;
    }

    private CameraCapability? GetActiveCameraCapability()
    {
        if (_cameraBox.SelectedItem is CameraCapability selected)
            return selected;
        CapabilityManifest? manifest;
        string? activeId;
        lock (_stateGate)
        {
            manifest = _manifest;
            activeId = _lastConfirmedState?.CameraId;
        }
        if (manifest?.Cameras is null) return null;
        return manifest.Cameras.FirstOrDefault(c => c.Id == activeId) ?? manifest.Cameras.FirstOrDefault();
    }

    private static CameraFormatCapability? FindMatchingFormat(CameraCapability cam, int width, int height, string mode)
    {
        if (cam.Formats is null || cam.Formats.Count == 0) return null;
        return cam.Formats.FirstOrDefault(f =>
                   f.Width == width && f.Height == height &&
                   (mode != "cinematic" || f.SupportsCinematic) &&
                   (mode != "depth" || f.SupportsDepth))
               ?? cam.Formats.FirstOrDefault(f => f.Width == width && f.Height == height)
               ?? cam.Formats[0];
    }

    private void SelectCameraInBox(string? cameraId)
    {
        if (string.IsNullOrWhiteSpace(cameraId))
        {
            if (_cameraBox.Items.Count > 0 && _cameraBox.SelectedIndex < 0) _cameraBox.SelectedIndex = 0;
            return;
        }
        for (int i = 0; i < _cameraBox.Items.Count; i++)
        {
            if (_cameraBox.Items[i] is CameraCapability c && c.Id == cameraId)
            {
                _cameraBox.SelectedIndex = i;
                return;
            }
        }
        if (_cameraBox.Items.Count > 0 && _cameraBox.SelectedIndex < 0) _cameraBox.SelectedIndex = 0;
    }

    private void SelectMicrophoneInBox(string? micId)
    {
        if (string.IsNullOrWhiteSpace(micId))
        {
            if (_micBox.Items.Count > 0 && _micBox.SelectedIndex < 0) _micBox.SelectedIndex = 0;
            return;
        }
        for (int i = 0; i < _micBox.Items.Count; i++)
        {
            if (_micBox.Items[i] is AudioInputCapability m && m.Id == micId)
            {
                _micBox.SelectedIndex = i;
                return;
            }
        }
        if (_micBox.Items.Count > 0 && _micBox.SelectedIndex < 0) _micBox.SelectedIndex = 0;
    }

    private void SelectResolutionInBox(int width, int height)
    {
        var target = new ResolutionChoice(width, height);
        for (int i = 0; i < _resolutionBox.Items.Count; i++)
        {
            if (_resolutionBox.Items[i] is ResolutionChoice r && r == target)
            {
                _resolutionBox.SelectedIndex = i;
                return;
            }
        }
    }

    private void UpdateDiscoveredEndpoints(IReadOnlyList<DiscoveredCameraEndpoint> endpoints)
    {
        var current = _discoveredBox.SelectedItem as DiscoveredCameraEndpoint;
        _discoveredBox.Items.Clear();
        if (endpoints.Count == 0)
        {
            _discoveredBox.Items.Add("No iPhone found yet (enter IP manually)");
            _discoveredBox.SelectedIndex = 0;
            return;
        }

        foreach (var ep in endpoints) _discoveredBox.Items.Add(ep);
        if (current is not null)
        {
            for (int i = 0; i < _discoveredBox.Items.Count; i++)
            {
                if (_discoveredBox.Items[i] is DiscoveredCameraEndpoint ep && ep.Host == current.Host && ep.Port == current.Port)
                {
                    _discoveredBox.SelectedIndex = i;
                    return;
                }
            }
        }
        _discoveredBox.SelectedIndex = 0;
    }

    private void UpdateRecordingStatusLabel()
    {
        bool pcActive;
        lock (_recorderGate) pcActive = _recorder is not null;

        _recordState.Text = (_isPhoneRecordingConfirmed, pcActive) switch
        {
            (true, true) => "Recording on iPhone + PC",
            (true, false) => "Recording on iPhone",
            (false, true) => "Recording on PC",
            _ => "Idle"
        };
    }

    private void SetConnectedControlsEnabled(bool connected)
    {
        _cameraBox.Enabled = connected;
        _applyCameraBtn.Enabled = connected;
        _modeBox.Enabled = connected;
        _applyModeBtn.Enabled = connected;
        _resolutionBox.Enabled = connected;
        _fpsBox.Enabled = connected;
        _applyFormatBtn.Enabled = connected;
        _codecBox.Enabled = connected;
        _bitrate.Enabled = connected;
        _applyCodecBtn.Enabled = connected;
        _requestKeyframeBtn.Enabled = connected;
        _zoom.Enabled = connected;
        _applyZoomBtn.Enabled = connected;
        _focusMode.Enabled = connected;
        _lensPosition.Enabled = connected;
        _useFocusPoint.Enabled = connected;
        _focusPointX.Enabled = connected;
        _focusPointY.Enabled = connected;
        _cinematicFocusStyle.Enabled = connected;
        _applyFocusBtn.Enabled = connected;
        _exposureMode.Enabled = connected;
        _iso.Enabled = connected;
        _shutter.Enabled = connected;
        _exposureBias.Enabled = connected;
        _applyExposureBtn.Enabled = connected;
        _wbMode.Enabled = connected;
        _kelvin.Enabled = connected;
        _tint.Enabled = connected;
        _applyWbBtn.Enabled = connected;
        _aperture.Enabled = false;
        _applyApertureBtn.Enabled = false;
        _stabilization.Enabled = connected;
        _applyStabilizationBtn.Enabled = connected;
        _orientationBox.Enabled = connected;
        _applyOrientationBtn.Enabled = connected;
        _torch.Enabled = connected;
        _torchLevel.Enabled = connected;
        _applyTorchBtn.Enabled = connected;
        _micBox.Enabled = connected;
        _applyMicBtn.Enabled = connected;
        _remoteRecord.Enabled = connected;
        _pcRecord.Enabled = connected;
    }

    // MARK: - UI Helpers

    private void Ui(Action action)
    {
        if (_isClosing || IsDisposed || Disposing || !IsHandleCreated) return;
        try
        {
            if (InvokeRequired)
            {
                BeginInvoke(() =>
                {
                    if (!_isClosing && !IsDisposed && !Disposing)
                        action();
                });
            }
            else
            {
                action();
            }
        }
        catch (ObjectDisposedException) { }
        catch (InvalidOperationException) { }
    }

    private void AddLog(string message)
    {
        AppLogging.WriteInfo(message);
        Ui(() =>
        {
            if (_log.TextLength > 64_000)
                _log.Text = _log.Text[^32_000..];
            _log.AppendText($"[{DateTime.Now:HH:mm:ss}] {message}{Environment.NewLine}");
        });
    }

    private static decimal SafeDecimal(double value, decimal fallback)
    {
        if (!double.IsFinite(value)) return fallback;
        double clamped = Math.Clamp(value, -1_000_000.0, 1_000_000.0);
        return (decimal)clamped;
    }

    private static Label ValueLabel(string value) => new()
    {
        Text = value,
        AutoSize = true,
        ForeColor = Color.White,
        Font = new Font("Segoe UI Semibold", 9F)
    };

    private static ComboBox Combo(IEnumerable<string> items, int width)
    {
        var box = new ComboBox { Width = width, DropDownStyle = ComboBoxStyle.DropDownList };
        box.Items.AddRange(items.Cast<object>().ToArray());
        if (box.Items.Count > 0) box.SelectedIndex = 0;
        return box;
    }

    private static NumericUpDown Number(decimal min, decimal max, decimal value, int decimals, int width) => new()
    {
        Minimum = min,
        Maximum = max,
        Value = Math.Clamp(value, min, max),
        DecimalPlaces = decimals,
        Increment = decimals == 0 ? 1 : (decimals == 1 ? 0.1m : (decimals == 2 ? 0.05m : 0.001m)),
        Width = width
    };

    private static void SetNumericBoundsSafe(NumericUpDown control, decimal min, decimal max)
    {
        if (max < min) max = min;
        decimal clampedCurrent = Math.Clamp(control.Value, min, max);
        if (min > control.Maximum)
        {
            control.Maximum = max;
            control.Minimum = min;
        }
        else
        {
            control.Minimum = min;
            control.Maximum = max;
        }
        control.Value = clampedCurrent;
    }

    private static void SetNumericSafe(NumericUpDown control, decimal value)
    {
        control.Value = Math.Clamp(value, control.Minimum, control.Maximum);
    }

    private Button MakeButton(string text, Func<Task> action)
    {
        var button = new Button
        {
            Text = text,
            AutoSize = true,
            MinimumSize = new Size(145, 28),
            BackColor = Color.FromArgb(53, 68, 88),
            ForeColor = Color.White,
            FlatStyle = FlatStyle.Flat,
            Margin = new Padding(0, 0, 8, 0)
        };
        button.FlatAppearance.BorderColor = Color.FromArgb(80, 100, 125);
        button.Click += async (_, _) =>
        {
            button.Enabled = false;
            try
            {
                await action();
            }
            catch (Exception ex)
            {
                AddLog($"{text} failed: {ex.Message}");
            }
            finally
            {
                if (!_isClosing && !IsDisposed && !button.IsDisposed)
                    button.Enabled = _client is { IsConnected: true };
            }
        };
        return button;
    }

    private static void AddSection(FlowLayoutPanel panel, string text)
    {
        panel.Controls.Add(new Label
        {
            Text = text,
            AutoSize = true,
            Margin = new Padding(0, 14, 0, 4),
            ForeColor = Color.FromArgb(120, 190, 255),
            Font = new Font("Segoe UI Semibold", 9.5F)
        });
    }

    private static void AddRow(FlowLayoutPanel panel, string title, Control control)
    {
        var row = new FlowLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            WrapContents = false,
            Margin = new Padding(0, 2, 0, 2)
        };
        if (title.Length > 0)
        {
            row.Controls.Add(new Label
            {
                Text = title,
                Width = 142,
                Height = 26,
                TextAlign = ContentAlignment.MiddleLeft,
                ForeColor = Color.Gainsboro,
                Margin = new Padding(0, 2, 4, 0)
            });
        }
        else
        {
            row.Controls.Add(new Label { Width = 142, Height = 1, Margin = new Padding(0, 0, 4, 0) });
        }
        control.Margin = new Padding(0, 2, 0, 0);
        row.Controls.Add(control);
        panel.Controls.Add(row);
    }

    private static void AddReadRow(FlowLayoutPanel panel, string title, Label value)
    {
        var row = new FlowLayoutPanel
        {
            AutoSize = true,
            AutoSizeMode = AutoSizeMode.GrowAndShrink,
            WrapContents = false,
            Margin = new Padding(0, 1, 0, 1)
        };
        row.Controls.Add(new Label
        {
            Text = title,
            Width = 142,
            Height = 22,
            ForeColor = Color.Silver,
            TextAlign = ContentAlignment.MiddleLeft,
            Margin = new Padding(0)
        });
        value.Margin = new Padding(0, 2, 0, 0);
        row.Controls.Add(value);
        panel.Controls.Add(row);
    }

    private static string FormatShutter(double seconds)
    {
        if (seconds <= 0 || double.IsNaN(seconds) || double.IsInfinity(seconds)) return "Auto";
        return seconds < 0.5 ? $"1/{Math.Round(1.0 / seconds):0}s" : $"{seconds:0.00}s";
    }

    private static string FormatBytes(long value) => value switch
    {
        >= 1_073_741_824 => $"{value / 1_073_741_824d:F1} GB",
        >= 1_048_576 => $"{value / 1_048_576d:F1} MB",
        >= 1024 => $"{value / 1024d:F1} KB",
        _ => $"{value} B"
    };
}
