// Package jobs runs commands that outlive the connection to the host and the
// agent itself. A supervisor process per job (this binary, "job-run FOLDER")
// runs the command and keeps its output and its end in files; the agent only
// reads them. The macOS agent does the same (guest/macos-agent/Sources/Jobs.swift).
package jobs

const (
	// SuperviseCommand is the argument that makes the agent's binary a job's supervisor.
	SuperviseCommand = "job-run"
	// MaxOutput is how much of a job's output is kept.
	MaxOutput = 64 << 20
	// MaxRead is the most output one read returns.
	MaxRead = 256 << 10
	// MaxWaitSeconds bounds how long a read waits for the job to end.
	MaxWaitSeconds = 50

	tailBytes  = 16 << 10
	maxRunning = 16
	// maxCommandShown bounds the command in answers.
	maxCommandShown = 500
)
