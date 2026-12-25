# Networking

A VM has one network adapter. Configuration ▸ Hardware ▸ Network (or `vitrinectl set NAME --network …`)
picks what it is plugged into:

| Source | `--network` | VZ | QEMU | Reaches |
|---|---|---|---|---|
| Shared Network (NAT) | `nat` | `VZNATNetworkDeviceAttachment` | user-mode (slirp) | internet, Mac; forwarded ports in |
| Host-only | `host-only` | vmnet host mode (macOS 26+) | slirp `restrict=on` | Mac and other host-only VMs (VZ); forwarded ports only (QEMU) |
| Named network | `network:NAME` | vmnet network (macOS 26+) | relayed into the same vmnet network | other VMs on NAME, Mac, internet if the network is shared |
| Bridged | `bridged:IF` | file-handle attachment ↔ relay ↔ bridge helper | socket ↔ relay ↔ bridge helper | the LAN the interface is on; own address from its router |
| VPN of its own | `wireguard:FILE` | file-handle attachment ↔ gateway | socket ↔ relay ↔ gateway | the internet, through a WireGuard tunnel only |
| Proxy of its own | `socks5:SERVER:PORT` | the same | the same | the internet (TCP), through a SOCKS5 proxy only |
| Only allowed sites | `allow:example.com,*.example.org` | the same | the same | the named sites, nothing else |
| Offline | `offline` | the same, with no way out | the same | nothing |
| Disconnected | `none` | no adapter | no adapter | nothing |

TCP and UDP port forwards work on every backend and mode except Disconnected and those with a gateway (VPN, proxy, Only allowed sites, Offline). `--ip ADDR` on a named
network with DHCP reserves that address for the VM's MAC (`--ip dhcp` clears it).

```sh
vitrinectl network create lab --subnet 192.168.120.0/24     # shared; --kind host-only for no internet
vitrinectl set web --network network:lab --ip 192.168.120.50
vitrinectl set db  --network network:lab
vitrinectl network interfaces                                # what can be bridged
vitrinectl set web --network bridged:en0
```

Named networks live in `networks.json` in the library and are edited in Settings ▸ Networks. A
change applies once every VM on that network has stopped.

## Isolation

`vitrinectl set NAME --isolated on`, or Configuration ▸ Options ▸ Isolate this VM from the Mac, turns off everything a VM shares with the
Mac at once: clipboard, shared folders, dropped files, USB devices (and disk images as USB drives), camera, microphone, Bluetooth, and seamless mode with
its app launchers. What is set for each stays, and counts again when isolation is turned off. It can only be changed while the VM is shut down (not
suspended).

- **The network is set apart.** An isolated VM on the shared network still reaches the internet, the Mac and your local network. Choose Offline
  or Only allowed sites as well.
- **On QEMU, the shared network includes the Mac's own services.** QEMU's network answers at 10.0.2.2 for the Mac itself, so
  such a VM, isolated or not, also reaches services that only listen on 127.0.0.1. On Virtualization.framework it doesn't.
- Its screen, sound output, keyboard and mouse work as always.
- `vitrinectl exec`, `push`, `pull` and `job` work: they only do what you ask for.
- To forget what happened in the VM too, make it disposable (`--disposable on`).
- Disk images and installer discs that are part of its configuration stay attached, and so does Rosetta.
- A clone and a backup keep the setting. Going back to a snapshot from before doesn't turn it off; one with the memory of
  a run that wasn't isolated can only be restored once you turn isolation off. Vitrine 0.4.2 and older don't know it and ignore it.
- It doesn't make the virtual machine itself any stronger: a flaw in macOS's hypervisor or in QEMU is as serious as before.

## Offline, and only allowed sites

The adapter of such a VM is connected to a program that Vitrine starts for this VM alone, `vitrine-gateway`,
and to nothing else. The gateway decides which connections are made, and makes them from the Mac. There is no
other way out: when the gateway stops, the VM has no network, and Vitrine doesn't put the shared network in its
place. Neither needs an administrator's password or macOS 26.

- `example.com` allows that name only, `*.example.com` every name below it. A site often needs more than one
  name (for downloads, pictures, sign-in).
- The gateway answers every DNS query, whichever server the guest asks. Names that aren't allowed "don't
  exist", and are never sent on to a DNS server. Offline, no name does.
- Connections are made only to addresses the guest got for an allowed name in the last hour. An address
  typed in is refused.
- A suspended VM still knows those addresses when it is resumed, so Vitrine keeps them beside its saved state, and they
  count for ten more minutes, if the sites are still the same.
- The Mac itself, the networks it is on, and private addresses are never reachable, even if an allowed name points to them.
- **Offline** differs from Disconnected in that the guest still has an adapter and an address, which some
  programs need.
- IPv4 only, and TCP and UDP only. Only the gateway itself answers a ping.

`vitrinectl exec`, `push`, `pull` and `job` work through the guest agent, which doesn't use the network; `exec` then
ends with the command's own exit code.
What needs a connection from the Mac to the guest doesn't work: port forwards, SSH, and shared folders and
drag and drop for Windows. A VM installed on first start (a Linux desktop, the agent) needs the internet until
that is done, so limit it afterwards.

What it doesn't do:

- **It limits where connections go, not what they carry.** An allowed site can be used to send data out, and
  a site that shares an address with an allowed one (large hosting networks) can be reached by a guest that tries.
- DNS over HTTPS works only if its server is allowed, and then hides nothing from the list: names it answers aren't
  allowed by that.
- A company network with public addresses that the Mac reaches only by a route, such as a VPN's, isn't recognized as
  local: an allowed name that points there can be reached.
- If the Mac runs a proxy that answers DNS with stand-in addresses from 198.18.0.0/15, allowed sites
  can't be reached: those addresses count as private.

Speed, from a server on the Mac itself into Ubuntu 26.04 with 2 CPUs (MacBook Pro M1 Max under other load, 2026-12-24): 2.9 to
3.8 Gbit/s down and 1.3 to 2.5 Gbit/s up on Virtualization.framework, 1.4 to 1.5 down and 1.0 to 1.5 up on QEMU. The gateway takes
most of one CPU core at that speed and 35 to 50 MB of memory. A guest that tries to fill the gateway's memory gets at most a
few hundred MB: it can have 512 TCP connections at a time.

## A VPN or proxy of its own

The same gateway can send everything a VM does through a WireGuard tunnel or a SOCKS5 proxy, for this VM alone: the
Mac and the other VMs keep their own connections. Sites see the address of the VPN or proxy, so that is where
the VM seems to be.

```sh
vitrinectl set web --network wireguard:~/Downloads/tokyo.conf --time-zone Asia/Tokyo
vitrinectl set web --network socks5:proxy.example.com:1080 --proxy-user ann --password-stdin
vitrinectl set web --sites example.com,*.example.org      # only these, through the VPN or proxy; any: all again
```

- **If the VPN or proxy stops, the VM is offline.** The gateway knows no other way, and connects to nothing but
  the VPN's or proxy's server. When a VPN's server answers again, the VM is online again; no restart is needed.
- **DNS goes the same way.** The gateway asks the DNS server in the WireGuard file through the tunnel, or
  `--proxy-dns` (1.1.1.1 if not given) through the proxy. The only name that the Mac's own DNS is asked for is that of
  the VPN's or proxy's server.
- The Mac, its networks and private addresses are out of reach here too, on the far side as well: a company VPN gives
  access to sites with public addresses only.
- A WireGuard file needs an IPv4 address and DNS server, one `[Peer]`, and `AllowedIPs = 0.0.0.0/0`. Commands in it
  (`PostUp` and the like) are ignored. The file isn't needed afterwards. A new
  file for the same VM keeps its `--sites`.
- A proxy carries TCP only. UDP is refused at once, so browsers use HTTPS over TCP instead of HTTP/3. The way
  to a SOCKS5 proxy isn't encrypted, its password included.
- Keys and passwords are in the login keychain, as “Vitrine VM network”, not in the VM's folder: clones,
  backups and copies on another Mac don't have them, and such a VM doesn't start until it gets them again. Any program that runs as you can read
  them there, because Vitrine and `vitrinectl` must do so without asking. Deleting a VM with `vitrinectl` deletes them; for one
  in the Trash they stay, since it can be put back. They also stay when you change to a network without a gateway, such as the Shared Network, so
  that you can change back; choosing Offline or allowed sites deletes them.
- One key can't be used by two VMs at a time: ask the VPN service for a file for each.

What still tells where a VM really is: its language and keyboard, its time zone unless you set one (Configuration ▸ Options, or
`--time-zone`), accounts you sign in to, and how long answers take. A VPN hides an address; it doesn't make a VM anonymous.

Speed on the same Mac, with the VPN server or proxy on the Mac itself: about 0.6 Gbit/s down and up through WireGuard, where the test's own
server takes part of the time, and about 1.8 down and 1.0 to 1.8 up through the proxy. The gateway uses about 90 MB of memory for a tunnel, and a guest that tries to fill it gets at
most several hundred MB (256 TCP connections at a time).

The gateway's messages are in `gateway.log` in the VM's socket folder. Its source is in `gateway/`; it uses gVisor's
network stack and WireGuard's own Go implementation.

## How named networks are shared between processes

The Vitrine app and every `vitrinectl run` are separate processes, and a vmnet network made with
`vmnet_network_create` lives in the process that created it: when that process exits the network
goes away even if another process still holds it, and joining a network whose creator has gone
hangs. So the first VM to use a network starts a small owner process, `vitrinectl netd <key>`, in
its own session; it creates the network, writes its serialization (`vmnet_network_copy_serialization`)
next to a lock in `$TMPDIR/vitrine-networks/`, and every VM joins from that with
`vmnet_network_create_with_serialization`. Each VM registers its pid there; netd exits about six
seconds after the last one has gone, and the bridge interface disappears with it. Named networks
are defined per library, so their owners are too: two libraries (`VITRINE_HOME`) with a network of
the same name don't share it.

QEMU can't attach to vmnet itself, so the process running a QEMU VM starts a vmnet interface on the
network (`vmnet_interface_start_with_network`, which needs no root on macOS 26) and relays frames to
QEMU over a Unix stream socket (`-netdev stream`).

## Bridged networking

Bridging needs root on macOS: `vmnet_start_interface` in bridged mode fails for other users, and the
new vmnet network API has no bridged mode. Vitrine ships a helper, `vitrine-bridged`, that
Settings ▸ Networks ▸ Install Bridge Helper installs as a LaunchDaemon
(`/Library/LaunchDaemons/com.vitrine.bridged.plist`, binary in `/Library/PrivilegedHelperTools`,
log in `/var/log/vitrine-bridged.log`) after asking for an administrator's password. It runs as
root for one user and listens on `/var/run/vitrine/bridged.<interface>`, owned by that user, mode
0600; each connection gets its own bridged vmnet interface. The Uninstall button or
`vitrinectl network uninstall-bridge-helper` removes it.

If socket_vmnet already runs in bridged mode (`socket_vmnet.bridged.<interface>` under
`/opt/homebrew/var/run`, `/usr/local/var/run` or `/var/run`), Vitrine uses its socket instead.

Tested through the installed LaunchDaemon on an M1 Max with macOS 27.0.1: a Debian guest on VZ
bridged to Wi-Fi (`en0`) and to a USB Ethernet adapter, and a Windows 11 guest on QEMU bridged to
the USB Ethernet adapter, each getting an address from the office router, reachable over SSH from
the Mac and fetching https://www.apple.com. The helper notices adapters plugged in later within 15
seconds.

**Bridge to a wired interface when you can.** Wi-Fi access points accept frames only from the
Mac's own MAC address, so macOS bridges Wi-Fi with MAC translation (the `MACNAT` flag on the
bridge member): the guest's frames leave with the Mac's MAC, and the router sees the guest as
another address of the Mac. DHCP still works (the request carries the guest's MAC) and the guest
is reachable, but anything that tells devices apart by MAC (a router's device list, MAC filtering)
won't see it as a machine of its own. On Ethernet there is no translation.

## Finding the guest's address

The Mac's DHCP lease file only knows NAT guests. For the other modes the guest agent reports its
addresses (Linux and macOS agents, protocol message `guestNetwork`); the process running the VM
writes the one matching the adapter's MAC to the bundle's `guest-ip`. Port forwards and SSH
connect to that address, and the guest is not trusted, so a report is used only if a guest could
own the address: IPv4, not loopback, unspecified, link-local, multicast or broadcast, not one of
the Mac's own addresses, and inside the network's subnet when Vitrine knows it (a named network
with a subnet set, or the Mac's subnet on the bridged interface).

Without an agent, Vitrine learns the address from the guest's own frames wherever they pass
through its relay (bridged on both backends, QEMU on a named network): the sender of an ARP packet
or the source of an IPv4 packet sent from the adapter's MAC, checked the same way before it is
written. That works seconds after the guest's DHCP client finishes, before the Mac has talked to
the guest. While an address is in use (seen in the last 30 seconds) another one doesn't replace
it, so a guest with two addresses or a spoofed source doesn't make it flap.

Elsewhere (VZ on host-only and named networks, and VZ bridged with `com.apple.vm.networking`, where
Virtualization.framework moves the frames itself) Vitrine falls back to the reserved address on a
named network or the Mac's ARP cache. **macOS's Local Network privacy hides the ARP cache from
Vitrine's processes**: for a process that isn't Apple's, the neighbour-table sysctl returns
nothing, and so does `/usr/sbin/arp` when such a process runs it, while the same command in a
Terminal sees the entries. So on those networks, give the VM a fixed address or install the agent.

## Measured throughput

SSH `dd` from a Debian guest to the Mac, M1 Max, macOS 27.0.1:

| Path | MB/s |
|---|---|
| VZ on a vmnet network (direct) | ~234 |
| VZ bridged through the relay | ~185 |
| QEMU bridged (straight to the helper, before the relay) | ~165 |
| QEMU on a vmnet network (relay) | ~155 |

The relay itself handles about 209k packets/s (316 MB/s) in isolation.

## Known limitations and recommendations

- **Networks are per process in vmnet.** Solved by netd as described above. Anything else that
  creates vmnet networks (a future XPC service, a privileged helper) should follow the same rule:
  one long-lived owner per network, joiners only ever use the serialization, and joiners check the
  owner is alive before joining, because joining a dead network blocks instead of failing.
- **Pass the gateway address as the subnet.** `vmnet_network_configuration_set_ipv4_subnet` wants
  the Mac's address on the network (x.x.x.1), not the network address. Given x.x.x.0 the network is
  created but starting an interface on it fails with 1001 (`EADDRNOTAVAIL`).
- **`com.apple.security.virtualization` is required** for `vmnet_network_create`; an unsigned
  binary gets 1002.
- **Auto-subnet shared networks in long-lived processes** can fail with InternetSharing `err 16`
  (`EBUSY`) after many other networks have been created and torn down in the same process. Owners
  that exit when idle (netd) don't run into it; it affected only the helper's `--serve-shared` test
  mode.
- **Linux guests with an agent older than 0.6 report no address without a desktop.** Install the agent
  again (Actions ▸ Install Vitrine Agent, or `vitrinectl agent install`), or give such VMs a fixed address.
- **On a network without a way out, Ubuntu lets nobody in for the first two minutes**, the agent included: its
  own start waits that long for the network to be online.
- **Duplicate MACs.** Cloned VMs get new MACs, but VMs copied by hand may not; two adapters with
  one MAC on the same network will break each other.
- **Windows guests**: shared folders and drag and drop go through the NAT gateway, so they need the
  Shared Network.
- **QEMU NAT DNS needs an IPv4 resolver among the Mac's first three.** libslirp forwards the guest's
  IPv4 DNS server (10.0.2.3) to the first IPv4 server `res_ninit`/`res_getservers` return, and those
  read at most three (`MAXNS`) from `/etc/resolv.conf`. When the network the Mac is on lists three
  IPv6 resolvers first (an IPv6-first ISP, seen 2026-10-21 on a wired adapter: Google's two IPv6
  servers and HiNet's), libslirp finds no IPv4 server, sends the query to 127.0.0.1:53 and the guest's
  lookups time out. Everything else keeps working: TCP and UDP by address, port forwards, the IPv6
  DNS server fec0::3 and any public resolver the guest asks directly. Guests that also take DNS from
  router advertisements (Windows, NetworkManager) know fec0::3 too, but Windows asks 10.0.2.3 first and
  falls back only after a timeout, so some programs still fail: in a Windows 11 guest on 2026-10-21,
  `Resolve-DnsName` succeeded while `curl.exe` and `Invoke-WebRequest` reported names that "could not
  be resolved" in two of four tries. Fixes: put an IPv4
  resolver in the first three on the Mac (System Settings › Network › the interface › DNS), give the
  guest a resolver itself, or run the VM on a named network (vmnet's DNS proxy uses mDNSResponder,
  like VZ NAT). Virtualization.framework guests are not affected.
