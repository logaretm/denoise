import AppKit
import SwiftUI

// MARK: - Shared building blocks

enum Pane: String, CaseIterable, Identifiable {
    case general, test, driver
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .test: return "Test"
        case .driver: return "Driver"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .test: return "waveform"
        case .driver: return "puzzlepiece.extension.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: return .gray
        case .test: return .orange
        case .driver: return .blue
        }
    }
}

enum SidebarItem: Hashable {
    case pane(Pane)
    case profile(UUID)

    var storageKey: String {
        switch self {
        case .pane(let p): return p.rawValue
        case .profile(let id): return "profile:" + id.uuidString
        }
    }

    init?(storageKey: String) {
        if storageKey.hasPrefix("profile:"), let id = UUID(uuidString: String(storageKey.dropFirst(8))) {
            self = .profile(id)
        } else if let p = Pane(rawValue: storageKey) {
            self = .pane(p)
        } else {
            return nil
        }
    }
}

final class UIState: ObservableObject {
    static let shared = UIState()
    /// The effect card being dragged (set when a drag starts), to show where it will land.
    var draggingEffect: UUID?
    @Published var selection: SidebarItem? = SidebarItem(storageKey: UserDefaults.standard.string(forKey: "pane") ?? "") ?? .pane(.general) {
        didSet { UserDefaults.standard.set(selection?.storageKey, forKey: "pane") }
    }

    @MainActor func title(model: AppModel) -> String {
        switch selection ?? .pane(.general) {
        case .pane(let p): return p.title
        case .profile(let id): return model.profile(id)?.name ?? "General"
        }
    }
}

/// A colored rounded-square icon, like System Settings.
struct SettingsIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).fill(color.gradient))
            .overlay(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
    }
}

struct AppIconView: View {
    var size: CGFloat
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
    }
}

/// Title + secondary subtitle, the standard settings row label.
struct RowLabel: View {
    let title: String
    var subtitle: String?

    init(_ title: String, _ subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let subtitle {
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension AppModel {
    var statusTitle: String {
        if driverState == .notInstalled || driverState == .notBundled { return "Needs setup" }
        if starting { return "Starting…" }
        return enabled ? "On" : "Off"
    }

    var runningBinding: Binding<Bool> {
        Binding(get: { self.enabled }, set: { self.setEnabled($0) })
    }
}

// MARK: - Meters

@MainActor
final class MeterModel: ObservableObject {
    static let shared = MeterModel()

    @Published var inLevel: Float = 0
    @Published var outLevel: Float = 0
    @Published var bufferMs: Float = 0
    @Published var driftPPM: Float = 0
    @Published var underruns = 0
    /// Rolling level history (0...1, newest last) for the live waveform.
    @Published private(set) var inHistory = [Float](repeating: 0, count: MeterModel.historyLength)
    @Published private(set) var outHistory = [Float](repeating: 0, count: MeterModel.historyLength)
    /// Output peak of each effect in the running chain (linear, with a falling hold).
    @Published private(set) var effectLevels: [Float] = []
    static let historyLength = 150
    private var timer: Timer?

    private init() {
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24, repeats: true) { _ in
            MainActor.assumeIsolated { MeterModel.shared.tick() }
        }
    }

    private func tick() {
        let p = AppModel.shared.pipeline
        let i = p.inputPeak.value; p.inputPeak.value = 0
        let o = p.outputPeak.value; p.outputPeak.value = 0
        func norm(_ v: Float) -> Float { max(0, min(1, (20 * log10(max(v, 1e-5)) + 66) / 60)) }
        inHistory.removeFirst(); inHistory.append(norm(i))
        outHistory.removeFirst(); outHistory.append(norm(o))
        let newIn = max(i, inLevel * 0.82), newOut = max(o, outLevel * 0.82)
        if abs(newIn - inLevel) > 1e-4 { inLevel = newIn }
        if abs(newOut - outLevel) > 1e-4 { outLevel = newOut }
        let peaks = p.takeEffectPeaks()
        let levels = peaks.enumerated().map { i, v in max(v, (i < effectLevels.count ? effectLevels[i] : 0) * 0.82) }
        if levels.count != effectLevels.count || zip(levels, effectLevels).contains(where: { abs($0 - $1) > 1e-4 }) {
            effectLevels = levels
        }
        bufferMs = p.bufferedMs.value
        driftPPM = p.correctionPPM.value
        let u = p.underruns.load(ordering: .relaxed)
        if u != underruns { underruns = u }
    }
}

/// Slim output meter on an effect card: −60…0 dBFS, mint → orange (−6) → red (−1).
struct CardMeter: View {
    let index: Int?
    @ObservedObject private var meters = MeterModel.shared

    var body: some View {
        let v = index.flatMap { $0 < meters.effectLevels.count ? meters.effectLevels[$0] : nil } ?? 0
        let db = 20 * log10(max(v, 1e-6))
        let fill = CGFloat(max(0, min(1, (db + 60) / 60)))
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(db > -1 ? Color.red : db > -6 ? Color.orange : mint)
                    .frame(width: g.size.width * fill)
            }
        }
        .frame(height: 4)
        .help(index == nil ? "Level (when this profile is active)" : "Output level")
    }
}

struct LevelMeter: View {
    let level: Float
    var segments = 24

    var body: some View {
        let db = 20 * log10(max(level, 1e-5))
        let lit = Int((max(0, min(1, (db + 60) / 60)) * Float(segments)).rounded())
        HStack(spacing: 2) {
            ForEach(0..<segments, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(i < lit ? color(for: i) : Color.primary.opacity(0.08))
            }
        }
        .frame(height: 8)
        .animation(.linear(duration: 0.05), value: lit)
    }

    private func color(for i: Int) -> Color {
        let f = Double(i) / Double(segments)
        return f > 0.9 ? .red : f > 0.75 ? .yellow : .green
    }
}

struct MetersStack: View {
    @ObservedObject var meters = MeterModel.shared

    var body: some View {
        VStack(spacing: 6) {
            meterRow("In", meters.inLevel)
            meterRow("Out", meters.outLevel)
        }
    }

    private func meterRow(_ label: String, _ level: Float) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption.weight(.medium)).foregroundStyle(.secondary).frame(width: 24, alignment: .leading)
            LevelMeter(level: level)
        }
    }
}

/// Live/processed audio. A deeper shade in light mode: the bright one washes out on white.
let mint = Color(nsColor: NSColor(name: "VoxatMint") { ap in
    ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(red: 0.36, green: 0.95, blue: 0.80, alpha: 1)
        : NSColor(red: 0.12, green: 0.74, blue: 0.58, alpha: 1)
})

/// The raw mic in waveforms: faint grey, a bit stronger on light backgrounds.
let rawWave = Color(nsColor: NSColor(name: "VoxatRawWave") { ap in
    ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor.white.withAlphaComponent(0.13)
        : NSColor.black.withAlphaComponent(0.2)
})

/// Scrolling mirrored level bars: raw mic (grey) behind the processed output (mint).
struct LiveWaveform: View {
    @ObservedObject var meters = MeterModel.shared
    var active: Bool

    var body: some View {
        Canvas { ctx, size in
            let n = meters.inHistory.count
            let step = size.width / CGFloat(n)
            let barW = max(1.5, step * 0.55)
            let mid = size.height / 2
            for i in 0..<n {
                let x = CGFloat(i) * step + (step - barW) / 2
                let hin = max(1.5, CGFloat(meters.inHistory[i]) * size.height * 0.92)
                let hout = max(1.5, CGFloat(meters.outHistory[i]) * size.height * 0.92)
                ctx.fill(Path(roundedRect: CGRect(x: x, y: mid - hin / 2, width: barW, height: hin), cornerRadius: barW / 2),
                         with: .color(rawWave))
                ctx.fill(Path(roundedRect: CGRect(x: x, y: mid - hout / 2, width: barW, height: hout), cornerRadius: barW / 2),
                         with: .color(mint.opacity(active ? 0.95 : 0.3)))
            }
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.18),
                                     .init(color: .black, location: 1)], startPoint: .leading, endPoint: .trailing))
        .accessibilityLabel("Live microphone level")
    }
}

struct WaveformLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            legendItem(.primary.opacity(0.3), "Microphone")
            legendItem(mint, "Voxat Mic")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func legendItem(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
        }
    }
}

// MARK: - Main window

struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var ui = UIState.shared

    var body: some View {
        List(selection: Binding(get: { ui.selection }, set: { item in
            ui.selection = item
            // Viewing a profile = using it, so the waveform always shows the profile on screen.
            if case .profile(let id)? = item { model.activateProfile(id) }
        })) {
            SidebarStatus()
                .padding(.vertical, 6)
                .selectionDisabled()
            Section {
                row(.general)
                row(.test)
            }
            Section("Profiles") {
                ForEach(model.profiles) { profile in
                    ProfileSidebarRow(profile: profile)
                        .tag(SidebarItem.profile(profile.id))
                        .contextMenu { ProfileActions(profileID: profile.id) }
                }
                Button {
                    ui.selection = .profile(model.createProfile())
                } label: {
                    Label("New Profile", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .selectionDisabled()
            }
            Section {
                row(.driver)
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ pane: Pane) -> some View {
        Label {
            Text(pane.title)
        } icon: {
            SettingsIcon(symbol: pane.symbol, color: pane.color)
        }
        .tag(SidebarItem.pane(pane))
    }
}

struct ProfileSidebarRow: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile

    var body: some View {
        Label {
            HStack(spacing: 6) {
                Text(profile.name).lineLimit(1)
                Spacer(minLength: 4)
                if model.switchingTo == profile.id {
                    ProgressView().controlSize(.mini)
                } else if model.isActive(profile.id) {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                        .help("Active profile")
                }
            }
        } icon: {
            SettingsIcon(symbol: profile.icon, color: profile.color.color)
        }
    }
}

/// Makes an effect card draggable (for reordering), only when there's something to reorder.
struct CardDrag: ViewModifier {
    let cfg: EffectConfig
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag {
                UIState.shared.draggingEffect = cfg.id
                return NSItemProvider(object: cfg.id.uuidString as NSString)
            } preview: {
                HStack(spacing: 8) {
                    SettingsIcon(symbol: BuiltIn.symbol(name: cfg.name, maker: cfg.maker), color: .teal, size: 22)
                    Text(cfg.name).font(.callout.weight(.semibold))
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
            }
        } else {
            content
        }
    }
}

/// The big profile icon: click to choose its symbol and color.
struct ProfileIconButton: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile
    @StateObject private var popover = PopoverState()
    @StateObject private var hover = HoverState()

    var body: some View {
        Button { popover.shown.toggle() } label: {
            SettingsIcon(symbol: profile.icon, color: profile.color.color, size: 44)
                .overlay(alignment: .bottomTrailing) {
                    if hover.hovering {
                        Image(systemName: "pencil.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.white, Color.accentColor)
                            .offset(x: 4, y: 4)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { hover.hovering = $0 }
        .help("Change icon and color")
        .popover(isPresented: $popover.shown, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 6), spacing: 6) {
                    ForEach(Profile.symbols, id: \.self) { sym in
                        let selected = profile.icon == sym
                        Button { model.setSymbol(profile.id, sym) } label: {
                            Image(systemName: sym)
                                .font(.system(size: 14, weight: .medium))
                                .frame(width: 32, height: 32)
                                .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.8))
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selected ? AnyShapeStyle(profile.color.color.gradient) : AnyShapeStyle(Color.primary.opacity(0.06))))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    ForEach(ProfileColor.allCases) { c in
                        Button { model.setColor(profile.id, c) } label: {
                            Circle().fill(c.color.gradient)
                                .frame(width: 20, height: 20)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(profile.color == c ? 0.9 : 0), lineWidth: 2).padding(-3))
                                .padding(3)
                        }
                        .buttonStyle(.plain)
                        .help(c.title)
                    }
                }
            }
            .padding(14)
        }
    }
}

/// Shared menu items for a profile (context menu and ⋯ menu).
struct ProfileActions: View {
    @EnvironmentObject var model: AppModel
    let profileID: UUID

    var body: some View {
        let profile = model.profile(profileID)
        Button("Use Profile") { model.activateProfile(profileID) }
            .disabled(model.isActive(profileID))
        Divider()
        Menu("Color") {
            ForEach(ProfileColor.allCases) { c in
                Button {
                    model.setColor(profileID, c)
                } label: {
                    if profile?.color == c { Label(c.title, systemImage: "checkmark") } else { Text(c.title) }
                }
            }
        }
        Button("Duplicate") {
            if let id = model.duplicateProfile(profileID) { UIState.shared.selection = .profile(id) }
        }
        Divider()
        Button("Delete", role: .destructive) {
            if UIState.shared.selection == .profile(profileID) { UIState.shared.selection = .pane(.general) }
            model.deleteProfile(profileID)
        }
        .disabled(profile?.isDefault ?? true)
    }
}

struct DetailView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var ui = UIState.shared

    var body: some View {
        Group {
            switch ui.selection ?? .pane(.general) {
            case .pane(.general): GeneralPane()
            case .pane(.test): TestPane()
            case .pane(.driver): DriverPane()
            case .profile(let id):
                if model.profile(id) != nil { ProfilePane(profileID: id) } else { GeneralPane() }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SidebarStatus: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var watcher = MicWatcher.shared

    var body: some View {
        HStack(spacing: 10) {
            AppIconView(size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text("Voxat").font(.body.weight(.medium))
                if model.running, !watcher.voxatUsers.isEmpty {
                    Text("Live").font(.caption.weight(.medium)).foregroundStyle(mint)
                } else {
                    Text(model.enabled && !model.starting ? "Ready" : model.statusTitle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - General

struct GeneralPane: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject private var watcher = MicWatcher.shared

    private var heroTitle: String {
        if model.starting { return "Starting Voxat…" }
        if !model.enabled { return "Voxat is off" }
        return watcher.voxatUsers.isEmpty ? "Voxat is on" : "Voxat is live"
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    AppIconView(size: 44)
                        .overlay(alignment: .bottomTrailing) { statusBadge.offset(x: 3, y: 3) }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(heroTitle).font(.headline)
                        if model.running, !watcher.voxatUsers.isEmpty {
                            InUseByLine(users: watcher.voxatUsers)
                        } else {
                            Text(model.starting ? "Loading your effects."
                                 : model.enabled ? "Ready. The mic opens only while an app uses “Voxat Mic”."
                                 : "Turn it on to send your voice to “Voxat Mic”.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if model.starting { ProgressView().controlSize(.small) }
                    Toggle("", isOn: model.runningBinding)
                        .toggleStyle(.switch).labelsHidden()
                        .disabled(model.starting || model.driverState == .notInstalled || model.driverState == .notBundled)
                }
                .padding(.vertical, 2)

                VStack(spacing: 10) {
                    LiveWaveform(active: model.running && !model.bypassAll)
                        .frame(height: 84)
                    HStack {
                        WaveformLegend()
                        Spacer()
                        if model.running {
                            Text("\(formatRate(model.pipeline.inputRate)) · \(Int(model.latencyMs.rounded())) ms")
                                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(.vertical, 6)
            }

            DriverSetupSection()
            StatusMessageSection()

            Section("Microphone") {
                Picker(selection: $model.micUID) {
                    Text("System Default").tag(AppModel.systemDefaultUID)
                    Divider()
                    ForEach(model.inputDevices) { dev in Text(dev.name).tag(dev.uid) }
                } label: {
                    RowLabel("Source", model.running ? "Listening to \(model.activeMicName)." : "The microphone Voxat listens to.")
                }
            }

            Section("Processing") {
                Picker(selection: Binding(get: { model.activeProfileID }, set: { model.activateProfile($0) })) {
                    ForEach(model.profiles) { p in Text(p.name).tag(p.id) }
                } label: {
                    RowLabel("Profile", "Which effect chain shapes your voice.")
                }
                .disabled(model.switchingTo != nil)
                Toggle(isOn: $model.bypassAll) {
                    RowLabel("Bypass effects", "Send your raw microphone, to compare.")
                }
                .toggleStyle(.switch)
            }

            Section("Startup") {
                Toggle(isOn: $model.launchAtLogin) {
                    RowLabel("Open at login", "Keeps “Voxat Mic” working after a restart.")
                }
                .toggleStyle(.switch)
            }

            MicWarningsSection()
            UpdatesSection()
            PrivacySection()
            AcknowledgementsSection()
        }
    }

    @ViewBuilder private var statusBadge: some View {
        if model.running {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .green)
                .font(.system(size: 16))
                .background(Circle().fill(.background).padding(1))
        }
    }
}

func formatRate(_ rate: Double) -> String {
    rate.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(rate / 1000)) kHz" : String(format: "%.1f kHz", rate / 1000)
}

struct DriverSetupSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch model.driverState {
        case .installed:
            EmptyView()
        case .notInstalled, .outdated, .notBundled:
            let outdated = model.driverState == .outdated
            Section {
                HStack(spacing: 12) {
                    SettingsIcon(symbol: "puzzlepiece.extension.fill", color: .blue, size: 32)
                    RowLabel(outdated ? "Driver update available" : "Install the Voxat Mic driver",
                             model.driverState == .notBundled ? "Rebuild with scripts/build-app.sh to bundle the driver."
                                                              : "Adds “Voxat Mic” to your Mac. Needs your password once.")
                    Spacer()
                    if model.driverBusy { ProgressView().controlSize(.small) }
                    Button(outdated ? "Update" : "Install") { model.installDriver() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.driverBusy || model.driverState == .notBundled)
                }
            }
        }
    }
}

struct StatusMessageSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let msg = model.statusMessage {
            Section {
                Label {
                    Text(msg).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
    }
}

// MARK: - Profiles

struct ProfilePane: View {
    @EnvironmentObject var model: AppModel
    let profileID: UUID

    var body: some View {
        if let profile = model.profile(profileID) {
            let active = model.isActive(profileID)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                GroupBox {
                    HStack(spacing: 14) {
                        ProfileIconButton(profile: profile)
                        VStack(alignment: .leading, spacing: 3) {
                            TextField("Profile name", text: Binding(get: { profile.name },
                                                                    set: { model.renameProfile(profileID, $0) }))
                                .textFieldStyle(.plain)
                                .labelsHidden()
                                .font(.title3.weight(.semibold))
                            Text(subtitle(profile, active: active)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.switchingTo == profileID {
                            ProgressView().controlSize(.small)
                        } else if active {
                            Label("Active", systemImage: "checkmark.circle.fill")
                                .labelStyle(.titleAndIcon)
                                .foregroundStyle(.green)
                                .font(.callout.weight(.medium))
                        }
                        Menu {
                            ProfileActions(profileID: profileID)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    }
                    .padding(.vertical, 4)
                    Divider().padding(.vertical, 6)
                    VStack(spacing: 10) {
                        // Selecting a profile activates it; while it's switching (a moment), the
                        // waveform dims instead of showing the previous profile.
                        LiveWaveform(active: model.running && !model.bypassAll && active)
                            .frame(height: 84)
                            .opacity(active ? 1 : 0.35)
                            .animation(.easeOut(duration: 0.2), value: active)
                        HStack {
                            WaveformLegend()
                            Spacer()
                            Text("Compare with raw mic").font(.callout).foregroundStyle(.secondary)
                            Toggle("Compare with raw mic", isOn: $model.bypassAll)
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .controlSize(.small)
                                .disabled(!model.running)
                        }
                    }
                    .padding(.vertical, 6)
                }
                GroupBox("Signal Flow") { SignalFlow(profile: profile) }
                    .padding(.top, 16)
                    HStack {
                        Text(profile.effects.count > 1 ? "Drag effects to reorder. Audio flows left to right." : "Audio flows left to right.")
                        Spacer()
                        if let total = totalLatency(profile), total > 0.5 {
                            LatencyButton(profile: profile, total: total, live: model.isActive(profileID) && model.running)
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
                .padding(20)
            }
        }
    }

    private func subtitle(_ p: Profile, active: Bool) -> String {
        let count = p.effects.count == 1 ? "1 effect" : "\(p.effects.count) effects"
        if p.isDefault { return "Default profile · \(count)" }
        return active ? "Active · \(count)" : count
    }

    /// End-to-end (what apps hear, same as the menu bar and General) when this profile is live;
    /// otherwise just the effects, since there's no buffering to add.
    private func totalLatency(_ p: Profile) -> Double? {
        if model.isActive(p.id), model.running { return model.latencyMs }
        guard !p.effects.isEmpty else { return nil }
        return p.effects.filter { !$0.bypassed }.compactMap { model.latencyMs(of: $0) }.reduce(0, +)
    }
}

/// The chain's total latency; click for what each plugin adds.
struct LatencyButton: View {
    let profile: Profile
    let total: Double
    let live: Bool
    @StateObject private var popover = PopoverState()
    @StateObject private var hover = HoverState()

    var body: some View {
        Button { popover.shown.toggle() } label: {
            HStack(spacing: 4) {
                Text("\(live ? "Latency" : "Effects") ≈ \(Int(total.rounded())) ms").monospacedDigit()
                Image(systemName: "info.circle").imageScale(.small)
            }
            .foregroundStyle(hover.hovering ? Color.primary : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover.hovering = $0 }
        .help(live ? "What apps hear, end to end. Click for the breakdown." : "Latency the effects add. Click for the breakdown.")
        .popover(isPresented: $popover.shown, arrowEdge: .top) {
            LatencyBreakdown(profile: profile)
        }
    }
}

struct LatencyBreakdown: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile

    private struct Row: Identifiable {
        let id = UUID()
        let symbol: String, color: Color, name: String, ms: Double?, note: String?
    }

    private var rows: [Row] {
        var rows = profile.effects.map { cfg in
            let ms = model.latencyMs(of: cfg)
            return Row(symbol: BuiltIn.symbol(name: cfg.name, maker: cfg.maker), color: cfg.bypassed ? .gray : .teal,
                       name: cfg.name, ms: cfg.bypassed ? nil : ms,
                       note: cfg.bypassed ? "Bypassed" : ms == nil ? "Unknown" : nil)
        }
        if model.isActive(profile.id), model.running {
            rows.append(Row(symbol: "arrow.left.arrow.right", color: mint, name: "Voxat buffering",
                            ms: model.pipeline.bufferLatency * 1000, note: nil))
        }
        return rows
    }

    var body: some View {
        let rows = rows
        let maxMs = max(1, rows.compactMap(\.ms).max() ?? 1)
        let live = model.isActive(profile.id) && model.running
        let total = live ? model.latencyMs : rows.compactMap(\.ms).reduce(0, +)
        VStack(alignment: .leading, spacing: 10) {
            Text("Latency").font(.headline)
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        SettingsIcon(symbol: row.symbol, color: row.color, size: 18)
                        Text(row.name).lineLimit(1)
                        Spacer(minLength: 12)
                        if let note = row.note {
                            Text(note).foregroundStyle(.tertiary)
                        } else if let ms = row.ms {
                            Text(ms < 0.5 ? "< 1 ms" : "\(Int(ms.rounded())) ms").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    GeometryReader { g in
                        Capsule().fill(row.ms.map { $0 == maxMs && rows.count > 1 ? Color.orange : mint } ?? .clear)
                            .frame(width: max(row.ms.map { _ in 3 } ?? 0, g.size.width * CGFloat((row.ms ?? 0) / maxMs)))
                    }
                    .frame(height: 3)
                    .padding(.leading, 26)
                }
            }
            Divider()
            HStack {
                Text(live ? "What apps hear" : "Effects total").fontWeight(.semibold)
                Spacer()
                Text("≈ \(Int(total.rounded())) ms").monospacedDigit().fontWeight(.semibold)
            }
            Text("Under ~150 ms feels natural on calls. Over ~250 ms people start talking over each other.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// Mic → effects → Voxat Mic, as a horizontal strip of cards.
struct SignalFlow: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                FlowEndpoint(title: "Microphone", symbol: "mic.fill", color: .gray)
                FlowConnector(profileID: profile.id, insertAt: 0, emphasize: profile.effects.isEmpty, toEndpoint: profile.effects.isEmpty)
                ForEach(Array(profile.effects.enumerated()), id: \.element.id) { index, cfg in
                    EffectCard(profileID: profile.id, cfg: cfg, index: index, count: profile.effects.count)
                    FlowConnector(profileID: profile.id, insertAt: index + 1, emphasize: false, toEndpoint: index == profile.effects.count - 1)
                }
                FlowEndpoint(title: "Voxat Mic", symbol: "waveform", color: mint)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 2)
            .animation(.spring(response: 0.32, dampingFraction: 0.85), value: profile.effects.map(\.id))
        }
    }
}

struct FlowEndpoint: View {
    let title: String
    let symbol: String
    let color: Color

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(color == .gray ? Color.primary.opacity(0.8) : Color.black.opacity(0.75))
                .frame(width: 46, height: 46)
                .background(Circle().fill(color == .gray ? AnyShapeStyle(Color.primary.opacity(0.1)) : AnyShapeStyle(color.gradient)))
                .overlay(Circle().strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
        .frame(width: 76)
    }
}

/// A 1.5 pt line ending in a solid arrowhead at the right edge.
struct FlowArrow: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let head: CGFloat = 7, mid = r.midY
        p.addRect(CGRect(x: r.minX, y: mid - 0.75, width: r.width - head + 1, height: 1.5))
        p.move(to: CGPoint(x: r.maxX - head, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: mid))
        p.addLine(to: CGPoint(x: r.maxX - head, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// The line between two nodes, with a + to insert an effect there.
struct FlowConnector: View {
    @EnvironmentObject var model: AppModel
    let profileID: UUID
    let insertAt: Int
    let emphasize: Bool
    var toEndpoint = false
    @StateObject private var hover = HoverState()

    var body: some View {
        ZStack {
            FlowArrow()
                .fill(Color.primary.opacity(0.4))
                .frame(height: 8)
                // Endpoint circles (46) sit centered in 76-wide columns: reach across the 15 pt gap so the arrow touches them.
                .padding(.leading, insertAt == 0 ? -15 : 0)
                .padding(.trailing, toEndpoint ? -15 : 0)
            // The circle is drawn here, not in the menu label: borderless menus drop label backgrounds.
            ZStack {
                Circle().fill(.background)    // hides the line behind it
                Circle().fill(hover.hovering || emphasize ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(0.16)))
                Circle().strokeBorder(Color.primary.opacity(hover.hovering || emphasize ? 0 : 0.22), lineWidth: 1)
                AddEffectMenu(profileID: profileID, position: insertAt) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(hover.hovering || emphasize ? Color.white : Color.primary.opacity(0.85))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
            }
            .frame(width: 24, height: 24)
            .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
            .help("Insert an effect here")
            .offset(x: emphasize ? -10 : 0)
            if emphasize {
                Text("Add an effect").font(.caption).foregroundStyle(.secondary).offset(x: -10, y: 22)
            }
        }
        .frame(width: emphasize ? 140 : 64, height: 46)
        .padding(.bottom, 22)   // align with endpoint circles, above their labels
        .contentShape(Rectangle())
        .onHover { hover.hovering = $0 }
    }
}

struct AddEffectMenu<Label: View>: View {
    let profileID: UUID
    let position: Int
    @ViewBuilder let label: () -> Label
    @StateObject private var popover = PopoverState()

    var body: some View {
        Button { popover.shown.toggle() } label: { label() }
            .buttonStyle(.plain)
            .popover(isPresented: $popover.shown, arrowEdge: .bottom) {
                EffectPicker(profileID: profileID, position: position) { popover.shown = false }
            }
    }
}

struct EffectCard: View {
    @EnvironmentObject var model: AppModel
    let profileID: UUID
    let cfg: EffectConfig
    let index: Int
    let count: Int
    @StateObject private var dropTarget = HoverState()
    @StateObject private var replace = PopoverState()

    var body: some View {
        let active = model.isActive(profileID)
        let status = model.status(of: cfg, in: profileID)
        let broken = status == .missing || status == .failed || status == .crashed
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                SettingsIcon(symbol: broken ? "exclamationmark.triangle.fill" : BuiltIn.symbol(name: cfg.name, maker: cfg.maker),
                             color: broken ? .red : cfg.bypassed ? .gray : .teal, size: 28)
                Spacer()
                if !broken {
                    Toggle("", isOn: Binding(get: { !cfg.bypassed }, set: { model.setBypass(cfg.id, in: profileID, !$0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.mini)
                        .help(cfg.bypassed ? "Enable" : "Bypass")
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(cfg.name).font(.body.weight(.semibold)).lineLimit(1)
                switch status {
                case .loading:
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("Loading…")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                case .missing:
                    Text("Not installed").font(.caption.weight(.medium)).foregroundStyle(.red)
                        .help("\(cfg.maker) \(cfg.name) isn't installed on this Mac. Replace it or remove it.")
                case .failed:
                    Text("Couldn’t load").font(.caption.weight(.medium)).foregroundStyle(.red)
                        .help("\(cfg.name) failed to load. Replace it or remove it.")
                case .crashed:
                    Text("Crashed while loading").font(.caption.weight(.medium)).foregroundStyle(.red)
                        .help("\(cfg.name) made Voxat quit while loading, so it's turned off. Try again from the ⋯ menu, or replace it.")
                case .ok:
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
                }
            }
            CardMeter(index: active && status == .ok ? index : nil)
            HStack(spacing: 6) {
                if broken {
                    Button("Replace…") { replace.shown = true }
                        .controlSize(.small)
                        .popover(isPresented: $replace.shown, arrowEdge: .bottom) {
                            EffectPicker(profileID: profileID, position: index, replacing: cfg.id) { replace.shown = false }
                        }
                } else {
                    Button("Edit") { model.editEffect(cfg.id) }
                        .controlSize(.small)
                        .disabled(!active || model.slot(for: cfg.id) == nil)
                        .help(active ? "Open \(cfg.name)" : "Use this profile to edit plugin settings")
                }
                Spacer()
                Menu {
                    Button("Move Left") { model.moveEffect(cfg.id, by: -1, in: profileID) }.disabled(index == 0)
                    Button("Move Right") { model.moveEffect(cfg.id, by: 1, in: profileID) }.disabled(index == count - 1)
                    Divider()
                    if model.status(of: cfg, in: profileID) == .crashed {
                        Button("Try Loading Again") { model.retryPlugin(cfg.componentKey) }
                    }
                    Button("Remove", role: .destructive) { model.removeEffect(cfg.id, from: profileID) }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 20, height: 20)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .padding(12)
        .frame(width: 160)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(showsDrop ? Color.accentColor : Color.primary.opacity(0.09),
                              lineWidth: showsDrop ? 2 : 0.5)
        )
        .opacity(cfg.bypassed && !broken ? 0.6 : 1)
        .scaleEffect(showsDrop ? 0.96 : 1)
        // Where the dragged card will land: an accent bar in the gap before or after this one.
        .overlay(alignment: landsAfter ? .trailing : .leading) {
            if showsDrop {
                Capsule().fill(Color.accentColor)
                    .frame(width: 4)
                    .padding(.vertical, 8)
                    .offset(x: landsAfter ? 14 : -14)
                    .shadow(color: Color.accentColor.opacity(0.6), radius: 4)
                    .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: showsDrop)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .modifier(CardDrag(cfg: cfg, enabled: count > 1))   // nothing to reorder with a single effect
        .dropDestination(for: String.self) { items, _ in
            UIState.shared.draggingEffect = nil
            guard let s = items.first, let id = UUID(uuidString: s) else { return false }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                model.moveEffect(id, onto: cfg.id, in: profileID)
            }
            return true
        } isTargeted: { dropTarget.hovering = $0 }
    }

    /// Hovering a card over its own spot isn't a move, so no indicator.
    private var showsDrop: Bool { dropTarget.hovering && UIState.shared.draggingEffect != cfg.id }

    /// A card dragged from the left lands after this one (moveEffect inserts at this index).
    private var landsAfter: Bool {
        guard let dragged = UIState.shared.draggingEffect,
              let from = model.profile(profileID)?.effects.firstIndex(where: { $0.id == dragged }) else { return false }
        return from < index
    }

    private var detail: String {
        if let ms = model.latencyMs(of: cfg), ms > 0.5 { return "\(cfg.maker) · \(Int(ms.rounded())) ms" }
        return cfg.maker
    }
}

// MARK: - Test

struct TestPane: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    SettingsIcon(symbol: "record.circle", color: .red, size: 32)
                    RowLabel("Record a sample",
                             "Talk for \(Int(AppModel.testSeconds)) seconds, then compare what apps hear with your raw mic. Use headphones.")
                    Spacer()
                    switch model.testState {
                    case .recording:
                        Button("Stop") { model.cancelTest() }
                    default:
                        Button(model.hasTestRecording ? "Record Again" : "Record") { model.startTest() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.enabled)
                    }
                }
                if model.testState == .recording {
                    VStack(alignment: .leading, spacing: 8) {
                        LiveWaveform(active: true).frame(height: 64)
                        ProgressView(value: model.testProgress) {
                            Text("Recording… \(Int((1 - model.testProgress) * AppModel.testSeconds + 0.99))s left")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        .tint(.red)
                    }
                }
            }

            if let analysis = model.testAnalysis, model.hasTestRecording, model.testState != .recording {
                Section {
                    AudioDiffCard(analysis: analysis)
                } header: {
                    Text("Result")
                } footer: {
                    Text("Click the waveform to jump. Switch between Processed and Original while it plays to compare the same moment.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if model.testTakes.count > 1, model.testState != .recording {
                Section {
                    ForEach(model.testTakes) { take in
                        TakeRow(take: take, selected: take.id == model.selectedTakeID)
                    }
                } header: {
                    Text("Recent takes")
                } footer: {
                    Text("Record with different profiles to compare them. The last \(AppModel.maxTakes) are kept.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if !model.enabled {
                Section {
                    Text("Turn Voxat on to record a sample.").foregroundStyle(.secondary)
                }
            }
        }
    }
}

let coral = Color(red: 1.0, green: 0.42, blue: 0.38)

struct TakeRow: View {
    @EnvironmentObject var model: AppModel
    let take: TestTake
    let selected: Bool

    var body: some View {
        TakeButton(take: take, selected: selected)
            .contextMenu {
                Button("Show in Finder") { model.revealTake(take.id) }
                Divider()
                Button("Delete", role: .destructive) { model.deleteTake(take.id) }
            }
    }
}

private struct TakeButton: View {
    @EnvironmentObject var model: AppModel
    let take: TestTake
    let selected: Bool

    var body: some View {
        Button { model.selectTake(take.id) } label: {
            HStack(spacing: 10) {
                SettingsIcon(symbol: take.icon, color: take.color.color, size: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(take.profileName).fontWeight(selected ? .semibold : .regular)
                    Text("\(take.chain.isEmpty ? "No effects" : take.chain) · \(take.date.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if take.analysis.hasSpeech {
                    Text("Background \(TestAnalysis.format(take.analysis.backgroundChange, removedText: "removed"))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text("Voice \(TestAnalysis.format(take.analysis.voiceChange, removedText: "muted"))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("No speech").font(.caption).foregroundStyle(.tertiary)
                }
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(selected ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The audio diff: original and processed on one timeline. Mint is what reaches apps;
/// coral is the original showing through where it was removed.
struct AudioDiffCard: View {
    let analysis: TestAnalysis
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                legend(mint, "Kept")
                legend(coral, "Removed")
                Spacer()
                if analysis.hasSpeech {
                    stat("Background", analysis.backgroundChange, removedText: "Removed")
                    stat("Voice", analysis.voiceChange, removedText: "Muted")
                } else {
                    Text("No speech detected. Try talking during the recording.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            AudioDiffView(analysis: analysis, playhead: model.testPlayhead,
                          listenProcessed: model.testListenProcessed) { model.seekTest(to: $0) }
                .frame(height: 120)

            HStack(spacing: 12) {
                Button { model.toggleTestPlayback() } label: {
                    Image(systemName: model.testState == .playing ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.space, modifiers: [])

                Picker("Listen to", selection: $model.testListenProcessed) {
                    Text("Processed").tag(true)
                    Text("Original").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Spacer()
                Text("\(time(model.testPlayhead * analysis.duration)) / \(time(analysis.duration))")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func legend(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func stat(_ title: String, _ change: Double?, removedText: String) -> some View {
        let text = TestAnalysis.format(change, removedText: removedText)
        return HStack(spacing: 4) {
            Text(title).foregroundStyle(.secondary)
            Text(text).fontWeight(.semibold).monospacedDigit()
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }

    private func time(_ seconds: Double) -> String {
        let s = max(0, seconds)
        return String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }
}

struct AudioDiffView: View {
    let analysis: TestAnalysis
    let playhead: Double
    let listenProcessed: Bool
    let seek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let n = analysis.rawPeaks.count
                guard n > 0 else { return }
                let step = size.width / CGFloat(n)
                let barW = max(1.5, step * 0.55)
                let mid = size.height / 2
                let half = size.height / 2 - 2
                let playX = CGFloat(playhead) * size.width

                // Centre line.
                ctx.fill(Path(CGRect(x: 0, y: mid - 0.25, width: size.width, height: 0.5)),
                         with: .color(.primary.opacity(0.12)))

                for i in 0..<n {
                    let x = CGFloat(i) * step + (step - barW) / 2
                    let played = x < playX
                    let r = CGFloat(analysis.rawPeaks[i]), p = CGFloat(analysis.processedPeaks[i])
                    // Original behind (coral where it was removed), processed in front (mint).
                    let rh = max(0.5, r * half), ph = p * half
                    ctx.fill(Path(roundedRect: CGRect(x: x, y: mid - rh, width: barW, height: rh * 2), cornerRadius: barW / 2),
                             with: .color(coral.opacity((listenProcessed ? 0.8 : 1) * (played ? 1 : 0.8))))
                    if ph > 0.3 {
                        ctx.fill(Path(roundedRect: CGRect(x: x, y: mid - ph, width: barW, height: ph * 2), cornerRadius: barW / 2),
                                 with: .color(mint.opacity((listenProcessed ? 1 : 0.5) * (played ? 1 : 0.75))))
                    }
                }

                // Playhead.
                if playhead > 0 {
                    ctx.fill(Path(roundedRect: CGRect(x: playX - 1, y: 0, width: 2, height: size.height), cornerRadius: 1),
                             with: .color(.primary.opacity(0.85)))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                seek(Double(v.location.x / max(1, geo.size.width)))
            })
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.18)))
    }
}

// MARK: - Driver

struct DriverPane: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var meters = MeterModel.shared

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    SettingsIcon(symbol: "puzzlepiece.extension.fill", color: .blue, size: 40)
                        .overlay(alignment: .bottomTrailing) {
                            if model.driverState == .installed {
                                Image(systemName: "checkmark.circle.fill")
                                    .symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                                    .font(.system(size: 15))
                                    .background(Circle().fill(.background).padding(1))
                                    .offset(x: 4, y: 4)
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(driverTitle).font(.headline)
                        Text("Provides the “Voxat Mic” input to every app.").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.driverBusy { ProgressView().controlSize(.small) }
                    Button(model.driverState == .installed ? "Reinstall" : model.driverState == .outdated ? "Update" : "Install") {
                        model.installDriver()
                    }
                    .disabled(model.driverBusy || DriverInstaller.bundledURL == nil)
                }
                .padding(.vertical, 2)
            }

            Section {
                LabeledContent {
                    Button("Show Setup Guide") { (NSApp.delegate as? AppDelegate)?.showSetup() }
                } label: {
                    RowLabel("Setup guide", "Mic access, driver, and using Voxat Mic in your apps, step by step.")
                }
            }

            Section("Diagnostics") {
                LabeledContent("Total latency", value: model.running ? "\(Int(model.latencyMs.rounded())) ms" : "—")
                LabeledContent("Buffer", value: model.running ? String(format: "%.1f ms", meters.bufferMs) : "—")
                LabeledContent("Clock drift correction", value: model.running ? String(format: "%+.0f ppm", meters.driftPPM) : "—")
                LabeledContent("Dropouts", value: model.running ? "\(meters.underruns)" : "—")
                LabeledContent("Sample rate", value: model.running
                               ? "\(formatRate(model.pipeline.inputRate)) → \(formatRate(model.pipeline.outputRate))" : "—")
            }
            .monospacedDigit()

            if model.driverState == .installed || model.driverState == .outdated {
                Section {
                    LabeledContent {
                        Button("Uninstall…", role: .destructive) { model.uninstallDriver() }
                            .disabled(model.driverBusy)
                    } label: {
                        RowLabel("Remove driver", "Removes “Voxat Mic” from your Mac.")
                    }
                }
            }
        }
    }

    private var driverTitle: String {
        switch model.driverState {
        case .installed: return "Driver installed"
        case .outdated: return "Driver update available"
        case .notInstalled: return "Driver not installed"
        case .notBundled: return "Driver not bundled"
        }
    }
}

// MARK: - Menu bar panel

struct MenuPanel: View {
    @EnvironmentObject var model: AppModel
    static let maxVisibleProfiles = 5
    static let profileRowHeight = 41.0
    @ObservedObject private var updates = Updates.shared
    @ObservedObject private var watcher = MicWatcher.shared

    @ViewBuilder private var headerStatus: some View {
        let profile = model.profiles.first { $0.id == model.activeProfileID }?.name
        let suffix = profile.map { " · \($0)" } ?? ""
        if model.running, !watcher.voxatUsers.isEmpty {
            // The apps are listed right below under "In use"; naming them here got truncated.
            Text("Live\(suffix)")
                .font(.caption.weight(.medium)).foregroundStyle(mint).lineLimit(1)
        } else {
            Text(model.enabled && !model.starting ? "Ready\(suffix)" : model.statusTitle)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AppIconView(size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Voxat").font(.headline)
                    headerStatus
                }
                Spacer()
                Toggle("", isOn: model.runningBinding)
                    .toggleStyle(.switch).labelsHidden()
                    .disabled(model.driverState == .notInstalled || model.driverState == .notBundled)
            }
            .padding(14)

            if model.enabled || !watcher.clients.isEmpty {
                Divider()
                InUseSection(clients: watcher.clients, running: model.running)
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                if model.driverState == .notInstalled || model.driverState == .outdated {
                    HStack {
                        Text(model.driverState == .outdated ? "Driver update available" : "Driver not installed")
                            .font(.callout)
                        Spacer()
                        Button(model.driverState == .outdated ? "Update" : "Install") { model.installDriver() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                            .disabled(model.driverBusy)
                    }
                }
                Picker("Source", selection: $model.micUID) {
                    Text("System Default").tag(AppModel.systemDefaultUID)
                    Divider()
                    ForEach(model.inputDevices) { dev in Text(dev.name).tag(dev.uid) }
                }
                VStack(spacing: 8) {
                    LiveWaveform(active: model.running && !model.bypassAll)
                        .frame(height: 52)
                    HStack {
                        WaveformLegend()
                        Spacer()
                        if model.running {
                            Text("\(Int(model.latencyMs.rounded())) ms")
                                .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(0.05)))
                Toggle(isOn: $model.bypassAll) {
                    Text("Bypass effects")
                }
                .toggleStyle(.switch).controlSize(.small)
            }
            .padding(14)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                Text("Profile")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 9).padding(.top, 4).padding(.bottom, 3)
                if model.profiles.count > Self.maxVisibleProfiles {
                    // Past ~5 profiles, scroll instead of growing the panel off the screen.
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 0) {
                                ForEach(model.profiles) { p in ProfileMenuRow(profile: p).id(p.id) }
                            }
                        }
                        .frame(height: Self.profileRowHeight * (Double(Self.maxVisibleProfiles) + 0.5))
                        .onAppear { proxy.scrollTo(model.activeProfileID, anchor: .center) }
                    }
                } else {
                    ForEach(model.profiles) { p in
                        ProfileMenuRow(profile: p)
                    }
                }
            }
            .padding(5)

            Divider()

            VStack(spacing: 0) {
                if let version = updates.pendingVersion {
                    MenuRow(title: "Update to \(version)…", accent: true) { updates.checkForUpdates() }
                } else if updates.isAvailable {
                    MenuRow(title: "Check for Updates…") { updates.checkForUpdates() }
                        .disabled(!updates.canCheck)
                }
                MenuRow(title: "Open Voxat…") { AppDelegate.shared?.showWindow() }
                MenuRow(title: "Quit Voxat", shortcut: "⌘Q") { NSApp.terminate(nil) }
            }
            .padding(5)
        }
        .frame(width: 300)
    }
}

final class HoverState: ObservableObject {
    @Published var hovering = false
}

final class PopoverState: ObservableObject {
    @Published var shown = false
}

/// A menu-style row with a hover highlight.
struct MenuRow: View {
    let title: String
    var shortcut: String?
    var accent = false
    let action: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack {
                if accent {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(mint)
                }
                Text(title)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(hover.hovering ? Color.primary.opacity(0.1) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover.hovering = $0 }
    }
}

/// One-click profile switcher row for the menu bar panel.
struct ProfileMenuRow: View {
    @EnvironmentObject var model: AppModel
    let profile: Profile
    @StateObject private var hover = HoverState()

    var body: some View {
        let active = model.isActive(profile.id)
        Button {
            model.activateProfile(profile.id)
        } label: {
            HStack(spacing: 9) {
                SettingsIcon(symbol: profile.icon, color: profile.color.color, size: 20)
                VStack(alignment: .leading, spacing: 0) {
                    Text(profile.name).lineLimit(1)
                    Text(profile.effects.isEmpty ? "No effects" : profile.effects.map(\.name).joined(separator: " → "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if model.switchingTo == profile.id {
                    ProgressView().controlSize(.mini)
                } else if active {
                    Image(systemName: "checkmark").font(.callout.weight(.semibold)).foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(hover.hovering ? Color.primary.opacity(0.1) : .clear))
        }
        .buttonStyle(.plain)
        .disabled(model.switchingTo != nil)
        .onHover { hover.hovering = $0 }
    }
}

let appVersion: String = {
    let info = Bundle.main.infoDictionary ?? [:]
    let version = info["CFBundleShortVersionString"] as? String ?? "?"
    let build = info["CFBundleVersion"] as? String ?? "?"
    return "\(version) (\(build))"
}()

/// General → Updates: Sparkle settings, version, and "Check Now".
struct AcknowledgementsSection: View {
    private struct Credit: Identifiable {
        let name: String, detail: String, url: String
        var id: String { name }
    }
    private let credits = [
        Credit(name: "DeepFilterNet", detail: "Noise Removal · Hendrik Schröter et al. · MIT/Apache-2.0",
               url: "https://github.com/Rikorose/DeepFilterNet"),
        Credit(name: "BlackHole", detail: "Voxat Mic driver · Existential Audio · GPL-3.0",
               url: "https://github.com/ExistentialAudio/BlackHole"),
        Credit(name: "Sparkle", detail: "Updates · MIT", url: "https://sparkle-project.org"),
    ]

    var body: some View {
        Section {
            ForEach(credits) { c in
                LabeledContent {
                    Link(destination: URL(string: c.url)!) { Image(systemName: "arrow.up.forward.square") }
                        .buttonStyle(.borderless)
                        .help(c.url)
                } label: {
                    RowLabel(c.name, c.detail)
                }
            }
            LabeledContent {
                Button("Show Licenses") {
                    if let dir = Bundle.main.resourceURL?.appendingPathComponent("Licenses") {
                        NSWorkspace.shared.open(dir)
                    }
                }
            } label: {
                RowLabel("Licenses", "Full credits, including every library built into the noise removal.")
            }
        } header: {
            Text("Acknowledgements")
        }
    }
}

struct UpdatesSection: View {
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        Section("Updates") {
            if updates.isAvailable {
                Toggle(isOn: Binding(get: { updates.automaticallyChecks },
                                     set: { updates.automaticallyChecks = $0 })) {
                    RowLabel("Check for updates automatically", "Looks for new releases on GitHub once a day.")
                }
                .toggleStyle(.switch)
                Toggle(isOn: Binding(get: { updates.automaticallyDownloads },
                                     set: { updates.automaticallyDownloads = $0 })) {
                    RowLabel("Download updates in the background", "Installs the next time Voxat quits.")
                }
                .toggleStyle(.switch)
                .disabled(!updates.automaticallyChecks)
            }
            HStack {
                RowLabel("Version \(appVersion)",
                         updates.pendingVersion.map { "Version \($0) is available." })
                Spacer()
                if updates.isAvailable {
                    Button(updates.pendingVersion == nil ? "Check Now" : "Update…") { updates.checkForUpdates() }
                        .disabled(!updates.canCheck)
                }
            }
        }
    }
}

/// Menu panel: every app recording right now and which microphone it uses.
struct InUseSection: View {
    let clients: [MicWatcher.Client]
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("In use")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 9).padding(.top, 4).padding(.bottom, 3)
            if clients.isEmpty {
                Text("No app is using Voxat Mic right now.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 9).padding(.vertical, 5)
            }
            ForEach(clients) { ClientRow(client: $0) }
        }
        .padding(5)
    }
}

struct ClientRow: View {
    let client: MicWatcher.Client
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                AppIcon(path: client.appPath).frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(client.name).lineLimit(1)
                    if let detail {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                if client.problem == nil { MicChip(client: client) }
            }
            if let problem = client.problem {
                HStack(spacing: 6) {
                    if problem == .silent {
                        Button("Turn On Voxat") { model.runningBinding.wrappedValue = true }
                            .buttonStyle(.borderedProminent).tint(.orange)
                    }
                    Button("Ignore") { MicWatcher.shared.ignore(client.id) }
                        .help("Don’t warn about \(client.name) again")
                }
                .controlSize(.small)
                .padding(.leading, 31)
            }
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(client.problem != nil ? Color.orange.opacity(0.13) : .clear))
    }

    private var detail: String? {
        switch client.problem {
        case .bypassing(let device)?: return "Recording from \(device), not Voxat Mic."
        case .silent?: return "Hears silence: Voxat is off."
        case nil: return client.isIgnored && !client.usesVoxat ? "Ignored" : nil
        }
    }
}

/// Which microphone an app records from: mint for Voxat Mic, orange when it skips it.
struct MicChip: View {
    let client: MicWatcher.Client

    var body: some View {
        let color: Color = client.problem != nil ? .orange : client.usesVoxat ? mint : .secondary
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(client.usesVoxat ? "Voxat Mic" : client.device).lineLimit(1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(client.problem != nil ? Color.orange : client.usesVoxat ? Color.primary : Color.secondary)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.15)))
        .frame(maxWidth: 150, alignment: .trailing)
    }
}

/// "Used by [icon] Dia and [icon] Zoom" for the status card.
struct InUseByLine: View {
    let users: [MicWatcher.Client]

    var body: some View {
        HStack(spacing: 5) {
            Text("Used by").foregroundStyle(.secondary)
            ForEach(Array(users.prefix(4).enumerated()), id: \.element.id) { i, u in
                if i > 0 { Text(i == users.prefix(4).count - 1 ? "and" : ",").foregroundStyle(.secondary) }
                AppIcon(path: u.appPath).frame(width: 16, height: 16)
                Text(u.name)
            }
            if users.count > 4 { Text("+\(users.count - 4)").foregroundStyle(.secondary) }
        }
        .font(.callout)
        .lineLimit(1)
    }
}

/// An app's Finder icon, or a generic terminal glyph for command-line tools.
struct AppIcon: View {
    let path: String?

    var body: some View {
        if let path {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().interpolation(.high)
        } else {
            Image(systemName: "terminal").resizable().scaledToFit().foregroundStyle(.secondary).padding(2)
        }
    }
}

/// General → Alerts: the mic warning switch and ignored apps.
struct PrivacySection: View {
    @AppStorage(CrashReporting.enabledKey) private var crashReports = true

    var body: some View {
        if CrashReporting.isAvailable {
            Section("Privacy") {
                LabeledContent {
                    Toggle("Send crash reports", isOn: Binding(get: { crashReports }, set: { CrashReporting.isEnabled = $0 }))
                        .toggleStyle(.switch).labelsHidden()
                } label: {
                    RowLabel("Send crash reports",
                             "If Voxat crashes or freezes, send an anonymous report so it gets fixed. Never includes audio.")
                }
            }
        }
    }
}

struct MicWarningsSection: View {
    @ObservedObject private var watcher = MicWatcher.shared

    var body: some View {
        Section("Alerts") {
            Toggle(isOn: $watcher.isEnabled) {
                RowLabel("Warn when an app skips Voxat Mic",
                         "Flashes the menu bar icon if an app records from another microphone, or from Voxat Mic while Voxat is off.")
            }
            .toggleStyle(.switch)
            if !watcher.ignored.isEmpty {
                HStack {
                    RowLabel("Ignored apps", watcher.ignored.compactMap(Self.appName).sorted().joined(separator: ", "))
                    Spacer()
                    Button("Reset") { watcher.resetIgnored() }
                }
            }
        }
    }

    private static func appName(_ bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
}
