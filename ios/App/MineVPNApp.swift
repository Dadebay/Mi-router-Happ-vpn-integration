import NetworkExtension
import SwiftUI

@main
struct MineVPNApp: App {
    @StateObject private var vpn = VpnModel()

    var body: some Scene {
        WindowGroup { HomeView(vpn: vpn).preferredColorScheme(.dark) }
    }
}

private extension Color {
    static let page = Color(red: 13 / 255, green: 17 / 255, blue: 28 / 255)
    static let card = Color(red: 23 / 255, green: 29 / 255, blue: 44 / 255)
    static let line = Color(red: 36 / 255, green: 44 / 255, blue: 64 / 255)
    static let muted = Color(red: 134 / 255, green: 145 / 255, blue: 168 / 255)
    static let brand = Color(red: 84 / 255, green: 120 / 255, blue: 1)
    static let on = Color(red: 46 / 255, green: 210 / 255, blue: 140 / 255)
    static let bad = Color(red: 240 / 255, green: 96 / 255, blue: 96 / 255)
    static let pending = Color(red: 240 / 255, green: 180 / 255, blue: 60 / 255)
}

struct HomeView: View {
    @ObservedObject var vpn: VpnModel
    @State private var adding = false
    @State private var clearing = false

    private var color: Color {
        switch vpn.status {
        case .connected: .on
        case .connecting, .reasserting, .disconnecting: .pending
        default: .brand
        }
    }

    private var statusKey: LocalizedStringKey {
        switch vpn.status {
        case .connected: "on"
        case .connecting, .reasserting: "connecting"
        case .disconnecting: "disconnecting"
        default: "off"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 8) {
                    power.padding(.vertical, 24)
                    Text(statusKey).font(.title2.bold()).foregroundStyle(vpn.status == .connected ? Color.on : .white)
                    Group {
                        if vpn.selected.isEmpty { Text("auto") } else { Text(verbatim: vpn.selected) }
                    }
                    .font(.subheadline).foregroundStyle(Color.muted)
                    if !vpn.stats.isEmpty {
                        Text(verbatim: vpn.stats).font(.subheadline.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(Color.card, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.line))
                    }
                    if !vpn.message.isEmpty {
                        Text(verbatim: vpn.message).font(.footnote).foregroundStyle(Color.pending)
                            .multilineTextAlignment(.center)
                    }
                    HStack {
                        Text("servers").font(.headline)
                        Spacer()
                        Button("ping", systemImage: "arrow.clockwise") { vpn.ping() }.disabled(vpn.pinging)
                            .padding(.trailing, 10)
                        Button("addServer", systemImage: "plus") { adding = true }
                    }
                    .padding(.top, 20)
                    LazyVStack(spacing: 8) {
                        row(Text("auto"), badge: "AUTO", tag: "", delay: vpn.delays.values.filter { $0 >= 0 }.min())
                        ForEach(vpn.sorted.map { (tag: $0.tag, type: $0["type"] as? String ?? "") }, id: \.tag) {
                            row(Text(verbatim: $0.tag), badge: badge($0.type), tag: $0.tag, delay: vpn.delays[$0.tag])
                        }
                    }
                    if !vpn.profiles.isEmpty {
                        Button("clear", role: .destructive) { clearing = true }.padding(.top, 12)
                    }
                }
                .padding(.horizontal, 18).padding(.bottom, 32)
            }
            .background(Color.page)
            .navigationTitle(Text(verbatim: "Mine VPN"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(.brand)
        .sheet(isPresented: $adding) { AddView(vpn: vpn) }
        .confirmationDialog("clear", isPresented: $clearing) {
            Button("clear", role: .destructive) { vpn.clear() }
        }
    }

    private var power: some View {
        Button { vpn.toggle() } label: {
            Image(systemName: "power").font(.system(size: 56, weight: .semibold))
                .foregroundStyle(vpn.status == .disconnected || vpn.status == .invalid ? color : .white)
                .frame(width: 140, height: 140)
                .background(vpn.status == .connected ? color : .card, in: Circle())
                .overlay(Circle().stroke(color, lineWidth: 3))
                .padding(22).background(color.opacity(0.16), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(vpn.status == .connected ? Text("disconnect") : Text("connect"))
        .accessibilityIdentifier("power")
    }

    private func row(_ title: Text, badge: String, tag: String, delay: Int?) -> some View {
        let active = vpn.selected == tag
        return Button { vpn.choose(tag) } label: {
            HStack(spacing: 12) {
                Text(verbatim: badge).font(.caption2.bold()).foregroundStyle(active ? .white : Color.muted)
                    .frame(width: 50).padding(.vertical, 4)
                    .background(active ? Color.brand : .line, in: RoundedRectangle(cornerRadius: 8))
                title.lineLimit(1).fontWeight(active ? .semibold : .regular).foregroundStyle(.white)
                Spacer(minLength: 0)
                delayLabel(delay).font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            .padding(14)
            .background(Color.card, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(active ? Color.brand : .line))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func delayLabel(_ delay: Int?) -> Text {
        guard let delay else { return Text(verbatim: vpn.pinging ? "…" : "").foregroundColor(.muted) }
        if delay < 0 { return Text("timeout").foregroundColor(.bad) }
        return Text(verbatim: "\(delay) ms").foregroundColor(delay < 300 ? .on : delay < 800 ? .pending : .bad)
    }

    private func badge(_ type: String) -> String {
        ["hysteria2": "HY2", "shadowsocks": "SS"][type] ?? type.uppercased()
    }
}

private struct AddView: View {
    @ObservedObject var vpn: VpnModel
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("pasteHint", text: $input, axis: .vertical).lineLimit(4...10)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    PasteButton(payloadType: String.self) { input = $0.joined(separator: "\n") }
                } footer: {
                    if !vpn.message.isEmpty { Text(verbatim: vpn.message).foregroundStyle(Color.pending) }
                }
                Section {
                    Text(verbatim: "HWID: \(VpnModel.hwid)").font(.footnote.monospaced()).textSelection(.enabled)
                } footer: { Text("hwidHint") }
            }
            .navigationTitle("addServer").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if vpn.busy { ProgressView() } else { Button("add") { vpn.add(input) { dismiss() } } }
                }
            }
        }
        .onAppear { vpn.message = "" }
    }
}
