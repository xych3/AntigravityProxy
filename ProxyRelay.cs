using System;
using System.ComponentModel;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

// The upstream speaks HTTP CONNECT and ordinary HTTP proxying. Relay its TCP
// stream unchanged so credentials and request contents stay out of our logs.
public sealed class AntigravityProxyRelay : IDisposable
{
    private readonly TcpListener listener;
    private readonly IPEndPoint upstream;
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly Task acceptLoop;
    private const int MaxConnections = 256;
    private const int ConnectTimeoutMs = 5000;
    private long accepted, failed, uploaded, downloaded;
    private int active;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);

    private static void PreventInheritance(Socket socket)
    {
        const uint handleFlagInherit = 1;
        if (!SetHandleInformation(socket.Handle, handleFlagInherit, 0))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    public long Accepted { get { return Interlocked.Read(ref accepted); } }
    public long Failed { get { return Interlocked.Read(ref failed); } }
    public long Uploaded { get { return Interlocked.Read(ref uploaded); } }
    public long Downloaded { get { return Interlocked.Read(ref downloaded); } }
    public int Active { get { return Volatile.Read(ref active); } }
    public Task Completion { get { return acceptLoop; } }

    public AntigravityProxyRelay(int listenPort, string upstreamAddress, int upstreamPort)
    {
        upstream = new IPEndPoint(IPAddress.Parse(upstreamAddress), upstreamPort);
        listener = new TcpListener(IPAddress.Loopback, listenPort);
        listener.ExclusiveAddressUse = true;
        // Child processes must not hold the listener open after the launcher exits.
        PreventInheritance(listener.Server);
        listener.Start();
        acceptLoop = AcceptClients();
    }

    private async Task AcceptClients()
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                TcpClient client = await listener.AcceptTcpClientAsync().ConfigureAwait(false);
                Interlocked.Increment(ref accepted);
                if (Interlocked.Increment(ref active) <= MaxConnections)
                {
                    StartRelay(client);
                }
                else
                {
                    Interlocked.Decrement(ref active);
                    Interlocked.Increment(ref failed);
                    client.Close();
                }
            }
        }
        catch (ObjectDisposedException) { if (!stop.IsCancellationRequested) throw; }
        catch (SocketException) { if (!stop.IsCancellationRequested) throw; }
    }

    // RelayClient handles connection failures and releases each slot in finally.
    private void StartRelay(TcpClient client)
    {
        Task pending = RelayClient(client);
        // Unexpected faults do not go unobserved.
        pending.ContinueWith(delegate(Task failedTask)
        {
            if (failedTask.Exception != null) Interlocked.Increment(ref failed);
        }, TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously);
    }

    private async Task RelayClient(TcpClient client)
    {
        try
        {
            using (client)
            using (var server = new TcpClient(upstream.AddressFamily))
            using (stop.Token.Register(delegate { client.Close(); server.Close(); }))
            {
                PreventInheritance(client.Client);
                PreventInheritance(server.Client);
                client.NoDelay = true;
                server.NoDelay = true;
                using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                {
                    Task connect = server.ConnectAsync(upstream.Address, upstream.Port);
                    Task timeout = Task.Delay(ConnectTimeoutMs, deadline.Token);
                    if (await Task.WhenAny(connect, timeout).ConfigureAwait(false) != connect)
                    {
                        server.Close();
                        try { await connect.ConfigureAwait(false); }
                        catch (Exception) { if (!connect.IsFaulted && !connect.IsCanceled) throw; }
                        throw new TimeoutException();
                    }
                    deadline.Cancel();
                    await connect.ConfigureAwait(false);
                }

                Task send = Pump(client, server, true);
                Task receive = Pump(server, client, false);
                Task first = await Task.WhenAny(send, receive).ConfigureAwait(false);
                if (first.IsFaulted || first.IsCanceled)
                {
                    client.Close();
                    server.Close();
                }
                await Task.WhenAll(send, receive).ConfigureAwait(false);
            }
        }
        catch (Exception ex)
        {
            if (!(ex is System.IO.IOException || ex is SocketException || ex is InvalidOperationException ||
                ex is TimeoutException || ex is OperationCanceledException)) throw;
            if (!stop.IsCancellationRequested) Interlocked.Increment(ref failed);
        }
        finally
        {
            Interlocked.Decrement(ref active);
        }
    }

    private async Task Pump(TcpClient source, TcpClient destination, bool upload)
    {
        NetworkStream input = source.GetStream();
        NetworkStream output = destination.GetStream();
        var buffer = new byte[16384];
        int count;
        while ((count = await input.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) > 0)
        {
            await output.WriteAsync(buffer, 0, count).ConfigureAwait(false);
            if (upload) Interlocked.Add(ref uploaded, count);
            else Interlocked.Add(ref downloaded, count);
        }

        destination.Client.Shutdown(SocketShutdown.Send);
    }

    public void Dispose()
    {
        stop.Cancel();
        listener.Stop();
        try { acceptLoop.GetAwaiter().GetResult(); }
        catch (Exception) { if (!acceptLoop.IsFaulted) throw; }
    }
}
