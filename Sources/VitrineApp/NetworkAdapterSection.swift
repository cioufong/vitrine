import SwiftUI
import VitrineCore
import VitrineVZ

/// Configuration ▸ Hardware ▸ Network: what the VM's adapter is plugged into.
struct NetworkAdapterSection: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var controller: VirtualMachineController
    @State private var networks = VirtualNetworks.load()
    @State private var interfaces = BridgeInterfaces.list()
    @State private var fixedIP = ""
    @State private var helperBusy = false
    @State private var sites = ""
    /// Chosen, but its sites, file or server are still missing. Meanwhile the VM is offline.
    @State private var unfinished: Source?
    @State private var proxy = ProxyFields()

    private struct ProxyFields: Equatable {
        var server = "", username = "", password = "", dns = VMConfig.NetworkConfig.Gateway.SOCKS5.usualDNS

        init() {}
        init(_ p: VMConfig.NetworkConfig.Gateway.SOCKS5) {
            server = p.server
            username = p.username ?? ""
            dns = p.dns
        }
    }

    /// One Picker tag per choice: the mode plus, for named and bridged, which one.
    enum Source: Hashable {
        case nat, hostOnly, offline, allowedSites, vpn, proxy, none
        case network(String)
        case bridged(String)
    }

    private var config: VMConfig { controller.config }

    private var source: Source {
        switch config.network.mode {
        case .nat: return .nat
        case .hostOnly: return .hostOnly
        case .none: return .none
        case .gateway:
            switch config.network.gateway?.route {
            case .allowlist: return .allowedSites
            case .wireguard: return .vpn
            case .socks5: return .proxy
            case .offline, nil: return unfinished ?? .offline
            }
        case .network: return .network(config.network.networkName ?? "")
        case .bridged: return .bridged(config.network.bridgeInterface ?? "")
        }
    }

    var body: some View {
        Section("Network adapter") {
            Picker("Source", selection: Binding(get: { source }, set: apply)) {
                Text("Shared Network (NAT)").tag(Source.nat)
                Text("Host-Only (no internet)").tag(Source.hostOnly)
                if !networks.isEmpty {
                    Divider()
                    ForEach(networks) { n in
                        Text("Network: \(n.name)").tag(Source.network(n.name))
                    }
                }
                if case .network(let name) = source, !networks.contains(where: { $0.name == name }) {
                    Text("Network: \(name) (missing)").tag(source)
                }
                Divider()
                ForEach(interfaces) { i in
                    Text("Bridged: \(i.displayName) (\(i.bsdName))").tag(Source.bridged(i.bsdName))
                }
                if case .bridged(let name) = source, !interfaces.contains(where: { $0.bsdName == name }) {
                    Text("Bridged: \(name) (not available)").tag(source)
                }
                Divider()
                Text("VPN of its own (WireGuard)").tag(Source.vpn)
                Text("Proxy of its own (SOCKS5)").tag(Source.proxy)
                Text("Only allowed sites").tag(Source.allowedSites)
                Text("Offline").tag(Source.offline)
                Text("Disconnected").tag(Source.none)
            }
            caption
            if config.guestOS == .oldMac { Text(OldMacText.securityNote).font(.caption).foregroundStyle(.secondary) }
            LabeledContent("MAC address", value: config.network.macAddress).textSelection(.enabled)
            if let ip = controller.bundle.guestIPAddress(config) {
                LabeledContent("IP address", value: ip).textSelection(.enabled)
            }
        }
        .onAppear {
            networks = VirtualNetworks.load()
            interfaces = BridgeInterfaces.list()
            fixedIP = config.network.fixedIPv4 ?? ""
            sites = (config.network.gateway?.allow ?? []).joined(separator: "\n")
            proxy = config.network.gateway?.socks5.map(ProxyFields.init) ?? ProxyFields()
        }
        // Changed elsewhere, by vitrinectl for one: what the box shows is what gets saved. Sites that aren't saved yet stay.
        .onChange(of: config.network.gateway?.allow) { _, now in
            if let now { sites = now.joined(separator: "\n") }
        }
        if source == .vpn {
            Section("VPN") {
                if let tunnel = config.network.gateway?.wireguard {
                    LabeledContent("Server", value: tunnel.endpoint).textSelection(.enabled)
                    LabeledContent("DNS server", value: tunnel.dns.joined(separator: ", ")).textSelection(.enabled)
                }
                Button("Choose WireGuard File…", action: chooseTunnel)
            }
        }
        if source == .proxy {
            Section("Proxy") {
                TextField("Server", text: $proxy.server, prompt: Text(verbatim: "proxy.example.com:1080"))
                TextField("User name", text: $proxy.username, prompt: Text("Optional"))
                SecureField("Password", text: $proxy.password, prompt: needsPassword ? nil : Text("Unchanged"))
                    .disabled(proxy.username.isEmpty)
                TextField("DNS server", text: $proxy.dns)
                HStack {
                    Text("Names are looked up by this DNS server, through the proxy.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save", action: saveProxy)
                        .disabled(proxy.server.isEmpty || !proxy.username.isEmpty && needsPassword && proxy.password.isEmpty
                                  || !needsPassword && proxy.password.isEmpty && savedProxy == proxy)
                }
            }
        }
        if source == .allowedSites || takesSites {
            Section("Allowed sites") {
                TextEditor(text: $sites).font(.system(.body, design: .monospaced)).frame(minHeight: 90)
                    .accessibilityLabel(Text("Allowed sites"))
                HStack {
                    Text(takesSites
                         ? "Leave this empty for every site. Or one on each line: example.com for that name, *.example.com for every name below it."
                         : "One on each line: example.com for that name, *.example.com for every name below it.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Save", action: saveSites)
                        .disabled(VMConfig.NetworkConfig.Gateway.sites(in: sites) == config.network.gateway?.allow ?? [])
                }
            }
        }
        if case .network(let name) = source, let net = networks.first(where: { $0.name == name }), net.dhcp {
            Section("Address") {
                LabeledContent("Fixed IP address") {
                    TextField("Automatic (DHCP)", text: $fixedIP, prompt: Text("Automatic (DHCP)"))
                        .labelsHidden().multilineTextAlignment(.trailing)
                        .onSubmit(saveFixedIP)
                }
                Text(net.subnet.map { String(localized: "Reserved for this VM by the network's DHCP server; pick an address in \($0) other than \(IPv4Subnet(cidr: $0)?.hostAddress ?? "") (the Mac).") }
                     ?? String(localized: "Give the network a subnet in Settings ▸ Networks to reserve fixed addresses."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var caption: some View {
        switch source {
        case .hostOnly:
            note(config.effectiveBackend == .vz
                 ? "The VM reaches this Mac and other host-only VMs, but not the internet. Needs macOS 26 or later."
                 : "The VM can't open connections to the Mac or the internet; forwarded ports and shared folders still work.")
        case .network(let name):
            let net = networks.first { $0.name == name }
            note(net == nil
                 ? "This network no longer exists. Choose another one or create it in Settings ▸ Networks."
                 : net!.kind == .shared
                 ? "The VM reaches the other VMs on “\(name)”, this Mac and the internet. Needs macOS 26 or later."
                 : "The VM reaches the other VMs on “\(name)” and this Mac, but not the internet. Needs macOS 26 or later.")
            windowsSharesNote
        case .offline:
            note(config.supportsAgent
                 ? "The VM reaches nothing: not the internet, not this Mac, not other VMs. Commands and files still go through the guest agent."
                 : "The VM reaches nothing: not the internet, not this Mac, not other VMs.")
            windowsSharesNote
        case .allowedSites:
            note(config.network.gateway?.route == .allowlist
                 ? "The VM reaches only the sites listed below, never this Mac or your local network. If its gateway stops, the VM is offline."
                 : "The VM is offline until you save at least one site.")
            windowsSharesNote
        case .vpn:
            note(config.network.gateway?.route == .wireguard
                 ? "Everything the VM sends goes through this VPN, DNS too. If the VPN or the gateway stops, the VM is offline; it never uses this Mac's connection instead."
                 : "The VM is offline until you choose the VPN's WireGuard file (.conf).")
            windowsSharesNote
        case .proxy:
            note(config.network.gateway?.route == .socks5
                 ? "Everything the VM sends goes through this proxy, DNS too. Only TCP works. If the proxy or the gateway stops, the VM is offline; it never uses this Mac's connection instead."
                 : "The VM is offline until you save the proxy's address.")
            windowsSharesNote
        case .bridged(let name):
            if Entitlement.vmNetworking.isGranted || BridgeSockets.socket(for: name) != nil {
                note("The VM joins the network \(name) is on and gets its own address from that network's router, like another computer.")
            } else {
                note("Bridging needs Vitrine's bridge helper, which asks for an administrator's password once.")
                HStack {
                    Button("Install Bridge Helper…", action: installHelper).disabled(helperBusy)
                    if helperBusy { ProgressView().controlSize(.small) }
                }
            }
            windowsSharesNote
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var windowsSharesNote: some View {
        if config.guestOS == .windows {
            note("Shared folders and drag and drop for Windows need the Shared Network (NAT).")
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func apply(_ s: Source) {
        let named = VMConfig.NetworkConfig.Gateway.sites(in: sites)
        let before = config.network.gateway?.route
        do {
            try controller.updateConfig { c in
                switch s {
                case .nat: c.network.mode = .nat
                case .hostOnly: c.network.mode = .hostOnly
                case .none: c.network.mode = .none
                case .offline: c.network.mode = .gateway; c.network.gateway = .init(route: .offline)
                case .vpn, .proxy:
                    c.network.mode = .gateway
                    if c.network.gateway?.route != (s == .vpn ? .wireguard : .socks5) { c.network.gateway = .init(route: .offline) }
                case .allowedSites:
                    c.network.mode = .gateway
                    c.network.gateway = named.isEmpty ? .init(route: .offline) : .init(route: .allowlist, allow: named)
                case .network(let name): c.network.mode = .network; c.network.networkName = name
                case .bridged(let name): c.network.mode = .bridged; c.network.bridgeInterface = name
                }
            }
            if [.wireguard, .socks5].contains(before), config.network.gateway?.route != before { GatewaySecrets.forget(config.id) }
            unfinished = [.allowedSites, .vpn, .proxy].contains(s) ? s : nil
        } catch { model.report(error) }
    }

    private func saveSites() {
        let named = VMConfig.NetworkConfig.Gateway.sites(in: sites)
        do {
            try controller.updateConfig {
                if takesSites {
                    $0.network.gateway?.allow = named.isEmpty ? nil : named
                } else {
                    $0.network.gateway = named.isEmpty ? .init(route: .offline) : .init(route: .allowlist, allow: named)
                }
            }
            if !takesSites { unfinished = .allowedSites }
            sites = named.joined(separator: "\n")
        } catch { model.report(error) }
    }

    /// A VPN or proxy that is set up can be limited to some sites.
    private var takesSites: Bool {
        config.network.mode == .gateway && [.wireguard, .socks5].contains(config.network.gateway?.route)
    }

    /// The box of allowed sites appears with what was typed before, so that is what must hold.
    private var allowedByBox: [String]? {
        let named = VMConfig.NetworkConfig.Gateway.sites(in: sites)
        return named.isEmpty ? nil : named
    }

    private var savedProxy: ProxyFields? { config.network.gateway?.socks5.map(ProxyFields.init) }

    /// The password in the keychain is for one user at one server.
    private var needsPassword: Bool {
        savedProxy.map { $0.username.isEmpty || $0.username != proxy.username || $0.server != proxy.server } ?? true
    }

    private func chooseTunnel() {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose the WireGuard file (.conf) from your VPN service.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = try WireGuardFile.read(url)
            try save(.init(wireguard: file.tunnel, allow: allowedByBox), secret: file.secret)
        } catch { model.report(error) }
    }

    private func saveProxy() {
        let server = proxy.server.trimmingCharacters(in: .whitespaces)
        let to = VMConfig.NetworkConfig.Gateway.SOCKS5(server: server, username: proxy.username.isEmpty ? nil : proxy.username,
                                                       dns: proxy.dns.trimmingCharacters(in: .whitespaces))
        do {
            let secret: GatewaySecret? = proxy.username.isEmpty ? nil
                : proxy.password.isEmpty ? try GatewaySecrets.secret(for: config) : GatewaySecret(password: proxy.password)
            try save(.init(socks5: to, allow: allowedByBox), secret: secret)
            proxy = ProxyFields(to)
        } catch { model.report(error) }
    }

    private func save(_ gateway: VMConfig.NetworkConfig.Gateway, secret: GatewaySecret?) throws {
        var next = config
        next.network.gateway = gateway
        try GatewaySecrets.keep(secret, for: next) {
            try controller.updateConfig { $0.network.gateway = gateway }
        }
    }

    private func saveFixedIP() {
        var c = config
        let t = fixedIP.trimmingCharacters(in: .whitespaces)
        c.network.fixedIPv4 = t.isEmpty ? nil : t
        if let ip = c.network.fixedIPv4, let cidr = networks.first(where: { $0.name == c.network.networkName })?.subnet,
           let subnet = IPv4Subnet(cidr: cidr), !(subnet.contains(ip) && IPv4Subnet.parse(ip).map(subnet.assignableRange.contains) == true) {
            model.report(VitrineError.invalidConfig("\(ip) is not a free address in \(cidr)"))
            fixedIP = config.network.fixedIPv4 ?? ""
            return
        }
        do { try controller.updateConfig { $0.network.fixedIPv4 = c.network.fixedIPv4 } } catch {
            model.report(error)
            fixedIP = config.network.fixedIPv4 ?? ""
        }
    }

    private func installHelper() {
        helperBusy = true
        Task.detached {
            let failure: Error?
            do { try BridgeHelper.install(); failure = nil } catch { failure = error }
            await MainActor.run {
                helperBusy = false
                if let failure, failure.localizedDescription != "cancelled" { model.report(failure) }
                interfaces = BridgeInterfaces.list()
            }
        }
    }
}
