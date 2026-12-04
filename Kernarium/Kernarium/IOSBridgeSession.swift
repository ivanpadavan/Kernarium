// SPDX-License-Identifier: GPL-2.0-or-later

import Darwin
import Foundation
import KernariumNativeBridge
import UIKit

/// Owns the Linux run's native-service connection and the process's one JS host.
@MainActor
final class IOSBridgeSession {
    static let shared = IOSBridgeSession()
    private var host: KernariumNativeScriptHost?
    private var connection: KernariumBridgeConnection?
    private var task: Task<Void, Never>?

    private init() {}

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            var deadline = ContinuousClock.now.advanced(by: .seconds(300))
            while !Task.isCancelled {
                // A failed connect must not wake a guest the application paused in the background.
                if UIApplication.shared.applicationState != .active {
                    try? await Task.sleep(for: .seconds(1))
                    deadline = .now.advanced(by: .seconds(300))
                    continue
                }
                guard ContinuousClock.now < deadline else {
                    print("Kernarium: the guest iOS bridge service did not become available")
                    return
                }
                let descriptor = await Task.detached(priority: .utility) {
                    kernarium_runtime_loader_connect_vsock(31338, 1000)
                }.value
                guard !Task.isCancelled else {
                    if descriptor >= 0 { Darwin.close(descriptor) }
                    return
                }
                guard descriptor >= 0 else {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                do {
                    if host == nil {
                        guard let bundle = Bundle.main.url(forResource: "KernariumNativeBridgeResources", withExtension: "bundle") else {
                            throw NSError(domain: "org.linux-um-darwin.NativeBridge", code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "Native bridge resources are missing."])
                        }
                        #if targetEnvironment(simulator)
                        let resources = bundle.appendingPathComponent("ios-simulator")
                        #else
                        let resources = bundle.appendingPathComponent("ios")
                        #endif
                        // The guest has reserved its address space before V8 allocates its heap.
                        host = try KernariumNativeScriptHost(resources: resources)
                    }
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        self.connection = KernariumBridgeConnection(host: self.host!, connectedSocket: descriptor) { [weak self] error in
                            MainActor.assumeIsolated {
                                self?.connection = nil
                                if let error { print("Kernarium: iOS bridge disconnected: \(error.localizedDescription)") }
                                continuation.resume()
                            }
                        }
                    }
                    deadline = .now.advanced(by: .seconds(300))
                } catch {
                    Darwin.close(descriptor)
                    print("Kernarium: cannot initialize the iOS bridge: \(error.localizedDescription)")
                    return
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        connection?.close()
    }
}
