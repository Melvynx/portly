// The macOS app's bundled HTTP worker. Its only control channel is the
// parent-owned stdin pipe. EOF (including a crashed parent) ends the worker.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

// macOS permits unprivileged binds below 1024 on wildcard addresses only.
// Pin both sockets to lo0, then check both endpoints before parsing any HTTP.
type localListener struct{ net.Listener }

func (l localListener) Accept() (net.Conn, error) {
	for {
		c, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		if c.LocalAddr().(*net.TCPAddr).IP.IsLoopback() && c.RemoteAddr().(*net.TCPAddr).IP.IsLoopback() {
			return c, nil
		}
		c.Close()
	}
}

func listen(network, address string) (net.Listener, error) {
	loopback, err := net.InterfaceByName("lo0")
	if err != nil {
		return nil, err
	}
	cfg := net.ListenConfig{Control: func(_, _ string, raw syscall.RawConn) error {
		var bindErr error
		if err := raw.Control(func(fd uintptr) {
			if network == "tcp6" {
				bindErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, syscall.IPV6_BOUND_IF, loopback.Index)
			} else {
				bindErr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, loopback.Index)
			}
		}); err != nil {
			return err
		}
		return bindErr
	}}
	l, err := cfg.Listen(context.Background(), network, address)
	if err != nil {
		return nil, err
	}
	return localListener{l}, nil
}

// Never use environment proxies or resolve an upstream on the network.
// Vite often listens on ::1 alone, so support both loopback families.
func dialLocal(ctx context.Context, _, address string) (net.Conn, error) {
	_, port, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	dialer := net.Dialer{Timeout: 2 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp4", "127.0.0.1:"+port)
	if err != nil {
		return dialer.DialContext(ctx, "tcp6", "[::1]:"+port)
	}
	return conn, nil
}

type routes map[string]int

type router struct {
	active    atomic.Pointer[routes]
	transport http.RoundTripper
}

func (r *router) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	host := strings.TrimSuffix(strings.ToLower(req.Host), ":80")
	host = strings.TrimSuffix(host, ".")
	table := r.active.Load()
	if table == nil || (*table)[host] == 0 || req.Method == http.MethodConnect || req.URL.IsAbs() {
		http.NotFound(w, req)
		return
	}
	target := "localhost:" + strconv.Itoa((*table)[host])
	proxy := httputil.ReverseProxy{
		Transport: r.transport,
		Rewrite: func(p *httputil.ProxyRequest) {
			p.Out.URL.Scheme = "http"
			p.Out.URL.Host = target
			p.Out.Host = target
			p.SetXForwarded()
		},
	}
	proxy.ServeHTTP(w, req)
}

func (r *router) update(input io.Reader) error {
	decoder := json.NewDecoder(input)
	for {
		var next routes
		if err := decoder.Decode(&next); err != nil {
			return err
		}
		for host, port := range next {
			if !strings.HasSuffix(host, ".local") || port < 1 || port > 65535 || port == 80 {
				return fmt.Errorf("invalid local route for %q", host)
			}
		}
		r.active.Store(&next)
	}
}

func main() {
	r := &router{transport: &http.Transport{
		DialContext: dialLocal, IdleConnTimeout: 60 * time.Second,
		MaxIdleConnsPerHost: 16, DisableCompression: true,
	}}
	srv := &http.Server{Handler: r, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: 90 * time.Second}
	for _, family := range []string{"tcp4", "tcp6"} {
		l, err := listen(family, ":80")
		if err != nil {
			if errors.Is(err, syscall.EADDRINUSE) {
				os.Exit(2)
			}
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		go func() {
			fmt.Fprintln(os.Stderr, srv.Serve(l))
			os.Exit(1)
		}()
	}
	// Portly waits for both listeners before registering Bonjour records.
	fmt.Println("ready")
	if err := r.update(os.Stdin); !errors.Is(err, io.EOF) {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
