import ServiceManagement
import SwiftUI

/// The welcome tour: what Extras is, a page per extra, then the switches. Opens on first launch and from Welcome Tour….
struct TourView: View {
    @ObservedObject var host: App
    @State private var page = Int(ProcessInfo.processInfo.environment["OPENOATS_EXTRAS_TEST_TOUR_PAGE"] ?? "") ?? 0
    @State private var forward = true
    @State private var login = SMAppService.mainApp.status == .enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var last: Int { host.extras.count + 1 }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                content.id(page).transition(transition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            HStack {
                Button(page == 0 ? "Not Now" : "Back") { page == 0 ? close() : go(-1) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                HStack(spacing: 7) {
                    ForEach(0...last, id: \.self) { i in
                        Circle().fill(i == page ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary)).frame(width: 7, height: 7)
                    }
                }
                .accessibilityElement().accessibilityLabel("Page \(page + 1) of \(last + 1)")
                Spacer()
                Button(page == last ? "Done" : "Continue") { page == last ? close() : go(1) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
        }
        .frame(width: 560, height: 520)
    }

    var transition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                                              removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity))
    }

    func go(_ step: Int) {
        forward = step > 0
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.12)) { page += step }
    }

    func close() { host.tour?.close() }

    @ViewBuilder var content: some View {
        if page == 0 { welcome } else if page == last { picker } else { extraPage(host.extras[page - 1]) }
    }

    var welcome: some View {
        VStack(spacing: 18) {
            Image(nsImage: logoImage(size: 54)).renderingMode(.template).foregroundStyle(.white)
                .frame(width: 96, height: 96)
                .background(.black, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.15)))
                .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
            Text("Welcome to OpenOats Extras").font(.largeTitle.bold())
            VStack(spacing: 10) {
                Text("Extras are small add-ons that run beside OpenOats, from the menu bar.")
                Text("Each one starts when OpenOats starts recording and stops when the recording ends. You don't have to do a thing.")
                Text("Everything is off until you turn it on.").bold()
            }
            .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                ForEach(host.extras, id: \.id) { tile($0, size: 44) }
            }
            .padding(.top, 6)
        }
        .padding(.horizontal, 48)
        .padding(.top, 28)
    }

    func extraPage(_ extra: any Extra) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 18) {
                tile(extra, size: 80)
                VStack(alignment: .leading, spacing: 4) {
                    Text(extra.name).font(.largeTitle.bold())
                    Text(extra.blurb).font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 26)
            Text("During a call").font(.headline).padding(.bottom, 12)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(extra.steps.enumerated()), id: \.offset) { i, step in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("\(i + 1)").font(.callout.bold().monospacedDigit()).foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Color(nsColor: extra.color).gradient, in: Circle())
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 6 }
                        Text(step).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checklist").foregroundStyle(Color(nsColor: extra.color))
                Text("Needs: ").bold() + Text(extra.needs)
            }
            .font(.callout)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(.top, 26)
            if let why = extra.unavailable {
                Text("\(why), so it can't run on this Mac.").font(.callout.weight(.semibold)).foregroundStyle(.orange).padding(.top, 8)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 40)
        .padding(.top, 44)
    }

    var picker: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Pick your extras").font(.largeTitle.bold())
            Text("Turn on the ones you want. Change them any time with Browse Extras… in the menu bar.")
                .font(.title3).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4).padding(.bottom, 10)
            ForEach(Array(host.extras.enumerated()), id: \.element.id) { index, extra in
                if index > 0 { Divider().padding(.leading, 52) }
                ExtraRow(host: host, extra: extra)
            }
            Divider().padding(.vertical, 6)
            Toggle(isOn: Binding(get: { login }, set: { _ in
                host.toggleLogin()
                login = SMAppService.mainApp.status == .enabled
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open at Login").font(.headline)
                    Text("So your extras are ready whenever OpenOats records.").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .padding(.vertical, 6)
        }
        .padding(.horizontal, 40)
        .padding(.top, 40)
    }

    func tile(_ extra: any Extra, size: CGFloat) -> some View {
        Image(systemName: extra.symbol)
            .font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color(nsColor: extra.color).gradient, in: RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
            .shadow(color: Color(nsColor: extra.color).opacity(0.35), radius: size / 8, y: size / 16)
    }
}

extension App {
    @objc func openTour() {
        defaults.set(true, forKey: "tour.seen")
        if tour?.isVisible != true {  // a fresh window starts on the first page
            let window = NSWindow(contentViewController: NSHostingController(rootView: TourView(host: self)))
            window.title = "Welcome to OpenOats Extras"
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.center()
            tour = window
        }
        NSApp.activate(ignoringOtherApps: true)
        tour?.makeKeyAndOrderFront(nil)
    }
}
