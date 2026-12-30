//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

// The last vector save names the source revisions it applied. Before replacing
// that receipt a competing writer must acknowledge those revisions first.
struct VectorReceipt: Codable {
    let token: String
    let names: Set<String>
    let fallback: Bool

    var marker: String {
        guard fallback else {
            return token
        }
        return Self.nonzero(String(contentDigest(components: [token] + names.sorted()).prefix(22)))
    }

    static func makeToken() -> String {
        nonzero((0..<11).map { _ in UInt8.random(in: .min ... .max) }.hexString)
    }

    private static func nonzero(_ token: String) -> String {
        token.allSatisfy { $0 == "0" } ? String(repeating: "f", count: token.count) : token
    }

    var id: CKRecord.ID {
        CKRecord.ID(recordName: "receipt-" + marker)
    }

    var record: CKRecord {
        get throws {
            let record = CKRecord(recordType: "Entity", recordID: id)
            record[Envelope.entity] = "__receipt"
            record[Envelope.uuid] = id.recordName
            record[Envelope.version] = Int64(1)
            record["b_00"] = try PropertyListEncoder().encode(self)
            return record
        }
    }
}

extension VectorReceipt {
    init(record: CKRecord) throws {
        guard record[Envelope.entity] as? String == "__receipt", let data = record["b_00"] as? Data else {
            throw CKError(.invalidArguments)
        }

        self = try PropertyListDecoder().decode(Self.self, from: data)
        guard id == record.recordID else {
            throw CKError(.invalidArguments)
        }
    }
}

extension CKRecord {
    // Older readers sum every c_* value. Encode the token by the presence of
    // zeros beyond Sunday's last hour. Min and max are safe to replay as-is.
    private static let bits = (Date.hoursPerWeek..<256).map { "c_\($0)" }

    var receiptID: CKRecord.ID? {
        var bytes = [UInt8](repeating: 0, count: 11)
        let keys = Set(allKeys())
        for (index, key) in Self.bits.enumerated() where keys.contains(key) {
            bytes[index / 8] |= 1 << (index % 8)
        }

        guard bytes.contains(where: { $0 != 0 }) else {
            return nil
        }
        return CKRecord.ID(recordName: "receipt-" + bytes.hexString)
    }

    func mark(token: String) throws {
        guard token.count == 22, token.contains(where: { $0 != "0" }) else {
            throw CKError(.invalidArguments)
        }

        for (index, digit) in token.enumerated() {
            guard let nibble = digit.hexDigitValue else {
                throw CKError(.invalidArguments)
            }

            let start = (index / 2) * 8 + (index.isMultiple(of: 2) ? 4 : 0)
            for bit in 0..<4 {
                self[Self.bits[start + bit]] = nibble & (1 << bit) == 0 ? nil : 0.0
            }
        }
    }
}
