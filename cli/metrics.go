package main

import (
	"bufio"
	"fmt"
	"os"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

const linuxClockTicks = 100

type cpuSnapshot struct {
	ticks uint64
	at    time.Time
}

var (
	cpuMu       sync.Mutex
	cpuPrevious = map[int]cpuSnapshot{}
)

type processMetrics struct {
	CPUPercent float64
	// ActiveCPUPercent is the instantaneous tree sum. CPUPercent is replaced by
	// the lifetime average on Linux, which stays high long after startup work.
	ActiveCPUPercent    float64
	CPUTicks            uint64
	StartTime           uint64
	MemoryBytes         uint64
	ResidentMemoryBytes uint64
	ProcessCount        int
}

type procRecord struct {
	PID        int
	ParentPID  int
	RSSBytes   uint64
	FromProc   bool
	CPUPercent float64
	CPUTicks   uint64
	StartTime  uint64
}

func sampleMetrics(rootPIDs map[int]struct{}) map[int]processMetrics {
	if len(rootPIDs) == 0 {
		cpuMu.Lock()
		clear(cpuPrevious)
		cpuMu.Unlock()
		return map[int]processMetrics{}
	}
	records := listProcesses()
	return aggregateMetrics(rootPIDs, records, linuxFootprint)
}

func aggregateMetrics(rootPIDs map[int]struct{}, records []procRecord, footprint func(int, uint64) uint64) map[int]processMetrics {
	parent := map[int]int{}
	for _, rec := range records {
		parent[rec.PID] = rec.ParentPID
	}
	owner := func(pid int) int {
		seen := map[int]bool{}
		current := pid
		for current > 0 && !seen[current] {
			seen[current] = true
			if _, ok := rootPIDs[current]; ok {
				return current
			}
			next, ok := parent[current]
			if !ok {
				return 0
			}
			current = next
		}
		return 0
	}
	totals := map[int]processMetrics{}
	for _, rec := range records {
		root := owner(rec.PID)
		if root == 0 {
			continue
		}
		m := totals[root]
		m.CPUPercent += rec.CPUPercent
		m.ActiveCPUPercent += rec.CPUPercent
		m.CPUTicks += rec.CPUTicks
		// Reading smaps_rollup walks the process page tables. Only pay that
		// cost for descendants that actually contribute to a managed tree.
		if rec.FromProc {
			m.MemoryBytes += footprint(rec.PID, rec.RSSBytes)
		} else {
			m.MemoryBytes += rec.RSSBytes
		}
		m.ResidentMemoryBytes += rec.RSSBytes
		m.ProcessCount++
		if rec.PID == root {
			m.StartTime = rec.StartTime
		}
		totals[root] = m
	}
	uptime := linuxUptime()
	for root, m := range totals {
		if life := processLifetime(m.StartTime, uptime); life > 0 && m.CPUTicks > 0 {
			m.CPUPercent = float64(m.CPUTicks) / linuxClockTicks / life * 100
		}
		totals[root] = m
	}
	return totals
}

func listProcesses() []procRecord {
	if runtime.GOOS == "linux" {
		if recs := listLinuxProcesses(); len(recs) > 0 {
			return recs
		}
	}
	return listPSProcesses()
}

func listLinuxProcesses() []procRecord {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var recs []procRecord
	for _, entry := range entries {
		pid, err := strconv.Atoi(entry.Name())
		if err != nil {
			continue
		}
		stat, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
		if err != nil {
			continue
		}
		ppid, rssPages, ticks, startTime := parseStat(string(stat))
		rss := uint64(rssPages) * uint64(os.Getpagesize())
		recs = append(recs, procRecord{
			PID:        pid,
			ParentPID:  ppid,
			RSSBytes:   rss,
			FromProc:   true,
			CPUPercent: linuxCPUPercent(pid, ticks),
			CPUTicks:   ticks,
			StartTime:  startTime,
		})
	}
	pruneCPUSnapshots(recs)
	return recs
}

func parseStat(stat string) (ppid int, rssPages int, cpuTicks uint64, startTime uint64) {
	rparen := strings.LastIndex(stat, ")")
	if rparen < 0 || rparen+2 >= len(stat) {
		return 0, 0, 0, 0
	}
	fields := strings.Fields(stat[rparen+2:])
	if len(fields) < 22 {
		return 0, 0, 0, 0
	}
	ppid, _ = strconv.Atoi(fields[1])
	utime, _ := strconv.ParseUint(fields[11], 10, 64)
	stime, _ := strconv.ParseUint(fields[12], 10, 64)
	startTime, _ = strconv.ParseUint(fields[19], 10, 64)
	rssPages, _ = strconv.Atoi(fields[21])
	return ppid, rssPages, utime + stime, startTime
}

func linuxUptime() float64 {
	data, err := os.ReadFile("/proc/uptime")
	if err != nil {
		return 0
	}
	fields := strings.Fields(string(data))
	if len(fields) == 0 {
		return 0
	}
	uptime, _ := strconv.ParseFloat(fields[0], 64)
	return uptime
}

func processLifetime(startTime uint64, uptime float64) float64 {
	life := uptime - float64(startTime)/linuxClockTicks
	if life < 0 {
		return 0
	}
	return life
}

func linuxCPUPercent(pid int, ticks uint64) float64 {
	now := time.Now()
	cpuMu.Lock()
	defer cpuMu.Unlock()
	previous, ok := cpuPrevious[pid]
	cpuPrevious[pid] = cpuSnapshot{ticks: ticks, at: now}
	if !ok || ticks < previous.ticks {
		return 0
	}
	elapsed := now.Sub(previous.at).Seconds()
	if elapsed < 0.2 {
		return 0
	}
	return float64(ticks-previous.ticks) / linuxClockTicks / elapsed * 100
}

func pruneCPUSnapshots(recs []procRecord) {
	cpuMu.Lock()
	defer cpuMu.Unlock()
	live := map[int]bool{}
	for _, rec := range recs {
		live[rec.PID] = true
	}
	for pid := range cpuPrevious {
		if !live[pid] {
			delete(cpuPrevious, pid)
		}
	}
}

func linuxFootprint(pid int, rss uint64) uint64 {
	f, err := os.Open(fmt.Sprintf("/proc/%d/smaps_rollup", pid))
	if err != nil {
		return rss
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := scanner.Text()
		if strings.HasPrefix(line, "Pss:") {
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				kb, _ := strconv.ParseUint(fields[1], 10, 64)
				return kb * 1024
			}
		}
	}
	return rss
}

func listPSProcesses() []procRecord {
	cmd := exec.Command("ps", "-axo", "pid=,ppid=,rss=,%cpu=")
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	out, err := cmd.Output()
	if err != nil {
		return nil
	}
	var recs []procRecord
	for _, line := range strings.Split(string(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		pid, err1 := strconv.Atoi(fields[0])
		ppid, err2 := strconv.Atoi(fields[1])
		rssKB, err3 := strconv.ParseUint(fields[2], 10, 64)
		cpu, err4 := strconv.ParseFloat(fields[3], 64)
		if err1 != nil || err2 != nil || err3 != nil || err4 != nil {
			continue
		}
		recs = append(recs, procRecord{
			PID:        pid,
			ParentPID:  ppid,
			RSSBytes:   rssKB * 1024,
			CPUPercent: cpu,
		})
	}
	return recs
}
