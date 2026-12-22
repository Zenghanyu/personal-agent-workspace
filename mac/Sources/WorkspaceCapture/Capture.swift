import CoreGraphics
import Foundation
import ScreenCaptureKit

struct Display: Encodable {
    let id: UInt32
    let width: Int
    let height: Int
    let primary: Bool
}

struct Index: Encodable {
    let permitted: Bool
    let displays: [Display]
}

@main
struct WorkspaceCapture {
    static func list(_ displays: [SCDisplay], permitted: Bool) throws {
        let main = CGMainDisplayID()
        let rows = displays.map {
            Display(id: $0.displayID, width: $0.width, height: $0.height, primary: $0.displayID == main)
        }.sorted { lhs, rhs in lhs.primary != rhs.primary ? lhs.primary : lhs.id < rhs.id }
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(Index(permitted: permitted, displays: rows)))
    }

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["request"] {
            // Local operator only. The network service has no operation for requesting consent.
            let allowed = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
            print(allowed ? "Screen recording allowed." : "Review Screen Recording in System Settings, then retry.")
            exit(allowed ? 0 : 77)
        }
        guard args == ["list"] || (args.count == 3 && args[0] == "stream") else {
            print("Usage: WorkspaceCapture request | list | stream DISPLAY_ID economy|balanced|detail")
            exit(64)
        }
        do {
            guard CGPreflightScreenCaptureAccess() else {
                if args == ["list"] { try list([], permitted: false); return }
                exit(77)
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if args == ["list"] { try list(content.displays, permitted: true); return }
            guard let id = UInt32(args[1]), let display = content.displays.first(where: { $0.displayID == id }),
                  let profile = CaptureProfile(args[2]) else { exit(64) }
            let output = FrameOutput(profile)
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let stream = SCStream(filter: filter, configuration: profile.configuration(for: display), delegate: output)
            let queue = DispatchQueue(label: "app.personalagent.frames", qos: .userInitiated)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            defer { withExtendedLifetime((output, stream)) {} }
            // Closing the parent pipe stops capture even if the display is entirely static.
            _ = await Task.detached { FileHandle.standardInput.readData(ofLength: 1) }.value
            try? await stream.stopCapture()
        } catch { exit(75) }
    }
}
