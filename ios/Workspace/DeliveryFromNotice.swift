import SwiftUI

struct DeliveryFromNotice: View {
    let route: RequestRoute
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @State private var checked = false
    @State private var found: Delivery?

    private var source: Device? {
        fleet.devices.first { $0.client == route.client && fleet.canReadFiles($0) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let device = source, let file = found {
                    DeliveryDetail(file: file, device: device)
                } else if !checked && source != nil {
                    ProgressView("核对文件来源…")
                } else {
                    ContentUnavailableView {
                        Label("这份成果不可用", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text("设备已解除配对、文件已更新，或本机没有离线记录。")
                    } actions: {
                        if let source {
                            NavigationLink("查看这台设备的成果") { DeliveryPage(device: source) }
                        }
                    }
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .task(id: route) {
                guard let device = source else { return }
                await fleet.synchronizeFiles(device, force: true)
                guard !Task.isCancelled, fleet.canReadFiles(device) else { return }
                let index = fleet.deliveries[route.client]
                let match = await Task.detached { index?.locate(route, on: device) }.value
                guard !Task.isCancelled, fleet.canReadFiles(device) else { return }
                found = match
                checked = true
            }
        }
    }
}
