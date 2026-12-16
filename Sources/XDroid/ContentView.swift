import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 190, ideal: 220)
        } detail: {
            VStack(spacing: 0) {
                if let connection = model.connection, model.home != nil {
                    BrowserView(connection: connection)
                } else if model.connection != nil, let message = model.loadError {
                    ContentUnavailableView {
                        Label(model.selectedDevice?.name ?? "Phone", systemImage: "lock.iphone")
                    } description: {
                        Text(message)
                    } actions: {
                        ProgressView().controlSize(.small)
                    }
                } else if model.hasPolled && model.connection == nil {
                    ConnectHelpView(device: model.selectedDevice)
                } else {
                    ProgressView("Connecting…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if !model.transfers.isEmpty {
                    Divider()
                    TransfersView()
                }
            }
        }
        .frame(minWidth: 760, minHeight: 460)
        .onAppear { model.start() }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selectedDeviceID) {
            Section("Devices") {
                if model.devices.isEmpty {
                    Text("No phone connected")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.devices) { device in
                    VStack(alignment: .leading, spacing: 2) {
                        Label(device.name, systemImage: "smartphone")
                        Text(device.statusText)
                            .font(.caption)
                            .foregroundStyle(device.isReady ? Color.secondary : Color.orange)
                            .padding(.leading, 26)
                    }
                    .tag(device.id)
                }
            }
            if model.connection != nil, model.home != nil {
                Section("Places") {
                    ForEach(AppModel.places, id: \.path) { place in
                        let path = model.placePath(place.path) ?? "/"
                        Button {
                            model.navigate(to: path)
                        } label: {
                            Label(place.name, systemImage: place.icon)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(model.path == path ? Color.accentColor : Color.primary)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }
}

struct TransfersView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                Button("Clear Finished") { model.clearFinishedTransfers() }
                    .buttonStyle(.link)
                    .disabled(!model.transfers.contains { $0.state != .running })
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.transfers) { transfer in
                        TransferRow(transfer: transfer)
                        Divider()
                    }
                }
            }
        }
        .frame(height: min(CGFloat(model.transfers.count) * 60 + 34, 200))
        .background(.bar)
    }
}

struct TransferRow: View {
    let transfer: Transfer

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: transfer.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.title2)
                .foregroundStyle(transfer.direction == .upload ? Color.blue : Color.green)
            VStack(alignment: .leading, spacing: 3) {
                Text(transfer.title).lineLimit(1).truncationMode(.middle)
                switch transfer.state {
                case .running:
                    if let progress = transfer.progress {
                        ProgressView(value: progress).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                    if !transfer.detail.isEmpty {
                        Text(transfer.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                case .done:
                    Text("Done").font(.caption).foregroundStyle(.secondary)
                case .cancelled:
                    Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            if transfer.state == .running {
                Text(transfer.progress.map { "\(Int($0 * 100))%" } ?? "")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button {
                    transfer.cancel()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Cancel")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

struct ConnectHelpView: View {
    let device: Device?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if case .adb(_, "unauthorized") = device?.transport {
                    Label("Unlock your phone and tap **Allow** on the “Allow USB debugging?” prompt.", systemImage: "hand.tap")
                        .font(.title3)
                }
                Text("Connect your Android phone").font(.largeTitle.bold())
                Text("No apps or developer settings needed on the phone.")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 12) {
                    Step(n: 1, text: "Plug the phone into the Mac with a USB cable that supports data (some cables only charge).")
                    Step(n: 2, text: "**Unlock** the phone.")
                    Step(n: 3, text: "Pull down the notification shade, tap **Charging this device via USB**, and choose **File transfer**.")
                    Step(n: 4, text: "If the Mac asks **“Allow accessory to connect?”**, click **Allow**.")
                }
                GroupBox("Still not showing up?") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• Quit Android File Transfer, OpenMTP, Smart Switch, Image Capture or Photos. Only one app can use the phone at a time.")
                        Text("• Try another cable or USB port, and avoid hubs.")
                        Text("• Unplug the phone, wait a few seconds and plug it back in, then choose **File transfer** again.")
                        Text("• Check **System Settings → Privacy & Security → Allow accessories to connect**.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                }
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for a phone…").foregroundStyle(.secondary)
                }
            }
            .padding(32)
            .frame(maxWidth: 620, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private struct Step: View {
        let n: Int
        let text: LocalizedStringKey

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(n)")
                    .font(.callout.bold())
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.accentColor.opacity(0.18)))
                Text(text)
            }
        }
    }
}
