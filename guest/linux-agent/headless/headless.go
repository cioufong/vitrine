//go:build !windows

// Package headless is the agent's backend for a guest without a desktop, or before anybody is logged in to it.
// The agent itself then still reports addresses and statistics, runs commands and copies files.
package headless

import (
	"errors"

	"github.com/cioufong/vitrine/guest/linux-agent/agent"
	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
	"github.com/cioufong/vitrine/guest/linux-agent/system"
)

var errNoDisplay = errors.New("the guest has no desktop to show")

// Backend satisfies agent.Backend and agent.ClockSetter. The host sends no input, clipboard or window actions to an
// agent that doesn't offer them; whatever comes anyway is ignored.
type Backend struct{ system.Clock }

func (Backend) OS() string { return system.Description() }

// Capabilities is empty: the agent adds those that need no desktop.
func (Backend) Capabilities() []string { return []string{} }

func (Backend) DisplayInfo() (protocol.DisplayInfo, error) {
	return protocol.DisplayInfo{}, errNoDisplay
}
func (Backend) Windows() ([]protocol.WindowInfo, error) { return nil, errNoDisplay }
func (Backend) StartStream(int, agent.FrameSink) (agent.Stream, error) {
	return nil, errNoDisplay
}
func (Backend) Pointer(protocol.Pointer) error             { return nil }
func (Backend) Key(protocol.Key) error                     { return nil }
func (Backend) WindowAction(protocol.WindowAction) error   { return nil }
func (Backend) SetClipboard(protocol.Clipboard) error      { return nil }
func (Backend) ResetInput()                                {}
func (Backend) OnClipboardChange(func(protocol.Clipboard)) {}

func (Backend) Close()                 {}
func (Backend) StartAutoResize() error { return nil }
