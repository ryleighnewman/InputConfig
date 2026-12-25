import Foundation
import IOKit
import IOKit.serial

enum RCN3Discovery {
    enum DiscoveryError: Error { case matchingFailed(kern_return_t) }

    // The properties belong to the nearest USB device, never to a hub above it.
    static func accepted(path: String, vendor: Int?, product: Int?) -> Bool {
        path.hasPrefix("/dev/cu.usbmodem") && vendor == 0x2ca3 && product == 0x1020
    }

    static func paths() throws -> [String] {
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue) else {
            throw DiscoveryError.matchingFailed(KERN_FAILURE)
        }
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard result == KERN_SUCCESS else { throw DiscoveryError.matchingFailed(result) }
        defer { IOObjectRelease(iterator) }
        var found = Set<String>()
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard
                let path = IORegistryEntryCreateCFProperty(
                    service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String
            else { continue }

            var current = service
            var owned: io_registry_entry_t = 0
            while true {
                var parent: io_registry_entry_t = 0
                guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else {
                    break
                }
                if owned != 0 { IOObjectRelease(owned) }
                owned = parent
                current = parent
                if IOObjectConformsTo(parent, "IOUSBHostDevice") != 0 {
                    let vendor =
                        IORegistryEntryCreateCFProperty(parent, "idVendor" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? NSNumber
                    let product =
                        IORegistryEntryCreateCFProperty(
                            parent, "idProduct" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                        as? NSNumber
                    if accepted(path: path, vendor: vendor?.intValue, product: product?.intValue) {
                        found.insert(path)
                    }
                    break
                }
            }
            if owned != 0 { IOObjectRelease(owned) }
        }
        return found.sorted()
    }
}
