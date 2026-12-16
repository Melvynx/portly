package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"syscall"
	"testing"
	"time"
)

func newRouter(t *testing.T) *router {
	t.Helper()
	tr := &http.Transport{DialContext: dialLocal}
	t.Cleanup(tr.CloseIdleConnections)
	return &router{transport: tr}
}

func replace(t *testing.T, r *router, next routes) {
	t.Helper()
	b, err := json.Marshal(next)
	if err != nil {
		t.Fatal(err)
	}
	if err := r.update(strings.NewReader(string(b))); !errors.Is(err, io.EOF) {
		t.Fatal(err)
	}
}

func TestHTTPRoutes(t *testing.T) {
	backend := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusCreated)
		fmt.Fprintf(w, "%s %s %s %s ", r.Host, r.Method, r.RequestURI, r.Header.Get("X-Forwarded-Host"))
		io.Copy(w, r.Body)
	}))
	defer backend.Close()
	port := backend.Listener.Addr().(*net.TCPAddr).Port
	r := newRouter(t)
	request := func(host string) *httptest.ResponseRecorder {
		req := httptest.NewRequest("POST", "/api/a%2Fb?x=1&x=2", strings.NewReader("request-body"))
		req.Host = host
		rec := httptest.NewRecorder()
		r.ServeHTTP(rec, req)
		return rec
	}

	replace(t, r, routes{"demo.local": port})
	resp := request("DEMO.local:80")
	want := fmt.Sprintf("localhost:%d POST /api/a%%2Fb?x=1&x=2 DEMO.local:80 request-body", port)
	if resp.Code != 201 || resp.Body.String() != want {
		t.Fatalf("unexpected upstream response: %d %q", resp.Code, resp.Body)
	}
	for _, host := range []string{"missing.local", "demo.local:81", "localhost", "127.0.0.1"} {
		if got := request(host).Code; got != 404 {
			t.Fatalf("host %s: got %d", host, got)
		}
	}
	replace(t, r, routes{"second.local": port})
	if request("demo.local").Code != 404 || request("second.local").Code != 201 {
		t.Fatal("live replacement retained a stale route")
	}
	if err := r.update(strings.NewReader("{\"demo.local\":80}")); err == nil {
		t.Fatal("allowed a proxy loop")
	}
}

func TestUpgradeToIPv6OnlyBackend(t *testing.T) {
	backend := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		c, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			t.Error(err)
			return
		}
		defer c.Close()
		c.SetDeadline(time.Now().Add(3 * time.Second))
		fmt.Fprint(rw, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
		rw.Flush()
		io.CopyN(c, rw, 4)
	}))
	backend.Listener.Close()
	l, err := net.Listen("tcp6", "[::1]:0")
	if err != nil {
		t.Fatal(err)
	}
	backend.Listener = l
	backend.Start()
	defer backend.Close()
	r := newRouter(t)
	replace(t, r, routes{"hmr.local": l.Addr().(*net.TCPAddr).Port})
	proxy := httptest.NewServer(r)
	defer proxy.Close()
	conn, err := net.DialTimeout("tcp", proxy.Listener.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	fmt.Fprint(conn, "GET /hmr HTTP/1.1\r\nHost: hmr.local\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
	reader := bufio.NewReader(conn)
	resp, err := http.ReadResponse(reader, nil)
	if err != nil || resp.StatusCode != 101 {
		t.Fatalf("upgrade: %v %v", resp, err)
	}
	fmt.Fprint(conn, "ping")
	b := make([]byte, 4)
	if _, err := io.ReadFull(reader, b); err != nil || string(b) != "ping" {
		t.Fatalf("tunnel: %q %v", b, err)
	}
}

func TestLoopbackListenersAndConflicts(t *testing.T) {
	for family, ip := range map[string]string{"tcp4": "127.0.0.1", "tcp6": "::1"} {
		t.Run(family, func(t *testing.T) {
			l, err := listen(family, ":0")
			if err != nil {
				t.Fatal(err)
			}
			defer l.Close()
			_, port, _ := net.SplitHostPort(l.Addr().String())
			if second, err := listen(family, ":"+port); !errors.Is(err, syscall.EADDRINUSE) {
				if second != nil {
					second.Close()
				}
				t.Fatalf("unexpected conflict result: %v", err)
			}
			c, err := net.DialTimeout(family, net.JoinHostPort(ip, port), time.Second)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			l.(localListener).Listener.(*net.TCPListener).SetDeadline(time.Now().Add(time.Second))
			peer, err := l.Accept()
			if err != nil {
				t.Fatal(err)
			}
			peer.Close()
		})
	}
}
