import Foundation

/// Feature vector extracted from a live Mac telemetry snapshot for online power regression.
public struct PowerFeatureVector: Sendable, Equatable {
    public let brightness: Double      // 0.0...1.0
    public let totalCPUPercent: Double // e.g. 0...1200
    public let totalWakeupsPerSec: Double
    public let totalDiskMBPerSec: Double
    public let bluetoothOn: Bool
    public let wifiOn: Bool
    public let lowPowerMode: Bool
    /// Total allocated max power (in Watts) of connected external USB / USB-C peripherals (e.g. iPhone 12W).
    public let usbAllocatedWatts: Double

    public init(
        brightness: Double,
        totalCPUPercent: Double,
        totalWakeupsPerSec: Double,
        totalDiskMBPerSec: Double,
        bluetoothOn: Bool,
        wifiOn: Bool,
        lowPowerMode: Bool,
        usbAllocatedWatts: Double = 0
    ) {
        self.brightness = max(0, min(1, brightness))
        self.totalCPUPercent = max(0, totalCPUPercent)
        self.totalWakeupsPerSec = max(0, totalWakeupsPerSec)
        self.totalDiskMBPerSec = max(0, totalDiskMBPerSec)
        self.bluetoothOn = bluetoothOn
        self.wifiOn = wifiOn
        self.lowPowerMode = lowPowerMode
        self.usbAllocatedWatts = max(0, usbAllocatedWatts)
    }

    /// 8-element well-conditioned feature vector:
    /// [1, brightness^2, cpu/100, wakeups/1000, diskMB/100, bt, wifi, usbAllocatedW/10]
    public var asArray: [Double] {
        [
            1.0,
            brightness * brightness,
            totalCPUPercent / 100.0,
            totalWakeupsPerSec / 1000.0,
            totalDiskMBPerSec / 100.0,
            bluetoothOn ? 1.0 : 0.0,
            wifiOn ? 1.0 : 0.0,
            usbAllocatedWatts / 10.0
        ]
    }
}

/// Learned per-app extra power (e.g., hidden GPU / Media Engine / Camera drain observed causally).
public struct AppLearnedProfile: Codable, Sendable, Equatable {
    public var extraWatts: Double
    public var observations: Int
    public var lastUpdated: Date

    public init(extraWatts: Double, observations: Int, lastUpdated: Date = Date()) {
        self.extraWatts = extraWatts
        self.observations = observations
        self.lastUpdated = lastUpdated
    }
}

/// Immutable snapshot of the current learned parameters, safely read by EnergyScorer, Advice, and UI.
public struct LearnedPowerParameters: Sendable, Equatable {
    public let wIdle: Double          // Base SoC + RAM + OS idle Watts
    public let wScreenFull: Double    // Additional Watts at 100% display brightness (scales with b^2)
    public let wCpuPerCore: Double    // Watts per 100% CPU core
    public let wWakeupsPerK: Double   // Watts per 1000 idle wakeups/sec
    public let wDiskPer100MB: Double  // Watts per 100 MB/s disk I/O
    public let wBluetooth: Double     // Bluetooth radio Watts
    public let wWifi: Double          // Wi-Fi radio Watts
    public let wUsbPer10WAlloc: Double // Actual Watts drawn per 10W of USB-C allocated budget (e.g. 7.0 => 70%)
    public let appProfiles: [String: AppLearnedProfile]
    public let sampleCount: Int
    public let causalEventCount: Int
    public let emaAbsErrorWatts: Double
    public let calibrationPercent: Int

    public static let physicalDefaults = LearnedPowerParameters(
        wIdle: 3.0,
        wScreenFull: 3.5,
        wCpuPerCore: 2.8,
        wWakeupsPerK: 0.45,
        wDiskPer100MB: 1.0,
        wBluetooth: 0.35,
        wWifi: 0.65,
        wUsbPer10WAlloc: 7.0,
        appProfiles: [:],
        sampleCount: 0,
        causalEventCount: 0,
        emaAbsErrorWatts: 0,
        calibrationPercent: 0
    )

    public var calibrationLabel: String {
        switch calibrationPercent {
        case 0..<15: return "Initialisation physique"
        case 15..<60: return "Apprentissage en cours"
        case 60..<90: return "Calibré sur ce Mac"
        default: return "Haute précision"
        }
    }

    public func predictTotalWatts(for features: PowerFeatureVector) -> Double {
        let x = features.asArray
        let w = [wIdle, wScreenFull, wCpuPerCore, wWakeupsPerK, wDiskPer100MB, wBluetooth, wWifi, wUsbPer10WAlloc]
        var sum = 0.0
        for i in 0..<w.count {
            sum += w[i] * x[i]
        }
        return max(1.0, sum)
    }

    public func estimatedUSBWatts(allocatedWatts: Double) -> Double {
        guard allocatedWatts > 0.05 else { return 0 }
        return max(0, (allocatedWatts / 10.0) * wUsbPer10WAlloc)
    }

    /// Learned hardware floor (idle SoC + current display brightness + active radios) that cannot be removed by quitting apps.
    public func estimatedHardwareFloorWatts(brightness: Double?, bluetoothOn: Bool?, wifiOn: Bool?) -> Double {
        let b = max(0, min(1, brightness ?? 0.55))
        let screenW = wScreenFull * (b * b)
        let btW = (bluetoothOn ?? false) ? wBluetooth : 0
        let wifiW = (wifiOn ?? true) ? wWifi : 0
        return max(1.8, wIdle + screenW + btW + wifiW)
    }

    /// Learned savings from reducing display brightness from `from` to `to`.
    public func estimatedBrightnessSavings(from current: Double, to target: Double) -> Double {
        let c = max(0, min(1, current))
        let t = max(0, min(1, target))
        guard c > t else { return 0 }
        return max(0.2, wScreenFull * (c * c - t * t))
    }

    /// Returns learned hidden GPU/Media extra watts for an app when it is actively running.
    public func learnedExtraWatts(for appID: String, cpuPercent: Double, wakeupsPerSec: Double) -> Double {
        guard let profile = appProfiles[appID], profile.extraWatts > 0.15 else { return 0 }
        let activityFactor = min(1.0, max(cpuPercent / 5.0, wakeupsPerSec / 60.0))
        return profile.extraWatts * max(0.25, activityFactor)
    }
}

/// On-device adaptive power model using Exponentially Weighted Ridge Normal Equations (A*w = b)
/// solved via bounded Projected Gauss-Seidel initialized with Cholesky on a strictly positive-definite
/// information matrix A.
///
/// Mathematically guaranteed SPD forever — even when features are 100% collinear (e.g. Wi-Fi & BT always ON).
public final class AdaptivePowerModel: @unchecked Sendable {
    private static let dim = 8
    private static let schemaVersion = 3
    private static let forgettingFactor: Double = 0.995

    private static let priorWeights: [Double] = [
        3.0,   // wIdle
        3.5,   // wScreenFull
        2.8,   // wCpuPerCore
        0.45,  // wWakeupsPerK
        1.0,   // wDiskPer100MB
        0.35,  // wBluetooth
        0.65,  // wWifi
        7.0    // wUsbPer10WAlloc (70% of allocated USB-C budget)
    ]

    /// Bayesian prior strength (precision A0_ii) per feature.
    /// Higher precision on radios keeps them anchored to physical priors unless toggled,
    /// while lower precision on idle/screen/CPU/USB lets them adapt quickly to each Mac.
    private static let priorPrecision: [Double] = [
        2.0,   // wIdle
        2.0,   // wScreenFull
        1.5,   // wCpuPerCore
        4.0,   // wWakeupsPerK
        4.0,   // wDiskPer100MB
        8.0,   // wBluetooth
        8.0,   // wWifi
        3.0    // wUsbPer10WAlloc
    ]

    private static let minBounds: [Double] = [1.5, 0.8, 1.0, 0.05, 0.10, 0.05, 0.10, 1.5]
    private static let maxBounds: [Double] = [8.5, 8.0, 6.5, 1.50, 2.50, 1.00, 1.60, 10.5]

    private struct PersistedState: Codable {
        var version: Int
        var weights: [Double]
        /// Strictly positive-definite information matrix A = A0 + sum(w_k * x_k * x_k^T)
        var infoMatrix: [[Double]]
        /// Right-hand side vector b = A0*w0 + sum(w_k * x_k * y_k)
        var targetVector: [Double]
        var sampleCount: Int
        var causalEventCount: Int
        var emaAbsErrorWatts: Double
        var minSeenBrightness: Double
        var maxSeenBrightness: Double
        var minSeenCPU: Double
        var maxSeenCPU: Double
        var appProfiles: [String: AppLearnedProfile]
    }

    private let lock = NSLock()
    private let storageURL: URL?
    private var state: PersistedState
    private var unsavedUpdates: Int = 0

    public init(storageURL: URL? = AdaptivePowerModel.defaultStorageURL()) {
        self.storageURL = storageURL
        if let url = storageURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data),
           decoded.version == Self.schemaVersion,
           decoded.weights.count == Self.dim,
           decoded.infoMatrix.count == Self.dim,
           decoded.targetVector.count == Self.dim {
            self.state = decoded
        } else {
            // Automatically start fresh if schema changed (e.g. migrating away from legacy v1 covariance).
            self.state = Self.freshState()
        }
    }

    public static func defaultStorageURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("WattMac", isDirectory: true)
            .appendingPathComponent("power-model-v2.json")
    }

    // MARK: - Read Parameters

    public func currentParameters() -> LearnedPowerParameters {
        lock.lock()
        defer { lock.unlock() }
        return buildParametersLocked()
    }

    // MARK: - Online Learning (Guaranteed SPD Normal Equations + Huber Robust Weighting)

    /// Ingests one real `(features, actualSystemWatts)` observation from IOKit.
    public func observe(features: PowerFeatureVector, actualWatts: Double, weightMultiplier: Double = 1.0) {
        guard actualWatts >= 1.2 && actualWatts <= 140.0 else { return }

        lock.lock()
        defer { lock.unlock() }

        let x = features.asArray
        let predicted = dot(state.weights, x)
        let rawError = actualWatts - predicted
        let absErr = abs(rawError)

        // Huber robust weight: down-weight transient GPU/media/charger spikes so they don't skew hardware weights.
        let huberWeight: Double
        if absErr <= 3.0 || state.sampleCount < 10 {
            huberWeight = 1.0
        } else {
            huberWeight = 3.0 / absErr
        }
        let sampleWeight = max(0.15, weightMultiplier * huberWeight)

        // Exponentially forget old samples while continuously anchoring to Bayesian physical prior (A0, b0):
        //   A <- lambda * A + (1 - lambda) * A0 + w * (x * x^T)
        //   b <- lambda * b + (1 - lambda) * b0 + w * (x * y)
        // Because A0 > 0 and w*x*x^T >= 0, A is mathematically guaranteed SPD forever!
        let lambda = Self.forgettingFactor
        let anchor = 1.0 - lambda

        for i in 0..<Self.dim {
            let priorB = Self.priorPrecision[i] * Self.priorWeights[i]
            state.targetVector[i] = lambda * state.targetVector[i] + anchor * priorB + sampleWeight * x[i] * actualWatts
            for j in 0..<Self.dim {
                let priorA = (i == j) ? Self.priorPrecision[i] : 0.0
                state.infoMatrix[i][j] = lambda * state.infoMatrix[i][j] + anchor * priorA + sampleWeight * x[i] * x[j]
            }
        }

        // Solve bounded Ridge optimization: min_w 0.5 * w^T A w - b^T w  s.t. minBounds <= w <= maxBounds
        state.weights = Self.solveBoundedSPD(
            A: state.infoMatrix,
            b: state.targetVector,
            initialGuess: state.weights
        )

        // Track accuracy & real feature diversity
        state.sampleCount += 1
        if state.sampleCount == 1 {
            state.emaAbsErrorWatts = absErr
        } else {
            state.emaAbsErrorWatts = 0.92 * state.emaAbsErrorWatts + 0.08 * absErr
        }
        state.minSeenBrightness = min(state.minSeenBrightness, features.brightness)
        state.maxSeenBrightness = max(state.maxSeenBrightness, features.brightness)
        state.minSeenCPU = min(state.minSeenCPU, features.totalCPUPercent)
        state.maxSeenCPU = max(state.maxSeenCPU, features.totalCPUPercent)

        unsavedUpdates += 1
        if unsavedUpdates >= 10 {
            saveLocked()
            unsavedUpdates = 0
        }
    }

    // MARK: - Causal Learning (Before/After Clean or Advice Actions)

    /// Learns from a real before/after observation after quitting or freezing a single app.
    public func recordCausalSingleAppQuit(
        appID: String,
        predictedCPUWatts: Double,
        wattsBefore: Double,
        wattsAfter: Double
    ) {
        guard wattsBefore >= 1.5 && wattsAfter >= 1.0 else { return }
        let observedDrop = wattsBefore - wattsAfter
        guard observedDrop >= -0.5 && observedDrop <= 45.0 else { return }

        lock.lock()
        defer { lock.unlock() }

        let hiddenExtra = max(0.0, min(22.0, observedDrop - predictedCPUWatts))
        if var existing = state.appProfiles[appID] {
            let alpha = 0.35
            existing.extraWatts = (1.0 - alpha) * existing.extraWatts + alpha * hiddenExtra
            existing.observations += 1
            existing.lastUpdated = Date()
            state.appProfiles[appID] = existing
        } else if hiddenExtra >= 0.35 {
            state.appProfiles[appID] = AppLearnedProfile(
                extraWatts: hiddenExtra,
                observations: 1,
                lastUpdated: Date()
            )
        }

        state.causalEventCount += 1
        saveLocked()
    }

    /// Learns directly from a real before/after hardware change (brightness, Bluetooth, Wi-Fi, or preset).
    public func recordCausalHardwareDelta(
        featuresBefore: PowerFeatureVector,
        featuresAfter: PowerFeatureVector,
        wattsBefore: Double,
        wattsAfter: Double
    ) {
        guard wattsBefore >= 1.5 && wattsAfter >= 1.0 else { return }
        let deltaW = wattsBefore - wattsAfter
        guard abs(deltaW) <= 25.0 else { return }

        // Ingest both endpoints + a direct differential observation (dx, dW) into the SPD information matrix!
        observe(features: featuresBefore, actualWatts: wattsBefore, weightMultiplier: 2.0)
        observe(features: featuresAfter, actualWatts: wattsAfter, weightMultiplier: 2.0)

        let x1 = featuresBefore.asArray
        let x2 = featuresAfter.asArray
        var dx = [Double](repeating: 0, count: Self.dim)
        var normSq = 0.0
        for i in 0..<Self.dim {
            dx[i] = x1[i] - x2[i]
            normSq += dx[i] * dx[i]
        }

        lock.lock()
        defer { lock.unlock() }

        // Direct difference equation dx^T w ≈ dW cancels out all constant/unmeasured baseline load!
        if normSq >= 0.04 {
            let diffWeight = 3.0
            for i in 0..<Self.dim {
                state.targetVector[i] += diffWeight * dx[i] * deltaW
                for j in 0..<Self.dim {
                    state.infoMatrix[i][j] += diffWeight * dx[i] * dx[j]
                }
            }
            state.weights = Self.solveBoundedSPD(
                A: state.infoMatrix,
                b: state.targetVector,
                initialGuess: state.weights
            )
        }

        state.causalEventCount += 1
        saveLocked()
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        state = Self.freshState()
        unsavedUpdates = 0
        if let url = storageURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    public func flushToDisk() {
        lock.lock()
        defer { lock.unlock() }
        saveLocked()
        unsavedUpdates = 0
    }

    // MARK: - Numerically Guaranteed SPD Solver (Cholesky + Projected Gauss-Seidel)

    private static func solveBoundedSPD(A: [[Double]], b: [Double], initialGuess: [Double]) -> [Double] {
        // 1. Exact unconstrained solution via Cholesky A = L * L^T (fast & exact for 7x7 SPD)
        if let unconstrained = solveCholesky(A: A, b: b) {
            let allInBounds = (0..<dim).allSatisfy {
                unconstrained[$0] >= minBounds[$0] && unconstrained[$0] <= maxBounds[$0]
            }
            if allInBounds {
                return unconstrained
            }
        }

        // 2. If any coordinate hits a physical bound, solve the exact box-constrained QP via Projected Gauss-Seidel.
        // Guaranteed monotone convergence because A is strictly positive definite!
        var w = initialGuess
        for i in 0..<dim {
            w[i] = max(minBounds[i], min(maxBounds[i], w[i]))
        }
        for _ in 0..<40 {
            var maxDelta = 0.0
            for i in 0..<dim {
                let diag = A[i][i]
                guard diag > 1e-9 else { continue }
                var sum = b[i]
                for j in 0..<dim where j != i {
                    sum -= A[i][j] * w[j]
                }
                let candidate = max(minBounds[i], min(maxBounds[i], sum / diag))
                maxDelta = max(maxDelta, abs(candidate - w[i]))
                w[i] = candidate
            }
            if maxDelta < 1e-6 { break }
        }
        return w
    }

    private static func solveCholesky(A: [[Double]], b: [Double]) -> [Double]? {
        var L = Array(repeating: Array(repeating: 0.0, count: dim), count: dim)
        for i in 0..<dim {
            for j in 0...i {
                var sum = A[i][j]
                for k in 0..<j {
                    sum -= L[i][k] * L[j][k]
                }
                if i == j {
                    guard sum > 1e-10 else { return nil }
                    L[i][j] = sqrt(sum)
                } else {
                    L[i][j] = sum / L[j][j]
                }
            }
        }

        // Forward substitution: L * y = b
        var y = [Double](repeating: 0, count: dim)
        for i in 0..<dim {
            var sum = b[i]
            for k in 0..<i {
                sum -= L[i][k] * y[k]
            }
            y[i] = sum / L[i][i]
        }

        // Back substitution: L^T * w = y
        var w = [Double](repeating: 0, count: dim)
        for i in stride(from: dim - 1, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<dim {
                sum -= L[k][i] * w[k]
            }
            w[i] = sum / L[i][i]
        }
        return w
    }

    // MARK: - Internals

    private static func freshState() -> PersistedState {
        var info = Array(repeating: Array(repeating: 0.0, count: dim), count: dim)
        var rhs = [Double](repeating: 0.0, count: dim)
        for i in 0..<dim {
            info[i][i] = priorPrecision[i]
            rhs[i] = priorPrecision[i] * priorWeights[i]
        }
        return PersistedState(
            version: schemaVersion,
            weights: priorWeights,
            infoMatrix: info,
            targetVector: rhs,
            sampleCount: 0,
            causalEventCount: 0,
            emaAbsErrorWatts: 0,
            minSeenBrightness: 1.0,
            maxSeenBrightness: 0.0,
            minSeenCPU: 999.0,
            maxSeenCPU: 0.0,
            appProfiles: [:]
        )
    }

    private func buildParametersLocked() -> LearnedPowerParameters {
        let sampleScore = min(1.0, Double(state.sampleCount) / 400.0) * 40.0
        let brightnessSpan = max(0, state.maxSeenBrightness - state.minSeenBrightness)
        let cpuSpan = max(0, state.maxSeenCPU - state.minSeenCPU)
        let brightnessScore = min(1.0, brightnessSpan / 0.40) * 20.0
        let cpuScore = min(1.0, cpuSpan / 120.0) * 20.0
        let causalScore = min(1.0, Double(state.causalEventCount) / 6.0) * 20.0
        let rawPct = state.sampleCount == 0 ? 0 : Int((sampleScore + brightnessScore + cpuScore + causalScore).rounded())
        let calibrationPct = max(0, min(100, rawPct))

        return LearnedPowerParameters(
            wIdle: state.weights[0],
            wScreenFull: state.weights[1],
            wCpuPerCore: state.weights[2],
            wWakeupsPerK: state.weights[3],
            wDiskPer100MB: state.weights[4],
            wBluetooth: state.weights[5],
            wWifi: state.weights[6],
            wUsbPer10WAlloc: state.weights[7],
            appProfiles: state.appProfiles,
            sampleCount: state.sampleCount,
            causalEventCount: state.causalEventCount,
            emaAbsErrorWatts: state.emaAbsErrorWatts,
            calibrationPercent: calibrationPct
        )
    }

    private func dot(_ a: [Double], _ b: [Double]) -> Double {
        var s = 0.0
        for i in 0..<min(a.count, b.count) {
            s += a[i] * b[i]
        }
        return s
    }

    private func saveLocked() {
        guard let url = storageURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
