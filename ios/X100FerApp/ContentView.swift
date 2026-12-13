import SwiftUI
import FujiPTP

struct ContentView: View {
    @StateObject private var vm = CameraSessionViewModel()
    @State private var showLogs = false
    @State private var previewHandle: UInt32?

    var body: some View {
        NavigationStack {
            Group {
                switch vm.phase {
                case .disconnected, .failed:
                    ConnectView(vm: vm)
                case let .connecting(status):
                    ConnectingView(status: status) {
                        vm.disconnect()
                    }
                case let .connected(session):
                    GalleryView(
                        vm: vm,
                        session: session,
                        onPreview: { previewHandle = $0 }
                    )
                }
            }
            .navigationTitle("X100Fer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showLogs = true
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .accessibilityLabel("Protocol Logs")
                }

                if case .connected = vm.phase {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Disconnect") {
                            vm.disconnect()
                        }
                        .foregroundColor(.red)
                    }
                }
            }
            .sheet(isPresented: $showLogs) {
                LogSheetView(logs: vm.logs)
            }
            .sheet(item: Binding(
                get: { previewHandle.map(IdentifiableHandle.init) },
                set: { previewHandle = $0?.handle }
            )) { item in
                PhotoDetailSheet(vm: vm, handle: item.handle)
            }
        }
    }
}

private struct IdentifiableHandle: Identifiable {
    let handle: UInt32
    var id: UInt32 { handle }
}

// MARK: - Connect Screen

private struct ConnectView: View {
    @ObservedObject var vm: CameraSessionViewModel

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 8) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 52, weight: .light))
                        .foregroundColor(.orange)
                    Text("Fujifilm X100F Wi-Fi Transfer")
                        .font(.title3.bold())
                    Text("Direct PTP/IP client pinned to Wi-Fi — no bloat, full-res JPEGs.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 16)

                if case let .failed(message) = vm.phase {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        Text(message)
                            .font(.footnote)
                            .foregroundColor(.primary)
                        Spacer()
                    }
                    .padding()
                    .background(Color.orange.opacity(0.15))
                    .cornerRadius(12)
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("Quick Checklist")
                        .font(.headline)
                    stepRow(num: "1", text: "On X100F: open Wireless Communication. First time pairing? Press CHANGE (Switch Destination) on the camera screen so it accepts X100Fer instead of Fuji Cam Remote.")
                    stepRow(num: "2", text: "In iOS Settings → Wi-Fi, join the FUJIFILM-X100F network (set Private Wi-Fi Address → Off for this SSID).")
                    stepRow(num: "3", text: "For full 24 MP JPEGs, turn off Resize Image for Smartphone (3M) in X100F Wireless Settings.")
                    stepRow(num: "4", text: "Tap Connect below, then press OK on the X100F when prompted.")
                }
                .padding()
                .background(Color(.secondarySystemBackground))
                .cornerRadius(14)

                VStack(spacing: 12) {
                    HStack {
                        Text("Camera IP")
                            .foregroundColor(.secondary)
                        Spacer()
                        TextField("192.168.0.1", text: $vm.host)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 160)
                    }
                    Divider()
                    HStack {
                        Text("PTP Port")
                            .foregroundColor(.secondary)
                        Spacer()
                        TextField("55740", text: $vm.portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 100)
                    }
                    Divider()
                    HStack {
                        Text("Client Name")
                            .foregroundColor(.secondary)
                        Spacer()
                        TextField("X100Fer", text: $vm.clientName)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 160)
                    }
                    Divider()
                    Toggle("Pin socket to Wi-Fi (bypass cellular)", isOn: $vm.pinToWiFi)
                    Divider()
                    Toggle("Save into \"X100Fer\" Photos album", isOn: $vm.fileIntoAlbum)
                }
                .padding()
                .background(Color(.secondarySystemBackground))
                .cornerRadius(14)

                Button {
                    vm.connect()
                } label: {
                    Label("Connect to X100F", systemImage: "wifi")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
            .padding()
        }
    }

    private func stepRow(num: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(num)
                .font(.caption.bold())
                .frame(width: 22, height: 22)
                .background(Color.orange.opacity(0.2))
                .foregroundColor(.orange)
                .clipShape(Circle())
            Text(text)
                .font(.footnote)
                .foregroundColor(.secondary)
            Spacer()
        }
    }
}

// MARK: - Connecting Spinner

private struct ConnectingView: View {
    let status: String
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            ProgressView()
                .scaleEffect(1.4)
                .tint(.orange)
            Text(status)
                .font(.headline)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Button("Cancel", role: .cancel, action: onCancel)
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Gallery Screen

private struct GalleryView: View {
    @ObservedObject var vm: CameraSessionViewModel
    let session: FujiSessionInfo
    let onPreview: (UInt32) -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 3),
        GridItem(.flexible(), spacing: 3),
        GridItem(.flexible(), spacing: 3),
    ]

    var body: some View {
        VStack(spacing: 0) {
            // Header bar with camera info + quick selection presets
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.cameraName)
                        .font(.subheadline.bold())
                    Text("\(vm.handles.count) photos • newest first")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Menu {
                    Button("Select Latest 5") { vm.selectLatest(5) }
                    Button("Select Latest 10") { vm.selectLatest(10) }
                    Button("Select Latest 25") { vm.selectLatest(25) }
                    if !vm.selectedHandles.isEmpty {
                        Divider()
                        Button("Clear Selection", role: .destructive) { vm.clearSelection() }
                    }
                } label: {
                    Label("Select", systemImage: "checklist")
                        .font(.subheadline)
                }
                .disabled(vm.isTransferring)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground))

            if let banner = vm.lastBannerMessage {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(banner)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color.green.opacity(0.15))
            }

            if let transfer = vm.transferState {
                TransferProgressBanner(state: transfer) {
                    vm.cancelTransfer()
                }
            }

            if vm.handles.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("No photos reported by camera.")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 3) {
                        ForEach(vm.handles, id: \.self) { handle in
                            ThumbnailCell(
                                handle: handle,
                                image: vm.thumbnails[handle],
                                isSelected: vm.selectedHandles.contains(handle),
                                isSaved: vm.savedHandles.contains(handle),
                                onTap: { vm.toggleSelection(handle) },
                                onLongPress: { onPreview(handle) }
                            )
                            .onAppear {
                                vm.loadThumbnailIfNeeded(for: handle)
                            }
                        }
                    }
                    .padding(3)
                }
            }

            if !vm.selectedHandles.isEmpty && !vm.isTransferring {
                HStack {
                    Text("\(vm.selectedHandles.count) selected")
                        .font(.subheadline.bold())
                    Spacer()
                    Button {
                        vm.downloadSelected()
                    } label: {
                        Label("Save to Photos", systemImage: "square.and.arrow.down")
                            .font(.subheadline.bold())
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }
                .padding()
                .background(Color(.secondarySystemBackground))
            }
        }
    }
}

private struct ThumbnailCell: View {
    let handle: UInt32
    let image: UIImage?
    let isSelected: Bool
    let isSaved: Bool
    let onTap: () -> Void
    let onLongPress: () -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                if let image = image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.width)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color(.tertiarySystemBackground))
                        .overlay {
                            Text("#\(handle)")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                }

                if isSelected {
                    Rectangle()
                        .strokeBorder(Color.orange, lineWidth: 3)
                }

                HStack(spacing: 4) {
                    if isSaved {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundColor(.green)
                            .background(Color.black.opacity(0.6).clipShape(Circle()))
                    }
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(isSelected ? .orange : .white.opacity(0.85))
                        .shadow(radius: 2)
                }
                .padding(6)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onLongPressGesture(perform: onLongPress)
    }
}

private struct TransferProgressBanner: View {
    let state: BatchTransferState
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Transferring \(state.currentIndex)/\(state.totalCount): \(state.currentFilename)")
                    .font(.caption.bold())
                    .lineLimit(1)
                Spacer()
                Text(String(format: "%.2f MB/s", state.speedMBps))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.orange)
                Button("Cancel", role: .destructive, action: onCancel)
                    .font(.caption)
            }
            ProgressView(value: state.currentProgress)
                .tint(.orange)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color(.tertiarySystemBackground))
    }
}

// MARK: - Detail & Logs Sheets

private struct PhotoDetailSheet: View {
    @ObservedObject var vm: CameraSessionViewModel
    let handle: UInt32
    @Environment(\.dismiss) private var dismiss
    @State private var info: PTPObjectInfo?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let img = vm.thumbnails[handle] {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .cornerRadius(10)
                        .padding(.horizontal)
                }

                if let info = info {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(info.filename).font(.headline)
                        Text("\(info.imageWidth) × \(info.imageHeight) px")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        if !info.captureDate.isEmpty {
                            Text("Captured: \(info.captureDate)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                }

                Button {
                    dismiss()
                    vm.downloadSingle(handle)
                } label: {
                    Label("Save Full-Res to Photos", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .padding(.horizontal)
                .disabled(vm.isTransferring)

                Spacer()
            }
            .padding(.top)
            .navigationTitle("Photo #\(handle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                info = await vm.loadObjectInfoIfNeeded(for: handle)
            }
        }
    }
}

private struct LogSheetView: View {
    let logs: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2.monospaced())
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("Protocol Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Copy") {
                        UIPasteboard.general.string = logs.joined(separator: "\n")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
