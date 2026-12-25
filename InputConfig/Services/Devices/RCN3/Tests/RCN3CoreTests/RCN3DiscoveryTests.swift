import Testing

@testable import RCN3Core

@Test func candidateFiltering() {
    #expect(RCN3Discovery.accepted(path: "/dev/cu.usbmodem1103", vendor: 0x2ca3, product: 0x1020))
    #expect(!RCN3Discovery.accepted(path: "/dev/tty.usbmodem1103", vendor: 0x2ca3, product: 0x1020))
    #expect(!RCN3Discovery.accepted(path: "/dev/cu.Bluetooth-Incoming-Port", vendor: 0x2ca3, product: 0x1020))
    #expect(!RCN3Discovery.accepted(path: "/dev/cu.usbmodem1", vendor: 0x2ca3, product: 0x1021))
    #expect(!RCN3Discovery.accepted(path: "/dev/cu.usbmodem1", vendor: nil, product: 0x1020))
}
