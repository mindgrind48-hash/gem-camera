using System.Diagnostics;
using System.Globalization;
using GemCameraStudio.Protocol;

namespace GemCameraStudio.Media;

internal sealed record PreviewFrameItem(
    WireVideoCodec Codec,
    byte[] AnnexBData,
    bool IsKeyframe,
    bool ParameterSetsIncluded,
    bool IsDiscontinuity,
    int Width,
    int Height,
    int Fps);

/// Bounded, non-blocking FFplay live video preview player.
/// - Decouples TCP reads from FFplay stdin pipe writes via a bounded keyframe-preserving queue.
/// - Drains FFplay stderr asynchronously so pipe buffers never deadlock.
/// - Strictly refuses to launch processes after disposal, eliminating orphan ffplay instances on exit.
internal sealed class VideoPreviewPlayer : IDisposable
{
    private const int MaxQueuedFrames = 8;
    private static readonly byte[] AnnexBStartCode = { 0x00, 0x00, 0x00, 0x01 };

    private readonly object _queueGate = new();
    private readonly Queue<PreviewFrameItem> _queue = new();
    private readonly SemaphoreSlim _signal = new(0, int.MaxValue);
    private readonly CancellationTokenSource _shutdown = new();
    private readonly Task _workerTask;

    private readonly object _processGate = new();
    private Process? _process;
    private string _activeStreamKey = string.Empty;
    private byte[] _cachedParameterSetsAnnexB = Array.Empty<byte>();
    private bool _awaitingKeyframe = true;
    private bool _missingPlayerNotified;
    private int _disposed;

    public event Action<string>? DiagnosticMessage;
    public event Action? KeyframeRecoveryRequested;

    public VideoPreviewPlayer()
    {
        _workerTask = Task.Run(() => WorkerLoopAsync(_shutdown.Token));
    }

    public void UpdateVideoConfig(VideoConfigMessage config)
    {
        byte[] annexBParams = BuildParameterSetsAnnexB(config.ParameterSetsBase64);
        lock (_queueGate)
        {
            _cachedParameterSetsAnnexB = annexBParams;
        }
    }

    public void Enqueue(PreviewFrameItem frame)
    {
        if (Volatile.Read(ref _disposed) != 0) return;

        bool requestKeyframe = false;
        bool shouldSignal = false;

        lock (_queueGate)
        {
            if (Volatile.Read(ref _disposed) != 0) return;

            if (!frame.IsKeyframe)
            {
                if (_awaitingKeyframe) return;
                if (_queue.Count >= MaxQueuedFrames)
                {
                    _awaitingKeyframe = true;
                    requestKeyframe = true;
                    return;
                }
                _queue.Enqueue(frame);
                shouldSignal = true;
            }
            else
            {
                _awaitingKeyframe = false;
                if (_queue.Count >= MaxQueuedFrames)
                {
                    _queue.Clear();
                }
                _queue.Enqueue(frame);
                shouldSignal = true;
            }
        }

        if (shouldSignal)
        {
            try { _signal.Release(); } catch (ObjectDisposedException) { }
        }

        if (requestKeyframe)
        {
            KeyframeRecoveryRequested?.Invoke();
        }
    }

    public void ResetSession()
    {
        lock (_queueGate)
        {
            _queue.Clear();
            _awaitingKeyframe = true;
            _cachedParameterSetsAnnexB = Array.Empty<byte>();
        }
        lock (_processGate)
        {
            StopProcessLocked();
        }
    }

    private async Task WorkerLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await _signal.WaitAsync(token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }

            PreviewFrameItem? item;
            byte[] cachedParams;
            lock (_queueGate)
            {
                if (_queue.Count == 0) continue;
                item = _queue.Dequeue();
                cachedParams = _cachedParameterSetsAnnexB;
            }

            if (item is not null)
            {
                WriteFrameToPlayer(item, cachedParams);
            }
        }

        lock (_processGate)
        {
            StopProcessLocked();
        }
    }

    private void WriteFrameToPlayer(PreviewFrameItem item, byte[] cachedParams)
    {
        if (Volatile.Read(ref _disposed) != 0) return;

        string codec = item.Codec == WireVideoCodec.H264 ? "h264" : "hevc";
        int safeFps = Math.Clamp(item.Fps > 0 ? item.Fps : 30, 1, 240);
        string streamKey = $"{codec}:{item.Width}x{item.Height}@{safeFps}";

        lock (_processGate)
        {
            if (Volatile.Read(ref _disposed) != 0) return;

            bool needsRestart = _process is null
                || SafeHasExited(_process)
                || !string.Equals(_activeStreamKey, streamKey, StringComparison.Ordinal)
                || item.IsDiscontinuity;

            if (needsRestart)
            {
                if (!item.IsKeyframe)
                {
                    lock (_queueGate) { _awaitingKeyframe = true; }
                    return;
                }

                StopProcessLocked();

                string? playerPath = ToolLocator.FindExecutable("ffplay.exe");
                if (playerPath is null)
                {
                    if (!_missingPlayerNotified)
                    {
                        _missingPlayerNotified = true;
                        DiagnosticMessage?.Invoke("ffplay.exe was not found next to GemCameraStudio.exe or in PATH. Live preview window is disabled; remote controls and PC raw capture remain active.");
                    }
                    return;
                }

                _missingPlayerNotified = false;
                if (!TryStartPlayerLocked(playerPath, codec, safeFps, streamKey))
                {
                    return;
                }
            }

            if (_process is null || SafeHasExited(_process))
            {
                StopProcessLocked();
                return;
            }

            try
            {
                Stream stdin = _process.StandardInput.BaseStream;
                if (item.IsKeyframe && !item.ParameterSetsIncluded && cachedParams.Length > 0)
                {
                    stdin.Write(cachedParams, 0, cachedParams.Length);
                }
                stdin.Write(item.AnnexBData, 0, item.AnnexBData.Length);
                stdin.Flush();
            }
            catch (Exception ex)
            {
                AppLogging.WriteInfo($"FFplay pipe write stopped: {ex.Message}");
                StopProcessLocked();
                lock (_queueGate) { _awaitingKeyframe = true; }
            }
        }
    }

    private bool TryStartPlayerLocked(string playerPath, string codec, int fps, string streamKey)
    {
        try
        {
            string? workingDir = Path.GetDirectoryName(playerPath);
            var start = new ProcessStartInfo(playerPath)
            {
                UseShellExecute = false,
                RedirectStandardInput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                WorkingDirectory = string.IsNullOrWhiteSpace(workingDir) ? AppContext.BaseDirectory : workingDir
            };

            string[] args =
            {
                "-hide_banner",
                "-loglevel", "error",
                "-fflags", "nobuffer",
                "-flags", "low_delay",
                "-framedrop",
                "-window_title", "Gem Camera Live (Video Preview)",
                "-f", codec,
                "-framerate", fps.ToString(CultureInfo.InvariantCulture),
                "-i", "pipe:0"
            };
            foreach (string arg in args)
                start.ArgumentList.Add(arg);

            var proc = Process.Start(start);
            if (proc is null)
            {
                DiagnosticMessage?.Invoke("Could not launch ffplay.exe for live video preview.");
                return false;
            }

            _process = proc;
            _activeStreamKey = streamKey;
            _ = DrainStderrAsync(proc);
            return true;
        }
        catch (Exception ex)
        {
            DiagnosticMessage?.Invoke($"Failed to launch ffplay.exe: {ex.Message}");
            AppLogging.WriteError("Launch ffplay.exe", ex);
            StopProcessLocked();
            return false;
        }
    }

    private async Task DrainStderrAsync(Process proc)
    {
        try
        {
            while (true)
            {
                string? line = await proc.StandardError.ReadLineAsync();
                if (line is null) break;
                if (!string.IsNullOrWhiteSpace(line))
                {
                    AppLogging.WriteInfo($"ffplay: {line}");
                }
            }
        }
        catch
        {
            // Ignore stream closure on process exit.
        }
    }

    private static bool SafeHasExited(Process process)
    {
        try { return process.HasExited; }
        catch { return true; }
    }

    private static byte[] BuildParameterSetsAnnexB(IReadOnlyList<string>? parameterSetsBase64)
    {
        if (parameterSetsBase64 is null || parameterSetsBase64.Count == 0)
            return Array.Empty<byte>();

        using var ms = new MemoryStream();
        foreach (string b64 in parameterSetsBase64)
        {
            if (string.IsNullOrWhiteSpace(b64)) continue;
            try
            {
                byte[] nal = Convert.FromBase64String(b64);
                if (nal.Length == 0) continue;
                ms.Write(AnnexBStartCode);
                ms.Write(nal);
            }
            catch
            {
                // Ignore malformed Base64 parameter set.
            }
        }
        return ms.ToArray();
    }

    private void StopProcessLocked()
    {
        var proc = _process;
        _process = null;
        _activeStreamKey = string.Empty;
        if (proc is null) return;

        try { proc.StandardInput.Close(); } catch { }
        try { if (!SafeHasExited(proc)) proc.Kill(entireProcessTree: true); } catch { }
        try { proc.Dispose(); } catch { }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        try { _shutdown.Cancel(); } catch { }
        lock (_queueGate)
        {
            _queue.Clear();
        }
        lock (_processGate)
        {
            StopProcessLocked();
        }
        try { _workerTask.Wait(TimeSpan.FromSeconds(2)); } catch { }
        try { _signal.Dispose(); } catch { }
        try { _shutdown.Dispose(); } catch { }
    }
}
