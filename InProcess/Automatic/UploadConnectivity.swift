import Network
import Foundation

@MainActor final class UploadConnectivity {
    private let monitor = NWPathMonitor()
    private var hasObservedPath = false

    init(
        coordinator: UploadCoordinator,
        onStateChange: (@MainActor (_ online: Bool, _ expensive: Bool, _ constrained: Bool) -> Void)? = nil,
        onReconnect: (@MainActor () async -> Void)? = nil
    ) {
        monitor.pathUpdateHandler = { [weak self, weak coordinator] path in
            let isOnline = path.status == .satisfied
            let isExpensive = path.isExpensive
            let isConstrained = path.isConstrained
            Task { @MainActor in
                guard let self else { return }
                let wasOnline = coordinator?.online ?? true
                let wasExpensive = coordinator?.expensive ?? false
                let wasConstrained = coordinator?.constrained ?? false
                if !self.hasObservedPath || wasOnline != isOnline || wasExpensive != isExpensive || wasConstrained != isConstrained {
                    DevelopmentLog.shared.emit(.connectivity, .network, [.online: .flag(isOnline), .expensive: .flag(isExpensive)])
                }
                coordinator?.online = isOnline
                coordinator?.expensive = isExpensive
                coordinator?.constrained = isConstrained
                onStateChange?(isOnline, isExpensive, isConstrained)

                let recovered = self.hasObservedPath && isOnline && (!wasOnline || (wasExpensive && !isExpensive) || (wasConstrained && !isConstrained))
                self.hasObservedPath = true
                if recovered {
                    await coordinator?.connectivityRestored()
                    await onReconnect?()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.xdjs.InProcess.connectivity"))
    }
    deinit { monitor.cancel() }
    static func current() async -> (online: Bool, expensive: Bool, constrained: Bool) {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.pathUpdateHandler = nil; monitor.cancel()
                continuation.resume(returning: (path.status == .satisfied, path.isExpensive, path.isConstrained))
            }
            monitor.start(queue: DispatchQueue(label: "com.xdjs.InProcess.extension-connectivity"))
        }
    }
}
