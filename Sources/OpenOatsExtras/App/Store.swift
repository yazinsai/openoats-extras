import SwiftUI

/// Every extra with its switch. Opens from Browse Extras… and on launch when no extra is on (the first launch shows the tour).
struct StoreView: View {
    @ObservedObject var host: App

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: logoImage(size: 30)).renderingMode(.template).foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(.black, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.white.opacity(0.15)))  // an edge in dark mode
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenOats Extras").font(.title2.bold())
                    Text("Little superpowers for your calls.").foregroundStyle(.secondary)
                }
            }
            .padding(.bottom, 18)
            ForEach(Array(host.extras.enumerated()), id: \.element.id) { index, extra in
                if index > 0 { Divider().padding(.leading, 52) }
                ExtraRow(host: host, extra: extra)
            }
            Text("Extras only run while OpenOats is recording.")
                .font(.caption).foregroundStyle(.tertiary)
                .padding(.top, 14)
        }
        .padding(.horizontal, 22)
        .padding(.top, 34)
        .padding(.bottom, 18)
        .frame(width: 420)
    }
}

/// An extra with its switch, in the store and on the tour's last page.
struct ExtraRow: View {
    @ObservedObject var host: App
    let extra: any Extra

    var body: some View {
        let on = host.isOn(extra)
        return HStack(spacing: 12) {
            Image(systemName: extra.symbol)
                .font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                .symbolEffect(.bounce, value: on)
                .frame(width: 40, height: 40)
                .background(Color(nsColor: extra.color).gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(extra.name).font(.headline)
                Text(extra.blurb)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let why = extra.unavailable { Text(why).font(.caption.weight(.semibold)) }
            }
            Spacer(minLength: 12)
            Toggle(extra.name, isOn: Binding(get: { on }, set: { host.set(extra, on: $0) }))
                .toggleStyle(.switch).labelsHidden().disabled(extra.unavailable != nil)
        }
        .padding(.vertical, 12)
        .opacity(extra.unavailable == nil ? 1 : 0.5)
    }
}

extension App {
    @objc func openStore() {
        if store == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: StoreView(host: self)))
            window.title = "OpenOats Extras"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.center()
            store = window
        }
        NSApp.activate(ignoringOtherApps: true)
        store?.makeKeyAndOrderFront(nil)
    }
}
