using System.Buffers.Binary;
using System.Diagnostics;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace GemCameraStudio;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        try
        {
            ApplicationConfiguration.Initialize();
            Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
            Application.ThreadException += (_, args) => ShowStartupError(args.Exception);
            AppDomain.CurrentDomain.UnhandledException += (_, args) =>
            {
                if (args.ExceptionObject is Exception exception)
                    ShowStartupError(exception);
            };
            Application.Run(new GemCameraForm());
        }
        catch (Exception ex)
        {
            ShowStartupError(ex);
        }
    }

    private static void ShowStartupError(Exception exception)
    {
        string folder = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "GemCameraStudio");
        string logPath = Path.Combine(folder, "startup.log");
        string details = $"[{DateTime.Now:O}] {exception}{Environment.NewLine}{Environment.NewLine}";
        try
        {
            Directory.CreateDirectory(folder);
            File.AppendAllText(logPath, details);
        }
        catch { }

        try
        {
            MessageBox.Show(
                $"Gem Camera Studio could not start.\n\n{exception.Message}\n\nDetails: {logPath}",
                "Gem Camera Studio — Startup Error",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error);
        }
        catch { }
    }
}

internal sealed class GemCameraForm : Form
{
    private readonly TextBox _ip = new() { Text = "192.168.1.100", Width = 150 };
    private readonly NumericUpDown _port = new() { Minimum = 1, Maximum = 65535, Value = 48210, Width = 82 };
    private readonly Button _connect = new() { Text = "Connect", Width = 100 };
    private readonly Label _connection = new() { Text = "Disconnected", AutoSize = true, ForeColor = Color.Silver };
    private readonly Label _device = ValueLabel("Waiting for iPhone");
    private readonly Label _modeState = ValueLabel("—");
    private readonly Label _formatState = ValueLabel("—");
    private readonly Label _codecState = ValueLabel("—");
    private readonly Label _lensState = ValueLabel("—");
    private readonly Label _recordState = ValueLabel("—");
    private readonly Label _telemetryState = ValueLabel("—");
    private readonly Label _capabilityState = ValueLabel("Not received");
    private readonly Label _previewState = ValueLabel("Waiting for video");
    private readonly ComboBox _cameraBox = Combo(new[] { "Waiting for camera list" }, 240);
    private readonly ComboBox _modeBox = Combo(new[] { "standard", "cinematic", "depth" }, 125);
    private readonly NumericUpDown _width = Number(320, 7680, 1920, 0, 120);
    private readonly NumericUpDown _height = Number(240, 4320, 1080, 0, 120);
    private readonly ComboBox _fps = Combo(new[] { "24", "25", "30", "48", "50", "60", "100", "120" }, 80);
    private readonly ComboBox _codec = Combo(new[] { "hevc", "h264" }, 90);
    private readonly NumericUpDown _bitrate = Number(2000, 100000, 20000, 0, 110);
    private readonly NumericUpDown _zoom = Number(1, 100, 1, 1, 95);
    private readonly ComboBox _focusMode = Combo(new[] { "continuousAuto", "locked" }, 135);
    private readonly NumericUpDown _lensPosition = Number(0, 1, 0.5m, 2, 95);
    private readonly ComboBox _exposureMode = Combo(new[] { "continuousAuto", "custom" }, 135);
    private readonly NumericUpDown _iso = Number(25, 100000, 100, 0, 90);
    private readonly NumericUpDown _shutter = Number(0.00001m, 10, 0.01m, 5, 100);
    private readonly NumericUpDown _exposureBias = Number(-8, 8, 0, 1, 75);
    private readonly ComboBox _wbMode = Combo(new[] { "continuousAuto", "locked" }, 135);
    private readonly NumericUpDown _kelvin = Number(2000, 10000, 5600, 0, 90);
    private readonly NumericUpDown _tint = Number(-150, 150, 0, 1, 75);
    private readonly NumericUpDown _aperture = Number(1.4m, 22, 2.8m, 1, 90);
    private readonly ComboBox _stabilization = Combo(new[] { "off", "standard", "cinematic", "auto" }, 120);
    private readonly CheckBox _torch = new() { Text = "Torch enabled", AutoSize = true };
    private readonly CheckBox _previewEnabled = new() { Text = "Open live preview window", Checked = true, AutoSize = true };
    private readonly Button _remoteRecord = new() { Text = "Start iPhone recording", Width = 190 };
    private readonly Button _pcRecord = new() { Text = "Start PC recording", Width = 190 };
    private readonly Button _openCaptures = new() { Text = "Open captures folder", Width = 190 };
    private readonly TextBox _log = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill, BackColor = Color.FromArgb(18, 21, 27), ForeColor = Color.Gainsboro, BorderStyle = BorderStyle.FixedSingle, Font = new Font("Consolas", 9) };

    private GemCameraClient? _client;
    private readonly VideoPreviewPlayer _preview = new();
    private PcCaptureRecorder? _recorder;
    private readonly object _recorderGate = new();
    private volatile bool _previewOn = true;
    private ulong _stateRevision;
    private readonly object _revisionGate = new();
    private string _videoCodec = "hevc";
    private int _videoWidth = 0, _videoHeight = 0, _videoFps = 30, _videoBitrate = 0;
    private double _audioSampleRate = 48000;
    private int _audioChannels = 2;
    private long _receivedVideoBytes, _receivedAudioBytes;
    private string _captureDirectory = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "Gem Camera Captures");

    public GemCameraForm()
    {
        Text = "Gem Camera Studio";
        MinimumSize = new Size(1050, 700);
        Size = new Size(1260, 860);
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Color.FromArgb(27, 31, 39);
        ForeColor = Color.Gainsboro;
        Font = new Font("Segoe UI", 9F);
        BuildLayout();
        _connect.Click += async (_, _) => await ToggleConnectionAsync();
        _remoteRecord.Click += async (_, _) => await TogglePhoneRecordingAsync();
        _pcRecord.Click += async (_, _) => await TogglePcRecordingAsync();
        _openCaptures.Click += (_, _) => OpenCapturesFolder();
        _previewEnabled.CheckedChanged += (_, _) => _previewOn = _previewEnabled.Checked;
        FormClosing += (_, _) => Disconnect();
        AddLog("Gem Camera Studio ready. Connect your iPhone and PC to the same Wi-Fi network.");
        AddLog("On the iPhone, open Gem Camera and keep the camera app in the foreground.");
    }

    private void BuildLayout()
    {
        var top = new FlowLayoutPanel
        {
            Dock = DockStyle.Top, Height = 56, Padding = new Padding(12, 10, 10, 6),
            BackColor = Color.FromArgb(36, 42, 52), WrapContents = false
        };
        top.Controls.Add(new Label { Text = "iPhone IP", AutoSize = true, Margin = new Padding(0, 8, 6, 0) });
        top.Controls.Add(_ip);
        top.Controls.Add(new Label { Text = "Port", AutoSize = true, Margin = new Padding(12, 8, 5, 0) });
        top.Controls.Add(_port);
        top.Controls.Add(_connect);
        top.Controls.Add(_connection);
        _connection.Margin = new Padding(12, 8, 0, 0);
        Controls.Add(top);

        // SplitContainer validates its splitter and minimum panel sizes against its
        // current (tiny default) size. Setting 570/400/300 in the object initializer
        // throws before the form is shown, which makes the EXE appear not to open.
        // Apply these values only after WinForms has laid out the form at its real size.
        var split = new SplitContainer
        {
            Dock = DockStyle.Fill,
            BackColor = BackColor,
            FixedPanel = FixedPanel.Panel2
        };
        Shown += (_, _) =>
        {
            int usableWidth = split.ClientSize.Width - split.SplitterWidth;
            int panel1Minimum = 400;
            int panel2Minimum = 300;
            if (usableWidth >= panel1Minimum + panel2Minimum)
            {
                split.Panel1MinSize = panel1Minimum;
                split.Panel2MinSize = panel2Minimum;
                split.SplitterDistance = Math.Clamp(570, panel1Minimum, usableWidth - panel2Minimum);
            }
        };
        Controls.Add(split);
        split.BringToFront();

        var settings = new FlowLayoutPanel
        {
            Dock = DockStyle.Fill, AutoScroll = true, FlowDirection = FlowDirection.TopDown,
            WrapContents = false, Padding = new Padding(12), BackColor = Color.FromArgb(27, 31, 39)
        };
        split.Panel1.Controls.Add(settings);

        AddSection(settings, "CAMERA STATUS");
        AddReadRow(settings, "Device", _device);
        AddReadRow(settings, "Capture mode", _modeState);
        AddReadRow(settings, "Format", _formatState);
        AddReadRow(settings, "Codec / bitrate", _codecState);
        AddReadRow(settings, "Zoom / focus", _lensState);
        AddReadRow(settings, "Recording", _recordState);
        AddReadRow(settings, "Telemetry", _telemetryState);
        AddReadRow(settings, "Camera features", _capabilityState);
        AddReadRow(settings, "Live stream", _previewState);

        AddSection(settings, "CAMERA SELECTION");
        AddRow(settings, "Camera", _cameraBox);
        AddRow(settings, "", MakeButton("Select camera", async () =>
        {
            if (_cameraBox.SelectedItem is CameraChoice item)
                await SendCommandAsync("selectCamera", new Dictionary<string, object?> { ["cameraId"] = item.Id });
        }));

        AddSection(settings, "CAPTURE MODE & FORMAT");
        AddRow(settings, "Mode", _modeBox);
        AddRow(settings, "", MakeButton("Apply mode", async () =>
            await SendCommandAsync("setCaptureMode", new Dictionary<string, object?> { ["mode"] = _modeBox.Text })));
        var formatPanel = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0) };
        formatPanel.Controls.Add(new Label { Text = "W", AutoSize = true, Margin = new Padding(0, 7, 3, 0) });
        formatPanel.Controls.Add(_width);
        formatPanel.Controls.Add(new Label { Text = "H", AutoSize = true, Margin = new Padding(7, 7, 3, 0) });
        formatPanel.Controls.Add(_height);
        formatPanel.Controls.Add(new Label { Text = "FPS", AutoSize = true, Margin = new Padding(7, 7, 3, 0) });
        formatPanel.Controls.Add(_fps);
        AddRow(settings, "Resolution", formatPanel);
        AddRow(settings, "", MakeButton("Apply format", async () =>
            await SendCommandAsync("setFormat", new Dictionary<string, object?>
            {
                ["width"] = (int)_width.Value, ["height"] = (int)_height.Value,
                ["fps"] = int.Parse(_fps.Text)
            })));

        AddSection(settings, "VIDEO ENCODING");
        AddRow(settings, "Codec", _codec);
        AddRow(settings, "Bitrate (kbps)", _bitrate);
        AddRow(settings, "", MakeButton("Apply codec / bitrate", async () =>
            await SendCommandAsync("setCodecAndBitrate", new Dictionary<string, object?>
            {
                ["codec"] = _codec.Text, ["bitrateKbps"] = (int)_bitrate.Value
            })));

        AddSection(settings, "LENS & FOCUS");
        AddRow(settings, "Zoom factor", _zoom);
        AddRow(settings, "", MakeButton("Apply zoom", async () =>
            await SendCommandAsync("setZoom", new Dictionary<string, object?> { ["zoomFactor"] = (double)_zoom.Value })));
        AddRow(settings, "Focus mode", _focusMode);
        AddRow(settings, "Manual lens position", _lensPosition);
        AddRow(settings, "", MakeButton("Apply focus", async () =>
        {
            var parameters = new Dictionary<string, object?> { ["mode"] = _focusMode.Text };
            if (_focusMode.Text == "locked") parameters["lensPosition"] = (double)_lensPosition.Value;
            await SendCommandAsync("setFocus", parameters);
        }));

        AddSection(settings, "EXPOSURE");
        AddRow(settings, "Exposure mode", _exposureMode);
        AddRow(settings, "ISO", _iso);
        AddRow(settings, "Shutter (seconds)", _shutter);
        AddRow(settings, "Exposure bias (EV)", _exposureBias);
        AddRow(settings, "", MakeButton("Apply exposure", async () =>
            await SendCommandAsync("setExposure", new Dictionary<string, object?>
            {
                ["mode"] = _exposureMode.Text, ["iso"] = (double)_iso.Value,
                ["exposureDurationSeconds"] = (double)_shutter.Value, ["exposureBias"] = (double)_exposureBias.Value
            })));

        AddSection(settings, "WHITE BALANCE & CINEMATIC");
        AddRow(settings, "White balance", _wbMode);
        AddRow(settings, "Temperature (K)", _kelvin);
        AddRow(settings, "Tint", _tint);
        AddRow(settings, "", MakeButton("Apply white balance", async () =>
            await SendCommandAsync("setWhiteBalance", new Dictionary<string, object?>
            {
                ["mode"] = _wbMode.Text, ["temperatureKelvin"] = (double)_kelvin.Value, ["tint"] = (double)_tint.Value
            })));
        AddRow(settings, "Simulated f-stop", _aperture);
        AddRow(settings, "", MakeButton("Apply aperture", async () =>
            await SendCommandAsync("setSimulatedAperture", new Dictionary<string, object?> { ["simulatedAperture"] = (double)_aperture.Value })));
        AddRow(settings, "Stabilization", _stabilization);
        AddRow(settings, "", MakeButton("Apply stabilization", async () =>
            await SendCommandAsync("setStabilization", new Dictionary<string, object?> { ["mode"] = _stabilization.Text })));
        AddRow(settings, "", _torch);
        AddRow(settings, "", MakeButton("Apply torch", async () =>
            await SendCommandAsync("setTorch", new Dictionary<string, object?> { ["enabled"] = _torch.Checked, ["level"] = 1.0 })));

        AddSection(settings, "RECORDING & PREVIEW");
        AddRow(settings, "", _previewEnabled);
        AddRow(settings, "", _remoteRecord);
        AddRow(settings, "", _pcRecord);
        AddRow(settings, "", _openCaptures);

        var right = new TableLayoutPanel
        {
            Dock = DockStyle.Fill, ColumnCount = 1, RowCount = 3, Padding = new Padding(12),
            BackColor = Color.FromArgb(23, 27, 34)
        };
        right.RowStyles.Add(new RowStyle(SizeType.Absolute, 48));
        right.RowStyles.Add(new RowStyle(SizeType.Absolute, 150));
        right.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        right.Controls.Add(new Label
        {
            Text = "GEM CAMERA LINK", Font = new Font("Segoe UI Semibold", 14),
            ForeColor = Color.White, Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft
        }, 0, 0);
        var help = new Label
        {
            Dock = DockStyle.Fill, ForeColor = Color.Silver,
            Text = "1. Connect iPhone and PC to the same Wi-Fi.\r\n2. Find the iPhone's local IP in iOS Wi-Fi settings.\r\n3. Open Gem Camera, enter that IP above, and press Connect.\r\n4. Live video opens in a separate preview window when FFplay is bundled.",
            AutoSize = false
        };
        right.Controls.Add(help, 0, 1);
        right.Controls.Add(_log, 0, 2);
        split.Panel2.Controls.Add(right);
    }

    private static Label ValueLabel(string value) => new()
    {
        Text = value, AutoSize = true, ForeColor = Color.White,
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
        Minimum = min, Maximum = max, Value = value, DecimalPlaces = decimals,
        Increment = decimals == 0 ? 1 : (decimals == 1 ? 0.1m : 0.001m), Width = width
    };

    private static Button MakeButton(string text, Func<Task> action)
    {
        var button = new Button { Text = text, AutoSize = true, MinimumSize = new Size(150, 30), BackColor = Color.FromArgb(53, 68, 88), ForeColor = Color.White, FlatStyle = FlatStyle.Flat };
        button.FlatAppearance.BorderColor = Color.FromArgb(80, 100, 125);
        button.Click += async (_, _) =>
        {
            button.Enabled = false;
            try { await action(); }
            catch (Exception ex) { MessageBox.Show(ex.Message, "Gem Camera", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
            finally { button.Enabled = true; }
        };
        return button;
    }

    private static void AddSection(FlowLayoutPanel panel, string text)
    {
        panel.Controls.Add(new Label
        {
            Text = text, Width = 515, Height = 27, Margin = new Padding(0, 14, 0, 4),
            ForeColor = Color.FromArgb(120, 190, 255), Font = new Font("Segoe UI Semibold", 10)
        });
    }

    private static void AddRow(FlowLayoutPanel panel, string title, Control control)
    {
        var row = new FlowLayoutPanel { Width = 525, Height = Math.Max(34, control.Height + 4), WrapContents = false, Margin = new Padding(0, 2, 0, 2) };
        if (title.Length > 0)
            row.Controls.Add(new Label { Text = title, Width = 142, Height = 28, TextAlign = ContentAlignment.MiddleLeft, ForeColor = Color.Gainsboro, Margin = new Padding(0, 2, 4, 0) });
        else row.Controls.Add(new Label { Width = 0, Height = 1, Margin = new Padding(0) });
        control.Margin = new Padding(0, 2, 0, 0);
        row.Controls.Add(control);
        panel.Controls.Add(row);
    }

    private static void AddReadRow(FlowLayoutPanel panel, string title, Label value)
    {
        var row = new FlowLayoutPanel { Width = 525, Height = 25, WrapContents = false, Margin = new Padding(0, 1, 0, 1) };
        row.Controls.Add(new Label { Text = title, Width = 142, Height = 24, ForeColor = Color.Silver, TextAlign = ContentAlignment.MiddleLeft, Margin = new Padding(0) });
        value.Margin = new Padding(0, 3, 0, 0);
        row.Controls.Add(value);
        panel.Controls.Add(row);
    }

    private async Task ToggleConnectionAsync()
    {
        if (_client is not null)
        {
            Disconnect();
            return;
        }

        var client = new GemCameraClient();
        client.PacketReceived += HandlePacket;
        client.Disconnected += reason => Ui(() =>
        {
            if (_client == client)
            {
                _client = null;
                _connect.Text = "Connect";
                _connection.Text = "Disconnected";
                _connection.ForeColor = Color.Silver;
                _remoteRecord.Text = "Start iPhone recording";
                _recordState.Text = "—";
            }
            AddLog("Connection closed: " + reason);
        });
        try
        {
            _connection.Text = "Connecting…";
            _connection.ForeColor = Color.Khaki;
            await client.ConnectAsync(_ip.Text.Trim(), (int)_port.Value);
            _client = client;
            _connect.Text = "Disconnect";
            _connection.Text = "Connected";
            _connection.ForeColor = Color.LightGreen;
            AddLog($"Connected to {_ip.Text}:{_port.Value}. Waiting for camera information…");
        }
        catch (Exception ex)
        {
            client.Dispose();
            _connection.Text = "Connection failed";
            _connection.ForeColor = Color.OrangeRed;
            AddLog("Connect failed: " + ex.Message);
        }
    }

    private void Disconnect()
    {
        _client?.Dispose();
        _client = null;
        _preview.Dispose();
        lock (_recorderGate)
        {
            _recorder?.Dispose();
            _recorder = null;
        }
        _pcRecord.Text = "Start PC recording";
        _connect.Text = "Connect";
        _connection.Text = "Disconnected";
        _connection.ForeColor = Color.Silver;
        _recordState.Text = "—";
    }

    private async Task SendCommandAsync(string action, Dictionary<string, object?> parameters)
    {
        var client = _client;
        if (client is null) { AddLog("Not connected; command not sent."); return; }
        ulong revision;
        lock (_revisionGate) revision = _stateRevision;
        await client.SendCommandAsync(action, parameters, revision);
        AddLog($"Sent {action} (base revision {revision}).");
    }

    private async Task TogglePhoneRecordingAsync()
    {
        bool start = _remoteRecord.Text.Contains("Start", StringComparison.OrdinalIgnoreCase);
        await SendCommandAsync("setRecording", new Dictionary<string, object?> { ["recording"] = start });
        _remoteRecord.Text = start ? "Stop iPhone recording" : "Start iPhone recording";
    }

    private async Task TogglePcRecordingAsync()
    {
        if (_recorder is null)
        {
            var recorder = new PcCaptureRecorder();
            try
            {
                string path = recorder.Start(_videoCodec, _videoFps, _audioSampleRate, _audioChannels);
                lock (_recorderGate) _recorder = recorder;
                _pcRecord.Text = "Stop PC recording";
                _recordState.Text = "PC recording";
                AddLog("PC capture started: " + path);
            }
            catch (Exception ex)
            {
                recorder.Dispose();
                AddLog("Could not start PC recording: " + ex.Message);
                return;
            }
        }
        else
        {
            PcCaptureRecorder? recorder;
            lock (_recorderGate)
            {
                recorder = _recorder;
                _recorder = null;
            }
            if (recorder is null) return;
            _pcRecord.Text = "Finalizing capture…";
            _pcRecord.Enabled = false;
            try
            {
                string result = await recorder.StopAsync(_videoFps);
                AddLog(result);
                _recordState.Text = "PC capture saved";
            }
            catch (Exception ex) { AddLog("Capture finalization failed: " + ex.Message); }
            finally
            {
                recorder.Dispose();
                _pcRecord.Text = "Start PC recording";
                _pcRecord.Enabled = true;
            }
        }
    }

    private void OpenCapturesFolder()
    {
        Directory.CreateDirectory(_captureDirectory);
        Process.Start(new ProcessStartInfo("explorer.exe", _captureDirectory) { UseShellExecute = true });
    }

    private void HandlePacket(GemPacket packet)
    {
        try
        {
            switch (packet.Type)
            {
                case 1:
                    using (var doc = JsonDocument.Parse(packet.Payload))
                    {
                        var root = doc.RootElement;
                        string app = GetString(root, "appName", "Gem Camera");
                        string name = GetString(root, "deviceName", "iPhone");
                        Ui(() => _device.Text = $"{app} · {name}");
                        AddLog($"Phone handshake: {app} ({name})");
                    }
                    break;

                case 2:
                    ParseCapabilities(packet.Payload);
                    break;

                case 3:
                    ParseState(packet.Payload);
                    break;

                case 5:
                    using (var doc = JsonDocument.Parse(packet.Payload))
                    {
                        var root = doc.RootElement;
                        AddLog($"Command {GetString(root, "status", "ack")}: {GetString(root, "reason", "")}");
                    }
                    break;

                case 10:
                    using (var doc = JsonDocument.Parse(packet.Payload))
                    {
                        var root = doc.RootElement;
                        _videoCodec = GetString(root, "codec", _videoCodec).ToLowerInvariant();
                        _videoWidth = GetInt(root, "width", _videoWidth);
                        _videoHeight = GetInt(root, "height", _videoHeight);
                        _videoFps = (int)GetDouble(root, "fps", _videoFps);
                        _videoBitrate = GetInt(root, "bitrateKbps", _videoBitrate);
                        Ui(() =>
                        {
                            _previewState.Text = $"{_videoWidth}×{_videoHeight} @ {_videoFps} FPS · {_videoCodec}";
                            _codecState.Text = $"{_videoCodec} · {_videoBitrate:N0} kbps";
                        });
                        AddLog($"Video stream: {_videoCodec} {_videoWidth}×{_videoHeight} at {_videoFps} FPS.");
                    }
                    break;

                case 11:
                    if (packet.Payload.Length > 16)
                    {
                        byte codec = packet.Payload[12];
                        byte flags = packet.Payload[13];
                        var annexB = packet.Payload.AsSpan(16).ToArray();
                        _receivedVideoBytes += annexB.Length;
                        lock (_recorderGate) _recorder?.WriteVideo(annexB);
                        if (_previewOn)
                            _preview.Write(codec, annexB, (flags & 1) != 0, _videoFps);
                        if (_receivedVideoBytes % (5 * 1024 * 1024) < annexB.Length)
                            Ui(() => _previewState.Text = $"{_videoWidth}×{_videoHeight} · {FormatBytes(_receivedVideoBytes)} received");
                    }
                    break;

                case 20:
                    using (var doc = JsonDocument.Parse(packet.Payload))
                    {
                        var root = doc.RootElement;
                        _audioSampleRate = GetDouble(root, "sampleRate", 48000);
                        _audioChannels = GetInt(root, "channels", 2);
                        AddLog($"Audio stream: {_audioSampleRate:N0} Hz, {_audioChannels} channels.");
                    }
                    break;

                case 21:
                    if (packet.Payload.Length > 12)
                    {
                        byte channels = packet.Payload[10];
                        byte audioCodec = packet.Payload[11];
                        if (audioCodec == 1)
                        {
                            var audio = packet.Payload.AsSpan(12).ToArray();
                            _receivedAudioBytes += audio.Length;
                            lock (_recorderGate) _recorder?.WriteAudio(audio, _audioSampleRate, channels);
                        }
                    }
                    break;

                case 30:
                    using (var doc = JsonDocument.Parse(packet.Payload))
                    {
                        var root = doc.RootElement;
                        string thermal = GetString(root, "thermalState", "—");
                        double fps = GetDouble(root, "actualFps", 0);
                        double bitrate = GetDouble(root, "encodedBitrateKbps", 0);
                        ulong dropped = GetULong(root, "droppedFrames", 0);
                        Ui(() => _telemetryState.Text = $"{fps:N1} FPS · {bitrate:N0} kbps · {thermal} · drops {dropped}");
                    }
                    break;

                case 40:
                    _ = _client?.SendRawPacketAsync(41, packet.Payload);
                    break;

                case 50:
                    using (var doc = JsonDocument.Parse(packet.Payload))
                        AddLog("Phone: " + GetString(doc.RootElement, "message", "Unknown error"));
                    break;
            }
        }
        catch (Exception ex) { AddLog("Packet handling issue: " + ex.Message); }
    }

    private void ParseCapabilities(byte[] payload)
    {
        using var doc = JsonDocument.Parse(payload);
        var cameras = new List<CameraChoice>();
        if (doc.RootElement.TryGetProperty("cameras", out var array) && array.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in array.EnumerateArray())
            {
                string id = GetString(item, "id", "");
                string name = GetString(item, "name", "Camera");
                if (id.Length > 0) cameras.Add(new CameraChoice(id, name));
            }
        }

        Ui(() =>
        {
            _cameraBox.Items.Clear();
            foreach (var camera in cameras) _cameraBox.Items.Add(camera);
            if (_cameraBox.Items.Count > 0) _cameraBox.SelectedIndex = 0;
            _capabilityState.Text = $"{cameras.Count} camera(s) reported";
        });
        AddLog($"Received capability manifest: {cameras.Count} camera(s).");
    }

    private void ParseState(byte[] payload)
    {
        using var doc = JsonDocument.Parse(payload);
        var root = doc.RootElement;
        lock (_revisionGate) _stateRevision = GetULong(root, "stateRevision", _stateRevision);

        string cameraId = GetString(root, "cameraId", "");
        string captureMode = GetString(root, "captureMode", "—");
        int width = GetInt(root, "width", 0);
        int height = GetInt(root, "height", 0);
        int fps = GetInt(root, "fps", 0);
        string codec = GetString(root, "codec", "—");
        int bitrate = GetInt(root, "bitrateKbps", 0);
        double zoom = GetDouble(root, "zoomFactor", 1);
        string focus = GetString(root, "focusMode", "—");
        bool recording = GetBool(root, "isRecordingLocal", false);
        string warning = GetString(root, "warningMessage", "");

        _videoCodec = codec;
        _videoWidth = width; _videoHeight = height; _videoFps = fps; _videoBitrate = bitrate;
        Ui(() =>
        {
            _modeState.Text = captureMode;
            _formatState.Text = $"{width}×{height} @ {fps} FPS";
            _codecState.Text = $"{codec} · {bitrate:N0} kbps";
            _lensState.Text = $"{zoom:F2}× · {focus}";
            _recordState.Text = recording ? "Recording on iPhone" : "Idle";
            if (_cameraBox.SelectedItem is not CameraChoice selected || selected.Id != cameraId)
            {
                for (int i = 0; i < _cameraBox.Items.Count; i++)
                    if (_cameraBox.Items[i] is CameraChoice c && c.Id == cameraId) _cameraBox.SelectedIndex = i;
            }
            _remoteRecord.Text = recording ? "Stop iPhone recording" : "Start iPhone recording";
            if (!string.IsNullOrWhiteSpace(warning)) AddLog("Camera warning: " + warning);
        });
    }

    private void Ui(Action action)
    {
        if (IsDisposed || !IsHandleCreated) return;
        try
        {
            if (InvokeRequired) BeginInvoke(action);
            else action();
        }
        catch (InvalidOperationException) { }
    }

    private void AddLog(string message)
    {
        Ui(() =>
        {
            _log.AppendText($"[{DateTime.Now:HH:mm:ss}] {message}{Environment.NewLine}");
        });
    }

    private static string GetString(JsonElement element, string key, string fallback)
        => element.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() ?? fallback : fallback;
    private static int GetInt(JsonElement element, string key, int fallback)
        => element.TryGetProperty(key, out var value) && value.TryGetInt32(out int result) ? result : fallback;
    private static double GetDouble(JsonElement element, string key, double fallback)
        => element.TryGetProperty(key, out var value) && value.TryGetDouble(out double result) ? result : fallback;
    private static ulong GetULong(JsonElement element, string key, ulong fallback)
        => element.TryGetProperty(key, out var value) && value.TryGetUInt64(out ulong result) ? result : fallback;
    private static bool GetBool(JsonElement element, string key, bool fallback)
        => element.TryGetProperty(key, out var value) && (value.ValueKind is JsonValueKind.True or JsonValueKind.False) ? value.GetBoolean() : fallback;

    private static string FormatBytes(long value) => value switch
    {
        >= 1_073_741_824 => $"{value / 1_073_741_824d:F1} GB",
        >= 1_048_576 => $"{value / 1_048_576d:F1} MB",
        >= 1024 => $"{value / 1024d:F1} KB",
        _ => $"{value} B"
    };

    private sealed record CameraChoice(string Id, string Name)
    {
        public override string ToString() => Name;
    }
}

internal sealed record GemPacket(byte Type, byte[] Payload, uint Sequence);

internal sealed class GemCameraClient : IDisposable
{
    private const uint Magic = 0x47454D31;
    private const int HeaderSize = 16;
    private const int MaxPayload = 16 * 1024 * 1024;
    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };

    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private TcpClient? _tcp;
    private NetworkStream? _stream;
    private CancellationTokenSource? _stop;
    private uint _sequence;

    public event Action<GemPacket>? PacketReceived;
    public event Action<string>? Disconnected;
    public bool IsConnected => _tcp?.Connected == true;

    public async Task ConnectAsync(string host, int port)
    {
        _tcp = new TcpClient { NoDelay = true };
        await _tcp.ConnectAsync(host, port);
        _stream = _tcp.GetStream();
        _stop = new CancellationTokenSource();

        var hello = new
        {
            protocolVersion = 1, appName = "Gem Camera Studio", appVersion = "1.0.0",
            osVersion = Environment.OSVersion.VersionString, deviceModel = "Windows PC",
            deviceName = Environment.MachineName
        };
        await SendJsonAsync(1, hello);
        _ = Task.Run(() => ReadLoopAsync(_stop.Token));
    }

    public Task SendCommandAsync(string action, Dictionary<string, object?> parameters, ulong revision)
    {
        var message = new
        {
            commandId = Guid.NewGuid().ToString(),
            baseRevision = revision,
            action,
            parameters
        };
        return SendJsonAsync(4, message);
    }

    public Task SendRawPacketAsync(byte type, byte[] payload) => SendPacketAsync(type, payload);

    private Task SendJsonAsync(byte type, object message)
        => SendPacketAsync(type, JsonSerializer.SerializeToUtf8Bytes(message, JsonOptions));

    private async Task SendPacketAsync(byte type, byte[] payload)
    {
        if (payload.Length > MaxPayload) throw new InvalidOperationException("Packet payload exceeds protocol limit.");
        await _sendLock.WaitAsync();
        try
        {
            var stream = _stream ?? throw new IOException("The iPhone connection is closed.");
            byte[] packet = new byte[HeaderSize + payload.Length];
            BinaryPrimitives.WriteUInt32BigEndian(packet.AsSpan(0, 4), Magic);
            packet[4] = 1;
            packet[5] = type;
            BinaryPrimitives.WriteUInt16BigEndian(packet.AsSpan(6, 2), 0);
            BinaryPrimitives.WriteUInt32BigEndian(packet.AsSpan(8, 4), (uint)payload.Length);
            BinaryPrimitives.WriteUInt32BigEndian(packet.AsSpan(12, 4), unchecked(++_sequence));
            payload.CopyTo(packet, HeaderSize);
            await stream.WriteAsync(packet);
        }
        finally { _sendLock.Release(); }
    }

    private async Task ReadLoopAsync(CancellationToken token)
    {
        string reason = "Connection ended.";
        try
        {
            var stream = _stream ?? throw new IOException("Network stream is unavailable.");
            byte[] header = new byte[HeaderSize];
            while (!token.IsCancellationRequested)
            {
                if (!await ReadExactAsync(stream, header, token)) break;
                if (BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(0, 4)) != Magic)
                    throw new InvalidDataException("The iPhone sent an invalid GEM1 packet header.");
                if (header[4] != 1) throw new InvalidDataException($"Unsupported GEM protocol version {header[4]}.");
                byte type = header[5];
                uint length = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(8, 4));
                uint sequence = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(12, 4));
                if (length > MaxPayload) throw new InvalidDataException($"Packet size {length} exceeds the 16 MB limit.");
                byte[] payload = new byte[length];
                if (length > 0 && !await ReadExactAsync(stream, payload, token)) break;
                PacketReceived?.Invoke(new GemPacket(type, payload, sequence));
            }
        }
        catch (OperationCanceledException) { reason = "Disconnected."; }
        catch (Exception ex) { reason = ex.Message; }
        finally
        {
            _stop?.Cancel();
            _tcp?.Close();
            Disconnected?.Invoke(reason);
        }
    }

    private static async Task<bool> ReadExactAsync(Stream stream, byte[] buffer, CancellationToken token)
    {
        int offset = 0;
        while (offset < buffer.Length)
        {
            int read = await stream.ReadAsync(buffer.AsMemory(offset), token);
            if (read == 0) return false;
            offset += read;
        }
        return true;
    }

    public void Dispose()
    {
        try { _stop?.Cancel(); } catch { }
        try { _tcp?.Close(); } catch { }
        _stream = null;
    }
}

internal sealed class VideoPreviewPlayer : IDisposable
{
    private readonly object _gate = new();
    private Process? _process;
    private string _codec = "";

    public void Write(byte codecByte, byte[] annexB, bool keyframe, int fps)
    {
        string codec = codecByte == 1 ? "h264" : "hevc";
        lock (_gate)
        {
            if (_process is null || _process.HasExited || codec != _codec)
            {
                if (!keyframe) return;
                StopLocked();
                string player = Path.Combine(AppContext.BaseDirectory, "ffplay.exe");
                if (!File.Exists(player)) return;
                var start = new ProcessStartInfo(player)
                {
                    UseShellExecute = false, RedirectStandardInput = true,
                    CreateNoWindow = true, WorkingDirectory = AppContext.BaseDirectory
                };
                foreach (string arg in new[] { "-hide_banner", "-loglevel", "error", "-fflags", "nobuffer", "-flags", "low_delay", "-framedrop", "-window_title", "Gem Camera Live", "-f", codec, "-framerate", Math.Clamp(fps, 1, 240).ToString(), "-i", "pipe:0" })
                    start.ArgumentList.Add(arg);
                _process = Process.Start(start);
                _codec = codec;
            }
            try
            {
                if (_process is { HasExited: false })
                {
                    _process.StandardInput.BaseStream.Write(annexB, 0, annexB.Length);
                    _process.StandardInput.BaseStream.Flush();
                }
            }
            catch { StopLocked(); }
        }
    }

    private void StopLocked()
    {
        try { _process?.StandardInput.Close(); } catch { }
        try { if (_process is { HasExited: false }) _process.Kill(true); } catch { }
        try { _process?.Dispose(); } catch { }
        _process = null;
        _codec = "";
    }

    public void Dispose()
    {
        lock (_gate) StopLocked();
    }
}

internal sealed class PcCaptureRecorder : IDisposable
{
    private FileStream? _video;
    private FileStream? _audio;
    private string _folder = "";
    private string _videoPath = "";
    private string _audioPath = "";
    private string _codec = "hevc";
    private double _sampleRate = 48000;
    private int _channels = 2;
    private long _audioLength;

    public string Start(string codec, int fps, double sampleRate, int channels)
    {
        if (_video is not null) throw new InvalidOperationException("A PC recording is already active.");
        _folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "Gem Camera Captures",
            DateTime.Now.ToString("yyyyMMdd_HHmmss"));
        Directory.CreateDirectory(_folder);
        _codec = codec == "h264" ? "h264" : "hevc";
        _sampleRate = sampleRate;
        _channels = channels;
        _videoPath = Path.Combine(_folder, _codec == "h264" ? "video.h264" : "video.hevc");
        _audioPath = Path.Combine(_folder, "audio.f32le");
        _video = new FileStream(_videoPath, FileMode.Create, FileAccess.Write, FileShare.Read, 1024 * 1024);
        _audio = new FileStream(_audioPath, FileMode.Create, FileAccess.Write, FileShare.Read, 256 * 1024);
        return _folder;
    }

    public void WriteVideo(byte[] data)
    {
        try { _video?.Write(data, 0, data.Length); } catch { }
    }

    public void WriteAudio(byte[] data, double sampleRate, int channels)
    {
        if (_audio is null) return;
        _sampleRate = sampleRate;
        _channels = channels;
        try { _audio.Write(data, 0, data.Length); _audioLength += data.Length; } catch { }
    }

    public async Task<string> StopAsync(int fps)
    {
        _video?.Flush(); _video?.Dispose(); _video = null;
        _audio?.Flush(); _audio?.Dispose(); _audio = null;

        string ffmpeg = Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe");
        if (!File.Exists(ffmpeg))
            return $"Raw capture saved at {_folder}. FFmpeg was not bundled, so MP4 conversion was skipped.";

        string output = Path.Combine(_folder, "GemCamera.mp4");
        var start = new ProcessStartInfo(ffmpeg) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true, WorkingDirectory = AppContext.BaseDirectory };
        start.ArgumentList.Add("-y");
        start.ArgumentList.Add("-hide_banner");
        start.ArgumentList.Add("-loglevel"); start.ArgumentList.Add("error");
        start.ArgumentList.Add("-r"); start.ArgumentList.Add(Math.Max(1, fps).ToString(System.Globalization.CultureInfo.InvariantCulture));
        start.ArgumentList.Add("-f"); start.ArgumentList.Add(_codec);
        start.ArgumentList.Add("-i"); start.ArgumentList.Add(_videoPath);

        bool hasAudio = File.Exists(_audioPath) && new FileInfo(_audioPath).Length > 0;
        if (hasAudio)
        {
            start.ArgumentList.Add("-f"); start.ArgumentList.Add("f32le");
            start.ArgumentList.Add("-ar"); start.ArgumentList.Add(_sampleRate.ToString(System.Globalization.CultureInfo.InvariantCulture));
            start.ArgumentList.Add("-ac"); start.ArgumentList.Add(_channels.ToString());
            start.ArgumentList.Add("-i"); start.ArgumentList.Add(_audioPath);
        }
        start.ArgumentList.Add("-c:v"); start.ArgumentList.Add("copy");
        if (hasAudio)
        {
            start.ArgumentList.Add("-c:a"); start.ArgumentList.Add("aac");
            start.ArgumentList.Add("-b:a"); start.ArgumentList.Add("192k");
            start.ArgumentList.Add("-shortest");
        }
        start.ArgumentList.Add("-movflags"); start.ArgumentList.Add("+faststart");
        start.ArgumentList.Add(output);

        using var process = Process.Start(start) ?? throw new InvalidOperationException("Could not start ffmpeg.");
        string error = await process.StandardError.ReadToEndAsync();
        await process.WaitForExitAsync();
        if (process.ExitCode == 0 && File.Exists(output))
            return $"MP4 saved: {output}" + (hasAudio ? " (video + audio)" : " (video only)");
        return $"Raw capture saved at {_folder}. MP4 conversion failed: {error}";
    }

    public void Dispose()
    {
        try { _video?.Dispose(); } catch { }
        try { _audio?.Dispose(); } catch { }
        _video = null; _audio = null;
    }
}
