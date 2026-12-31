// Go servers: net/http (HTTP/1.1, HTTP/2, TLS) or fasthttp (HTTP/1.1, TLS).
//
// usage: go-server <net|fast> <http-port> <https-port> <cert.pem> <key.pem>
package main

import (
	"bytes"
	"log"
	"net/http"
	"os"

	"github.com/valyala/fasthttp"
)

var bodies = map[string][]byte{
	"/13": []byte("Hello, World!"),
	"/1k": bytes.Repeat([]byte("x"), 1024),
	"/1m": bytes.Repeat([]byte("x"), 1<<20),
}

func main() {
	plain, secure := "127.0.0.1:"+os.Args[2], "127.0.0.1:"+os.Args[3]
	cert, key := os.Args[4], os.Args[5]

	if os.Args[1] == "fast" {
		handler := func(ctx *fasthttp.RequestCtx) {
			ctx.SetContentType("text/plain")
			ctx.SetBody(bodies[string(ctx.Path())])
		}
		go func() { log.Fatal(fasthttp.ListenAndServeTLS(secure, cert, key, handler)) }()
		log.Fatal(fasthttp.ListenAndServe(plain, handler))
	}

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		w.Write(bodies[r.URL.Path])
	})
	go func() { log.Fatal(http.ListenAndServeTLS(secure, cert, key, handler)) }()
	log.Fatal(http.ListenAndServe(plain, handler))
}
