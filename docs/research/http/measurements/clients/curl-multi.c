/*
 * libcurl multi client: a closed loop of <concurrency> easy handles reused for
 * <warmup> + <requests> GETs on one thread, driven by curl_multi_poll.
 *
 * usage: curl-multi <url> <requests> <concurrency> <warmup> <h1|h2>
 */
#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

typedef struct
{
    CURL *easy;
    double started;
    unsigned long long bytes;
} Slot;

static double nowUs(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e6 + t.tv_nsec / 1e3;
}

static size_t sink(char *data, size_t size, size_t count, void *user)
{
    (void)data;
    ((Slot *)user)->bytes += size * count;
    return size * count;
}

static int byValue(const void *a, const void *b)
{
    const double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double cpuUs(struct timeval t)
{
    return t.tv_sec * 1e6 + t.tv_usec;
}

int main(int argc, char **argv)
{
    if (argc != 6)
        return 2;
    const char *url = argv[1];
    const long requests = atol(argv[2]), concurrency = atol(argv[3]), warmup = atol(argv[4]);
    const int h2 = strcmp(argv[5], "h2") == 0;
    const long total = requests + warmup;
    double *latency = malloc(sizeof(double) * requests);
    Slot *slots = calloc(concurrency, sizeof(Slot));

    curl_global_init(CURL_GLOBAL_DEFAULT);
    CURLM *multi = curl_multi_init();
    curl_multi_setopt(multi, CURLMOPT_PIPELINING, h2 ? CURLPIPE_MULTIPLEX : CURLPIPE_NOTHING);
    curl_multi_setopt(multi, CURLMOPT_MAXCONNECTS, concurrency);
    if (h2)
        curl_multi_setopt(multi, CURLMOPT_MAX_HOST_CONNECTIONS, 1L);

    long started = 0, finished = 0, errors = 0;
    for (long i = 0; i < concurrency; ++i, ++started)
    {
        CURL *e = slots[i].easy = curl_easy_init();
        curl_easy_setopt(e, CURLOPT_URL, url);
        curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, sink);
        curl_easy_setopt(e, CURLOPT_WRITEDATA, &slots[i]);
        curl_easy_setopt(e, CURLOPT_PRIVATE, &slots[i]);
        curl_easy_setopt(e, CURLOPT_SSL_VERIFYPEER, 0L);
        curl_easy_setopt(e, CURLOPT_SSL_VERIFYHOST, 0L);
        curl_easy_setopt(e, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(e, CURLOPT_HTTP_VERSION,
            h2 ? CURL_HTTP_VERSION_2TLS : CURL_HTTP_VERSION_1_1);
        curl_easy_setopt(e, CURLOPT_PIPEWAIT, h2 ? 1L : 0L);
        slots[i].started = nowUs();
        curl_multi_add_handle(multi, e);
    }

    struct rusage before, after;
    double wallStart = 0;
    if (warmup == 0)
    {
        getrusage(RUSAGE_SELF, &before);
        wallStart = nowUs();
    }
    while (finished < total)
    {
        int running, left;
        curl_multi_perform(multi, &running);
        CURLMsg *m;
        while ((m = curl_multi_info_read(multi, &left)))
        {
            CURL *e = m->easy_handle;
            long status = 0;
            Slot *slot;
            curl_easy_getinfo(e, CURLINFO_PRIVATE, &slot);
            curl_easy_getinfo(e, CURLINFO_RESPONSE_CODE, &status);
            const double t = nowUs();
            if (m->data.result != CURLE_OK || status != 200)
                ++errors;
            if (finished >= warmup)
                latency[finished - warmup] = t - slot->started;
            if (++finished == warmup)
            {
                getrusage(RUSAGE_SELF, &before);
                wallStart = t;
            }
            curl_multi_remove_handle(multi, e);
            if (started < total)
            {
                ++started;
                slot->started = t;
                curl_multi_add_handle(multi, e);
            }
        }
        if (finished < total)
            curl_multi_poll(multi, NULL, 0, 1000, NULL);
    }
    const double wall = nowUs() - wallStart;
    getrusage(RUSAGE_SELF, &after);

    unsigned long long bytes = 0;
    for (long i = 0; i < concurrency; ++i)
        bytes += slots[i].bytes;
    qsort(latency, requests, sizeof(double), byValue);
    printf(
        "{\"requests\":%ld,\"errors\":%ld,\"bytes\":%llu,\"wall_us\":%.0f,"
        "\"p50_us\":%.1f,\"p99_us\":%.1f,\"user_us\":%.0f,\"sys_us\":%.0f,\"rss_kb\":%ld}\n",
        requests, errors, bytes, wall, latency[requests / 2], latency[requests * 99 / 100],
        cpuUs(after.ru_utime) - cpuUs(before.ru_utime),
        cpuUs(after.ru_stime) - cpuUs(before.ru_stime), after.ru_maxrss);
    return 0;
}
