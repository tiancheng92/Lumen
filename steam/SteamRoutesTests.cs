// SPDX-License-Identifier: GPL-3.0-only
using System.Net;
using SteamKit2.CDN;

namespace MirageSteamService;

internal sealed partial class SteamSession
{
    private static Server Node(uint cell, string host, int port = 443, uint[]? apps = null)
    {
        Server node = new DnsEndPoint(host, port);
        typeof(Server).GetProperty(nameof(Server.CellID))!.SetValue(node, cell);
        typeof(Server).GetProperty(nameof(Server.Type))!.SetValue(node, "SteamCache");
        typeof(Server).GetProperty(nameof(Server.AllowedAppIds))!.SetValue(node, apps ?? []);
        return node;
    }

    static async Task Main()
    {
        static void Check(bool value) { if (!value) throw new Exception("Steam routing check failed"); }
        var hk = Node(33, "hk.test");
        var hk2 = Node(33, "hk2.test", apps: [AppId]);
        var jp = Node(32, "jp.test");
        var sg = Node(35, "sg.test");
        var queries = new List<uint?>();
        var servers = await LoadServersAsync(cell =>
        {
            queries.Add(cell);
            return Task.FromResult<IReadOnlyCollection<Server>>(
                [jp, hk, sg, hk2, Node(33, "plain.test", 80), Node(33, "wrong.test", apps: [1])]);
        }, default);
        Check(queries.SequenceEqual([33u]) && servers.Length == 4);
        await using var session = new SteamSession(new ProtocolWriter(TextWriter.Null));
        session.contentServers = servers;
        for (int i = 0; i < 16; i++) Check(session.SelectServer(servers, 0).CellID == 33);
        Check(session.SelectServer([jp], 0) == jp && session.SelectServer([hk], 1) == hk);
        var first = session.SelectServer(servers, 0);
        session.ReportDownloadServerFailure(AppId, first.Host);
        var second = session.SelectServer(servers, 1);
        Check(second.CellID != 33 && session.SelectServer(servers, 0).CellID != 33);
        session.ReportDownloadServerFailure(AppId, second.Host);
        var third = session.SelectServer(servers, 2);
        Check(third.CellID != 33 && third != second);
        session.retryHongKongAt = 0;
        Check(session.SelectServer(servers, 0).CellID == 33 && session.SelectServer(servers, 0) != first);

        queries.Clear();
        var fallback = await LoadServersAsync(cell =>
        {
            queries.Add(cell);
            if (cell.HasValue) throw new TaskCanceledException("Simulated timeout");
            return Task.FromResult<IReadOnlyCollection<Server>>([jp]);
        }, default);
        Check(queries.SequenceEqual([33u, null]) && fallback.Single() == jp);
        var both = await LoadServersAsync(cell => Task.FromResult<IReadOnlyCollection<Server>>(
            cell.HasValue ? [hk] : [hk, sg]), default);
        Check(both.SequenceEqual([hk, sg]));
        using var cancel = new CancellationTokenSource();
        try
        {
            await LoadServersAsync(cell =>
            {
                Check(cell == 33);
                cancel.Cancel();
                throw new OperationCanceledException(cancel.Token);
            }, cancel.Token);
            throw new Exception("Cancellation lost");
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested) { }
        Console.WriteLine("Steam routing checks passed");
    }
}
