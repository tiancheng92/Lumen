// SPDX-License-Identifier: GPL-3.0-only
// Lumen changes to MirageWallpaper's SteamService, 2026-12-27.
using SteamKit2.CDN;

namespace MirageSteamService;

internal sealed partial class SteamSession
{
    private const uint HongKong = 33;
    private long retryHongKongAt;

    internal static async Task<Server[]> LoadServersAsync(
        Func<uint?, Task<IReadOnlyCollection<Server>>> fetch, CancellationToken cancellationToken)
    {
        async Task<Server[]> Query(uint? cell)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var servers = await fetch(cell).WaitAsync(TimeSpan.FromSeconds(10), cancellationToken).ConfigureAwait(false);
            return servers.Where(server => !string.IsNullOrWhiteSpace(server.Host) &&
                server.Protocol == Server.ConnectionProtocol.HTTPS &&
                (server.AllowedAppIds.Length == 0 || server.AllowedAppIds.Contains(AppId)) &&
                (server.Type == "CDN" || server.Type == "SteamCache")).ToArray();
        }

        Server[] preferred = [];
        try { preferred = await Query(HongKong).ConfigureAwait(false); }
        catch (Exception) when (!cancellationToken.IsCancellationRequested) { }
        if (preferred.Length == 0) return await Query(null).ConfigureAwait(false);
        if (preferred.Any(server => server.CellID != HongKong)) return preferred;

        // A regional list can contain only Hong Kong. Keep it if the default directory fails.
        try
        {
            var fallback = await Query(null).ConfigureAwait(false);
            return [.. preferred, .. fallback.Where(server => server.CellID != HongKong)];
        }
        catch (Exception) when (!cancellationToken.IsCancellationRequested) { return preferred; }
    }

    internal Server SelectServer(Server[] servers, int attempt)
    {
        bool preferHongKong = attempt == 0 && Environment.TickCount64 >= Interlocked.Read(ref retryHongKongAt);
        var pool = servers.GroupBy(server => (
                failures: contentServerFailures.GetValueOrDefault(server.Host!),
                secondary: (server.CellID == HongKong) != preferHongKong))
            .MinBy(group => group.Key)!
            .OrderBy(server => server.WeightedLoad).Take(8).ToArray();
        uint cursor = unchecked((uint)(Interlocked.Increment(ref contentServerCursor) - 1));
        return pool[cursor % (uint)pool.Length];
    }
}
