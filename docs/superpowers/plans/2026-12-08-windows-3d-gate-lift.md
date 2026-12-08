# Windows 3D: lift the `VITRINE_3D_WINDOWS` gate

Spec: docs/superpowers/specs/2026-12-02-3d-acceleration-design.md (goals: resizing with the window
keeps working with 3D on; "Left to the builder": Windows resize through the Vitrine agent's closest-mode).
Requirements source: final review #2 and its re-review (kept outside the repo in
`~/project/vitrine-3d-gate-lift-notes/`: `final-review-2.md`, `final-rereview.md`, `final-fix-report.md`).

## Global Constraints

- Build and test with `env -u LDFLAGS -u CPPFLAGS swift build` / `env -u LDFLAGS -u CPPFLAGS swift test`.
  Never edit shell profiles. No sudo.
- Go agent: Go ≥ 1.26 is at `~/.local/share/mise/installs/go/1.26.10/bin/go` (the `go` on PATH is 1.21).
  Test with `cd guest/linux-agent && $GO test ./...` and `GOOS=windows $GO vet ./...`.
- No AI attribution in commit messages. Commit only files you changed.
- Never touch `~/project/vitrine-3d-spike/`, the `gpu-win` VM, or `~/Downloads/Windows11_Client_arm64_zh-tw_26300_9457.iso` (read-only use is allowed).
- Every new user-facing app string gets ja, zh-Hans and zh-Hant in
  `Sources/VitrineApp/Resources/Localizable.xcstrings` (rewrite the catalog with
  `json.dumps(indent=2, ensure_ascii=False)` and check an unchanged round trip is byte-identical first;
  Chinese uses full-width punctuation). `testNew3DStringsAreTranslated` lists 3D keys: extend it.
- Older guest agents drop the connection on an unknown message type: a host may send a new
  message type only to an agent whose Hello lists the matching capability.
- All 3D and Basic-display config writes go through `VMConfig.setAcceleration3D` / `setBasicFramebuffer`
  / `finishWindows3DDriverRemovalAtStop`.
- Write tests first (TDD); a compile failure counts as the red run.

## Task 1: Windows agent sets the closest display mode

Goal: the host can ask a Windows guest's agent for a display size; the agent applies the closest
mode the display driver offers (viogpu3d has a fixed mode list and ignores SPICE monitors config,
which needs spice-vdagent).

- Protocol (Go `guest/linux-agent/protocol`, and the Swift mirror in Task 2): new message
  `SetDisplayMode`, type `0x37`, host → guest, JSON `{"width": u32, "height": u32}`; both > 0 and
  ≤ `maxSurfaceDimension` (8192) or the decoder rejects it. Add to the codec's JSON message set,
  encode/decode, and the protocol round-trip tests (follow `SetCoherence`).
- Capability `"displayMode"`: listed in Hello only by the Windows backend (`win/backend_windows.go`
  `Capabilities()`), always (no runtime probe needed).
- Agent dispatch (`agent/agent.go` or wherever host messages are handled): on `SetDisplayMode`, if
  the backend implements an optional interface `DisplayModeSetter { SetDisplayMode(w, h int) error }`
  (type assertion; Linux/macOS backends unchanged) call it off the read loop (never block message
  handling); log an error via the agent's Logf. Coalesce: if requests arrive while one is applying,
  only the latest pending one is applied afterwards.
- Pure, cross-platform chooser in `win/` (a non-`_windows.go` file so `go test` on macOS runs it):
  `closestMode(modes []mode, w, h int) (mode, bool)` where `mode{W, H, Bits, Freq int}`:
  1. consider only modes at the highest bit depth present;
  2. among modes with `W ≤ w && H ≤ h`, pick the largest area; ties → aspect ratio closest to
     `w/h`, then higher frequency;
  3. if none fits, pick the smallest area (ties → closest aspect);
  4. empty list → false.
  Tests: exact match; no exact (1600×1000 request among 1024×768, 1280×800, 1440×900, 1920×1080 →
  1440×900); nothing fits (640×480 request → smallest); mixed bit depths (16-bit mode ignored);
  aspect tie-break; empty.
- Windows implementation (`win/*_windows.go`): enumerate the primary display device's modes with
  `EnumDisplaySettingsExW(nil, i, &devmode, 0)` for i = 0… until it returns false; skip the call when
  the chosen mode equals the current one (`ENUM_CURRENT_SETTINGS`); apply with
  `ChangeDisplaySettingsExW(nil, &devmode, 0, 0, 0)` setting `DM_PELSWIDTH|DM_PELSHEIGHT|DM_BITSPERPEL|DM_DISPLAYFREQUENCY`
  (dynamic only: not persisted; the host re-sends at every agent connection). Non-zero result →
  error naming the code (`DISP_CHANGE_*`). Follow the existing `api_windows.go`/`structs.go` style
  for the DLL procs and the `DEVMODEW` struct (size field set; check `unsafe.Sizeof` = 220 in a
  Windows-only test or a compile-time assertion).
- After a successful change the existing display poll publishes the new `DisplayInfo`; nothing else to send.
- Required (tested through the pure part): when the chosen mode equals the current mode, no change
  is made. The host re-requests on every layout because a closest mode rarely equals the view size;
  this rule is what keeps that quiet. Factor the decision ("chosen vs current → apply or skip") into
  the pure file and test it.
- Log, once per agent start, the mode list the display offers (W×H@bits/Hz, deduplicated) and each
  applied change ("display mode WxH (asked WxH)"), through the agent's Logf.
- Bump the agent version `0.4.0` → `0.5.0` (`agent/agent.go`) and anything that pins it (grep).
- `GOOS=windows GOARCH=arm64 $GO vet ./...` and `GOOS=windows GOARCH=amd64 $GO build ./...` clean;
  `$GO test ./...` green.

## Task 2: host routes a Windows 3D window resize through the agent

- Swift mirror (`Sources/VitrineAgentProtocol/Protocol.swift`): `MessageType.setDisplayMode = 0x37`,
  `AgentMessage.setDisplayMode(DisplayModeRequest)` with `width`, `height` (UInt32), encode/decode
  and the same bounds; protocol tests next to the existing round-trip tests.
- `SPICEClient` (`Sources/VitrineQEMU/SPICEClient.swift`):
  - `public var onDesktopSizeRequest: (@Sendable (Int, Int) -> Void)?` (lock-protected like the
    other state) called from `requestDesktopSize` after the existing monitors-config logic, for
    every valid request;
  - `public var lastRequestedSize: (width: Int, height: Int)?`, the latest valid request, kept
    (unlike `agent.pendingSize`, which is cleared once sent to spice-vdagent).
- `VirtualMachineController` (VitrineVZ): when the agent reaches `.ready` and the run is a QEMU 3D
  run of a Windows guest (the display connection is a `SPICEClient`) and Hello lists
  `"displayMode"`: set `onDesktopSizeRequest` to send `.setDisplayMode` through that session (hop to
  the main actor as the session requires), then send the size the view last asked for
  (`lastRequestedSize`), or, if none yet, the configured `config.display` pixel size. On agent close
  (`.closed`) clear the hook. Put the decision ("route resizes to the agent?") in a `nonisolated
  static` pure function with a unit test (guest OS × 3D × capability).
- After a successful 3D driver install (exit 0 or 259, `Windows3DDriver` install through the
  controller), re-send the last requested (or configured) size through the agent: the display drops
  to 1024×768 live and, under a headless `vitrinectl run`, no view layout re-requests.
- Hook lifetime: confirm whether the `SPICEClient` object exists when the agent reaches `.ready` and
  survives a SPICE relink. If it may not, install the hook where the client is created and look the
  agent session up at call time instead. Say in the report which you found.
- `resize(_:width:height:timeout:)` (`VirtualMachineController+Automation.swift`): for a display
  routed through the agent, return as soon as the size has changed from the start and stayed the
  same for 0.5 s (a closest mode rarely equals the request); keep today's behaviour otherwise.
  Change the final error to name the right fix per guest: Linux → "needs spice-vdagent running in
  the guest"; Windows → "needs the Vitrine agent 0.5 or later in Windows (update it with
  `vitrinectl agent install <vm>`)". The function gets the guest OS / routed flag as a parameter so
  the existing pure tests keep working; add tests for the stable-size return and both messages.
- `docs/verification.md` is not touched in this task.

## Task 3: the eight parked Minors and the two fixer concerns

Each item names the file:line from `final-rereview.md` at 92b987d; re-locate on the current tree.

1. `vitrinectl set --3d on --basic-display off` while the removal is pending prints the black-screen
   warning (`Sources/vitrinectl/main.swift`, the warning near the `--basic-display off` handling): don't
   print it when the same command turns 3D on. Test the predicate.
2. `VMConfig.setAcceleration3D(_:in:)` ejects the generated driver disc whenever
   `windows3DDriverRemovalPending == true`; eject only when this call starts the off-path (3D was on
   before the call). Extend `testTurningThreeDOffEjectsTheGeneratedDriverDisc` with the repeat case.
3. The "removed" state can outlive the stop that should clear it. Clear it on all three routes:
   - a stop through `fail()` (VitrineVZ `VirtualMachineController`): call the same
     `finishWindows3DDriverRemovalAtStop` path with the real `hasSavedState`;
   - Discard Suspended State, in the app/controller path and in `vitrinectl` (the discard command):
     after the saved state is deleted, apply `finishWindows3DDriverRemovalAtStop(hasSavedState: false)`
     through the config update;
   - a removal that succeeds after `didStop` already ran: when `removeIfPending` succeeds and the VM
     is no longer running, finish at once (no saved state check needed beyond `bundle.hasSavedState`).
   Unit-test what is pure; name in the report what is only wired.
4. `Windows3DDriver.sshCommand`: add a comment that the `cmd /v:on` wrapper only suits commands
   without `!`, `^`, unbalanced `)` or an odd number of `"`, and whose output ends in a newline
   (otherwise the marker is missed and the result reads as a failure); and a test that each of the
   three fixed commands is clear of those characters.
5. `docs/verification.md` row "Task 12 Step 4 … at 3d9b293": say the shutdown-and-start result
   (DOD controller at 1920×1080) is from the run before 3d9b293 and the re-run at 3d9b293 went up
   to the removal notice.
6. `VMConfig.setBasicFramebuffer(true)` clears `windows3DDriverRemoved` only, so a user's own Basic
   display isn't undone at the next shutdown. It must NOT clear `windows3DDriverRemovalPending` or the
   failure (that would cancel a removal while viogpu3d is still installed: black screen later).
   Tests: removed → setBasicFramebuffer(true) → `finishWindows3DDriverRemovalAtStop(false)` changes
   nothing and Basic display stays on; pending survives `setBasicFramebuffer(true)`.
7. Delete `AgentInstaller.runReturningStatus` (no caller left); keep `runReturningRawStatus`.
8. The app deletes the ejected `drivers.iso` before the config is validated and saved
   (`Sources/VitrineApp/ConfigurationView.swift`, the 3D toggle's config update): delete it only
   after the update succeeded, as `vitrinectl set` does.
9. Fixer concern: a guest reachable only by SSH (no agent) never gets the removal. When a Windows VM
   starts with `windows3DDriverRemovalPending == true` and no agent has reached `.ready` 120 s after
   the start, try `removeWindows3DDriverIfPending()` once in this run (it routes agent → SSH). Don't
   start a second attempt while one runs; the agent's `.ready` still triggers it as today. Put the
   timing decision in a testable pure function where practical. A slow Windows boot will fire this
   on guests that do have an agent, before it connects: the "one attempt in flight / done in this run"
   guard must cover the agent-triggered call too (whichever comes first runs; the other is skipped
   while it runs, and skipped afterwards if it succeeded).
10. Fixer concern: `fail()` and Discard Suspended State each leave one more start on Basic display —
    covered by item 3; the report says so.

## Task 4: remove the gate and update the copy

- Remove `VMConfig.windows3DEnabled`, the `windows3D:` parameter of `acceleration3DUnavailability`,
  and the `.windowsNotYet` case with its message (VitrineCore and `Acceleration3DSetting.swift`).
  Windows on QEMU arm64 is eligible like Linux, still subject to the existing Windows reasons
  (`windowsSetup`, `windowsBasicDisplay`). Remove the `.windowsNotYet` key from the catalog (its
  ja/zh-Hans/zh-Hant go with it). Update the tests that set `VITRINE_3D_WINDOWS`; no reference to
  `VITRINE_3D_WINDOWS` may remain in `Sources`, `Tests`, `scripts` or docs except historical rows of
  `docs/verification.md`.
- The Windows 3D caption in the app keeps "Experimental" and the D3D12 note; add that the window
  follows the guest only with the Vitrine agent 0.5 or later (new string, three translations).
- READMEs (`README.md`, `README.ja.md`, `README.zh-Hans.md`, `README.zh-Hant.md`): replace "arrives
  with the 3D driver installer" (and its translations) with what ships: Windows 11 Arm on the QEMU
  backend, Experimental, D3D11 through DXMT (no D3D12), the 3D driver (utmapp viogpu3d 0.6) installed
  with Install 3D Driver / `vitrinectl drivers <vm> --3d`, turning 3D off removes it automatically,
  and the window follows the guest with agent 0.5+. Same facts in each language.
- `docs/linux-gpu-roadmap.md` lines about Windows 3D being gated: say it shipped, as above.

## Task 5: guest verification (controller, by hand)

On a scratch Windows 11 Arm guest (`VITRINE_HOME` in the scratchpad, created from the zh-TW ISO with
`create-windows`, deleted afterwards), at the branch head, record each in `docs/verification.md`:
window follows (agent 0.5 installed, resize the app window, `vitrinectl display`); the in-app
Install 3D Driver button; the SSH-only install path with its `cmd /v:on` exit-code wrapper (agent
stopped, SSH up); the off-path ending in a suspend and a resume; the uninstall script under
PowerShell 5.1 with `$ErrorActionPreference='Stop'`; DXMT's log landing in the VM's folder.
