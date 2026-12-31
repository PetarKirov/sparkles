// java.net.http.HttpClient: <concurrency> chains of sendAsync in a closed loop.
//
// usage: java Client.java <url> <requests> <concurrency> <warmup> <h1|h2>
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse.BodyHandlers;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.SecureRandom;
import java.security.cert.X509Certificate;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import javax.net.ssl.SSLContext;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509ExtendedTrustManager;

public class Client
{
    static final AtomicLong bytes = new AtomicLong();
    static final AtomicInteger errors = new AtomicInteger();

    static final class TrustAll extends X509ExtendedTrustManager
    {
        public void checkClientTrusted(X509Certificate[] c, String a) {}
        public void checkServerTrusted(X509Certificate[] c, String a) {}
        public void checkClientTrusted(X509Certificate[] c, String a, java.net.Socket s) {}
        public void checkServerTrusted(X509Certificate[] c, String a, java.net.Socket s) {}
        public void checkClientTrusted(X509Certificate[] c, String a, javax.net.ssl.SSLEngine e) {}
        public void checkServerTrusted(X509Certificate[] c, String a, javax.net.ssl.SSLEngine e) {}
        public X509Certificate[] getAcceptedIssuers() { return new X509Certificate[0]; }
    }

    static void loop(HttpClient client, HttpRequest request, AtomicInteger next, int count,
        double[] latency, CountDownLatch done)
    {
        final int i = next.getAndIncrement();
        if (i >= count)
        {
            done.countDown();
            return;
        }
        final long start = System.nanoTime();
        client.sendAsync(request, BodyHandlers.ofByteArray()).whenComplete((response, error) -> {
            if (error != null || response.statusCode() != 200)
                errors.incrementAndGet();
            else
                bytes.addAndGet(response.body().length);
            if (latency != null)
                latency[i] = (System.nanoTime() - start) / 1e3;
            loop(client, request, next, count, latency, done);
        });
    }

    static void run(HttpClient client, HttpRequest request, int count, int concurrency, double[] latency)
        throws Exception
    {
        final var next = new AtomicInteger();
        final var done = new CountDownLatch(concurrency);
        for (int c = 0; c < concurrency; ++c)
            loop(client, request, next, count, latency, done);
        done.await();
    }

    /** utime and stime of the process in microseconds (USER_HZ is 100). */
    static long[] cpu() throws Exception
    {
        final var stat = Files.readString(Path.of("/proc/self/stat"));
        final var fields = stat.substring(stat.lastIndexOf(')') + 2).split(" ");
        return new long[] {Long.parseLong(fields[11]) * 10_000, Long.parseLong(fields[12]) * 10_000};
    }

    public static void main(String[] args) throws Exception
    {
        final int requests = Integer.parseInt(args[1]), concurrency = Integer.parseInt(args[2]);
        final int warmup = Integer.parseInt(args[3]);
        final var tls = SSLContext.getInstance("TLS");
        tls.init(null, new TrustManager[] {new TrustAll()}, new SecureRandom());
        final var client = HttpClient.newBuilder().sslContext(tls)
            .version(args[4].equals("h2") ? HttpClient.Version.HTTP_2 : HttpClient.Version.HTTP_1_1)
            .build();
        final var request = HttpRequest.newBuilder(URI.create(args[0])).build();
        // HTTP/2 dials one connection per racing request until one is pooled.
        client.send(request, BodyHandlers.ofByteArray());

        run(client, request, warmup, concurrency, null);
        final var latency = new double[requests];
        final var before = cpu();
        final long start = System.nanoTime();
        run(client, request, requests, concurrency, latency);
        final long wall = (System.nanoTime() - start) / 1000;
        final var after = cpu();
        Arrays.sort(latency);
        final var rss = Files.readAllLines(Path.of("/proc/self/status")).stream()
            .filter(l -> l.startsWith("VmHWM")).findFirst().get().replaceAll("[^0-9]", "");
        System.out.printf(java.util.Locale.ROOT,
            "{\"requests\":%d,\"errors\":%d,\"bytes\":%d,\"wall_us\":%d,\"p50_us\":%.1f,"
                + "\"p99_us\":%.1f,\"user_us\":%d,\"sys_us\":%d,\"rss_kb\":%s}%n",
            requests, errors.get(), bytes.get(), wall, latency[requests / 2],
            latency[(int) (requests * 0.99)], after[0] - before[0], after[1] - before[1], rss);
        System.exit(0);
    }
}
