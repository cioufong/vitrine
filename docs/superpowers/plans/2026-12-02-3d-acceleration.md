# 3D Acceleration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A per-VM 3D acceleration switch that runs aarch64 Linux and Windows guests on a self-built
UTM-fork QEMU with virtio-gpu-gl (Venus, and Neptune for Windows), shown through a Swift SPICE client.

**Architecture:** A downloaded "3D runtime" (UTM's QEMU + virglrenderer + ANGLE + MoltenVK + DXMT)
replaces Homebrew's QEMU only for VMs with the switch on. `QEMUArguments` gains a 3D branch,
`QEMUMachine` launches the runtime and connects a new `SPICEClient` instead of `RFBClient`, and both
clients sit behind one `GuestDisplayConnection` protocol so the window, screenshots and resizing work
on either. Cross-process display operations go through the owner's control socket.

**Tech Stack:** Swift 6 (SwiftPM, XCTest), AppKit/IOSurface, Security framework (RSA-OAEP), bash
for the runtime build script.

**Spec:** `docs/superpowers/specs/2026-12-02-3d-acceleration-design.md` (approved 2026-12-02).

## Global Constraints

- VMs with 3D off produce **exactly** today's QEMU arguments, environment and display path (VNC).
- 3D only for: guest Linux or Windows, architecture aarch64, backend QEMU; Windows only once installed (no install media).
- Linux VMs on Virtualization.framework are not converted; the switch is disabled for them with the reason "3D needs the QEMU backend; create the VM on QEMU".
- The runtime is never bundled in Vitrine.app; downloaded to `~/Library/Application Support/Vitrine/Runtime3D/<version>/`, SHA-256 checked against a value compiled into the app. `VITRINE_QEMU3D_PREFIX` overrides the location.
- 3D VMs keep Homebrew's `edk2-aarch64-code.fd` (64 MiB vars) and Homebrew's swtpm.
- QEMU 3D args: `-accel hvf,ipa-granule-size=0x1000`; `virtio-gpu-gl-pci,id=gpu0,hostmem=<H>,blob=true,venus=true` (+ `,neptune=true` for Windows); `-spice unix=on,addr=<spice.sock>,disable-ticketing=on,image-compression=off,gl=core` (Linux) / `gl=es` (Windows); `-display none`; no `-vnc`; `tpm-tis-device` without `ppi`.
- Process environment for 3D: `ANGLE_DEFAULT_PLATFORM=metal`, `VK_DRIVER_FILES=<runtime MoltenVK ICD json>`; Windows adds `NPT_BACKEND=dxmt` and `NPT_D3D11_LIBRARY_PATH`, `NPT_D3D12_LIBRARY_PATH`, `NPT_DXGI_LIBRARY_PATH` = `<runtime>/Frameworks/dxmt-native.framework/Versions/A/dxmt-native`.
- The SPICE client always answers `GL_DRAW` (321) with `GL_DRAW_DONE` (104), and never blocks on the scanout pipe.
- Windows 3D is labelled "Experimental" with the note that D3D12 games won't run.
- Commits: no AI attribution lines (CLAUDE.md). Nothing is pushed without Leo's OK.
- Task 12 depends on PR #40 (`feat/agent-exec`) being merged into `main`; rebase this branch onto `main` before starting it.

## Review Focus

1. Starting a 3D VM when the runtime is missing, half-downloaded or fails its checksum → a clear `VitrineError` naming the fix (turn 3D on again in Configuration to download, or `VITRINE_QEMU3D_PREFIX`), never a launch with Homebrew QEMU and GL args. Test in Task 8.
2. The guest changes resolution mid-session (new `GL_SCANOUT_UNIX` with a new pipe; the old pipe gets `POLLHUP`) → the client switches to the new surface and reports the new size. Test in Task 6.
3. The SPICE connection drops and reconnects while QEMU keeps running → the client reuses the last IOSurface ID (pipe empty, no HUP) instead of hanging. Test in Task 6.
4. A config written by an older Vitrine (no `acceleration3D` key) or saved by this one and re-read → decodes to `false` / round-trips. Test in Task 1.
5. `vitrinectl screenshot` / `click` / `display` on a running 3D VM, whether the app or `vitrinectl run` owns it → answered by the owner from the SPICE surface, not by QMP `screendump` (black). Test in Task 9.

---

### Task 1: Config switch and validation

**Files:**
- Modify: `Sources/VitrineCore/VMConfig.swift` (`DisplayConfig` ~218–235, its decoding ~607, `validate` ~357–430)
- Test: `Tests/VitrineCoreTests/Acceleration3DConfigTests.swift`; extend `Tests/VitrineCoreTests/ConfigMissingKeyTests.swift`

**Interfaces:**
- Produces:
  - `DisplayConfig.acceleration3D: Bool = false` (coding key `acceleration3D`)
  - `VMConfig.acceleration3DUnavailableReason: String?` — nil when the switch may be on; otherwise one of the exact strings below.
  - `validate` throws `VitrineError.invalidConfig(reason)` when `display.acceleration3D` is true and the reason is non-nil.

Reasons, checked in this order:
- macOS guest: `"macOS guests already have Metal acceleration"`
- x86_64: `"3D acceleration needs an Arm (aarch64) guest"`
- Linux on VZ: `"3D needs the QEMU backend; create the VM on QEMU"`
- Windows with install media: `"turn 3D on after Windows setup has finished"`

- [ ] **Step 1: Write failing tests** `testDefaultsOff`, `testMissingKeyDecodesOff`, `testRoundTrip`, `testReasons` (one assertion per reason above plus nil for Linux/QEMU/aarch64 and installed Windows/aarch64), `testValidateRejectsWhenUnavailable`. Add `acceleration3D` to the defaulted-keys list in `testEveryDefaultedKeyMayBeMissing`.
- [ ] **Step 2:** `swift test --filter "Acceleration3DConfigTests|ConfigMissingKeyTests"` → FAIL (no member `acceleration3D`).
- [ ] **Step 3:** Implement the property, `c.decode(.acceleration3D, default: false)`, the reason and the validate check.
- [ ] **Step 4:** Same filter → PASS.
- [ ] **Step 5:** Commit `Config: 3D acceleration switch`.

### Task 2: Runtime build and packaging script

**Files:**
- Create: `scripts/build-3d-runtime.sh`, `scripts/3d-runtime.lock` (pinned repo + commit per component), `scripts/tests/3d-runtime-check.sh`
- Modify: `THIRD_PARTY_NOTICES` (QEMU GPL-2.0, virglrenderer MIT, libepoxy MIT, ANGLE BSD-3, MoltenVK Apache-2.0, DXMT LGPL, plus QEMU's bundled deps), `docs/linux-gpu-roadmap.md` (Path 1 is now the implementation; link the spec)

**Interfaces:**
- Produces: `dist/runtime3d/vitrine-runtime3d-<version>-arm64.tar.gz` and `manifest.json` `{ "version", "sha256", "sources": [{ "name", "repo", "commit" }] }`. Archive layout (top level): `bin/qemu-system-aarch64`, `bin/virgl_render_server`, `Frameworks/…`, `lib/…`, `share/vulkan/icd.d/MoltenVK_icd.json`, `SOURCES.txt`.

Behaviour:
- `build-3d-runtime.sh [--from-sysroot DIR] [--version V]`. Without `--from-sysroot` it clones UTM at the locked commit and runs its `build_dependencies.sh -p macos -a arm64`, under `env -u LDFLAGS -u CPPFLAGS`. With it, it packages an existing sysroot (the spike's `~/project/vitrine-3d-spike/UTM/sysroot-macOS-arm64`).
- Trim: keep only `qemu-system-aarch64`, `virgl_render_server` and the dylibs/frameworks they load (walk `otool -L` from those two plus `dxmt-native`, ANGLE `libEGL`/`libGLESv2`, MoltenVK). Drop headers, `.a`, pkgconfig, gstreamer, spice-gtk, other QEMU targets.
- Fix: rewrite absolute sysroot install names to `@rpath/…`, add `LC_RPATH` `@executable_path/../Frameworks` and `@executable_path/../lib` to both executables, patch QEMU's relative `EGL.framework` dlopen by adding the rpath (if it still needs a working directory, Task 8 sets it).
- Sign: every Mach-O with `codesign -s "${VITRINE_SIGN_IDENTITY:--}" -f --options runtime`; `qemu-system-aarch64` also with entitlement `com.apple.security.hypervisor`.
- Write the ICD JSON with a relative `library_path`.

- [ ] **Step 1: Write the check** `scripts/tests/3d-runtime-check.sh ARCHIVE`: extracts to a temp dir and fails if (a) any `otool -L`/`LC_RPATH` entry of any Mach-O mentions `/Users/` or the sysroot path, (b) `bin/qemu-system-aarch64 --version` fails with no `DYLD_*` variables set, (c) `-device help` lacks `virtio-gpu-gl-pci`, (d) `codesign -d --entitlements -` on the QEMU binary lacks `com.apple.security.hypervisor`, (e) the archive's SHA-256 differs from `manifest.json`.
- [ ] **Step 2:** Run the check on an archive made by plain `tar` of the spike sysroot → FAIL on (a).
- [ ] **Step 3:** Write `build-3d-runtime.sh` and the lock file.
- [ ] **Step 4:** `scripts/build-3d-runtime.sh --from-sysroot ~/project/vitrine-3d-spike/UTM/sysroot-macOS-arm64 --version 0.1.0 && scripts/tests/3d-runtime-check.sh dist/runtime3d/vitrine-runtime3d-0.1.0-arm64.tar.gz` → all checks pass; note the archive size in the commit message.
- [ ] **Step 5:** Commit `3D runtime: build and packaging script`.

### Task 3: Locating the runtime

**Files:**
- Create: `Sources/VitrineQEMU/Runtime3D.swift`
- Test: `Tests/VitrineQEMUTests/Runtime3DTests.swift`

**Interfaces:**
- Produces:
  - `public struct Runtime3D: Sendable, Equatable { public let root: URL }`
  - `public static let version = "0.1.0"`, `public static let archiveSHA256: String` (from Task 2's manifest), `public static let downloadURL: URL` (GitHub release asset of `cioufong/vitrine`, tag `runtime3d-0.1.0`)
  - `public static func installDirectory(base: URL = <Application Support>/Vitrine/Runtime3D) -> URL` → `base/<version>`
  - `public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment) -> Runtime3D?` — `VITRINE_QEMU3D_PREFIX` first, then `installDirectory()`; valid only if `bin/qemu-system-aarch64` is executable and a `.complete` marker file exists (prefix override skips the marker).
  - `var qemu: URL`, `var frameworks: URL`, `var moltenVKICD: URL`, `var dxmtNative: URL`
  - `func processEnvironment(guest: VMConfig.GuestOS, base: [String: String]) -> [String: String]` — `base` plus the Global Constraints variables (NPT ones only for Windows).

- [ ] **Step 1: Tests** `testLocatePrefersOverride`, `testLocateNeedsCompleteMarker`, `testLocateRejectsMissingBinary`, `testLinuxEnvironmentHasNoNeptune`, `testWindowsEnvironmentPointsAllNPTPathsAtDXMT` (exact paths), `testEnvironmentKeepsBase`.
- [ ] **Step 2:** `swift test --filter Runtime3DTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter → PASS.
- [ ] **Step 5:** Commit `3D runtime: locate it and build its environment`.

### Task 4: QEMU arguments for 3D

**Files:**
- Modify: `Sources/VitrineQEMU/QEMUArguments.swift` (`QEMUSockets`, `build` machine/accel ~83–86, display ~172–199, TPM ~252–257)
- Test: `Tests/VitrineQEMUTests/QEMUArguments3DTests.swift`

**Interfaces:**
- Produces: `QEMUSockets.spice: URL` (`spice.sock`); `QEMUArguments.hostMemory3D(config:) -> String` returns `"\(min(config.memoryMiB, 8192))M"` (8 GiB tested in the spike; the builder may change the rule, and the test pins it).

- [ ] **Step 1: Tests**
  - `testThreeDOffIsUnchanged`: for Linux/aarch64, Windows/aarch64 installed and Windows installing, `build` with `acceleration3D = false` equals a golden array captured from `main` before the change (paste it into the test).
  - `testLinux3D`: contains `-accel hvf,ipa-granule-size=0x1000`, `virtio-gpu-gl-pci,id=gpu0,hostmem=8192M,blob=true,venus=true`, `gl=core` in the `-spice` value, `-display none`; contains no `-vnc` and no `virtio-gpu-pci`.
  - `testWindows3D`: GPU device ends with `,neptune=true`, `gl=es`, TPM device is `tpm-tis-device,tpmdev=tpm0` (no `ppi`).
  - `testSpiceSocketPath`: the `-spice` value has `addr=<sockets.spice.path>`.
- [ ] **Step 2:** `swift test --filter QEMUArguments3DTests` → FAIL.
- [ ] **Step 3:** Implement the branch (Global Constraints values).
- [ ] **Step 4:** `swift test --filter "QEMUArguments"` → PASS (old and new).
- [ ] **Step 5:** Commit `QEMU: arguments for 3D acceleration`.

### Task 5: SPICE wire format

**Files:**
- Create: `Sources/VitrineQEMU/SPICEProtocol.swift`
- Test: `Tests/VitrineQEMUTests/SPICEProtocolTests.swift`

**Interfaces:**
- Produces (pure, no I/O), all little-endian:
  - `enum SPICEChannel: UInt8 { case main = 1, display = 2, inputs = 3 }`
  - `static func linkMessage(channel:, connectionID: UInt32, channelCaps: UInt32) -> Data` — `"REDQ"`, version 2.2, size, then `connection_id, channel_type, channel_id=0, num_common_caps=1, num_channel_caps=1, caps_offset=18`, common caps `1<<3` (mini header), channel caps.
  - `struct LinkReply { error: UInt32; publicKeyDER: Data }` and `static func parseLinkReply(_ data: Data) throws -> LinkReply` (key = 162 bytes after `error`)
  - `static func encryptedPassword(publicKeyDER: Data) throws -> Data` — Security framework, `.rsaEncryptionOAEPSHA1` of a single `0` byte.
  - Mini header framing: `static func frame(type: UInt16, payload: Data) -> Data` (`u16 type, u32 size`) and `struct MessageReader` that yields `(type, payload)` from a byte stream.
  - Constants: main `INIT=103`, `ATTACH_CHANNELS=104`, `MONITORS_CONFIG` (client, from spice-protocol); common `SET_ACK=3`/`ACK_SYNC=1`, `PING=4`/`PONG=3`, `ACK=2`; display `INIT=101`, `GL_SCANOUT_UNIX=320`, `GL_DRAW=321`, `GL_DRAW_DONE=104`; display cap `GL_SCANOUT = 1<<7`; inputs key down/up and mouse position messages.
  - `struct GLScanout { width, height, stride, fourcc, flags: UInt32; var yZeroTop: Bool }` parsed from the first 20 bytes of 320.
  - Encoders for inputs: `keyDown(scancode:)`, `keyUp(scancode:)` (PC XT scancodes incl. `0xE0` prefix, from `XTScancodes`), `mousePosition(x:y:buttons:displayID: 0)`.
  - `static func monitorsConfig(width:height:) -> Data` (one head at 0,0).

Exact message numbers and layouts come from spice-protocol headers; the spike's `~/project/vitrine-3d-spike/spice_probe.py` shows the link/ack/scanout parts that already worked.

- [ ] **Step 1: Tests** with byte fixtures: `testLinkMessageBytes` (compare to bytes the probe sends for display channel with caps `1<<7`), `testParseLinkReply`, `testEncryptedPasswordDecryptsWithMatchingKey` (generate an RSA key in the test), `testFrameAndReadBackAcrossSplitReads`, `testGLScanoutParse` incl. `yZeroTop`, `testInputsEncoding` for one plain and one `0xE0` key.
- [ ] **Step 2:** `swift test --filter SPICEProtocolTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter → PASS.
- [ ] **Step 5:** Commit `SPICE: wire format`.

### Task 6: SPICE client

**Files:**
- Create: `Sources/VitrineQEMU/SPICEClient.swift`
- Test: `Tests/VitrineQEMUTests/SPICEClientTests.swift` (with a fake server in `Tests/VitrineQEMUTests/FakeSPICEServer.swift`)

**Interfaces:**
- Consumes: Task 5.
- Produces: `public final class SPICEClient: @unchecked Sendable`
  - `public init(socketPath: String, timeout: TimeInterval = 20) throws` (links main, then display with `GL_SCANOUT` cap, sends display `INIT`, then inputs)
  - `public func start()`, `public func close()`
  - `public var currentSurface: IOSurface? { get }`, `width`, `height`, `public var flipped: Bool { get }` (true when the scanout is not `yZeroTop`)
  - `public var onFrame: ((Rect) -> Void)?` (full-surface rect on every `GL_DRAW`), `public var onResize: ((Int, Int) -> Void)?`, `public var onSessionError: ((Error) -> Void)?`
  - `public var supportsResize: Bool { true }`, `public func requestDesktopSize(width:height:)`, `public func pointer(x:y:buttons:)`, `public func key(macKeyCode:down:keysym:)`
  - `public func writePNG(to url: URL) throws -> (Int, Int)` (locks the IOSurface, honours `flipped`)

Behaviour that is decided here:
- Reader thread per channel. `recvmsg` collects `SCM_RIGHTS` fds. On 320 read the 1-byte `@`, take the fd, `poll` it with a 2 s timeout: readable → read 4-byte ID, store as `lastSurfaceID`; `POLLHUP` without data → surface stale, keep waiting for the next scanout; neither (empty, open) → reuse `lastSurfaceID`. Never a blocking read.
- Close the previous pipe fd when a new scanout arrives.
- Every 321 → reply 104 on the display channel before calling `onFrame`.
- Reconnect like `RFBClient.reconnect()`: on EOF while not closed, relink every 0.5 s for up to 10 s, keeping `lastSurfaceID`.

- [ ] **Step 1: Tests** against `FakeSPICEServer` (a unix socket server in-process that accepts the link, sends 320 with a pipe fd whose write end it controls, and records client messages; the IOSurface is a real one created by the test with `kIOSurfaceIsGlobal`):
  - `testDrawIsAlwaysAnsweredWithDone` (3 draws → 3 messages of type 104)
  - `testScanoutSurfaceIsLookedUp` (size and surface ID match)
  - `testResolutionChangeSwitchesSurface` (second 320 with new pipe; old pipe's write end closed → `onResize` with the new size, `currentSurface` is the new one) — Review Focus 2
  - `testReconnectReusesConsumedPipe` (server drops the connection and re-sends the same, already-read pipe → client shows the same surface within 1 s, no hang) — Review Focus 3
  - `testStalePipeIsNotUsed` (pipe with `POLLHUP` and no data → `currentSurface` stays nil until the next scanout)
  - `testResizeSendsMonitorsConfig`, `testKeyAndPointerReachInputsChannel`
- [ ] **Step 2:** `swift test --filter SPICEClientTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter → PASS; run it 20 times (`for i in $(seq 20); do swift test --filter SPICEClientTests || break; done`) → no failures.
- [ ] **Step 5:** Commit `SPICE: client with GL scanout, input and resize`.

### Task 7: One display protocol for VNC and SPICE

**Files:**
- Create: `Sources/VitrineQEMU/GuestDisplayConnection.swift`
- Modify: `Sources/VitrineQEMU/RFBClient.swift` (conformance), `Sources/VitrineQEMU/SPICEClient.swift` (conformance), `Sources/VitrineQEMU/QEMUDisplayView.swift` (take the protocol; flip the image layer when `flipped`), `Sources/VitrineApp/VMWindowView.swift` (~40, ~262–275), `Sources/vitrinectl/VMRunner.swift` (~119)
- Test: `Tests/VitrineQEMUTests/GuestDisplayConnectionTests.swift`

**Interfaces:**
- Produces: `public protocol GuestDisplayConnection: AnyObject, Sendable` with exactly the members listed in Task 6 (`currentSurface`, `width`, `height`, `flipped`, `supportsResize`, `onFrame`, `onResize`, `onSessionError`, `requestDesktopSize`, `pointer`, `key`, `writePNG`, `close`). `RFBClient.flipped` is `false`; `RFBClient.writePNG` writes its framebuffer surface.
- `QEMUDisplayView.init(display: GuestDisplayConnection)`; `QEMUDisplayRepresentable(display:…)`.

- [ ] **Step 1: Test** `testViewDrawsFromAnyConnection`: a stub connection with a 2×2 IOSurface; `QEMUDisplayView(display:)` sets its image layer contents, and `flipped = true` sets the layer's transform to a vertical flip.
- [ ] **Step 2:** `swift test --filter GuestDisplayConnectionTests` → FAIL.
- [ ] **Step 3:** Implement; switch the app and `VMRunner` to `q.display` (Task 8 adds it; until then use `q.rfb` typed as the protocol).
- [ ] **Step 4:** `swift build` and `swift test --filter "GuestDisplayConnectionTests|QEMU"` → PASS.
- [ ] **Step 5:** Commit `Display: one protocol for VNC and SPICE`.

### Task 8: Launching a 3D VM

**Files:**
- Modify: `Sources/VitrineQEMU/QEMUMachine.swift` (init ~36–41, `startChildren` ~67–160, `rfb` property ~10)
- Test: `Tests/VitrineQEMUTests/QEMUMachine3DTests.swift`

**Interfaces:**
- Consumes: Tasks 1, 3, 4, 6, 7.
- Produces:
  - `public private(set) var display: GuestDisplayConnection?` (replaces external uses of `rfb`; keep `rfb` private)
  - `static func launchPlan(config: VMConfig, env: QEMUEnvironment, runtime: Runtime3D?, base: [String: String]) throws -> LaunchPlan` with `struct LaunchPlan { executable: URL; environment: [String: String]; workingDirectory: URL? }`
  - 3D on and `runtime == nil` → throws `VitrineError.unsupported("the 3D runtime isn't installed — turn 3D acceleration on again in Configuration ▸ Graphics to download it, or set VITRINE_QEMU3D_PREFIX")`.

Behaviour: 3D on → executable `runtime.qemu`, environment from `runtime.processEnvironment`, working directory `runtime.frameworks` (unless Task 2 removed the need, then nil); connect `SPICEClient(socketPath: sockets.spice.path)` where it connects `RFBClient` today, and `display = spiceClient`. 3D off → today's executable, inherited environment, `RFBClient`.

- [ ] **Step 1: Tests** `testPlanWithout3DIsHomebrewQEMU`, `testPlanWith3DUsesRuntimeAndEnvironment`, `testPlanWith3DButNoRuntimeThrowsTheFix` (exact message) — Review Focus 1.
- [ ] **Step 2:** `swift test --filter QEMUMachine3DTests` → FAIL.
- [ ] **Step 3:** Implement; replace `rfb` references in the termination handler and elsewhere with `display`.
- [ ] **Step 4:** Same filter and `swift test` → PASS. Manual: with `VITRINE_QEMU3D_PREFIX=<extracted Task 2 archive>`, create a Debian 13 arm64 desktop VM on QEMU (`vitrinectl create-linux <vm> --iso <debian-13 arm64 ISO> --backend qemu`, install with a desktop), `vitrinectl set <vm> --3d on` (Task 11 adds the flag; until then edit `config.json`), `vitrinectl run <vm>` → the desktop shows; in the guest `glxinfo -B` reports the host GPU.
- [ ] **Step 5:** Commit `QEMU: launch 3D VMs on the runtime with a SPICE display`.

### Task 9: Display operations through the owner

**Files:**
- Modify: `Sources/VitrineCore/VMControl.swift` (`Op` add `displaySize`; `Request` reuse `width`/`height`), `Sources/VitrineVZ/VirtualMachineController+Automation.swift` (QEMU 3D branch), `Sources/VitrineVZ/VirtualMachineController+USB.swift` (~101 dispatch), `Sources/vitrinectl/VMAutomation.swift` (~40–140), `Sources/VitrineQEMU/QEMUMachine.swift` (`setDisplaySize` ~578), `Sources/VitrineApp/AppModel.swift` (~557, ~606), `Sources/vitrinectl/main.swift` (~905)
- Test: `Tests/VitrineCoreTests/VMControlDisplaySizeTests.swift`, `Tests/VitrineVZTests/QEMU3DAutomationTests.swift`

**Interfaces:**
- Produces:
  - `VMControl.Request.Op.displaySize` → response `width`, `height` (the size after the change).
  - `VMAutomation.usesOwnerDisplay(_ config: VMConfig) -> Bool` = `config.display.acceleration3D`.
  - `QEMUMachine.setDisplaySize(bundle:width:height:)`: when the bundle's config has 3D on, sends `.displaySize` over `VMControl` instead of opening VNC.
  - Owner side (`handleAutomation`): for a QEMU VM with 3D on, `.screenshot` uses `display.writePNG`, `.displaySize` calls `requestDesktopSize` and waits up to 10 s for `onResize`; `.keys` and `.pointer` keep going over QMP from `vitrinectl` (QMP `input-send-event` works with SPICE), but `qemuPointer` gets the size from `.screenshot`'s width/height through the owner instead of `screendump`.

- [ ] **Step 1: Tests** `testDisplaySizeRequestRoundTrips` (Codable); `testAutomationRoutesThreeDToOwner` (a 3D config → `usesOwnerDisplay` true and `screenshot` takes the control path; uses a fake control socket like `scripts/tests` do in Swift) — Review Focus 5; `testOwnerScreenshotUsesSurface` with a stub `GuestDisplayConnection`.
- [ ] **Step 2:** `swift test --filter "VMControlDisplaySizeTests|QEMU3DAutomationTests"` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter and `swift test` → PASS. Manual on the Task 8 VM: `vitrinectl screenshot`, `vitrinectl click`, `vitrinectl display <vm> 1920x1080` with the VM run by the app and by `vitrinectl run`; enter and leave Coherence.
- [ ] **Step 5:** Commit `3D VMs: screenshots and resizing through the owner`.

### Task 10: Downloading the runtime

**Files:**
- Create: `Sources/VitrineVZ/Runtime3DInstaller.swift`
- Test: `Tests/VitrineVZTests/Runtime3DInstallerTests.swift`

**Interfaces:**
- Consumes: Task 3 (`Runtime3D.version`, `archiveSHA256`, `downloadURL`, `installDirectory`), `ResumableDownloader`.
- Produces: `public enum Runtime3DInstaller { public static func ensureInstalled(from url: URL = Runtime3D.downloadURL, sha256: String = Runtime3D.archiveSHA256, into dir: URL = Runtime3D.installDirectory(), progress: @escaping @Sendable (Double) -> Void) async throws -> Runtime3D }`

Behaviour: returns at once if `Runtime3D.locate()` finds it; else downloads to `dir.deletingLastPathComponent()/<version>.tar.gz.part` (resumable), verifies SHA-256 (mismatch → delete the file, throw `VitrineError.io("the 3D runtime download is damaged (checksum mismatch); try again")`), extracts with `/usr/bin/tar -xzf` into `<dir>.tmp`, renames to `dir`, writes `.complete` last. Older version directories are removed after success.

- [ ] **Step 1: Tests** with `file://` URLs to a small test archive built in the test: `testInstallsAndMarksComplete`, `testChecksumMismatchLeavesNothing`, `testAlreadyInstalledSkipsDownload`, `testInterruptedExtractionIsNotLocated` (no `.complete` → `locate` returns nil).
- [ ] **Step 2:** `swift test --filter Runtime3DInstallerTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter → PASS.
- [ ] **Step 5:** Commit `3D runtime: download on demand`.

### Task 11: Settings UI and `vitrinectl`

**Files:**
- Modify: `Sources/VitrineApp/ConfigurationView.swift` (Graphics section ~367), `Sources/VitrineApp/AppModel.swift` (download with progress when the switch turns on), `Sources/vitrinectl/main.swift` (`set` usage ~41, option parsing ~360–405), the close-action setting's help text
- Test: `Tests/VitrineAppTests/Acceleration3DSettingTests.swift`

**Interfaces:**
- Consumes: Task 1 reason, Task 10 installer.
- Produces:
  - Toggle "3D acceleration", disabled with `acceleration3DUnavailableReason` shown under it when non-nil; for Windows a caption "Experimental. Direct3D 11 and Vulkan; Direct3D 12 games won't run." and, once on, "Restart the VM, then install the 3D driver" (Task 12 adds the button).
  - Turning it on runs `Runtime3DInstaller.ensureInstalled` with a progress bar in the sheet; failure turns the switch back off and shows the error.
  - Close-action help, when 3D is on: "VMs with 3D acceleration can't be suspended; closing the window shuts the VM down or keeps it running."
  - `vitrinectl set <vm> --3d on|off` (validation errors are the Task 1 reasons; `on` also ensures the runtime, printing progress percentages).
  - `func acceleration3DToggleState(config: VMConfig) -> (enabled: Bool, caption: String?)` in the app target, which the test drives.

- [ ] **Step 1: Tests** `testToggleDisabledWithReasonOnVZLinux`, `testWindowsCaptionMentionsD3D12`, `testLinuxQEMUToggleEnabledWithoutCaption`.
- [ ] **Step 2:** `swift test --filter Acceleration3DSettingTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter and `swift test` → PASS. Manual: toggle on a fresh QEMU Linux VM with no runtime installed → progress bar, then the VM starts with 3D.
- [ ] **Step 5:** Commit `3D acceleration: settings and vitrinectl`.

### Task 12: Windows 3D driver (after PR #40 is merged)

**Files:**
- Create: `Sources/VitrineVZ/Windows3DDriver.swift`
- Modify: `Sources/VitrineQEMU/WindowsDriverDisc.swift` (optional viogpu3d folder), `Sources/VitrineApp/ConfigurationView.swift` (install button), `Sources/vitrinectl/main.swift` (`vitrinectl drivers <vm> --3d`)
- Test: `Tests/VitrineVZTests/Windows3DDriverTests.swift`

**Interfaces:**
- Consumes: `AgentRemoteOps.exec(_:timeout:)` and #40's SSH fallback routing; `AgentRemoteOps.push(_:to:)`; Task 10's download pattern.
- Produces:
  - `public enum Windows3DDriver { static let version = "0.6"; static let url: URL; static let sha256: String; static func install(on controller: VirtualMachineController) async throws -> InstallOutcome; static func uninstallCommand: String }`
  - `enum InstallOutcome { case installed(needsRestart: Bool), addedToDriverDisc }`
  - Install: download and verify the pinned utmapp/viogpu-wddm release, push the driver folder to `C:\Windows\Temp\vitrine-viogpu3d`, run `pnputil /add-driver C:\Windows\Temp\vitrine-viogpu3d\viogpu3d.inf /install`. No agent and no SSH → add the folder to the driver disc and return `.addedToDriverDisc` (the UI tells the user to run `install.cmd`).

- [ ] **Step 0: Verify on a real guest first (manual, decides Step 3's off-path):** on an installed Windows 11 Arm VM (a) boot with 3D on before installing viogpu3d: does the SPICE display show the desktop? (b) install viogpu3d, restart, confirm D3D11 with the spike's `gltest.html`; (c) turn 3D off and boot: does the desktop show on plain `virtio-gpu-pci`? Record the three answers in `docs/verification.md`.
- [ ] **Step 1: Tests** `testInstallCommandLine` (exact `pnputil` line), `testChecksumPinned`, `testFallsBackToDriverDisc` (stub remote ops throwing `.unavailable`), and — only if Step 0(c) showed a black screen — `testTurningThreeDOffPlansUninstallAndBasicDisplay` (turning the switch off sets `display.basicFramebuffer = true` for the next boot and queues `pnputil /delete-driver viogpu3d.inf /uninstall` through the agent).
- [ ] **Step 2:** `swift test --filter Windows3DDriverTests` → FAIL.
- [ ] **Step 3:** Implement (including the off-path if Step 0(c) needs it).
- [ ] **Step 4:** Same filter and `swift test` → PASS. Manual: install through the app on the Step 0 VM, run `gltest.html#40` → GPU renderer string and > 10 FPS.
- [ ] **Step 5:** Commit `Windows: install the 3D driver`.

### Task 13: Smoke test and docs

**Files:**
- Create: `scripts/smoke-3d.sh`
- Modify: `README.md` (GPU row, Roadmap: Linux/Windows 3D move to features; add "convert a Virtualization.framework Linux VM to QEMU" as a roadmap item), `README.zh-Hant.md`, `README.zh-Hans.md`, `README.ja.md` (same rows), `docs/verification.md`, `docs/linux-gpu-roadmap.md`

**Interfaces:** none.

- `smoke-3d.sh LINUX_VM [WINDOWS_VM]`: starts each with `vitrinectl run <name>` in the background (`&`, waits for `vitrinectl ip`); Linux: over `vitrinectl exec` checks `glxinfo -B` shows `virgl` with the host GPU name and `vulkaninfo --summary` shows `Virtio-GPU Venus`, then a 30 s `glmark2 --off-screen` scores > 50; Windows: opens the WebGL page and reads the reported renderer through `vitrinectl exec`. Stops the VMs.

- [ ] **Step 1:** Run `scripts/smoke-3d.sh` against a Task 8 Linux VM → PASS output with the scores.
- [ ] **Step 2:** Update the docs; record results (Mac model, macOS version, scores) in `docs/verification.md`.
- [ ] **Step 3:** `swift test` → PASS.
- [ ] **Step 4:** Commit `3D acceleration: smoke test and docs`.
