// .NET HttpClient (SocketsHttpHandler): <concurrency> tasks in a closed loop.
//
// usage: dotnet client.dll <url> <requests> <concurrency> <warmup> <h1|h2>
using System.Diagnostics;
using System.Net;

var url = new Uri(args[0]);
var (requests, concurrency, warmup) = (int.Parse(args[1]), int.Parse(args[2]), int.Parse(args[3]));
var version = args[4] == "h2" ? HttpVersion.Version20 : HttpVersion.Version11;

var handler = new SocketsHttpHandler { UseProxy = false, UseCookies = false };
handler.SslOptions.RemoteCertificateValidationCallback = (_, _, _, _) => true;
using var client = new HttpMessageInvoker(handler);

var latency = new double[requests];
long bytes = 0, errors = 0;

async Task Run(int count, bool measured)
{
    var next = -1;
    async Task Loop()
    {
        for (int i; (i = Interlocked.Increment(ref next)) < count;)
        {
            var start = Stopwatch.GetTimestamp();
            using var request = new HttpRequestMessage(HttpMethod.Get, url)
            {
                Version = version,
                VersionPolicy = HttpVersionPolicy.RequestVersionExact,
            };
            using var response = await client.SendAsync(request, default);
            await response.Content.CopyToAsync(Stream.Null);
            Interlocked.Add(ref bytes, response.Content.Headers.ContentLength ?? 0);
            if (response.StatusCode != HttpStatusCode.OK)
                Interlocked.Increment(ref errors);
            if (measured)
                latency[i] = Stopwatch.GetElapsedTime(start).TotalMicroseconds;
        }
    }
    await Task.WhenAll(Enumerable.Range(0, concurrency).Select(_ => Task.Run(Loop)));
}

await Run(warmup, false);
var process = Process.GetCurrentProcess();
var (user, sys) = (process.UserProcessorTime, process.PrivilegedProcessorTime);
var wall = Stopwatch.StartNew();
await Run(requests, true);
wall.Stop();
process.Refresh();
Array.Sort(latency);
var rss = File.ReadLines("/proc/self/status").First(l => l.StartsWith("VmHWM"))
    .Split(' ', StringSplitOptions.RemoveEmptyEntries)[1];
Console.WriteLine(FormattableString.Invariant(
    $"{{\"requests\":{requests},\"errors\":{errors},\"bytes\":{bytes},\"wall_us\":{wall.Elapsed.TotalMicroseconds:F0},\"p50_us\":{latency[requests / 2]:F1},\"p99_us\":{latency[(int)(requests * 0.99)]:F1},\"user_us\":{(process.UserProcessorTime - user).TotalMicroseconds:F0},\"sys_us\":{(process.PrivilegedProcessorTime - sys).TotalMicroseconds:F0},\"rss_kb\":{rss}}}"));
