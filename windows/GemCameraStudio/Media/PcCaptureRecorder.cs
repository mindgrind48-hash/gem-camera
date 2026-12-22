using System.Diagnostics;
using System.Globalization;
using System.Threading.Channels;
using GemCameraStudio.Protocol;

namespace GemCameraStudio.Media;

internal sealed class PcCaptureRecorder : IDisposable
{
    private readonly record struct RecorderWriteItem(
        bool IsVideo,
        byte[] Data,
        long PtsMicroseconds,
        WireVideoCodec VideoCodec,
        bool IsKeyframe,
        bool ParameterSetsIncluded,
        int AudioChannels,
        double AudioSampleRate);

    private static readonly byte[] AnnexBStartCode = { 0x00, 0x00, 0x00, 0x01 };

    private readonly Channel<RecorderWriteItem> _channel = Channel.CreateBounded<RecorderWriteItem>(
        new BoundedChannelOptions(256)
        {
            SingleReader = true,
            SingleWriter = false,
            FullMode = BoundedChannelFullMode.DropWrite
        });

    private FileStream? _videoStream;
    private FileStream? _audioStream;
    private Task? _writerTask;

    private string _folder = string.Empty;
    private string _videoPath = string.Empty;
    private string _audioPath = string.Empty;
    private WireVideoCodec _codec = WireVideoCodec.Hevc;
    private int _expectedFps = 30;
    private double _sampleRate = 48_000;
    private int _channels = 2;
    private byte[] _parameterSetsAnnexB = Array.Empty<byte>();

    private bool _videoStarted;
    private bool _videoFormatMismatchLogged;
    private bool _audioFormatMismatchLogged;
    private long? _firstVideoPtsUs;
    private long? _lastVideoPtsUs;
    private long _writtenVideoFrames;
    private long? _firstAudioPtsUs;
    private long _writtenAudioBytes;
    private long _droppedWrites;
    private int _stopped;
    private int _disposed;

    public event Action<string>? DiagnosticMessage;

    public string Start(string captureRootDirectory, WireVideoCodec codec, int fps, double sampleRate, int channels, IReadOnlyList<string>? parameterSetsBase64)
    {
        if (_videoStream is not null)
            throw new InvalidOperationException("A PC recording is already active.");

        _folder = Path.Combine(captureRootDirectory, DateTime.Now.ToString("yyyyMMdd_HHmmss_fff", CultureInfo.InvariantCulture));
        Directory.CreateDirectory(_folder);

        _codec = codec;
        _expectedFps = Math.Clamp(fps > 0 ? fps : 30, 1, 240);
        _sampleRate = sampleRate > 0 ? sampleRate : 48_000;
        _channels = Math.Clamp(channels > 0 ? channels : 2, 1, 8);
        _parameterSetsAnnexB = BuildParameterSetsAnnexB(parameterSetsBase64);

        _videoPath = Path.Combine(_folder, _codec == WireVideoCodec.H264 ? "video.h264" : "video.hevc");
        _audioPath = Path.Combine(_folder, "audio.f32le");

        _videoStream = new FileStream(_videoPath, FileMode.Create, FileAccess.Write, FileShare.Read, 512 * 1024);
        _audioStream = new FileStream(_audioPath, FileMode.Create, FileAccess.Write, FileShare.Read, 256 * 1024);
        _writerTask = Task.Run(WriterLoopAsync);
        return _folder;
    }

    public void UpdateParameterSets(IReadOnlyList<string>? parameterSetsBase64)
    {
        if (parameterSetsBase64 is null || parameterSetsBase64.Count == 0) return;
        _parameterSetsAnnexB = BuildParameterSetsAnnexB(parameterSetsBase64);
    }

    public void EnqueueVideo(WireVideoCodec codec, byte[] annexB, long ptsMicroseconds, bool isKeyframe, bool parameterSetsIncluded)
    {
        if (Volatile.Read(ref _stopped) != 0 || Volatile.Read(ref _disposed) != 0) return;

        var item = new RecorderWriteItem(
            IsVideo: true,
            Data: annexB,
            PtsMicroseconds: ptsMicroseconds,
            VideoCodec: codec,
            IsKeyframe: isKeyframe,
            ParameterSetsIncluded: parameterSetsIncluded,
            AudioChannels: 0,
            AudioSampleRate: 0);

        if (!_channel.Writer.TryWrite(item))
        {
            Interlocked.Increment(ref _droppedWrites);
        }
    }

    public void EnqueueAudio(byte[] pcmF32Le, long ptsMicroseconds, double sampleRate, int channels)
    {
        if (Volatile.Read(ref _stopped) != 0 || Volatile.Read(ref _disposed) != 0) return;

        var item = new RecorderWriteItem(
            IsVideo: false,
            Data: pcmF32Le,
            PtsMicroseconds: ptsMicroseconds,
            VideoCodec: _codec,
            IsKeyframe: false,
            ParameterSetsIncluded: false,
            AudioChannels: channels,
            AudioSampleRate: sampleRate);

        if (!_channel.Writer.TryWrite(item))
        {
            Interlocked.Increment(ref _droppedWrites);
        }
    }

    private async Task WriterLoopAsync()
    {
        try
        {
            await foreach (var item in _channel.Reader.ReadAllAsync())
            {
                if (item.IsVideo)
                    WriteVideoItem(item);
                else
                    WriteAudioItem(item);
            }
        }
        catch (Exception ex)
        {
            AppLogging.WriteError("PcCaptureRecorder writer loop", ex);
            DiagnosticMessage?.Invoke($"PC recording write error: {ex.Message}");
        }
    }

    private void WriteVideoItem(RecorderWriteItem item)
    {
        if (_videoStream is null) return;

        if (item.VideoCodec != _codec)
        {
            if (!_videoFormatMismatchLogged)
            {
                _videoFormatMismatchLogged = true;
                DiagnosticMessage?.Invoke("Video codec changed during PC recording; ignoring incompatible frames to keep the recorded stream valid.");
            }
            return;
        }

        if (!_videoStarted)
        {
            if (!item.IsKeyframe) return;
            _videoStarted = true;
            _firstVideoPtsUs = item.PtsMicroseconds;
        }

        try
        {
            if (item.IsKeyframe && !item.ParameterSetsIncluded && _parameterSetsAnnexB.Length > 0)
            {
                _videoStream.Write(_parameterSetsAnnexB, 0, _parameterSetsAnnexB.Length);
            }
            _videoStream.Write(item.Data, 0, item.Data.Length);
            _lastVideoPtsUs = item.PtsMicroseconds;
            _writtenVideoFrames++;
        }
        catch (Exception ex)
        {
            AppLogging.WriteError("PcCaptureRecorder video write", ex);
        }
    }

    private void WriteAudioItem(RecorderWriteItem item)
    {
        if (_audioStream is null) return;
        if (!_videoStarted) return;

        if (_writtenAudioBytes == 0)
        {
            if (item.AudioSampleRate > 0) _sampleRate = item.AudioSampleRate;
            if (item.AudioChannels > 0) _channels = item.AudioChannels;
            _firstAudioPtsUs = item.PtsMicroseconds;
        }
        else if ((item.AudioChannels > 0 && item.AudioChannels != _channels) ||
                 (item.AudioSampleRate > 0 && Math.Abs(item.AudioSampleRate - _sampleRate) > 1.0))
        {
            if (!_audioFormatMismatchLogged)
            {
                _audioFormatMismatchLogged = true;
                DiagnosticMessage?.Invoke("Audio sample rate or channel count changed during PC recording; skipping mismatched audio packets to preserve MP4 muxing.");
            }
            return;
        }

        try
        {
            _audioStream.Write(item.Data, 0, item.Data.Length);
            _writtenAudioBytes += item.Data.Length;
        }
        catch (Exception ex)
        {
            AppLogging.WriteError("PcCaptureRecorder audio write", ex);
        }
    }

    public async Task<string> StopAsync(CancellationToken cancellationToken = default)
    {
        if (Interlocked.Exchange(ref _stopped, 1) != 0)
            return $"Capture already finalized at {_folder}.";

        _channel.Writer.TryComplete();
        if (_writerTask is not null)
        {
            try { await _writerTask; } catch { }
        }

        CloseStreams();

        if (_writtenVideoFrames == 0)
            return $"No video keyframes were captured before stop. Folder: {_folder}";

        string? ffmpeg = ToolLocator.FindExecutable("ffmpeg.exe");
        if (ffmpeg is null)
            return $"Raw capture saved at {_folder} ({_writtenVideoFrames} video frames). ffmpeg.exe was not found, so MP4 muxing was skipped.";

        double muxFps = ComputeEffectiveFps();
        double audioOffsetSeconds = ComputeAudioSyncOffsetSeconds();
        string codecArg = _codec == WireVideoCodec.H264 ? "h264" : "hevc";
        string outputPath = Path.Combine(_folder, "GemCamera.mp4");

        bool hasAudio = _writtenAudioBytes > 0 && File.Exists(_audioPath) && new FileInfo(_audioPath).Length > 0;
        string? workingDir = Path.GetDirectoryName(ffmpeg);

        var start = new ProcessStartInfo(ffmpeg)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardError = true,
            RedirectStandardOutput = true,
            WorkingDirectory = string.IsNullOrWhiteSpace(workingDir) ? AppContext.BaseDirectory : workingDir
        };

        start.ArgumentList.Add("-y");
        start.ArgumentList.Add("-hide_banner");
        start.ArgumentList.Add("-loglevel");
        start.ArgumentList.Add("error");
        start.ArgumentList.Add("-r");
        start.ArgumentList.Add(muxFps.ToString("0.###", CultureInfo.InvariantCulture));
        start.ArgumentList.Add("-f");
        start.ArgumentList.Add(codecArg);
        start.ArgumentList.Add("-i");
        start.ArgumentList.Add(_videoPath);

        if (hasAudio)
        {
            if (Math.Abs(audioOffsetSeconds) >= 0.005)
            {
                start.ArgumentList.Add("-itsoffset");
                start.ArgumentList.Add(audioOffsetSeconds.ToString("0.###", CultureInfo.InvariantCulture));
            }
            start.ArgumentList.Add("-f");
            start.ArgumentList.Add("f32le");
            start.ArgumentList.Add("-ar");
            start.ArgumentList.Add(Math.Round(_sampleRate).ToString(CultureInfo.InvariantCulture));
            start.ArgumentList.Add("-ac");
            start.ArgumentList.Add(_channels.ToString(CultureInfo.InvariantCulture));
            start.ArgumentList.Add("-i");
            start.ArgumentList.Add(_audioPath);
        }

        start.ArgumentList.Add("-c:v");
        start.ArgumentList.Add("copy");
        if (hasAudio)
        {
            start.ArgumentList.Add("-c:a");
            start.ArgumentList.Add("aac");
            start.ArgumentList.Add("-b:a");
            start.ArgumentList.Add("192k");
            start.ArgumentList.Add("-shortest");
        }
        start.ArgumentList.Add("-movflags");
        start.ArgumentList.Add("+faststart");
        start.ArgumentList.Add(outputPath);

        using var muxCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        muxCts.CancelAfter(TimeSpan.FromSeconds(120));

        using var process = Process.Start(start) ?? throw new InvalidOperationException("Could not start ffmpeg.exe.");
        Task<string> stdoutTask = process.StandardOutput.ReadToEndAsync(muxCts.Token);
        Task<string> stderrTask = process.StandardError.ReadToEndAsync(muxCts.Token);

        try
        {
            await process.WaitForExitAsync(muxCts.Token);
        }
        catch (OperationCanceledException)
        {
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { }
            return $"Raw capture saved at {_folder}. FFmpeg MP4 muxing was canceled or timed out.";
        }

        _ = await stdoutTask;
        string error = await stderrTask;
        long dropped = Interlocked.Read(ref _droppedWrites);
        string dropNote = dropped > 0 ? $" ({dropped} dropped disk writes)" : string.Empty;

        if (process.ExitCode == 0 && File.Exists(outputPath))
            return $"MP4 saved: {outputPath}" + (hasAudio ? " (video + audio)" : " (video only)") + dropNote;

        return $"Raw capture saved at {_folder}. MP4 conversion failed: {error.Trim()}";
    }

    private double ComputeEffectiveFps()
    {
        if (_writtenVideoFrames >= 10 && _firstVideoPtsUs.HasValue && _lastVideoPtsUs.HasValue)
        {
            double spanSec = (_lastVideoPtsUs.Value - _firstVideoPtsUs.Value) / 1_000_000.0;
            if (spanSec > 0.2)
            {
                double measured = (_writtenVideoFrames - 1) / spanSec;
                if (measured is >= 1.0 and <= 240.0)
                    return measured;
            }
        }
        return _expectedFps;
    }

    private double ComputeAudioSyncOffsetSeconds()
    {
        if (_firstVideoPtsUs.HasValue && _firstAudioPtsUs.HasValue &&
            _firstVideoPtsUs.Value > 0 && _firstAudioPtsUs.Value > 0)
        {
            double deltaSec = (_firstAudioPtsUs.Value - _firstVideoPtsUs.Value) / 1_000_000.0;
            if (Math.Abs(deltaSec) <= 5.0)
                return deltaSec;
        }
        return 0.0;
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
            catch { }
        }
        return ms.ToArray();
    }

    private void CloseStreams()
    {
        try { _videoStream?.Flush(); } catch { }
        try { _videoStream?.Dispose(); } catch { }
        _videoStream = null;

        try { _audioStream?.Flush(); } catch { }
        try { _audioStream?.Dispose(); } catch { }
        _audioStream = null;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Interlocked.Exchange(ref _stopped, 1);
        _channel.Writer.TryComplete();
        try { _writerTask?.Wait(TimeSpan.FromSeconds(2)); } catch { }
        CloseStreams();
    }
}
