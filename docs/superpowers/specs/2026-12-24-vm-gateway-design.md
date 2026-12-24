# A VM's own way out: the gateway

Approved in outline on 2026-12-24. Three pull requests: (1) the gateway with "offline" and "allowed sites only",
(2) WireGuard and SOCKS5, (3) an isolation switch and sandbox tools for AI agents. This document fixes (1) and
what (2) and (3) rely on.

## Intent

A VM whose traffic can go only where its owner decided, on both backends, without an administrator's password.
When the way out breaks, the VM has no network. It never falls back to the Mac's own connection.

## How

`vitrine-gateway`, a program of its own (Go, gVisor's netstack), one process for each running VM. The VM's
adapter is a socket whose other end only the gateway holds; there is no vmnet interface and no slirp, so no
route exists that the gateway doesn't make. If the process ends, frames go nowhere.

- Virtualization.framework: `VZFileHandleNetworkDeviceAttachment` on a datagram socket pair; the gateway
  inherits the other end.
- QEMU: `-netdev stream` to `net.sock`, relayed by `NetworkLink` (as for bridged networks) to such a pair.
- The gateway's standard input is a socket. Settings go over it as one line of JSON, never as arguments (part 2
  has keys in them); it answers with one line, `ready` or an error. The VM starts only after `ready`. Its standard
  output is the datagram socket with the frames.
- The gateway ends when its standard input closes, so it can't outlive the process that runs the VM.
- If the gateway ends while the VM runs, Vitrine says so in the VM's log and status. It isn't started again:
  the VM is without network until its next start.

## What the guest sees

One /24 (`10.88.0.0/24`), the gateway at `.1`, the guest always at `.2`, by DHCP. ARP and ping are answered for the
gateway only. No IPv6: no router advertisements, and IPv6 frames are dropped.

## Rules (part 1)

- **Offline**: DHCP without a router. The gateway is still the DNS server (Ubuntu waits two minutes for one at every start), and
  knows no name. Every connection is refused. Commands and file copies
  through the guest agent still work, as they don't use the network.
- **Allowed sites only**: a list of names, `example.com` (that name) or `*.example.com` (names below it).
  - The gateway is the DNS server, and answers every query sent to any address on port 53. Names not on
    the list get NXDOMAIN and are never sent on. Only A is resolved; AAAA, HTTPS and SVCB get an empty answer.
  - A TCP or UDP connection is made only to an address the gateway gave this guest for an allowed name.
    Addresses typed in directly are refused.
  - Never to the Mac itself, or to private, loopback, link-local, carrier-grade NAT, multicast or reserved
    addresses, even if an allowed name resolves to one.
  - Everything else is refused at once (TCP reset, ICMP unreachable), not left to time out.
- Limits, since the guest isn't trusted: numbers of connections, DNS queries under way and remembered
  addresses.

Known limits, to be documented: sites that share an address with an allowed one can be reached by a guest that
tries; an allowed site can pass data on. The list says where connections go, not what they carry.

## VPN and proxy (part 2)

The gateway's connections go through an `Out`; for these routes it is a WireGuard tunnel (wireguard-go, with a second gVisor
stack inside the gateway) or a SOCKS5 client. There is one `Out`, chosen at the start, and nothing to fall back to.

- The rules above hold, on both sides of the tunnel. A list of allowed sites is optional; without one, every public address is allowed.
- DNS queries go through the tunnel (UDP, then TCP if cut short) or proxy (TCP), to a server from the settings.
- The server's name is looked up with the Mac's DNS, for a tunnel again while it doesn't answer.
- SOCKS5 carries TCP only; UDP is refused at once.
- `config.json` has what isn't secret. Keys and the password are in the login keychain, by the VM's ID and together with the server
  they are for, so that neither an old snapshot nor an edited file sends them elsewhere. Vitrine is signed ad hoc, so the keychain
  can't tell its programs apart from others: the items are open to every program of the user.
- The guest's time zone can be set (`features.timeZone`), as it would tell where the Mac is.

## Settings

`network.mode = "gateway"` with `network.gateway = { "route": "offline" | "allowlist", "allow": [...] }`. A Vitrine
that doesn't know the mode refuses the VM (as today), and a route it doesn't know is refused too: neither may
become NAT. `vitrinectl set NAME --network offline | allow:example.com,*.example.org`; the app's Network picker
has both. A backup keeps them.

Not with this mode in part 1: port forwards, SSH from the Mac and Windows' shared folders, which all need
connections from the Mac into the guest. Vitrine says so when they are set.

## Versions

A Go module of its own, `gateway/`, so that the guest agents don't get these dependencies. gVisor from its `go`
branch, pinned. `THIRD_PARTY_NOTICES` lists what is compiled in.

## Part 3: isolation and sandboxes

`features.isolated` is one switch over all that is shared: `VMConfig.forRun` is the configuration a run uses, without shared folders,
clipboard, microphone, seamless mode and new USB devices. The saved settings stay. One place could miss
something that is added later, so there are two more checks: `AgentSession` neither sends nor takes the messages that share
something, and the functions that attach a device or send a file refuse. exec, push, pull and jobs stay: the user asks for each.

It only changes while the VM is shut down, as a guest keeps in memory what it was given. The network isn't part of it: "no network"
and "the Mac's things" are separate wishes, and the network has its own setting.

For AI agents (MCP): `create_sandbox` clones a VM, isolated, offline or with a list of sites, and never with more network than the
original. `features.sandbox` marks it, and `delete_sandbox` deletes nothing else; the mark goes with isolation. There is no tool that
sets the network or isolation, and what an agent restores keeps the present network, isolation and sharing (`VMConfig.takeAccess`). The same holds when a
disposable run is rolled back, which `start_vm` does after a crash. For the user, a snapshot brings its settings back as before, except
that it never turns isolation off.
Not covered: an agent that may run `vitrinectl set` on the Mac.

Not taken: a tool that isolates an existing VM (an agent would change the user's VM), and limits on `create_vm` (it makes an
ordinary new VM, as before).

## Approaches not taken

- pf rules or a macOS network extension: need an administrator or Apple's entitlement, and act on the Mac's
  own connections.
- libslirp with filters: QEMU only, and no way to send traffic through WireGuard.
- Vitrine's own TCP/IP in Swift: gVisor's is used and tested widely; ours would not be.

## Tests

Go: a second netstack plays the guest against the gateway, with local servers behind an injected dialer and
resolver: allowed and refused names, typed addresses, private answers for allowed names, malformed frames, limits,
and the end of standard input. Swift: settings, their decoding, and command lines. In VMs on both backends: Linux
guest, `curl` to allowed and other sites, the gateway killed while traffic runs, and a capture on the Mac to
see that no packet of the guest leaves by another way.
