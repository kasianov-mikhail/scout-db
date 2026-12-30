//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

// Stored with the source until every affected vector acknowledges this revision.
// Keep the original vector IDs even if the week gains shards before a retry.
struct PendingWrite: Codable {
    static let field = "p_15"
    let token: String
    let payload: Data?
    var changes: [String: Change]

    struct Change: Codable {
        let metric: String
        let cells: [Int: Double]

        init(_ delta: VectorDelta) {
            metric = delta.kind.rawValue
            cells = delta.cells
        }

        func apply(to record: CKRecord) throws -> Bool {
            guard record.recordType == VectorSlot.recordType, record.recordID.recordName.hasPrefix("vector-") else {
                throw CKError(.invalidArguments)
            }

            let hours = VectorSlot.cellKeys.indices
            guard let kind = Metric(rawValue: metric), cells.keys.allSatisfy(hours.contains) else {
                throw CKError(.invalidArguments)
            }
            VectorDelta(kind: kind, cells: cells).apply(record: record)
            return kind.isReversible
        }
    }

    init(record: CKRecord, deltas: Deltas, token: String) {
        self.token = token
        self.payload = record[Self.field] as? Data
        self.changes = Dictionary(uniqueKeysWithValues: deltas.map { ($0.key.recordID.recordName, Change($0.value)) })
    }

    func store(in record: CKRecord) throws {
        if changes.isEmpty {
            record[Self.field] = payload
        } else {
            record[Self.field] = try PropertyListEncoder().encode(self)
        }
    }
}

extension CKRecord {
    var pendingWrite: PendingWrite? {
        get throws {
            // Ordinary payloads are JSON. Only an in-flight write uses a binary plist.
            guard let data = self[PendingWrite.field] as? Data, data.starts(with: "bplist".utf8) else {
                return nil
            }
            return try PropertyListDecoder().decode(PendingWrite.self, from: data)
        }
    }

    func payloadData(slot: String) throws -> Data? {
        if slot == PendingWrite.field, let pending = try pendingWrite {
            return pending.payload
        }
        return self[slot] as? Data
    }
}
