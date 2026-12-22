using System.Collections.Concurrent;
using System.Net.Sockets;
using System.Text.Json;
using GemCameraStudio.Protocol;

namespace GemCameraStudio.Network;

internal sealed record PendingCommandEntry(string CommandId, string Action, DateTime SentUtc);

internal sealed class GemCameraClient : IDisposable
{
    private static readonly TimeSpan ConnectTimeout = TimeSpan.FromSeconds(8);
    private static readonly TimeSpan HeartbeatInterval = TimeSpan.FromSeconds(3);
    private static readonly TimeSpan LivenessTimeout = TimeSpan.FromSeconds(12);
    private static readonly TimeSpan CommandAckTimeout = TimeSpan.FromSeconds(10);

    private readonly SemaphoreSlim _sendLock = new(1, 1);
    private readonly ConcurrentDictionary<string, PendingCommandEntry> _pendingCommands = new(StringComparer.Ordinal);
    private readonly CancellationTokenSource _stop = new();

    private TcpClient? _tcp;
    private NetworkStream? _stream;
    private uint _sequence;
    private long _lastReceiveTicks = DateTime.UtcNow.Ticks;
    private int _disconnectSignaled;
    private int _disposed;

    public event Action<GemPacket>? PacketReceived;
    public event Action<string>? Disconnected;
    public event Action<double>? LatencyMeasuredMs;
    public event Action<PendingCommandEntry>? CommandTimedOut;

    public bool IsConnected => Volatile.Read(ref _disposed) == 0 && _tcp?.Connected == true;

    public async Task ConnectAsync(string host, int port, CancellationToken externalToken = default)
    {
        if (string.IsNullOrWhiteSpace(host))
            throw new ArgumentException("Enter a valid iPhone IP address or hostname.");
        if (port is < 1 or > 65535)
            throw new ArgumentOutOfRangeException(nameof(port), "TCP port must be between 1 and 65535.");

        var tcp = new TcpClient { NoDelay = true };
        using var connectCts = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token, externalToken);
        connectCts.CancelAfter(ConnectTimeout);

        try
        {
            await tcp.ConnectAsync(host.Trim(), port, connectCts.Token);
        }
        catch (OperationCanceledException) when (!externalToken.IsCancellationRequested && !_stop.IsCancellationRequested)
        {
            tcp.Dispose();
            throw new TimeoutException($"Timed out connecting to {host}:{port} after {ConnectTimeout.TotalSeconds:0} seconds.");
        }
        catch
        {
            tcp.Dispose();
            throw;
        }

        _tcp = tcp;
        _stream = tcp.GetStream();
        Volatile.Write(ref _lastReceiveTicks, DateTime.UtcNow.Ticks);

        var hello = new HelloMessage(
            ProtocolVersion: GemProtocolConstants.ProtocolVersion,
            AppName: "Gem Camera Studio",
            AppVersion: "1.0.0",
            OsVersion: Environment.OSVersion.VersionString,
            DeviceModel: "Windows PC",
            DeviceName: Environment.MachineName
        );
        await SendJsonAsync(GemPacketType.Hello, hello, GemPacketFlags.Urgent, _stop.Token);

        _ = Task.Run(() => ReadLoopAsync(_stop.Token));
        _ = Task.Run(() => HeartbeatLoopAsync(_stop.Token));
    }

    public async Task<string> SendCommandAsync(string action, Dictionary<string, object?> parameters, ulong baseRevision, CancellationToken token = default)
    {
        string commandId = Guid.NewGuid().ToString("D");
        var entry = new PendingCommandEntry(commandId, action, DateTime.UtcNow);
        _pendingCommands[commandId] = entry;

        try
        {
            var request = new CommandRequest(commandId, baseRevision, action, parameters);
            await SendJsonAsync(GemPacketType.CommandRequest, request, GemPacketFlags.Urgent, token);
            return commandId;
        }
        catch
        {
            _pendingCommands.TryRemove(commandId, out _);
            throw;
        }
    }

    public bool TryCompletePendingCommand(string commandId, out PendingCommandEntry? entry)
    {
        return _pendingCommands.TryRemove(commandId, out entry);
    }

    public Task SendRawPacketAsync(GemPacketType type, byte[] payload, GemPacketFlags flags = GemPacketFlags.None, CancellationToken token = default)
        => SendPacketAsync(type, payload, flags, token);

    private Task SendJsonAsync<T>(GemPacketType type, T message, GemPacketFlags flags, CancellationToken token)
    {
        byte[] json = JsonSerializer.SerializeToUtf8Bytes(message, GemProtocolConstants.JsonOptions);
        return SendPacketAsync(type, json, flags, token);
    }

    private async Task SendPacketAsync(GemPacketType type, byte[] payload, GemPacketFlags flags, CancellationToken token)
    {
        if (Volatile.Read(ref _disposed) != 0)
            throw new ObjectDisposedException(nameof(GemCameraClient));
        if (payload.Length > GemProtocolConstants.MaxPayloadLength)
            throw new InvalidOperationException("Packet payload exceeds 16 MiB protocol limit.");

        using var linked = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token, token);
        await _sendLock.WaitAsync(linked.Token);
        try
        {
            var stream = _stream ?? throw new IOException("The iPhone connection is closed.");
            byte[] packet = new byte[GemProtocolConstants.HeaderByteCount + payload.Length];
            uint seq = unchecked(++_sequence);
            GemPacketHeader.Encode(packet.AsSpan(0, GemProtocolConstants.HeaderByteCount), type, (ushort)flags, (uint)payload.Length, seq);
            if (payload.Length > 0)
                Buffer.BlockCopy(payload, 0, packet, GemProtocolConstants.HeaderByteCount, payload.Length);
            await stream.WriteAsync(packet, linked.Token);
        }
        finally
        {
            try { _sendLock.Release(); } catch (ObjectDisposedException) { }
        }
    }

    private async Task HeartbeatLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                await Task.Delay(HeartbeatInterval, token);

                var lastSeen = new DateTime(Volatile.Read(ref _lastReceiveTicks), DateTimeKind.Utc);
                if (DateTime.UtcNow - lastSeen > LivenessTimeout)
                {
                    SignalDisconnect($"Connection timed out (no response from iPhone for {LivenessTimeout.TotalSeconds:0}s).");
                    break;
                }

                DateTime now = DateTime.UtcNow;
                foreach (var kv in _pendingCommands)
                {
                    if (now - kv.Value.SentUtc > CommandAckTimeout && _pendingCommands.TryRemove(kv.Key, out var timedOut))
                    {
                        CommandTimedOut?.Invoke(timedOut);
                    }
                }

                long timestampUs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() * 1000L;
                await SendJsonAsync(GemPacketType.HeartbeatPing, new HeartbeatMessage(timestampUs), GemPacketFlags.Urgent, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (Exception ex)
            {
                SignalDisconnect($"Heartbeat failed: {ex.Message}");
                break;
            }
        }
    }

    private async Task ReadLoopAsync(CancellationToken token)
    {
        string reason = "Connection closed by iPhone.";
        try
        {
            var stream = _stream ?? throw new IOException("Network stream is unavailable.");
            byte[] headerBuf = new byte[GemProtocolConstants.HeaderByteCount];

            while (!token.IsCancellationRequested)
            {
                if (!await ReadExactAsync(stream, headerBuf, token))
                    break;

                GemPacketHeader header = GemPacketHeader.Decode(headerBuf);
                byte[] payload = header.PayloadLength > 0 ? new byte[header.PayloadLength] : Array.Empty<byte>();
                if (payload.Length > 0 && !await ReadExactAsync(stream, payload, token))
                    break;

                Volatile.Write(ref _lastReceiveTicks, DateTime.UtcNow.Ticks);

                if (header.PacketType == GemPacketType.HeartbeatPing)
                {
                    try { await SendPacketAsync(GemPacketType.HeartbeatPong, payload, GemPacketFlags.Urgent, token); } catch { }
                    continue;
                }

                if (header.PacketType == GemPacketType.HeartbeatPong)
                {
                    TryReportLatency(payload);
                    continue;
                }

                PacketReceived?.Invoke(new GemPacket(header, payload));
            }
        }
        catch (OperationCanceledException)
        {
            reason = "Disconnected.";
        }
        catch (Exception ex)
        {
            reason = ex.Message;
        }
        finally
        {
            SignalDisconnect(reason);
        }
    }

    private void TryReportLatency(byte[] payload)
    {
        try
        {
            var pong = JsonSerializer.Deserialize<HeartbeatMessage>(payload, GemProtocolConstants.JsonOptions);
            if (pong is not null && pong.SenderTimestampMicroseconds > 0)
            {
                long nowUs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() * 1000L;
                double rttMs = Math.Max(0, (nowUs - pong.SenderTimestampMicroseconds) / 1000.0);
                if (rttMs < 60_000)
                    LatencyMeasuredMs?.Invoke(rttMs);
            }
        }
        catch
        {
            // Ignore malformed pong payload.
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

    private void SignalDisconnect(string reason)
    {
        try { _stop.Cancel(); } catch { }
        try { _tcp?.Close(); } catch { }
        _stream = null;
        _pendingCommands.Clear();

        if (Interlocked.Exchange(ref _disconnectSignaled, 1) == 0)
        {
            Disconnected?.Invoke(reason);
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        SignalDisconnect("Disconnected.");
        try { _tcp?.Dispose(); } catch { }
        _tcp = null;
        try { _stop.Dispose(); } catch { }
        try { _sendLock.Dispose(); } catch { }
    }
}
