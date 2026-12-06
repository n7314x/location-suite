import SwiftUI

@available(iOS 27.0, *)
struct LocalDevicePairingView: View {
    @ObservedObject private var service = LocalDevicePairingService.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section("Pair this iPhone") {
                Text("A fresh pairing may start the developer service when iOS resets connections to port 49152. Your existing record stays in place until the new pairing succeeds.")
                Text("Connect to Wi-Fi and allow Local Network access. Keep LocalDevVPN connected.")
                switch service.phase {
                case .idle:
                    Button("Start Pairing") { service.start() }
                case .preparing:
                    ProgressView("Preparing pairing host…")
                case .waiting, .pin:
                    Text("Open Settings → Privacy & Security → Developer Mode.")
                    Text("Select Pair with \(service.hostname), then enter the pairing code when prompted.")
                        .fontWeight(.semibold)
                    if case .pin(let code) = service.phase {
                        Text(code)
                            .font(.system(size: 38, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity)
                    } else {
                        ProgressView("Waiting for this iPhone…")
                    }
                    Text("Allow notifications so the code appears when you switch to Settings. Return to Location Suite promptly.")
                        .font(.caption).foregroundStyle(.secondary)
                case .success:
                    Label("Fresh pairing saved", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Return to the setup screen. Keep LocalDevVPN connected while Location Suite reconnects.")
                    Button("Done") { dismiss() }
                case .failure(let reason):
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Button("Try Again") { service.start() }
                }
                if service.phase.running {
                    Button("Cancel", role: .cancel) { service.cancel() }
                }
            }
        }
        .navigationTitle("Device Pairing")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            if service.phase.running { service.cancel() }
        }
    }
}
