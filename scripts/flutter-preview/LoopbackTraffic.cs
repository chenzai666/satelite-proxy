using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// A fixed-destination SOCKS5 fixture. The application dials the SOCKS gate,
// and only that gate can authorize the separate HTTP origin to send a body.
// The client uses the application's mixed port for every exchange.
public sealed class LoopbackTraffic : IDisposable
{
    public const int Lanes = 2;
    public const int RequestsPerLane = 4;
    public const int ChunkBytes = 16384;
    public const int ChunksPerRequest = 64;
    public const int ChunkIntervalMs = 125;
    public const int PayloadBytes = ChunkBytes * ChunksPerRequest;

    static readonly IPAddress Local = IPAddress.Loopback;
    static readonly byte[] Greeting = { 5, 1, 0 };
    static readonly byte[] NoAuth = { 5, 0 };
    static readonly byte[] Connected = { 5, 0, 0, 1, 127, 0, 0, 1, 0, 0 };
    static readonly byte[] Forbidden = { 5, 2, 0, 1, 0, 0, 0, 0, 0, 0 };
    static readonly byte[] Payload = Enumerable.Range(0, ChunkBytes)
        .Select(index => (byte)((index * 31 + 7) % 251)).ToArray();

    sealed class Exchange
    {
        public string Path;
        public int ClientPort, ReceivedPayloadBytes;
        public bool SocksAccepted, HttpAccepted, Completed;
    }

    public sealed class Receipt
    {
        public string Path { get; set; }
        public int ClientPort { get; set; }
        public int ReceivedPayloadBytes { get; set; }
        public bool SocksAccepted { get; set; }
        public bool HttpAccepted { get; set; }
        public bool Completed { get; set; }
    }

    readonly Dictionary<string, Exchange> exchanges = new Dictionary<string, Exchange>();
    readonly CancellationTokenSource lifetime = new CancellationTokenSource();
    readonly TcpListener socks, origin;
    readonly int mixedPort, originPort;
    readonly string gateKey = Guid.NewGuid().ToString("N");
    Task[] servers = Array.Empty<Task>();
    Task clients = Task.CompletedTask;
    bool started;
    int rejected, refusedDestinations;

    public int RejectedConnections => Volatile.Read(ref rejected);
    public int RefusedDestinations => Volatile.Read(ref refusedDestinations);

    public LoopbackTraffic(int mixedPort, int socksPort, int originPort)
    {
        this.mixedPort = mixedPort;
        this.originPort = originPort;
        for (int lane = 0; lane < Lanes; lane++)
            for (int request = 0; request < RequestsPerLane; request++)
            {
                string path = RequestPath(lane, request);
                exchanges.Add(path, new Exchange { Path = path });
            }

        socks = new TcpListener(Local, socksPort) { ExclusiveAddressUse = true };
        origin = new TcpListener(Local, originPort) { ExclusiveAddressUse = true };
        try
        {
            origin.Start(8);
            socks.Start(8);
            servers = Enumerable.Range(0, Lanes + 2).Select(_ => Serve(socks, ServeSocks))
                .Concat(Enumerable.Range(0, Lanes).Select(_ => Serve(origin, ServeHttp))).ToArray();
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    public Task Start()
    {
        if (started) throw new InvalidOperationException("Traffic trial already started");
        started = true;
        lifetime.CancelAfter(TimeSpan.FromSeconds(50));
        clients = Task.WhenAll(Enumerable.Range(0, Lanes).Select(RunLane));
        return clients;
    }

    public Receipt[] Evidence()
    {
        return exchanges.Values.Select(exchange =>
        {
            lock (exchange)
                return new Receipt
                {
                    Path = exchange.Path, ClientPort = exchange.ClientPort,
                    ReceivedPayloadBytes = exchange.ReceivedPayloadBytes,
                    SocksAccepted = exchange.SocksAccepted, HttpAccepted = exchange.HttpAccepted,
                    Completed = exchange.Completed,
                };
        }).ToArray();
    }

    public void Dispose()
    {
        lifetime.Cancel();
        socks.Stop();
        origin.Stop();
        try
        {
            Task all = Task.WhenAll(servers.Append(clients));
            if (Task.WhenAny(all, Task.Delay(5000)).GetAwaiter().GetResult() != all)
                throw new TimeoutException("Loopback traffic tasks did not exit");
            // The trial's caller observes client failures through Start().
            _ = all.Exception;
        }
        finally { lifetime.Dispose(); }
    }

    async Task Serve(TcpListener listener, Func<TcpClient, CancellationToken, Task> handler)
    {
        CancellationToken stop = lifetime.Token;
        while (!stop.IsCancellationRequested)
        {
            try
            {
                using TcpClient peer = await listener.AcceptTcpClientAsync(stop);
                peer.NoDelay = true;
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
                timeout.CancelAfter(TimeSpan.FromSeconds(13));
                await handler(peer, timeout.Token);
            }
            catch (Exception failure) when (failure is IOException || failure is InvalidDataException || failure is SocketException ||
                failure is OperationCanceledException || failure is ObjectDisposedException)
            {
                if (!stop.IsCancellationRequested) Interlocked.Increment(ref rejected);
            }
        }
    }

    async Task ServeSocks(TcpClient peer, CancellationToken stop)
    {
        NetworkStream client = peer.GetStream();
        byte[] greeting = await Read(client, 2, stop);
        if (greeting[0] != 5 || greeting[1] == 0 || !(await Read(client, greeting[1], stop)).Contains((byte)0))
            throw new InvalidDataException("Expected SOCKS5 no-auth greeting");
        await client.WriteAsync(NoAuth, stop);
        byte[] command = await Read(client, 4, stop);
        byte[] expected = Destination();
        if (!command.SequenceEqual(expected.Take(4)) || !(await Read(client, 6, stop)).SequenceEqual(expected.Skip(4)))
        {
            Interlocked.Increment(ref refusedDestinations);
            await client.WriteAsync(Forbidden, stop);
            return;
        }

        using var upstream = new TcpClient(AddressFamily.InterNetwork) { NoDelay = true };
        await upstream.ConnectAsync(Local, originPort, stop);
        await client.WriteAsync(Connected, stop);
        string header = await ReadHeader(client, stop);
        Exchange exchange = ParseRequest(header, "");
        lock (exchange)
        {
            if (exchange.SocksAccepted) throw new InvalidDataException("Duplicate SOCKS5 exchange");
            exchange.SocksAccepted = true;
        }
        NetworkStream server = upstream.GetStream();
        await server.WriteAsync(Encoding.ASCII.GetBytes(Request(exchange.Path, gateKey)), stop);
        // The request has no body, and only the fixed origin supplies a response.
        await server.CopyToAsync(client, stop);
    }

    async Task ServeHttp(TcpClient peer, CancellationToken stop)
    {
        NetworkStream stream = peer.GetStream();
        Exchange exchange = ParseRequest(await ReadHeader(stream, stop), gateKey);
        lock (exchange)
        {
            if (exchange.HttpAccepted) throw new InvalidDataException("Duplicate HTTP exchange");
            exchange.HttpAccepted = true;
        }

        await stream.WriteAsync(Encoding.ASCII.GetBytes(Response(exchange.Path)), stop);
        var pace = Stopwatch.StartNew();
        for (int chunk = 1; chunk <= ChunksPerRequest; chunk++)
        {
            // A late write may slow the workload. It never causes a burst of
            // catch-up writes or a change to the number of payload bytes.
            int delay = ChunkIntervalMs - (int)pace.ElapsedMilliseconds;
            if (delay > 0) await Task.Delay(delay, stop);
            await stream.WriteAsync(Payload, stop);
            pace.Restart();
        }
    }

    async Task RunLane(int lane)
    {
        CancellationToken stop = lifetime.Token;
        for (int request = 0; request < RequestsPerLane; request++)
        {
            Exchange exchange = exchanges[RequestPath(lane, request)];
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
            timeout.CancelAfter(TimeSpan.FromSeconds(13));
            await RequestThroughMixed(exchange, timeout.Token);
        }
    }

    async Task RequestThroughMixed(Exchange exchange, CancellationToken stop)
    {
        using var peer = new TcpClient(AddressFamily.InterNetwork) { NoDelay = true };
        await peer.ConnectAsync(Local, mixedPort, stop);
        lock (exchange) exchange.ClientPort = ((IPEndPoint)peer.Client.LocalEndPoint).Port;
        NetworkStream stream = peer.GetStream();
        await stream.WriteAsync(Greeting, stop);
        if (!(await Read(stream, 2, stop)).SequenceEqual(NoAuth))
            throw new InvalidDataException("Mixed port did not negotiate SOCKS5");
        await stream.WriteAsync(Destination(), stop);
        byte[] reply = await Read(stream, 4, stop);
        if (reply[0] != 5 || reply[1] != 0 || reply[2] != 0)
            throw new InvalidDataException("Mixed port rejected SOCKS5 CONNECT");
        int addressBytes = reply[3] switch
        {
            1 => 4, 4 => 16, 3 => (await Read(stream, 1, stop))[0],
            _ => throw new InvalidDataException("Invalid SOCKS5 reply address"),
        };
        await Read(stream, addressBytes + 2, stop);
        await stream.WriteAsync(Encoding.ASCII.GetBytes(Request(exchange.Path, "")), stop);
        if (await ReadHeader(stream, stop) != Response(exchange.Path))
            throw new InvalidDataException("HTTP response does not match the trial request");
        var buffer = new byte[ChunkBytes];
        for (int chunk = 0; chunk < ChunksPerRequest; chunk++)
        {
            await stream.ReadExactlyAsync(buffer, stop);
            if (!buffer.AsSpan().SequenceEqual(Payload))
                throw new InvalidDataException("HTTP payload did not match the fixture");
            lock (exchange) exchange.ReceivedPayloadBytes += buffer.Length;
        }
        if (await stream.ReadAsync(buffer.AsMemory(0, 1), stop) != 0)
            throw new InvalidDataException("Unexpected trailing HTTP payload");
        lock (exchange) exchange.Completed = true;
    }

    Exchange ParseRequest(string header, string key)
    {
        string[] parts = header.Split(' ');
        if (parts.Length < 3 || !exchanges.TryGetValue(parts[1], out Exchange exchange) ||
            header != Request(exchange.Path, key))
            throw new InvalidDataException("Unexpected HTTP request at loopback fixture");
        return exchange;
    }

    byte[] Destination() => new byte[] { 5, 1, 0, 1, 127, 0, 0, 1, (byte)(originPort >> 8), (byte)originPort };

    static string RequestPath(int lane, int request) => $"/benchmark/{lane}/{request}";

    string Request(string path, string key) =>
        $"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{originPort}\r\nConnection: close\r\n" +
        (key.Length == 0 ? "" : $"X-Preview-Gate: {key}\r\n") + "\r\n";

    static string Response(string path) =>
        $"HTTP/1.1 200 OK\r\nContent-Length: {PayloadBytes}\r\nConnection: close\r\nX-Preview-Request: {path}\r\n\r\n";

    static async Task<byte[]> Read(NetworkStream stream, int length, CancellationToken stop)
    {
        var buffer = new byte[length];
        await stream.ReadExactlyAsync(buffer, stop);
        return buffer;
    }

    static async Task<string> ReadHeader(NetworkStream stream, CancellationToken stop)
    {
        var header = new byte[1024];
        for (int index = 0; index < header.Length; index++)
        {
            await stream.ReadExactlyAsync(header.AsMemory(index, 1), stop);
            if (index >= 3 && header[index - 3] == 13 && header[index - 2] == 10 &&
                header[index - 1] == 13 && header[index] == 10)
                return Encoding.ASCII.GetString(header, 0, index + 1);
        }
        throw new InvalidDataException("HTTP fixture header exceeds 1024 bytes");
    }
}
