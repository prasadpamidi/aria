#if canImport(Darwin)
    import Foundation
    import Halyard
    import Network
    import os

    // MARK: - SystemDeviceConditions

    /// The device's real conditions for `AgentConfig.deviceConditions`
    /// (D2): `ProcessInfo`'s thermal state and Low Power Mode, the memory
    /// the app may still use (`os_proc_available_memory`, iOS only), and
    /// the network from an `NWPathMonitor` started when this is made.
    ///
    /// Whether the app is in front is the app's to say: pass
    /// `isForeground`, which reads it from its scene phase. Keep one
    /// instance for the app's life so the network monitor keeps running.
    public final class SystemDeviceConditions: DeviceConditionsReading, @unchecked Sendable {
        // MARK: Lifecycle

        public init(isForeground: @escaping @Sendable () async -> Bool = { true }) {
            self.isForeground = isForeground
            self.monitor.pathUpdateHandler = { [weak self] path in
                self?.store(Self.network(path))
            }
            self.monitor.start(queue: DispatchQueue(label: "com.halyard.device-conditions"))
        }

        deinit {
            self.monitor.cancel()
        }

        // MARK: Public

        public func read() async -> DeviceConditions {
            let info = ProcessInfo.processInfo
            return await DeviceConditions(
                thermal: Self.thermal(info.thermalState),
                lowPower: info.isLowPowerModeEnabled,
                availableMemoryBytes: Self.availableMemory(),
                network: self.network,
                foreground: self.isForeground()
            )
        }

        // MARK: Internal

        static func thermal(_ state: ProcessInfo.ThermalState) -> DeviceConditions.Thermal {
            switch state {
            case .nominal:
                .nominal
            case .fair:
                .fair
            case .serious:
                .serious
            case .critical:
                .critical
            @unknown default:
                .serious
            }
        }

        static func network(_ path: NWPath) -> DeviceConditions.Network {
            guard path.status == .satisfied else {
                return .offline
            }
            return path.isConstrained || path.isExpensive ? .constrained : .online
        }

        // MARK: Private

        private let monitor = NWPathMonitor()
        private let isForeground: @Sendable () async -> Bool
        private let lock = NSLock()
        private var latest: DeviceConditions.Network = .online

        private var network: DeviceConditions.Network {
            self.lock.withLock { self.latest }
        }

        private static func availableMemory() -> Int? {
            #if os(iOS) || os(visionOS)
                let available = os_proc_available_memory()
                return available > 0 ? Int(available) : nil
            #else
                return nil
            #endif
        }

        private func store(_ network: DeviceConditions.Network) {
            self.lock.withLock { self.latest = network }
        }
    }
#endif
