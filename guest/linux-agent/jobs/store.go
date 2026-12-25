package jobs

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// Files in a job's folder.
const (
	jobFile    = "job.json"
	endFile    = "end.json"
	outputFile = "output"
	lockFile   = "lock" // held by the supervisor while it lives
	stopFile   = "stop" // its presence asks the supervisor to stop the command
	cutFile    = "cut"  // its presence says that output was dropped
	// reserveFile only takes up space until the end is written.
	reserveFile = "reserve"
	// A terminal's: what is typed (a pipe), its size, and its output in parts named after their first byte.
	inputFile  = "input"
	sizeFile   = "size"
	partPrefix = "output."
)

const (
	poll = 100 * time.Millisecond
	// startWait is how long a supervisor may take to come up.
	startWait = 10 * time.Second
	// comingUpFor is how long a job without a supervisor counts as starting (longer than a start takes).
	comingUpFor = 20 * time.Second
	keepEnded   = 50
	keepFor     = 7 * 24 * time.Hour
)

type jobRecord struct {
	Command  string `json:"command"`
	Started  int64  `json:"started"`
	Terminal bool   `json:"terminal,omitempty"`
}

type endRecord struct {
	Ended    int64   `json:"ended"`
	ExitCode *int    `json:"exitCode,omitempty"`
	Reason   *string `json:"reason,omitempty"`
}

var (
	validID = regexp.MustCompile(`^[0-9a-f]{8}$`)
	// starting makes sure that two starts at once can't both take the last place.
	starting sync.Mutex
	// spawn starts the supervisor for a folder (a variable for tests).
	spawn = spawnSupervisor
)

// Handle answers one request. Cancelling ctx ends a wait early; it never
// touches the job.
func Handle(ctx context.Context, req protocol.JobRequest) protocol.JobResult {
	res := protocol.JobResult{ID: req.ID, Jobs: []protocol.JobInfo{}, Output: []byte{}}
	if err := handle(ctx, req, &res); err != nil {
		msg := err.Error()
		res.Error = &msg
	}
	if res.Output == nil { // null would end the session
		res.Output = []byte{}
	}
	return res
}

func handle(ctx context.Context, req protocol.JobRequest, res *protocol.JobResult) error {
	dir, err := root()
	if err != nil {
		return err
	}
	if req.Action == protocol.JobList {
		res.Jobs = list(dir)
		return nil
	}
	if !validID.MatchString(req.Job) {
		return fmt.Errorf("%q is not a job ID", req.Job)
	}
	folder := filepath.Join(dir, req.Job)
	if req.Action == protocol.JobStart {
		if err := start(dir, folder, req); err != nil {
			return err
		}
	}
	info, ok := inspect(folder)
	if !ok {
		return fmt.Errorf("no job %s", req.Job)
	}
	switch req.Action {
	case protocol.JobStart:
	case protocol.JobWrite:
		if err := write(ctx, folder, info, req); err != nil {
			return err
		}
	case protocol.JobStop:
		if info.State == protocol.JobRunning {
			if err := os.WriteFile(filepath.Join(folder, stopFile), nil, 0o600); err != nil {
				return err
			}
			info = waitForEnd(ctx, folder, info, stopGrace+5*time.Second)
			if info.State == protocol.JobRunning {
				return errors.New("the command is still stopping")
			}
		}
	case protocol.JobRead:
		wait := time.Duration(max(0, min(req.WaitSeconds, MaxWaitSeconds))) * time.Second
		// The state first: once it says ended, the output is complete.
		if req.WaitForOutput && req.Offset != nil {
			info = waitForOutput(ctx, folder, info, *req.Offset, wait)
		} else {
			info = waitForEnd(ctx, folder, info, wait)
		}
		read := readOutput
		if info.Terminal {
			read = readTerminal
		}
		if err := read(folder, req, res); err != nil {
			return err
		}
	default:
		return fmt.Errorf("unknown job action %q", req.Action)
	}
	res.Jobs = []protocol.JobInfo{info}
	return nil
}

func waitForEnd(ctx context.Context, folder string, info protocol.JobInfo, wait time.Duration) protocol.JobInfo {
	deadline := time.Now().Add(wait)
	for info.State == protocol.JobRunning && time.Now().Before(deadline) && ctx.Err() == nil {
		time.Sleep(poll)
		if now, ok := inspect(folder); ok {
			info = now
		}
	}
	return info
}

// start makes the job's folder and its supervisor, and returns once that runs.
func start(dir, folder string, req protocol.JobRequest) error {
	if req.Command == "" && !req.Terminal {
		return errors.New("no command")
	}
	if req.Terminal && !(windowSize{Cols: req.Cols, Rows: req.Rows}).ok() {
		return errBadSize
	}
	starting.Lock()
	defer starting.Unlock()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if n := prune(dir, time.Now()); n >= maxRunning {
		return fmt.Errorf("%d jobs are running already", n)
	}
	if err := os.Mkdir(folder, 0o700); err != nil {
		if errors.Is(err, os.ErrExist) {
			return fmt.Errorf("job %s exists already", filepath.Base(folder))
		}
		return err
	}
	var err error
	if req.Terminal {
		err = writeJSON(filepath.Join(folder, sizeFile), windowSize{Cols: req.Cols, Rows: req.Rows})
	}
	if err == nil {
		err = writeJSON(filepath.Join(folder, jobFile), jobRecord{Command: req.Command, Started: time.Now().Unix(), Terminal: req.Terminal})
	}
	if err == nil {
		err = spawn(folder)
	}
	if err != nil {
		os.RemoveAll(folder)
		return fmt.Errorf("could not start the job: %w", err)
	}
	for deadline := time.Now().Add(startWait); time.Now().Before(deadline); time.Sleep(poll / 5) {
		if locked(folder) || exists(folder, endFile) {
			return nil
		}
	}
	// It could still come up: then it finds this and ends without running the command.
	os.WriteFile(filepath.Join(folder, stopFile), nil, 0o600)
	return errors.New("could not start the job: its supervisor didn't come up")
}

// inspect reads a job's state.
func inspect(folder string) (protocol.JobInfo, bool) {
	var job jobRecord
	if readJSON(filepath.Join(folder, jobFile), &job) != nil {
		return protocol.JobInfo{}, false
	}
	info := protocol.JobInfo{Job: filepath.Base(folder), Command: shorten(job.Command), Started: job.Started, State: protocol.JobRunning, Terminal: job.Terminal}
	var end endRecord
	ended := func() bool { return readJSON(filepath.Join(folder, endFile), &end) == nil }
	// The end is written before the lock goes, so a free lock without an end, looked for again, means it is gone.
	if !ended() {
		// In this order: the lock can appear between the two.
		if comingUp(folder, job) || locked(folder) {
			return info, true
		}
		if !ended() {
			info.State = protocol.JobInterrupted
			why := "the guest restarted, or the job's supervisor was killed"
			info.Reason = &why
			return info, true
		}
	}
	info.State, info.Ended, info.ExitCode, info.Reason = protocol.JobEnded, &end.Ended, end.ExitCode, end.Reason
	return info, true
}

// comingUp: started a moment ago, and the supervisor has yet to take the lock.
func comingUp(folder string, job jobRecord) bool {
	age := time.Since(time.Unix(job.Started, 0))
	return !exists(folder, lockFile) && age >= -comingUpFor && age < comingUpFor
}

func exists(folder, name string) bool {
	_, err := os.Stat(filepath.Join(folder, name))
	return err == nil
}

// list returns the jobs, newest first.
func list(dir string) []protocol.JobInfo {
	jobs := []protocol.JobInfo{}
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if !validID.MatchString(e.Name()) {
			continue
		}
		if info, ok := inspect(filepath.Join(dir, e.Name())); ok {
			jobs = append(jobs, info)
		}
	}
	slices.SortStableFunc(jobs, func(a, b protocol.JobInfo) int { return cmp.Compare(b.Started, a.Started) })
	return jobs
}

// prune removes jobs that ended long ago and returns how many are running.
func prune(dir string, now time.Time) int {
	type past struct {
		folder string
		ended  time.Time
	}
	var ended []past
	running := 0
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if !validID.MatchString(e.Name()) {
			continue
		}
		folder := filepath.Join(dir, e.Name())
		job, ok := inspect(folder)
		switch {
		case !ok: // its start was cut off
			if st, err := os.Stat(folder); err == nil && now.Sub(st.ModTime()) > time.Hour {
				os.RemoveAll(folder)
			}
		case job.State == protocol.JobRunning:
			running++
		case job.Ended != nil:
			ended = append(ended, past{folder, time.Unix(*job.Ended, 0)})
		default: // interrupted: about when it last wrote something
			at := time.Unix(job.Started, 0)
			written := []string{filepath.Join(folder, outputFile)}
			for _, p := range parts(folder) {
				written = append(written, p.path)
			}
			for _, path := range written {
				if st, err := os.Stat(path); err == nil && st.ModTime().After(at) {
					at = st.ModTime()
				}
			}
			ended = append(ended, past{folder, at})
		}
	}
	slices.SortStableFunc(ended, func(a, b past) int { return b.ended.Compare(a.ended) })
	for i, j := range ended {
		if i >= keepEnded || now.Sub(j.ended) > keepFor {
			os.RemoveAll(j.folder)
		}
	}
	return running
}

func readOutput(folder string, req protocol.JobRequest, res *protocol.JobResult) error {
	f, err := os.Open(filepath.Join(folder, outputFile))
	if errors.Is(err, os.ErrNotExist) {
		return nil // nothing yet, or it never started
	} else if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	limit := int64(max(1, min(req.MaxBytes, MaxRead)))
	res.OutputSize, res.OutputTruncated = st.Size(), exists(folder, cutFile)
	res.Offset = max(0, st.Size()-min(limit, tailBytes))
	if req.Offset != nil {
		res.Offset = max(0, min(*req.Offset, st.Size()))
	}
	res.Output, err = io.ReadAll(io.NewSectionReader(f, res.Offset, min(limit, st.Size()-res.Offset)))
	return err
}

func shorten(command string) string {
	if len(command) <= maxCommandShown {
		return command
	}
	cut := maxCommandShown
	for cut > 0 && !utf8.RuneStart(command[cut]) {
		cut--
	}
	return command[:cut] + "…"
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, v)
}

// writeJSON writes the file so that a reader sees all of it or none.
func writeJSON(path string, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), "new-*") // two may write at once
	if err != nil {
		return err
	}
	_, err = f.Write(data)
	if err = errors.Join(err, f.Close()); err != nil { // a full disk: what there is of it must not take the place
		os.Remove(f.Name())
		return err
	}
	err = os.Rename(f.Name(), path)
	for i := 0; err != nil && runtime.GOOS == "windows" && i < 20; i++ { // while somebody reads the old one
		time.Sleep(poll / 10)
		err = os.Rename(f.Name(), path)
	}
	if err != nil {
		os.Remove(f.Name())
	}
	return err
}

// fileSize asks the open file: Windows is late to update what the folder says about one that is being written.
func fileSize(path string) (int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return 0, err
	}
	return st.Size(), nil
}
