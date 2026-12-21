import SwiftUI

/// The owner's answer to a `poki://` link that would change the relay, the pairing file, or AGY Bridge
/// (`AppModel.linkAsk`). Mounted on both the root view and the Settings full-screen cover so links
/// opened from Camera or Safari never get dropped behind a presented sheet.
struct LinkAskAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    /// False while another presentation of this alert is the one in front.
    var active = true

    private var nonAgyAsk: AppModel.LinkAsk? {
        guard active, let ask = model.linkAsk else { return nil }
        if case .agyBridge = ask.kind { return nil }
        return ask
    }

    private var agyAsk: (ask: AppModel.LinkAsk, link: AgyBridgeLink)? {
        guard active, let ask = model.linkAsk, case .agyBridge(let link) = ask.kind else { return nil }
        return (ask, link)
    }

    private var title: String {
        guard let ask = nonAgyAsk else { return "" }
        if case .relay = ask.kind { return AppLocalization.text("Use This Relay?") }
        return AppLocalization.text("Use This Pairing File?")
    }

    func body(content: Content) -> some View {
        // Each answer names the request the alert shows (`AppModel.answerLink(_:to:)`).
        content
            .alert(title, isPresented: Binding(get: { nonAgyAsk != nil }, set: { if !$0, let id = nonAgyAsk?.id { model.answerLink(false, to: id) } }), presenting: nonAgyAsk) { ask in
                Button("Don’t Allow", role: .cancel) { model.answerLink(false, to: ask.id) }
                Button("Allow") { model.answerLink(true, to: ask.id) }
            } message: { ask in
                switch ask.kind {
                case .relay:
                    Text("A link asks Poki to connect through \(ask.host). Whoever runs that relay can see your screen and act on this iPhone through Poki. Allow it only if you set up this relay yourself.")
                case .pairingData:
                    Text("A link carries a pairing file for Poki. It replaces the pairing this iPhone has now, and automation stops if the file is wrong. Allow it only if you made it yourself in Poki Setup.")
                case .pairingURL:
                    Text("A link asks Poki to fetch a pairing file from \(ask.host). It replaces the pairing this iPhone has now, and automation stops if the file is wrong. Allow it only if you made it yourself in Poki Setup.")
                case .agyBridge:
                    EmptyView()
                }
            }
            // Render AGY Bridge confirmation as a SwiftUI overlay card rather than UIAlertController so
            // cold launches, welcome overlays, and Settings full-screen covers can never swallow it.
            .overlay {
                if let pending = agyAsk {
                    ZStack {
                        Color.black.opacity(0.45)
                            .ignoresSafeArea()
                            .onTapGesture { model.answerLink(false, to: pending.ask.id) }
                        VStack(alignment: .leading, spacing: 14) {
                            Label("Connect AGY Bridge?", systemImage: "link.badge.plus")
                                .font(.allo(.headline))
                            Text("A link asks Poki to connect to AGY Bridge at \(pending.ask.host) (model \(pending.link.model)) and use it for chat. Allow it only if you started this bridge on your own Mac.")
                                .font(.allo(.subheadline))
                                .foregroundStyle(Color(.secondaryLabel))
                            HStack(spacing: 12) {
                                Button("Don’t Allow", role: .cancel) {
                                    model.answerLink(false, to: pending.ask.id)
                                }
                                .buttonStyle(.bordered)
                                .frame(maxWidth: .infinity)
                                Button("Allow") {
                                    model.answerLink(true, to: pending.ask.id)
                                }
                                .buttonStyle(.borderedProminent)
                                .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(20)
                        .frame(maxWidth: 340)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
                        .padding(.horizontal, 24)
                    }
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .top) {
                if active, let banner = model.agyBridgeBanner {
                    Label(banner.message, systemImage: banner.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.allo(.subheadline))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(banner.succeeded ? .systemGreen : .systemRed), in: Capsule())
                        .shadow(color: .black.opacity(0.2), radius: 8, y: 4)
                        .padding(.top, 12)
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: agyAsk?.ask.id)
            .animation(.spring(duration: 0.28, bounce: 0.1), value: model.agyBridgeBanner)
    }
}
