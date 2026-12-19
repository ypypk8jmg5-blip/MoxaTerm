import SwiftUI

/// 포트 포워딩 실행 관리
@MainActor
final class TunnelManager: ObservableObject {
    @Published private(set) var states: [UUID: PortForwarder.State] = [:]
    private var forwarders: [UUID: PortForwarder] = [:]

    func isRunning(_ id: UUID) -> Bool {
        switch states[id] {
        case .starting, .running: return true
        default: return false
        }
    }

    var runningCount: Int { states.values.filter { if case .running = $0 { return true } else { return false } }.count }

    func start(_ tunnel: Tunnel, profile: SessionProfile) {
        guard !isRunning(tunnel.id) else { return }
        let f = PortForwarder(config: profile.connectConfig,
                              interaction: PromptCenter.interaction(for: profile.id, persist: true),
                              localPort: tunnel.localPort, remoteHost: tunnel.remoteHost, remotePort: tunnel.remotePort)
        f.onState = { [weak self] s in
            self?.states[tunnel.id] = s
            switch s {
            case .running(let n) where n == 0: announce("터널 \(tunnel.name.isEmpty ? String(tunnel.localPort) : tunnel.name) 열림")
            case .failed(let m): announce("터널 실패: \(m)")
            default: break
            }
        }
        forwarders[tunnel.id] = f
        states[tunnel.id] = .starting
        let requireTouchID = AppSettings.shared.requireTouchID
        DispatchQueue.global().async {
            PromptCenter.loadStoredSecrets(for: profile, requireTouchID: requireTouchID)
            f.start()
        }
    }

    func stop(_ id: UUID) {
        forwarders[id]?.stop()
        forwarders[id] = nil
        states[id] = .stopped
    }

    func stopAll() {
        forwarders.keys.forEach(stop)
    }
}

struct TunnelListView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var tunnels: TunnelManager
    @EnvironmentObject var workspace: Workspace

    private var withTunnels: [SessionProfile] { store.profiles.filter { !$0.tunnels.isEmpty } }

    var body: some View {
        VStack(spacing: 0) {
            if withTunnels.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 36)).foregroundStyle(.secondary)
                    Text("포트 포워딩 터널이 없습니다.")
                        .foregroundStyle(.secondary)
                    Text("세션 편집 창의 ‘포트 포워딩’에서 추가하면\n여기서 켜고 끌 수 있습니다.")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List {
                    ForEach(withTunnels) { p in
                        Section {
                            ForEach(p.tunnels) { t in
                                TunnelRow(tunnel: t, profile: p)
                            }
                        } header: {
                            HStack {
                                Text(p.displayName)
                                Spacer()
                                Button("편집") { workspace.editingProfile = p }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
            Divider()
            HStack {
                Text("실행 중 \(tunnels.runningCount)개").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if tunnels.runningCount > 0 {
                    Button("모두 끄기") { tunnels.stopAll() }.controlSize(.small)
                }
            }
            .padding(8)
        }
    }
}

struct TunnelRow: View {
    let tunnel: Tunnel
    let profile: SessionProfile
    @EnvironmentObject var tunnels: TunnelManager

    var body: some View {
        let running = tunnels.isRunning(tunnel.id)
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(tunnel.name.isEmpty ? "포트 \(tunnel.localPort)" : tunnel.name)
                Text(tunnel.summary).font(.caption.monospaced()).foregroundStyle(.secondary)
                Text(statusText).font(.caption2).foregroundStyle(statusColor)
            }
            Spacer()
            Toggle("", isOn: Binding(get: { running }, set: { on in
                if on { tunnels.start(tunnel, profile: profile) } else { tunnels.stop(tunnel.id) }
            }))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("\(tunnel.name.isEmpty ? "포트 \(tunnel.localPort)" : tunnel.name) 터널 켜기")
        }
        .contextMenu {
            Button("localhost:\(tunnel.localPort) 주소 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("localhost:\(tunnel.localPort)", forType: .string)
            }
            if [80, 443, 8080, 3000, 8000, 8443, 9000].contains(tunnel.remotePort) {
                Button("브라우저로 열기") {
                    let scheme = [443, 8443].contains(tunnel.remotePort) ? "https" : "http"
                    if let u = URL(string: "\(scheme)://localhost:\(tunnel.localPort)") { NSWorkspace.shared.open(u) }
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        switch tunnels.states[tunnel.id] {
        case .starting: return "연결 중…"
        case .running(let n): return n == 0 ? "켜짐" : "켜짐 · 사용 중 \(n)개"
        case .failed(let m): return "실패: \(m)"
        case .stopped, .none: return "꺼짐"
        }
    }

    private var statusColor: Color {
        switch tunnels.states[tunnel.id] {
        case .running: return .green
        case .failed: return .red
        default: return .secondary
        }
    }
}
