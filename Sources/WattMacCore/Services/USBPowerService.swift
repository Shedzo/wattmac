import Foundation
import IOKit

/// Reads connected external USB / USB-C peripherals and their allocated power directly from IOKit (zero sudo).
public struct USBPowerService: Sendable {
    public init() {}

    public func readSnapshot() -> USBPowerSnapshot {
        let devices = readExternalUSBDevices()
        let activeOutgoingPorts = countActiveOutgoingUSBCPorts()

        // If a USB-C port is actively supplying power (not a charger) with no enumerated USB device
        // (e.g. a power-only charging cable or USB-C DisplayPort-only monitor), surface a generic entry.
        var finalDevices = devices
        if finalDevices.isEmpty && activeOutgoingPorts > 0 {
            for idx in 1...activeOutgoingPorts {
                finalDevices.append(
                    USBDevicePower(
                        id: "usbc.port.\(idx)",
                        name: "Périphérique USB-C",
                        vendor: nil,
                        category: .displayOrHub,
                        allocatedMilliamps: 900,
                        voltageVolts: 5.0,
                        estimatedWatts: 2.5
                    )
                )
            }
        }

        return USBPowerSnapshot(
            devices: finalDevices.sorted { $0.estimatedWatts > $1.estimatedWatts },
            activeOutgoingUSBCPorts: activeOutgoingPorts
        )
    }

    // MARK: - IOUSBHostDevice Enumeration

    private func readExternalUSBDevices() -> [USBDevicePower] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var results: [USBDevicePower] = []
        var seenIDs: Set<String> = []

        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            // Skip built-in internal controllers/hubs/keyboards/cameras.
            if (props["Built-In"] as? Bool) == true { continue }
            if let nonRemovable = props["non-removable"] as? String, nonRemovable.lowercased() == "yes" { continue }

            let name = (props["USB Product Name"] as? String)
                ?? (props["kUSBProductString"] as? String)
                ?? ""
            guard !name.isEmpty else { continue }

            let lowerName = name.lowercased()
            if lowerName.contains("root hub") || lowerName.contains("internal") || lowerName.contains("t2") {
                continue
            }

            let vendor = (props["USB Vendor Name"] as? String)
                ?? (props["kUSBVendorString"] as? String)

            // Read real allocated current from Apple Silicon IOUSBHostDevice keys (in mA).
            let sinkAlloc = (props["UsbPowerSinkAllocation"] as? NSNumber)?.intValue ?? 0
            let currentOverride = (props["kUSBConfigurationCurrentOverride"] as? NSNumber)?.intValue ?? 0
            let sinkCap = (props["UsbPowerSinkCapability"] as? NSNumber)?.intValue ?? 0
            let busAvail = (props["Bus Power Available"] as? NSNumber)?.intValue ?? 0

            let allocatedMA = max(sinkAlloc, max(currentOverride, sinkCap > 0 ? sinkCap : (busAvail > 0 ? busAvail * 2 : 0)))
            // Ignore zero-power passive virtual interfaces.
            guard allocatedMA >= 100 else { continue }

            let serial = (props["kUSBSerialNumberString"] as? String) ?? ""
            let addr = (props["USB Address"] as? NSNumber)?.intValue ?? 0
            let id = serial.isEmpty ? "usb:\(name):\(addr)" : "usb:\(serial)"
            guard !seenIDs.contains(id) else { continue }
            seenIDs.insert(id)

            let category = classify(name: name, vendor: vendor, allocatedMA: allocatedMA)
            let estWatts = Self.estimateWatts(allocatedMA: allocatedMA, category: category)

            results.append(
                USBDevicePower(
                    id: id,
                    name: name,
                    vendor: vendor,
                    category: category,
                    allocatedMilliamps: allocatedMA,
                    voltageVolts: 5.0,
                    estimatedWatts: estWatts
                )
            )
        }

        return results
    }

    // MARK: - IOPort Outgoing USB-C Port Check

    private func countActiveOutgoingUSBCPorts() -> Int {
        guard let matching = IOServiceMatching("IOPort") else { return 0 }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return 0
        }
        defer { IOObjectRelease(iterator) }

        var count = 0
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }

            let portType = (props["PortTypeDescription"] as? String) ?? ""
            let active = (props["ConnectionActive"] as? Bool) ?? false
            guard portType == "USB-C", active else { continue }

            // Check child "Power In" feature: if Power In is active, this port is a charger (incoming power), not a drain!
            if !isReceivingChargerPower(portService: service) {
                count += 1
            }
        }
        return count
    }

    private func isReceivingChargerPower(portService: io_registry_entry_t) -> Bool {
        var childIterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(portService, kIOServicePlane, &childIterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(childIterator) }

        while true {
            let child = IOIteratorNext(childIterator)
            guard child != 0 else { break }
            defer { IOObjectRelease(child) }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(child, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }
            if (props["FeatureTypeDescription"] as? String) == "Power In" {
                return (props["Active"] as? Bool) == true
            }
        }
        return false
    }

    // MARK: - Classification & Realistic Power Estimation

    private func classify(name: String, vendor: String?, allocatedMA: Int) -> USBDeviceCategory {
        let lower = name.lowercased()
        let lowerVendor = (vendor ?? "").lowercased()

        if lower.contains("iphone") || lower.contains("ipad") || lower.contains("watch") || lower.contains("airpods") {
            return .appleMobile
        }
        if lower.contains("ssd") || lower.contains("pssd") || lower.contains("disk") || lower.contains("drive")
            || lower.contains("nvme") || lower.contains("storage") || lower.contains("sandisk") || lower.contains("lacie")
            || lower.contains("samsung") {
            return .storage
        }
        if lower.contains("hub") || lower.contains("dock") || lower.contains("display") || lower.contains("monitor")
            || lower.contains("hdmi") || lower.contains("ethernet") || lower.contains("thunderbolt") {
            return .displayOrHub
        }
        if lowerVendor.contains("apple") && allocatedMA >= 1500 {
            return .appleMobile
        }
        return .accessory
    }

    /// Estimates typical real draw from negotiated USB current allocation.
    public static func estimateWatts(allocatedMA: Int, category: USBDeviceCategory) -> Double {
        let maxWatts = (Double(allocatedMA) * 5.0) / 1000.0
        let dutyFactor: Double = switch category {
        case .appleMobile: 0.72  // Charging iPhone/iPad typically pulls ~70–85% of 2.4A allocation
        case .storage: 0.55      // External SSD active/idle mix
        case .displayOrHub: 0.60 // Hub/dock power overhead
        case .accessory: 0.45    // Mouse/keyboard/dongle
        }
        return max(0.2, maxWatts * dutyFactor)
    }
}
