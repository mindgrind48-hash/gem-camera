using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Text;
using GemCameraStudio.Protocol;

namespace GemCameraStudio.Network;

internal sealed record DiscoveredCameraEndpoint(string Name, string Host, int Port, DateTime LastSeenUtc)
{
    public override string ToString() => $"{Name} ({Host}:{Port})";
}

/// Lightweight, fault-isolated mDNS browser for Apple Bonjour `_gemcamera._tcp.local.`.
/// Failures (e.g., restricted firewall or VPN without multicast) never affect app startup or manual IP connections.
internal sealed class MdnsDiscoveryBrowser : IDisposable
{
    private static readonly IPAddress MulticastGroup = IPAddress.Parse("224.0.0.251");
    private const int MdnsPort = 5353;
    private const string ServiceQueryName = GemProtocolConstants.BonjourServiceType + ".local";

    private readonly ConcurrentDictionary<string, DiscoveredCameraEndpoint> _endpoints = new(StringComparer.OrdinalIgnoreCase);
    private readonly CancellationTokenSource _cts = new();
    private UdpClient? _udp;
    private int _disposed;

    public event Action<IReadOnlyList<DiscoveredCameraEndpoint>>? EndpointsChanged;
    public event Action<string>? DiagnosticMessage;

    public IReadOnlyList<DiscoveredCameraEndpoint> CurrentEndpoints =>
        _endpoints.Values.OrderBy(e => e.Name, StringComparer.OrdinalIgnoreCase).ToList();

    public void Start()
    {
        if (Volatile.Read(ref _disposed) != 0) return;

        try
        {
            var udp = new UdpClient();
            udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
            udp.ExclusiveAddressUse = false;
            udp.Client.Bind(new IPEndPoint(IPAddress.Any, MdnsPort));
            udp.JoinMulticastGroup(MulticastGroup);
            _udp = udp;

            _ = Task.Run(() => ListenLoopAsync(udp, _cts.Token));
            _ = Task.Run(() => QueryLoopAsync(udp, _cts.Token));
        }
        catch (Exception ex)
        {
            DiagnosticMessage?.Invoke($"Automatic mDNS discovery unavailable ({ex.Message}); manual IP entry remains ready.");
            AppLogging.WriteInfo($"mDNS browser unavailable: {ex.Message}");
        }
    }

    public async Task RefreshNowAsync()
    {
        var udp = _udp;
        if (udp is null || Volatile.Read(ref _disposed) != 0) return;
        try
        {
            byte[] query = BuildPtrQuery(ServiceQueryName);
            await udp.SendAsync(query, query.Length, new IPEndPoint(MulticastGroup, MdnsPort));
        }
        catch
        {
            // Non-fatal: manual IP remains available.
        }
    }

    private async Task QueryLoopAsync(UdpClient udp, CancellationToken token)
    {
        byte[] query = BuildPtrQuery(ServiceQueryName);
        var target = new IPEndPoint(MulticastGroup, MdnsPort);

        while (!token.IsCancellationRequested)
        {
            try
            {
                await udp.SendAsync(query, query.Length, target);
                PruneStaleEntries();
                await Task.Delay(TimeSpan.FromSeconds(5), token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
                try { await Task.Delay(TimeSpan.FromSeconds(10), token); } catch { break; }
            }
        }
    }

    private async Task ListenLoopAsync(UdpClient udp, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            try
            {
                var result = await udp.ReceiveAsync(token);
                ParseMdnsResponse(result.Buffer, result.RemoteEndPoint.Address);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }
            catch
            {
                // Ignore transient malformed UDP packets.
            }
        }
    }

    private void PruneStaleEntries()
    {
        DateTime cutoff = DateTime.UtcNow.AddSeconds(-30);
        bool removed = false;
        foreach (var pair in _endpoints)
        {
            if (pair.Value.LastSeenUtc < cutoff && _endpoints.TryRemove(pair.Key, out _))
                removed = true;
        }
        if (removed)
            EndpointsChanged?.Invoke(CurrentEndpoints);
    }

    private void ParseMdnsResponse(byte[] packet, IPAddress senderIp)
    {
        if (packet.Length < 12) return;
        ushort flags = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(2, 2));
        if ((flags & 0x8000) == 0) return; // Not a DNS response

        ushort qdCount = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(4, 2));
        ushort anCount = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(6, 2));
        ushort nsCount = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(8, 2));
        ushort arCount = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(10, 2));

        int offset = 12;
        for (int i = 0; i < qdCount; i++)
        {
            if (!TryReadDnsName(packet, ref offset, out _)) return;
            offset += 4;
            if (offset > packet.Length) return;
        }

        int totalRecords = anCount + nsCount + arCount;
        var ptrInstances = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var srvRecords = new Dictionary<string, (string Target, int Port)>(StringComparer.OrdinalIgnoreCase);
        var aRecords = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        for (int i = 0; i < totalRecords; i++)
        {
            if (!TryReadDnsName(packet, ref offset, out string name)) break;
            if (offset + 10 > packet.Length) break;

            ushort type = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(offset, 2));
            ushort rdLength = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(offset + 8, 2));
            offset += 10;
            if (offset + rdLength > packet.Length) break;

            int rdataOffset = offset;
            if (type == 12 && name.Equals(ServiceQueryName, StringComparison.OrdinalIgnoreCase)) // PTR
            {
                int ptrPos = rdataOffset;
                if (TryReadDnsName(packet, ref ptrPos, out string instanceName))
                    ptrInstances.Add(instanceName);
            }
            else if (type == 33 && rdLength >= 6) // SRV
            {
                int port = BinaryPrimitives.ReadUInt16BigEndian(packet.AsSpan(rdataOffset + 4, 2));
                int targetPos = rdataOffset + 6;
                if (TryReadDnsName(packet, ref targetPos, out string targetHost) && port > 0)
                    srvRecords[name] = (targetHost, port);
            }
            else if (type == 1 && rdLength == 4) // A
            {
                var ip = new IPAddress(packet.AsSpan(rdataOffset, 4));
                if (!IPAddress.IsLoopback(ip))
                    aRecords[name] = ip.ToString();
            }

            offset += rdLength;
        }

        bool changed = false;
        foreach (var kv in srvRecords)
        {
            string instance = kv.Key;
            if (!instance.EndsWith("." + ServiceQueryName, StringComparison.OrdinalIgnoreCase) &&
                !ptrInstances.Contains(instance))
            {
                continue;
            }

            string displayName = instance.EndsWith("." + ServiceQueryName, StringComparison.OrdinalIgnoreCase)
                ? instance[..^("." + ServiceQueryName).Length]
                : instance;

            string? resolvedIp = aRecords.TryGetValue(kv.Value.Target, out string? ipFromA)
                ? ipFromA
                : (senderIp.AddressFamily == AddressFamily.InterNetwork ? senderIp.ToString() : null);

            if (string.IsNullOrWhiteSpace(resolvedIp)) continue;

            var endpoint = new DiscoveredCameraEndpoint(displayName, resolvedIp, kv.Value.Port, DateTime.UtcNow);
            string key = $"{resolvedIp}:{kv.Value.Port}";
            if (!_endpoints.TryGetValue(key, out var existing) ||
                !string.Equals(existing.Name, endpoint.Name, StringComparison.Ordinal))
            {
                changed = true;
            }
            _endpoints[key] = endpoint;
        }

        if (changed)
            EndpointsChanged?.Invoke(CurrentEndpoints);
    }

    private static byte[] BuildPtrQuery(string serviceName)
    {
        using var ms = new MemoryStream();
        ms.Write(new byte[] { 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 });
        foreach (string label in serviceName.Split('.', StringSplitOptions.RemoveEmptyEntries))
        {
            byte[] bytes = Encoding.UTF8.GetBytes(label);
            ms.WriteByte((byte)bytes.Length);
            ms.Write(bytes);
        }
        ms.WriteByte(0);
        ms.Write(new byte[] { 0, 12, 0, 1 }); // QTYPE=PTR, QCLASS=IN
        return ms.ToArray();
    }

    private static bool TryReadDnsName(byte[] packet, ref int offset, out string name)
    {
        var labels = new List<string>();
        int pos = offset;
        bool jumped = false;
        int safety = 0;

        while (pos < packet.Length && safety++ < 64)
        {
            byte len = packet[pos];
            if (len == 0)
            {
                if (!jumped) offset = pos + 1;
                name = string.Join('.', labels);
                return true;
            }

            if ((len & 0xC0) == 0xC0)
            {
                if (pos + 1 >= packet.Length)
                {
                    name = string.Empty;
                    return false;
                }
                int pointer = ((len & 0x3F) << 8) | packet[pos + 1];
                if (pointer >= packet.Length)
                {
                    name = string.Empty;
                    return false;
                }
                if (!jumped)
                {
                    offset = pos + 2;
                    jumped = true;
                }
                pos = pointer;
                continue;
            }

            pos++;
            if (pos + len > packet.Length)
            {
                name = string.Empty;
                return false;
            }
            labels.Add(Encoding.UTF8.GetString(packet, pos, len));
            pos += len;
        }

        name = string.Empty;
        return false;
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        try { _cts.Cancel(); } catch { }
        try { _udp?.Close(); } catch { }
        try { _udp?.Dispose(); } catch { }
        _udp = null;
        try { _cts.Dispose(); } catch { }
    }
}
