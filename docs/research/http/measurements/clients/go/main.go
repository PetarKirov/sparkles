// Go net/http client: <concurrency> goroutines in a closed loop over one
// http.Client.
//
// usage: go-client <url> <requests> <concurrency> <warmup> <h1|h2>
package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

func number(s string) int64 {
	n, err := strconv.ParseInt(s, 10, 64)
	if err != nil {
		panic(err)
	}
	return n
}

func main() {
	url, h2 := os.Args[1], os.Args[5] == "h2"
	requests, concurrency, warmup := number(os.Args[2]), number(os.Args[3]), number(os.Args[4])

	protocols := new(http.Protocols)
	protocols.SetHTTP1(!h2)
	protocols.SetHTTP2(h2)
	client := &http.Client{Transport: &http.Transport{
		MaxIdleConns:        int(concurrency),
		MaxIdleConnsPerHost: int(concurrency),
		TLSClientConfig:     &tls.Config{InsecureSkipVerify: true},
		Protocols:           protocols,
		DisableCompression:  true,
	}}

	latency := make([]float64, requests)
	var next, bytes, errors atomic.Int64
	var before syscall.Rusage
	var wallStart time.Time

	run := func(count int64, measured bool) {
		next.Store(0)
		var group sync.WaitGroup
		for range concurrency {
			group.Go(func() {
				for {
					i := next.Add(1) - 1
					if i >= count {
						return
					}
					start := time.Now()
					response, err := client.Get(url)
					if err != nil {
						errors.Add(1)
						continue
					}
					n, err := io.Copy(io.Discard, response.Body)
					response.Body.Close()
					if err != nil || response.StatusCode != 200 {
						errors.Add(1)
					}
					bytes.Add(n)
					if measured {
						latency[i] = float64(time.Since(start).Nanoseconds()) / 1e3
					}
				}
			})
		}
		group.Wait()
	}

	run(warmup, false)
	syscall.Getrusage(syscall.RUSAGE_SELF, &before)
	wallStart = time.Now()
	run(requests, true)
	wall := time.Since(wallStart)
	var after syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &after)

	micros := func(a, b syscall.Timeval) int64 { return (a.Nano() - b.Nano()) / 1000 }
	slices.Sort(latency)
	fmt.Printf("{\"requests\":%d,\"errors\":%d,\"bytes\":%d,\"wall_us\":%d,"+
		"\"p50_us\":%.1f,\"p99_us\":%.1f,\"user_us\":%d,\"sys_us\":%d,\"rss_kb\":%d}\n",
		requests, errors.Load(), bytes.Load(), wall.Microseconds(),
		latency[requests/2], latency[requests*99/100],
		micros(after.Utime, before.Utime), micros(after.Stime, before.Stime), after.Maxrss)
}
