import SwiftUI
import YTMCore
import YTMPlayback

/// Opens a small list of the Cast devices on the network
struct CastButton: View {
    @Environment(AppModel.self) private var app
    @State private var picking = false

    var body: some View {
        let casting = app.player.casting
        IconButton(icon: casting?.connected == true ? .castConnected : .cast, size: 44, iconSize: 22, active: casting != nil) {
            picking = true
        }
        .accessibilityLabel("Cast")
        .accessibilityValue(casting?.device.name ?? String(localized: "Off"))
        .popover(isPresented: $picking) {
            CastPicker { picking = false }
                .presentationCompactAdaptation(.popover)
        }
    }
}

/// Looks for devices only while it shows
private struct CastPicker: View {
    let done: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.isBackgrounded) private var isBackgrounded
    @State private var devices: [CastDevice] = []
    /// The list's own height, so the popover fits its rows
    @State private var height: CGFloat = 280

    var body: some View {
        let player = app.player
        List {
            if let casting = player.casting {
                Button("Stop casting to \(casting.device.name)", role: .destructive) {
                    player.stopCasting()
                    done()
                }
            }
            ForEach(devices) { device in
                let chosen = player.casting?.device.id == device.id
                Button {
                    if !chosen { player.startCasting(to: device) }
                    done()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: device.name)
                        if let model = device.model {
                            Text(verbatim: model).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
            if devices.isEmpty {
                Text("Looking for Cast devices on this Wi-Fi…").foregroundStyle(.secondary)
            }
        }
        .frame(idealWidth: 300, idealHeight: height)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            min(geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom, 360)
        } action: { _, next in
            if abs(height - next) > 0.5 { height = next }
        }
        // A lock leaves the picker mounted and the receiver playing, only discovery can rest
        .task(id: isBackgrounded) {
            guard !isBackgrounded else {
                if !devices.isEmpty { devices = [] }
                return
            }
            for await found in CastDevice.browse() {
                guard !Task.isCancelled else { return }
                devices = found
            }
        }
    }
}
