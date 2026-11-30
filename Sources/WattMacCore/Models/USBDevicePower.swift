import Foundation

public enum USBDeviceCategory: String, Sendable, Equatable {
    case appleMobile   // iPhone, iPad, Apple Watch, AirPods
    case storage       // External SSD / HDD / Flash drive
    case displayOrHub  // USB-C Hub, Dock, Display
    case accessory     // Generic USB/USB-C peripheral

    public var symbolName: String {
        switch self {
        case .appleMobile: return "iphone"
        case .storage: return "externaldrive.fill"
        case .displayOrHub: return "cable.connector.horizontal"
        case .accessory: return "cable.connector"
        }
    }
}

/// Represents a connected external USB / USB-C device drawing power from the Mac.
public struct USBDevicePower: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let vendor: String?
    public let category: USBDeviceCategory
    /// Current allocated by macOS USB host controller in milliamps (e.g. 2400 mA for an iPhone).
    public let allocatedMilliamps: Int
    /// Bus voltage in Volts (5.0V for standard USB / Apple 2.4A).
    public let voltageVolts: Double
    /// Estimated real power draw in Watts (calibrated from allocated current & device class).
    public let estimatedWatts: Double

    public init(
        id: String,
        name: String,
        vendor: String? = nil,
        category: USBDeviceCategory,
        allocatedMilliamps: Int,
        voltageVolts: Double = 5.0,
        estimatedWatts: Double
    ) {
        self.id = id
        self.name = name
        self.vendor = vendor
        self.category = category
        self.allocatedMilliamps = allocatedMilliamps
        self.voltageVolts = voltageVolts
        self.estimatedWatts = estimatedWatts
    }

    public var allocatedMaxWatts: Double {
        (Double(allocatedMilliamps) * voltageVolts) / 1000.0
    }

    public var formattedAllocated: String {
        if allocatedMilliamps >= 1000 {
            return String(format: "%.1f A (%.1f W max)", Double(allocatedMilliamps) / 1000.0, allocatedMaxWatts)
        }
        return "\(allocatedMilliamps) mA"
    }
}

/// Snapshot of all external USB / USB-C peripherals currently drawing power from the Mac.
public struct USBPowerSnapshot: Sendable, Equatable {
    public let devices: [USBDevicePower]
    public let activeOutgoingUSBCPorts: Int

    public init(devices: [USBDevicePower] = [], activeOutgoingUSBCPorts: Int = 0) {
        self.devices = devices
        self.activeOutgoingUSBCPorts = activeOutgoingUSBCPorts
    }

    public static let empty = USBPowerSnapshot()

    public var totalAllocatedWatts: Double {
        devices.reduce(0) { $0 + $1.allocatedMaxWatts }
    }

    public var totalEstimatedWatts: Double {
        devices.reduce(0) { $0 + $1.estimatedWatts }
    }

    public var hasExternalDevices: Bool {
        !devices.isEmpty
    }
}
