import SwiftUI
import NucleicLiveViews
import HydrangeaProtocol

/// The chat's VM screen, live from its Mac — the phone's copy of the Mac's VM Monitor panel
/// (docs/REMOTE_LIVE_VIEWS.md §6.2, §10). Look-only like the monitor: pinch and drag to read
/// detail, double-tap to fit again.
///
/// The view is open only while the sheet is up *and* the app is active: backgrounding cancels
/// the task, which closes it, and coming back reopens on a fresh keyframe.
struct ScreenLiveSheet: View {
    let sessionID: SessionID
    @State private var model: ScreenLiveModel
    @State private var zoom: CGFloat = 1
    @State private var settledZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var settledOffset: CGSize = .zero
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    init(sessionID: SessionID, opener: @escaping LiveViewOpener) {
        self.sessionID = sessionID
        _model = State(initialValue: ScreenLiveModel(sessionID: sessionID, opener: opener))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let picture = model.picture {
                    screen(picture)
                } else {
                    placeholder
                }
            }
            .onGeometryChange(for: CGSize.self) {
                CGSize(width: $0.size.width.rounded(), height: $0.size.height.rounded())
            } action: { size in
                // A pan / zoom made for the old stage means nothing on the new one (a fold, a
                // rotation, a Split View drag): fit again rather than strand the picture off-stage.
                zoom = 1
                settledZoom = 1
                resetPan()
                model.resize(
                    pixelWidth: Int((size.width * displayScale).rounded()),
                    pixelHeight: Int((size.height * displayScale).rounded()))
            }
            .safeAreaInset(edge: .bottom) {
                if model.picture != nil, model.status != .live { banner.padding(.bottom, 8) }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { PanelDoneToolbar() }
        }
        // A lone Done in a side column helps nobody — and a full-screen cover keeps whatever bar it
        // was presented with when the window changes shape under it.
        .singleActionSheetToolbar()
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await model.run()
        }
    }

    private var title: String {
        switch model.picture?.guest {
        case "linux": "Linux VM"
        case "mac": "macOS VM"
        default: "Screen"
        }
    }

    private func screen(_ picture: VMScreenPicture) -> some View {
        ZStack {
            Image(decorative: picture.image, scale: 1)
                .resizable()
                .interpolation(.medium)
            if let label = overlayLabel(model.overlay) {
                ZStack {
                    Color(white: 0.08).opacity(model.overlay == .waiting ? 0.62 : 0.72)
                    Label(label.text, systemImage: label.symbol)
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                .allowsHitTesting(false)
            }
        }
        .aspectRatio(
            CGFloat(picture.image.width) / CGFloat(max(picture.image.height, 1)),
            contentMode: .fit)
        .scaleEffect(zoom)
        .offset(offset)
        .gesture(
            MagnifyGesture()
                .onChanged { zoom = min(max(settledZoom * $0.magnification, 1), 6) }
                .onEnded { _ in
                    settledZoom = zoom
                    if zoom == 1 { resetPan() }
                }
                .simultaneously(with: DragGesture()
                    .onChanged { value in
                        guard zoom > 1 else { return }
                        offset = CGSize(
                            width: settledOffset.width + value.translation.width,
                            height: settledOffset.height + value.translation.height)
                    }
                    .onEnded { _ in settledOffset = offset }))
        .onTapGesture(count: 2) {
            withAnimation(.snappy) {
                zoom = 1
                settledZoom = 1
                resetPan()
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.overlay)
    }

    private func resetPan() {
        offset = .zero
        settledOffset = .zero
    }

    private func overlayLabel(_ overlay: VMScreenOverlay) -> (text: String, symbol: String)? {
        switch overlay {
        case .live: nil
        case .paused: ("Paused", "pause.circle.fill")
        case .background: ("Working in the background…", "apple.terminal.circle.fill")
        case .waiting: ("Waiting…", "hourglass.circle.fill")
        }
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: placeholderSymbol)
                .font(.system(size: 34)).foregroundStyle(.tertiary)
            Text(placeholderMessage)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if model.screenStatus == .booting || model.status != .live && !isUnavailable {
                ProgressView().controlSize(.small)
            }
        }
        .padding(24)
    }

    private var isUnavailable: Bool {
        if case .unavailable = model.status { return true }
        return false
    }

    private var placeholderSymbol: String {
        if isUnavailable { return "exclamationmark.triangle" }
        switch model.screenStatus {
        case .booting: return "hourglass"
        case .notRunning, .noSignal: return "power"
        case nil: return "display"
        }
    }

    private var placeholderMessage: String {
        switch model.status {
        case .unavailable(let message): return message
        case .connecting: return "Connecting to the Mac…"
        case .reconnecting: return "Reconnecting…"
        case .live: break
        }
        switch model.screenStatus {
        case .booting: return "The VM is starting up…"
        case .notRunning, .noSignal, nil:
            return "No VM is running for this chat. It appears here once the agent uses one."
        }
    }

    @ViewBuilder
    private var banner: some View {
        switch model.status {
        case .live:
            EmptyView()
        case .connecting, .reconnecting:
            Label("Reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption).foregroundStyle(.white)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.black.opacity(0.6), in: Capsule())
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(Palette.attention)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.black.opacity(0.6), in: Capsule())
        }
    }
}
