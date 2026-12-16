package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// statusQuery builds the GET /status path for the status filters.
func statusQuery(here bool, cwd, project string, problems bool, server string) string {
	params := []string{}
	if here {
		params = append(params, "path="+url.QueryEscape(cwd))
	}
	if project != "" {
		params = append(params, "project="+url.QueryEscape(project))
	}
	if problems {
		params = append(params, "problems=1")
	}
	if server != "" {
		params = append(params, "server="+url.QueryEscape(server))
	}
	if len(params) == 0 {
		return "status"
	}
	return "status?" + strings.Join(params, "&")
}

func renderProblems(status PortlyStatus) string {
	servers := namedServers(status)
	if len(servers) == 0 {
		return "No problems."
	}
	noun := "problems"
	if len(servers) == 1 {
		noun = "problem"
	}
	out := []string{fmt.Sprintf("%d %s", len(servers), noun), ""}
	for _, item := range servers {
		port := "no port"
		if item.status.Port != nil {
			port = fmt.Sprintf(":%d", *item.status.Port)
		}
		reason := string(item.status.State)
		if item.status.Problem != nil {
			reason = *item.status.Problem
		}
		out = append(out, fmt.Sprintf("%s %s  %s  %s", stateGlyph(item.status), item.name, port, reason))
		if item.status.Diagnosis != nil && *item.status.Diagnosis != "" {
			out = append(out, "    diagnosis: "+*item.status.Diagnosis)
		}
	}
	out = append(out, "", "Next: portly logs <project/server> --errors")
	return strings.Join(out, "\n")
}

func compactJSONLine(v any) string {
	data, err := json.Marshal(v)
	if err != nil {
		return "{}"
	}
	return string(data)
}

func cmdLogsStructured(g globalOpts, args []string) int {
	fs := flag.NewFlagSet("logs", flag.ExitOnError)
	lines := fs.Int("lines", 0, "lines")
	fs.IntVar(lines, "n", 0, "lines")
	fs.IntVar(lines, "tail", 0, "lines")
	fs.IntVar(lines, "t", 0, "lines")
	since := fs.String("since", "", "duration such as 5m")
	sinceRestart := fs.Bool("since-restart", false, "since the last start")
	errorsOnly := fs.Bool("errors", false, "error lines with context")
	grep := fs.String("grep", "", "text filter")
	follow := fs.Bool("follow", false, "keep printing")
	fs.BoolVar(follow, "f", false, "keep printing")
	jsonl := fs.Bool("jsonl", false, "one JSON object per line")
	_ = parseFlexible(fs, args)
	if fs.NArg() < 1 {
		fail("Pass a server name.")
	}
	filters := []string{"server=" + url.QueryEscape(fs.Arg(0))}
	if *since != "" {
		seconds, ok := parseTimeout(*since)
		if !ok {
			fail("Bad --since '" + *since + "'. Use 30s, 5m, 2h, or seconds")
		}
		filters = append(filters, "since="+strconv.FormatInt(time.Now().Unix()-int64(seconds), 10))
	}
	if *sinceRestart {
		filters = append(filters, "sinceRestart=1")
	}
	if *errorsOnly {
		filters = append(filters, "errors=1")
	}
	if *grep != "" {
		filters = append(filters, "grep="+url.QueryEscape(*grep))
	}
	streaming := *jsonl || (*follow && g.JSON)
	show := func(resp logsResponse) {
		if resp.Entries == nil {
			for _, line := range resp.Lines {
				fmt.Println(line)
			}
			return
		}
		for _, e := range resp.Entries {
			if streaming {
				fmt.Println(compactJSONLine(e))
			} else {
				fmt.Println(e.Text)
			}
		}
	}

	c := newClient(g.APIPort)
	first := append([]string{}, filters...)
	if *lines > 0 {
		first = append(first, "lines="+strconv.Itoa(*lines))
	}
	var resp logsResponse
	if err := c.get("logs?"+strings.Join(first, "&"), &resp); err != nil {
		fail(err.Error())
	}
	if g.JSON && !streaming {
		emit(resp, true, func() string { return "" })
	} else {
		show(resp)
	}
	if !*follow {
		return 0
	}
	if resp.NextSeq == nil {
		fail("This Portly version cannot follow logs. Update Portly.")
	}
	cursor := *resp.NextSeq
	for {
		time.Sleep(500 * time.Millisecond)
		var next logsResponse
		if err := c.get("logs?"+strings.Join(append(append([]string{}, filters...), "after="+strconv.Itoa(cursor)), "&"), &next); err != nil {
			fail(err.Error())
		}
		show(next)
		if next.NextSeq != nil {
			cursor = *next.NextSeq
		}
	}
}

func cmdEvents(g globalOpts, args []string) int {
	fs := flag.NewFlagSet("events", flag.ExitOnError)
	server := fs.String("server", "", "server")
	follow := fs.Bool("follow", false, "keep printing")
	fs.BoolVar(follow, "f", false, "keep printing")
	until := fs.String("until", "", "healthy|failed|stopped")
	timeout := fs.String("timeout", "", "give up after")
	jsonl := fs.Bool("jsonl", false, "one JSON object per line")
	_ = parseFlexible(fs, args)
	target := strings.ToLower(*until)
	if target != "" {
		if !validUntil(target) {
			fail("Bad --until '" + *until + "'. Use healthy, failed, or stopped")
		}
		if *server == "" {
			fail("--until needs --server <project/server>")
		}
	}
	var deadline time.Time
	if *timeout != "" {
		seconds, ok := parseTimeout(*timeout)
		if !ok {
			fail("Bad --timeout '" + *timeout + "'. Use seconds, 30s, 5m, or 2h")
		}
		deadline = time.Now().Add(time.Duration(seconds) * time.Second)
	} else if target != "" {
		deadline = time.Now().Add(5 * time.Minute)
	}
	streaming := *jsonl || g.JSON
	filter := ""
	if *server != "" {
		filter = "&server=" + url.QueryEscape(*server)
	}
	show := func(ev portlyEvent) {
		if streaming {
			fmt.Println(compactJSONLine(ev))
			return
		}
		fmt.Printf("%s  %s  %s  %s\n", ev.Time.Local().Format("2006-01-02 15:04:05"), ev.Server, ev.Type, ev.Message)
	}
	finish := func(outcome untilOutcome, server, reason, detail string) int {
		if outcome == untilReached {
			os.Exit(0)
		}
		msg := server + " " + reason
		if detail != "" {
			msg += ": " + detail
		}
		fail(msg)
		return 1
	}

	c := newClient(g.APIPort)
	// Cursor first, then the current state: nothing slips in between.
	var history eventsResponse
	if err := c.get("events?after=0"+filter, &history); err != nil {
		fail(err.Error())
	}
	cursor := history.NextSeq
	switch {
	case target != "":
		var status PortlyStatus
		if err := c.get("status?server="+url.QueryEscape(*server), &status); err != nil {
			fail(err.Error())
		}
		servers := append([]ServerStatus{}, status.TemporaryServers...)
		for _, p := range status.Projects {
			servers = append(p.Servers, servers...)
		}
		if len(servers) > 0 {
			current := servers[0]
			if outcome := evaluateUntilStatus(target, current); outcome != untilPending {
				detail := ""
				if current.LastError != nil {
					detail = *current.LastError
				}
				reason := "is " + string(current.State)
				if current.State == StateStopped {
					reason += " (start it first)"
				}
				return finish(outcome, current.ProjectName+"/"+current.Name, reason, detail)
			}
		}
	case !*follow:
		if g.JSON && !*jsonl {
			emit(history, true, func() string { return "" })
			return 0
		}
		for _, ev := range history.Events {
			show(ev)
		}
		return 0
	default:
		start := max(0, len(history.Events)-20)
		for _, ev := range history.Events[start:] {
			show(ev)
		}
	}

	for {
		wait := 10
		if !deadline.IsZero() {
			remaining := time.Until(deadline)
			if remaining <= 0 {
				label := target
				if label == "" {
					label = "events"
				}
				fmt.Fprintln(os.Stderr, "Timed out waiting for "+label)
				os.Exit(124)
			}
			wait = max(1, min(wait, int((remaining+time.Second-1)/time.Second)))
		}
		var page eventsResponse
		if err := c.get(fmt.Sprintf("events?after=%d&wait=%d%s", cursor, wait, filter), &page); err != nil {
			fail(err.Error())
		}
		for _, ev := range page.Events {
			show(ev)
			if target != "" {
				if outcome := evaluateUntilEvent(target, ev.Type); outcome != untilPending {
					return finish(outcome, ev.Server, "reached "+ev.Type, ev.Message)
				}
			}
		}
		cursor = page.NextSeq
	}
}
