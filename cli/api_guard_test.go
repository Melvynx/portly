package main

import (
	"net/http"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

func TestValidateControlRequest(t *testing.T) {
	const port = 7737
	json := http.Header{"Content-Type": {"application/json"}}
	cases := []struct {
		name    string
		method  string
		host    string
		header  http.Header
		hasBody bool
		want    int
	}{
		{"cli get", "GET", "127.0.0.1:7737", http.Header{}, false, 0},
		{"localhost get", "GET", "localhost:7737", http.Header{}, false, 0},
		{"ipv6 get", "GET", "[::1]:7737", http.Header{}, false, 0},
		{"host is case-insensitive", "GET", "LocalHost:7737", http.Header{}, false, 0},
		{"cli post", "POST", "127.0.0.1:7737", json, true, 0},
		{"json with charset", "POST", "127.0.0.1:7737", http.Header{"Content-Type": {"Application/JSON; charset=utf-8"}}, true, 0},
		{"sec-fetch-site none", "GET", "127.0.0.1:7737", http.Header{"Sec-Fetch-Site": {"none"}}, false, 0},
		{"rebinding host", "GET", "evil.example:7737", http.Header{}, false, http.StatusMisdirectedRequest},
		{"wrong port", "GET", "127.0.0.1:8080", http.Header{}, false, http.StatusMisdirectedRequest},
		{"no port", "GET", "127.0.0.1", http.Header{}, false, http.StatusMisdirectedRequest},
		{"missing host", "GET", "", http.Header{}, false, http.StatusMisdirectedRequest},
		{"origin on get", "GET", "127.0.0.1:7737", http.Header{"Origin": {"https://evil.example"}}, false, http.StatusForbidden},
		{"null origin", "POST", "127.0.0.1:7737", http.Header{"Origin": {"null"}, "Content-Type": {"application/json"}}, true, http.StatusForbidden},
		{"cross-site fetch", "GET", "127.0.0.1:7737", http.Header{"Sec-Fetch-Site": {"cross-site"}}, false, http.StatusForbidden},
		{"same-site fetch", "GET", "127.0.0.1:7737", http.Header{"Sec-Fetch-Site": {"same-site"}}, false, http.StatusForbidden},
		{"text/plain post", "POST", "127.0.0.1:7737", http.Header{"Content-Type": {"text/plain"}}, true, http.StatusUnsupportedMediaType},
		{"form post", "POST", "127.0.0.1:7737", http.Header{"Content-Type": {"application/x-www-form-urlencoded"}}, true, http.StatusUnsupportedMediaType},
		{"post without type", "POST", "127.0.0.1:7737", http.Header{}, false, http.StatusUnsupportedMediaType},
		{"json lookalike", "POST", "127.0.0.1:7737", http.Header{"Content-Type": {"application/jsonp"}}, true, http.StatusUnsupportedMediaType},
		{"get with text body", "GET", "127.0.0.1:7737", http.Header{"Content-Type": {"text/plain"}}, true, http.StatusUnsupportedMediaType},
	}
	for _, tc := range cases {
		got, _ := validateControlRequest(tc.method, tc.host, tc.header, tc.hasBody, port)
		if got != tc.want {
			t.Errorf("%s: status=%d want %d", tc.name, got, tc.want)
		}
	}
}

func TestAPIRejectsBrowserRequestsAndBareLifecycleCalls(t *testing.T) {
	home := t.TempDir()
	t.Setenv("PORTLY_HOME", home)
	store := newConfigStore(filepath.Join(home, "config.json"))
	sup := newSupervisor(store, 0)
	defer sup.close()
	srv, err := startAPI(sup, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.close()
	base := "http://127.0.0.1:" + strconv.Itoa(srv.port)

	send := func(method, path, body string, edit func(*http.Request)) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, base+path, strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		if edit != nil {
			edit(req)
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.Header.Get("Access-Control-Allow-Origin") != "" {
			t.Fatalf("%s %s returned a CORS header", method, path)
		}
		return resp
	}

	runBody := `{"name":"pwn","command":"touch pwned","directory":"` + home + `"}`
	checks := []struct {
		name string
		resp *http.Response
		want int
	}{
		{"plain get", send("GET", "/ping", "", nil), http.StatusOK},
		{"rebinding host", send("GET", "/config", "", func(r *http.Request) { r.Host = "evil.example:" + strconv.Itoa(srv.port) }), http.StatusMisdirectedRequest},
		{"origin", send("POST", "/temporary/run", runBody, func(r *http.Request) { r.Header.Set("Origin", "https://evil.example") }), http.StatusForbidden},
		{"text/plain", send("POST", "/temporary/run", runBody, func(r *http.Request) { r.Header.Set("Content-Type", "text/plain") }), http.StatusUnsupportedMediaType},
		{"preflight", send("OPTIONS", "/temporary/run", "", func(r *http.Request) {
			r.Header.Set("Origin", "https://evil.example")
			r.Header.Set("Access-Control-Request-Method", "POST")
		}), http.StatusForbidden},
		{"bare start", send("POST", "/start", "{}", nil), http.StatusBadRequest},
		{"bare restart", send("POST", "/restart", "{}", nil), http.StatusBadRequest},
		{"bare stop", send("POST", "/stop", "{}", nil), http.StatusBadRequest},
		{"start all", send("POST", "/start", `{"all":true}`, nil), http.StatusBadRequest},
		{"stop all", send("POST", "/stop", `{"all":true}`, nil), http.StatusOK},
	}
	for _, c := range checks {
		if c.resp.StatusCode != c.want {
			t.Errorf("%s: status=%d want %d", c.name, c.resp.StatusCode, c.want)
		}
	}
	if len(sup.status().TemporaryServers) != 0 {
		t.Fatal("a rejected request still created a temporary job")
	}

	// The real client must still pass the guard.
	var resp actionResponse
	if err := newClient(srv.port).request("POST", "stop", actRequest{All: true}, &resp, false); err != nil {
		t.Fatal(err)
	}
}
