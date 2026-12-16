import Darwin
import Foundation
import dnssd

/// A connection per hostname lets us withdraw both records together. All DNS-SD
/// calls, callbacks and releases are serialized on the main queue.
final class BonjourName {
    private var connection: DNSServiceRef?
    private var registrations = Set<DNSRecordRef>()
    private let changed: (BonjourName) -> Void
    private(set) var error: String?
    private var retryAfter: Date?
    var shouldRetry: Bool { retryAfter.map { $0 <= Date() } ?? false }
    var ready: Bool { registrations.count == 2 && error == nil }

    init(_ hostname: String, changed: @escaping (BonjourName) -> Void) {
        self.changed = changed
        var code = DNSServiceCreateConnection(&connection)
        if code == 0, let connection {
            code = DNSServiceSetDispatchQueue(connection, .main)
            if code == 0 {
                var ipv4 = inet_addr("127.0.0.1")
                code = register(hostname, type: kDNSServiceType_A, address: &ipv4)
            }
            if code == 0 {
                // With only an A record, macOS can wait five seconds for AAAA.
                var ipv6 = in6addr_loopback
                code = register(hostname, type: kDNSServiceType_AAAA, address: &ipv6)
            }
        }
        if code != 0 { fail(code) }
    }

    deinit { close() }

    private func close() {
        if let connection { DNSServiceRefDeallocate(connection) }
        connection = nil
    }

    private func register<T>(_ name: String, type: Int, address: inout T) -> DNSServiceErrorType {
        guard let connection else { return DNSServiceErrorType(kDNSServiceErr_BadReference) }
        var record: DNSRecordRef?
        return withUnsafeBytes(of: &address) { bytes in
            DNSServiceRegisterRecord(
                connection, &record, UInt32(kDNSServiceFlagsUnique), kDNSServiceInterfaceIndexLocalOnly,
                name + ".", UInt16(type), UInt16(kDNSServiceClass_IN),
                UInt16(bytes.count), bytes.baseAddress!, 0,
                { _, record, _, code, context in
                    guard let context else { return }
                    let owner = Unmanaged<BonjourName>.fromOpaque(context).takeUnretainedValue()
                    if code != 0 {
                        owner.fail(code)
                    } else if let record {
                        owner.registrations.insert(record)
                    }
                    owner.changed(owner)
                }, Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }

    private func fail(_ code: DNSServiceErrorType) {
        if code != kDNSServiceErr_NameConflict { retryAfter = Date().addingTimeInterval(5) }
        error = code == kDNSServiceErr_NameConflict
            ? "Bonjour name already in use. Choose another hostname."
            : "Bonjour registration failed (\(code))."
        close()
    }
}
