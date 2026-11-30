import Foundation
import IOKit
import IOKit.ps

/// Reads real-time battery status, Wh capacity, and power draw in Watts directly from IOKit (no sudo required).
public struct BatteryService: Sendable {
    public init() {}

    public func readSnapshot() -> BatterySnapshot {
        let iops = readIOPSPowerSource()
        let smart = readAppleSmartBattery()

        guard iops.hasBattery || smart.found else {
            return .unavailable
        }

        let percentage = iops.percentage ?? smart.percentage ?? 0
        let externalConnected = smart.externalConnected ?? iops.externalConnected ?? false
        let isCharging = smart.isCharging ?? iops.isCharging ?? false
        let fullyCharged = smart.fullyCharged ?? (externalConnected && percentage >= 100 && !isCharging)

        let state: PowerSourceState
        if !externalConnected {
            state = .battery
        } else if isCharging {
            state = .charging
        } else if fullyCharged {
            state = .charged
        } else {
            state = .acPower
        }

        let batteryFlowWatts = smart.batteryFlowWatts ?? 0
        let systemWatts: Double
        if let loadWatts = smart.systemLoadWatts, loadWatts > 0.05 {
            systemWatts = loadWatts
        } else if !externalConnected && batteryFlowWatts < 0 {
            systemWatts = abs(batteryFlowWatts)
        } else if let powerIn = smart.systemPowerInWatts, powerIn > 0.05 {
            let chargingPortion = max(0, batteryFlowWatts)
            systemWatts = max(0, powerIn - chargingPortion)
        } else {
            systemWatts = abs(batteryFlowWatts)
        }

        let timeRemaining = iops.timeRemainingMinutes ?? smart.timeRemainingMinutes

        return BatterySnapshot(
            hasBattery: true,
            percentage: max(0, min(100, percentage)),
            state: state,
            systemWatts: systemWatts,
            batteryFlowWatts: batteryFlowWatts,
            timeRemainingMinutes: timeRemaining,
            remainingWh: smart.remainingWh,
            maxWh: smart.maxWh,
            cycleCount: smart.cycleCount,
            healthPercentage: smart.healthPercentage,
            temperatureCelsius: smart.temperatureCelsius,
            timestamp: Date()
        )
    }

    // MARK: - IOPowerSources (matches macOS menu bar percentage & time remaining)

    private struct IOPSData {
        var hasBattery = false
        var percentage: Int?
        var externalConnected: Bool?
        var isCharging: Bool?
        var timeRemainingMinutes: Int?
    }

    private func readIOPSPowerSource() -> IOPSData {
        var result = IOPSData()
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return result
        }

        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if let type = desc[kIOPSTypeKey] as? String, type == kIOPSInternalBatteryType {
                result.hasBattery = true
                if let current = desc[kIOPSCurrentCapacityKey] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
                   maxCap > 0 {
                    result.percentage = Int((Double(current) / Double(maxCap) * 100.0).rounded())
                }
                if let powerState = desc[kIOPSPowerSourceStateKey] as? String {
                    result.externalConnected = (powerState == kIOPSACPowerValue)
                }
                if let charging = desc[kIOPSIsChargingKey] as? Bool {
                    result.isCharging = charging
                }
                if let toEmpty = desc[kIOPSTimeToEmptyKey] as? Int, toEmpty > 0 {
                    result.timeRemainingMinutes = toEmpty
                } else if let toFull = desc[kIOPSTimeToFullChargeKey] as? Int, toFull > 0 {
                    result.timeRemainingMinutes = toFull
                }
                break
            }
        }
        return result
    }

    // MARK: - AppleSmartBattery IORegistry (Voltage, InstantAmperage, SystemLoad, Wh)

    private struct SmartBatteryData {
        var found = false
        var percentage: Int?
        var externalConnected: Bool?
        var isCharging: Bool?
        var fullyCharged: Bool?
        var batteryFlowWatts: Double?
        var systemLoadWatts: Double?
        var systemPowerInWatts: Double?
        var remainingWh: Double?
        var maxWh: Double?
        var timeRemainingMinutes: Int?
        var cycleCount: Int?
        var healthPercentage: Int?
        var temperatureCelsius: Double?
    }

    private func readAppleSmartBattery() -> SmartBatteryData {
        var result = SmartBatteryData()
        guard let matching = IOServiceMatching("AppleSmartBattery") else {
            return result
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else {
            return result
        }
        defer { IOObjectRelease(service) }

        var propsRef: Unmanaged<CFMutableDictionary>?
        let status = IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0)
        guard status == KERN_SUCCESS,
              let props = propsRef?.takeRetainedValue() as? [String: Any] else {
            return result
        }

        result.found = true
        result.externalConnected = props["ExternalConnected"] as? Bool
        result.isCharging = props["IsCharging"] as? Bool
        result.fullyCharged = props["FullyCharged"] as? Bool
        result.cycleCount = (props["CycleCount"] as? NSNumber)?.intValue

        if let cur = (props["CurrentCapacity"] as? NSNumber)?.doubleValue,
           let maxCap = (props["MaxCapacity"] as? NSNumber)?.doubleValue,
           maxCap > 0 {
            result.percentage = Int((cur / maxCap * 100.0).rounded())
        }

        let rawCurrentMAH = (props["AppleRawCurrentCapacity"] as? NSNumber)?.doubleValue
        let rawMaxMAH = (props["AppleRawMaxCapacity"] as? NSNumber)?.doubleValue
            ?? (props["NominalChargeCapacity"] as? NSNumber)?.doubleValue
        let designMAH = (props["DesignCapacity"] as? NSNumber)?.doubleValue

        if let rawMaxMAH, let designMAH, designMAH > 0 {
            let health = Int((rawMaxMAH / designMAH * 100.0).rounded())
            result.healthPercentage = max(1, min(100, health))
        }

        let voltageMV = (props["Voltage"] as? NSNumber)?.int64Value ?? 0
        if voltageMV > 0 {
            let ampNum = (props["InstantAmperage"] as? NSNumber) ?? (props["Amperage"] as? NSNumber)
            if let ampNum {
                let signedAmperageMA = Int64(bitPattern: ampNum.uint64Value)
                result.batteryFlowWatts = Double(voltageMV) * Double(signedAmperageMA) / 1_000_000.0
            }

            // Compute real stored energy in Watt-hours (mAh * mV / 1e6).
            if let rawCurrentMAH, rawCurrentMAH > 0 {
                result.remainingWh = (rawCurrentMAH * Double(voltageMV)) / 1_000_000.0
            }
            if let rawMaxMAH, rawMaxMAH > 0 {
                result.maxWh = (rawMaxMAH * Double(voltageMV)) / 1_000_000.0
            }
        }

        if let telemetry = props["PowerTelemetryData"] as? [String: Any] {
            if let loadMW = (telemetry["SystemLoad"] as? NSNumber)?.doubleValue, loadMW > 0 {
                result.systemLoadWatts = loadMW / 1000.0
            }
            if let powerInMW = (telemetry["SystemPowerIn"] as? NSNumber)?.doubleValue, powerInMW > 0 {
                result.systemPowerInWatts = powerInMW / 1000.0
            }
        }

        if let rawTemp = (props["Temperature"] as? NSNumber)?.doubleValue {
            let celsius = rawTemp / 100.0
            if celsius > 5.0 && celsius < 90.0 {
                result.temperatureCelsius = celsius
            }
        }

        if let timeRem = (props["TimeRemaining"] as? NSNumber)?.intValue,
           timeRem > 0, timeRem < 65535 {
            result.timeRemainingMinutes = timeRem
        } else if let avgEmpty = (props["AvgTimeToEmpty"] as? NSNumber)?.intValue,
                  avgEmpty > 0, avgEmpty < 65535 {
            result.timeRemainingMinutes = avgEmpty
        }

        return result
    }
}
