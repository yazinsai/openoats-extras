import SwiftUI

/// Every extra with its switch. Opens from Browse Extras… and on launch when no extra is on.
struct StoreView: View {
    @ObservedObject var host: App

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(nsImage: logoImage(size: 36)).renderingMode(.template)
                Text("Extras that run alongside OpenOats. Turn on the ones you want.")
            }
            ForEach(host.extras, id: \.id) { extra in
                GroupBox {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: extra.symbol).font(.title2).frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(extra.name).font(.headline)
                            Text(extra.blurb).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            if let why = extra.unavailable { Text(why).font(.callout.weight(.medium)) }
                        }
                        Spacer(minLength: 8)
                        Toggle(extra.name, isOn: Binding(get: { host.isOn(extra) }, set: { host.set(extra, on: $0) }))
                            .toggleStyle(.switch).labelsHidden().disabled(extra.unavailable != nil)
                    }
                    .padding(4)
                }
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

extension App {
    @objc func openStore() {
        if store == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: StoreView(host: self)))
            window.title = "OpenOats Extras"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            store = window
        }
        NSApp.activate(ignoringOtherApps: true)
        store?.makeKeyAndOrderFront(nil)
    }
}
