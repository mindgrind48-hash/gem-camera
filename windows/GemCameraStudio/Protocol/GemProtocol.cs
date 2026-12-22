using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace GemCameraStudio.Protocol;

internal static class GemProtocolConstants
{
    public const uint Magic = 0x47454D31; // "GEM1"
    public const byte ProtocolVersion = 1;
    public const int DefaultTcpPort = 48210;
    public const string BonjourServiceType = "_gemcamera._tcp";
    public const int HeaderByteCount = 16;
    public const int MaxPayloadLength = 16 * 1024 * 1024;
    public const int VideoFrameHeaderByteCount = 16;
    public const int AudioFrameHeaderByteCount = 12;

    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = false,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };
}

internal enum GemPacketType : byte
{
    Hello = 1,
    CapabilityManifest = 2,
    StateSnapshot = 3,
    CommandRequest = 4,
    CommandAck = 5,
    VideoConfig = 10,
    VideoFrame = 11,
    DepthFrame = 12,
    AudioConfig = 20,
    AudioFrame = 21,
    Telemetry = 30,
    HeartbeatPing = 40,
    HeartbeatPong = 41,
    ErrorReport = 50
}

[Flags]
internal enum GemPacketFlags : ushort
{
    None = 0,
    Compressed = 1 << 0,
    Urgent = 1 << 1
}

internal enum WireVideoCodec : byte
{
    H264 = 1,
    Hevc = 2
}

[Flags]
internal enum VideoFrameFlags : byte
{
    None = 0,
    Keyframe = 1 << 0,
    ParameterSetsIncluded = 1 << 1,
    Discontinuity = 1 << 2
}

internal enum WireAudioCodec : byte
{
    PcmF32LE = 1,
    AacLC = 2
}

internal readonly record struct GemPacketHeader(
    byte Version,
    GemPacketType PacketType,
    ushort Flags,
    uint PayloadLength,
    uint SequenceNumber)
{
    public static void Encode(Span<byte> destination, GemPacketType type, ushort flags, uint payloadLength, uint sequence)
    {
        BinaryPrimitives.WriteUInt32BigEndian(destination.Slice(0, 4), GemProtocolConstants.Magic);
        destination[4] = GemProtocolConstants.ProtocolVersion;
        destination[5] = (byte)type;
        BinaryPrimitives.WriteUInt16BigEndian(destination.Slice(6, 2), flags);
        BinaryPrimitives.WriteUInt32BigEndian(destination.Slice(8, 4), payloadLength);
        BinaryPrimitives.WriteUInt32BigEndian(destination.Slice(12, 4), sequence);
    }

    public static GemPacketHeader Decode(ReadOnlySpan<byte> source)
    {
        if (source.Length < GemProtocolConstants.HeaderByteCount)
            throw new InvalidDataException("Incomplete GEM1 packet header.");

        uint magic = BinaryPrimitives.ReadUInt32BigEndian(source.Slice(0, 4));
        if (magic != GemProtocolConstants.Magic)
            throw new InvalidDataException($"Invalid GEM1 magic bytes: 0x{magic:X8}.");

        byte version = source[4];
        if (version != GemProtocolConstants.ProtocolVersion)
            throw new InvalidDataException($"Unsupported GEM protocol version: {version}.");

        byte rawType = source[5];
        if (!Enum.IsDefined(typeof(GemPacketType), rawType))
            throw new InvalidDataException($"Unknown GEM1 packet type: {rawType}.");

        ushort flags = BinaryPrimitives.ReadUInt16BigEndian(source.Slice(6, 2));
        uint payloadLength = BinaryPrimitives.ReadUInt32BigEndian(source.Slice(8, 4));
        uint sequence = BinaryPrimitives.ReadUInt32BigEndian(source.Slice(12, 4));

        if (payloadLength > GemProtocolConstants.MaxPayloadLength)
            throw new InvalidDataException($"Payload length {payloadLength} exceeds 16 MiB protocol limit.");

        return new GemPacketHeader(version, (GemPacketType)rawType, flags, payloadLength, sequence);
    }
}

internal sealed record GemPacket(GemPacketHeader Header, byte[] Payload);

internal readonly record struct VideoFrameHeader(
    long PtsMicroseconds,
    uint DurationMicroseconds,
    WireVideoCodec Codec,
    VideoFrameFlags Flags,
    ushort OrientationDegrees)
{
    public bool IsKeyframe => (Flags & VideoFrameFlags.Keyframe) != 0;
    public bool ParameterSetsIncluded => (Flags & VideoFrameFlags.ParameterSetsIncluded) != 0;
    public bool IsDiscontinuity => (Flags & VideoFrameFlags.Discontinuity) != 0;

    public static bool TryDecode(ReadOnlySpan<byte> payload, out VideoFrameHeader header, out string error)
    {
        header = default;
        error = string.Empty;

        if (payload.Length < GemProtocolConstants.VideoFrameHeaderByteCount)
        {
            error = $"Video frame payload too short ({payload.Length} bytes).";
            return false;
        }

        long pts = BinaryPrimitives.ReadInt64BigEndian(payload.Slice(0, 8));
        uint duration = BinaryPrimitives.ReadUInt32BigEndian(payload.Slice(8, 4));
        byte rawCodec = payload[12];
        if (rawCodec != (byte)WireVideoCodec.H264 && rawCodec != (byte)WireVideoCodec.Hevc)
        {
            error = $"Unknown video codec byte: {rawCodec}.";
            return false;
        }

        var flags = (VideoFrameFlags)payload[13];
        ushort orientation = BinaryPrimitives.ReadUInt16BigEndian(payload.Slice(14, 2));
        header = new VideoFrameHeader(pts, duration, (WireVideoCodec)rawCodec, flags, orientation);
        return true;
    }
}

internal readonly record struct AudioFrameHeader(
    long PtsMicroseconds,
    ushort SampleCount,
    byte Channels,
    WireAudioCodec Codec)
{
    public static bool TryDecode(ReadOnlySpan<byte> payload, out AudioFrameHeader header, out string error)
    {
        header = default;
        error = string.Empty;

        if (payload.Length < GemProtocolConstants.AudioFrameHeaderByteCount)
        {
            error = $"Audio frame payload too short ({payload.Length} bytes).";
            return false;
        }

        long pts = BinaryPrimitives.ReadInt64BigEndian(payload.Slice(0, 8));
        ushort sampleCount = BinaryPrimitives.ReadUInt16BigEndian(payload.Slice(8, 2));
        byte channels = payload[10];
        byte rawCodec = payload[11];

        if (channels == 0)
        {
            error = "Invalid audio channel count (0).";
            return false;
        }

        if (rawCodec != (byte)WireAudioCodec.PcmF32LE && rawCodec != (byte)WireAudioCodec.AacLC)
        {
            error = $"Unknown audio codec byte: {rawCodec}.";
            return false;
        }

        header = new AudioFrameHeader(pts, sampleCount, channels, (WireAudioCodec)rawCodec);
        return true;
    }
}

internal sealed record HelloMessage(
    int ProtocolVersion,
    string AppName,
    string AppVersion,
    string OsVersion,
    string DeviceModel,
    string DeviceName);

internal sealed record AudioInputCapability(
    string Id,
    string Name,
    string PortType,
    IReadOnlyList<string>? PolarPatterns)
{
    public override string ToString() => string.IsNullOrWhiteSpace(Name) ? Id : Name;
}

internal sealed record CameraFormatCapability(
    int Width,
    int Height,
    IReadOnlyList<int>? Fps,
    IReadOnlyList<int>? CinematicFps,
    bool SupportsCinematic,
    bool SupportsDepth,
    float? MinSimulatedAperture,
    float? MaxSimulatedAperture,
    float? DefaultSimulatedAperture,
    double? CinematicMinZoom,
    double? CinematicMaxZoom,
    float MinISO,
    float MaxISO,
    double MinExposureDurationSeconds,
    double MaxExposureDurationSeconds,
    IReadOnlyList<string>? StabilizationModes);

internal sealed record CameraCapability(
    string Id,
    string Name,
    string DeviceType,
    string Position,
    float PhysicalLensAperture,
    double MinimumZoom,
    double MaximumZoom,
    IReadOnlyList<double>? SwitchOverZoomFactors,
    bool HasTorch,
    bool SupportsManualFocus,
    bool SupportsCustomExposure,
    bool SupportsLockedWhiteBalance,
    IReadOnlyList<CameraFormatCapability>? Formats)
{
    public override string ToString() => string.IsNullOrWhiteSpace(Name) ? Id : $"{Name} ({Position})";
}

internal sealed record CapabilityManifest(
    int ProtocolVersion,
    IReadOnlyList<CameraCapability>? Cameras,
    IReadOnlyList<AudioInputCapability>? AudioInputs);

internal sealed record StateSnapshot(
    ulong StateRevision,
    string? AckCommandId,
    string CameraId,
    string CaptureMode,
    int Width,
    int Height,
    int Fps,
    string Codec,
    int BitrateKbps,
    double ZoomFactor,
    string FocusMode,
    float LensPosition,
    string ExposureMode,
    float Iso,
    double ExposureDurationSeconds,
    float ExposureBias,
    string WhiteBalanceMode,
    float TemperatureKelvin,
    float Tint,
    float PhysicalLensAperture,
    float? SimulatedAperture,
    bool IsSimulatedApertureSupported,
    string StabilizationMode,
    bool TorchEnabled,
    float TorchLevel,
    int OrientationDegrees,
    string MicrophoneId,
    bool IsAudioAttached,
    string? AudioErrorMessage,
    bool IsRecordingLocal,
    bool IsCinematicMetadataRecording,
    string? WarningMessage);

internal sealed record CommandRequest(
    string CommandId,
    ulong BaseRevision,
    string Action,
    Dictionary<string, object?> Parameters);

internal sealed record CommandAck(
    string CommandId,
    string Status,
    string? Reason,
    ulong NewRevision);

internal sealed record VideoConfigMessage(
    string Codec,
    int Width,
    int Height,
    double Fps,
    int BitrateKbps,
    string ColorPrimaries,
    IReadOnlyList<string>? ParameterSetsBase64);

internal sealed record AudioConfigMessage(
    double SampleRate,
    int Channels,
    string Codec,
    int BitsPerSample);

internal sealed record TelemetryMessage(
    float BatteryLevel,
    string ThermalState,
    double ActualFps,
    double EncodedBitrateKbps,
    ulong DroppedFrames,
    float LeftRmsDbfs,
    float LeftPeakDbfs,
    float RightRmsDbfs,
    float RightPeakDbfs,
    string TransportKind);

internal sealed record HeartbeatMessage(long SenderTimestampMicroseconds);

internal sealed record ErrorReportMessage(
    string Code,
    string Severity,
    string Message,
    bool Recoverable);
