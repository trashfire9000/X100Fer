import Foundation
import FujiPTP

/// Lightweight macOS CLI to verify live X100F Wi-Fi communication and benchmark transfer speeds
/// directly from your Mac terminal before sideloading to iOS.
@main
struct X100FerCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        let host = flagValue("--host", in: args) ?? FujiConstants.defaultHost
        let port = UInt16(flagValue("--port", in: args) ?? "") ?? FujiConstants.commandPort
        let verbose = args.contains("--verbose") || args.contains("-v")
        let pinWiFi = !args.contains("--no-wifi-pin")

        let config = FujiClientConfiguration(
            host: host,
            port: port,
            clientName: "X100Fer-CLI",
            pinToWiFi: pinWiFi
        )

        let client = FujiClient(configuration: config, onLog: { msg in
            if verbose {
                fputs("[FujiPTP] \(msg)\n", stderr)
            }
        })

        do {
            let session = try await client.connect { status in
                print("• \(status)")
            }

            switch command {
            case "info":
                print("\nCamera:        \(session.cameraName)")
                print("State:         \(session.cameraState)")
                print("Photos found:  \(session.objectCount)")
                if let rv = session.remoteVersion {
                    print(String(format: "Remote ver:    0x%X", rv))
                }
                if let riv = session.remoteImageViewVersion {
                    print(String(format: "Gallery ver:   0x%X", riv))
                }

            case "list":
                let limit = Int(flagValue("--limit", in: args) ?? "") ?? 20
                let handles = await client.handles(newestFirst: true).prefix(limit)
                print("\nShowing \(handles.count) of \(session.objectCount) photos (newest first):")
                for h in handles {
                    let info = try await client.fetchObjectInfo(handle: h, enableExactSize: false)
                    print(String(
                        format: "  #%5u  %-14@  %ux%u  (%@)",
                        h,
                        (info.filename as NSString),
                        info.imageWidth,
                        info.imageHeight,
                        info.captureDate
                    ))
                }

            case "download":
                let outDir = flagValue("--out", in: args) ?? "./downloads"
                try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

                let targetHandles: [UInt32]
                if let hStr = flagValue("--handle", in: args), let h = UInt32(hStr) {
                    targetHandles = [h]
                } else {
                    let count = Int(flagValue("--latest", in: args) ?? "") ?? 1
                    targetHandles = Array(await client.handles(newestFirst: true).prefix(count))
                }

                let chunkKB = UInt32(flagValue("--chunk-kb", in: args) ?? "")
                let chunkBytes = chunkKB.map { $0 * 1024 }

                for h in targetHandles {
                    print("\nDownloading handle #\(h)...")
                    let photo = try await client.downloadPhoto(handle: h, chunkSize: chunkBytes) { prog in
                        let pct = Int(prog.fractionCompleted * 100)
                        print(String(
                            format: "\r  %@: %3d%%  (%.2f / %.2f MB)  %.2f MB/s   ",
                            prog.filename,
                            pct,
                            Double(prog.bytesReceived) / 1_048_576.0,
                            Double(prog.totalBytes) / 1_048_576.0,
                            prog.megabytesPerSecond
                        ), terminator: "")
                        fflush(stdout)
                    }
                    let dest = URL(fileURLWithPath: outDir).appendingPathComponent(photo.info.filename)
                    try photo.data.write(to: dest)
                    print(String(
                        format: "\n  Saved %@ (%.2f MB in %.2fs = %.2f MB/s)",
                        dest.path,
                        Double(photo.data.count) / 1_048_576.0,
                        photo.durationSeconds,
                        photo.megabytesPerSecond
                    ))
                }

            case "bench":
                let handles = await client.handles(newestFirst: true)
                let handle = UInt32(flagValue("--handle", in: args) ?? "") ?? handles.first ?? 1
                let sizesKB: [UInt32] = [1024, 4096, 8192, 16384]
                print("\nBenchmarking handle #\(handle) across streaming chunk sizes (1 / 4 / 8 / 16 MiB):")
                for kb in sizesKB {
                    let photo = try await client.downloadPhoto(handle: handle, chunkSize: kb * 1024)
                    print(String(
                        format: "  chunk=%5u KiB (%2d req%@) -> %@  %.2f MB in %.2fs  (%.2f MB/s)",
                        kb,
                        photo.chunkRequests,
                        photo.chunkRequests == 1 ? " " : "s",
                        photo.info.filename,
                        Double(photo.data.count) / 1_048_576.0,
                        photo.durationSeconds,
                        photo.megabytesPerSecond
                    ))
                }

            default:
                printUsage()
            }

            await client.disconnect()
        } catch {
            fputs("\nError: \(error.localizedDescription)\n", stderr)
            await client.disconnect()
            exit(1)
        }
    }

    private static func flagValue(_ name: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func printUsage() {
        print("""
        X100Fer CLI — Fujifilm X100F Wi-Fi PTP/IP test & benchmark tool

        Usage:
          x100fer-cli info [--host 192.168.0.1] [--verbose]
          x100fer-cli list [--limit 20]
          x100fer-cli download [--handle N | --latest 5] [--out ./downloads] [--chunk-kb 16384]
          x100fer-cli bench [--handle N]

        Options:
          --host <ip>        Camera IP (default: 192.168.0.1)
          --port <port>      PTP/IP command port (default: 55740)
          --no-wifi-pin      Allow non-Wi-Fi interfaces (useful for localhost mocks)
          -v, --verbose      Print protocol logs to stderr
        """)
    }
}
