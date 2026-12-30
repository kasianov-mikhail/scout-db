//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct EntityDecoder {
    let definition: EntityDefinition

    private let jsonDecoder = JSONDecoder()

    func decode(record: CKRecord) throws -> EntityRecord {
        guard let version = record[Envelope.version] as? Int64 else {
            throw SchemaError.staleSchema(entity: definition.entity, version: 0)
        }
        guard version <= definition.version else {
            throw SchemaError.staleSchema(entity: definition.entity, version: Int(version))
        }

        var values: [String: RecordValue] = [:]
        for field in definition.fields(version: Int(version)) {
            switch field.storage {
            case .slot(_, let slot):
                var value = record[slot].flatMap(RecordValue.init(native:))
                if let decoded = value, field.type.isList, decoded.isEmptyList {
                    value = field.type.emptyList
                }
                values[field.name] = value

            case .payload(let slot):
                values[field.name] = try record.payloadData(slot: slot).map {
                    try jsonDecoder.decode(RecordValue.self, from: $0)
                }
            }
        }

        return EntityRecord(
            entity: definition.entity,
            uuid: record.recordID.recordName,
            schemaVersion: Int(version),
            values: values
        )
    }
}

extension RecordValue {
    fileprivate init?(native: Any) {
        switch native {
        case let value as String:
            self = .string(value)
        case let value as Date:
            self = .date(value)
        case let value as Data:
            self = .bytes(value)
        case let value as CKRecord.Reference:
            self = .reference(value.recordID.recordName)
        case let value as CKAsset:
            guard let url = value.fileURL, let data = FileManager.default.contents(atPath: url.path) else {
                return nil
            }
            self = .asset(data)
        case let value as [String]:
            self = .strings(value)
        case let value as [Date]:
            self = .dates(value)
        case let value as [CKRecord.Reference]:
            self = .references(value.map(\.recordID.recordName))
        case let value as [Data]:
            self = .blobs(value)
        case let value as [NSNumber]:
            if value.contains(where: { CFNumberIsFloatType($0) }) {
                self = .doubles(value.map(\.doubleValue))
            } else {
                self = .ints(value.map(\.int64Value))
            }
        case let value as NSNumber where CFNumberIsFloatType(value):
            self = .double(value.doubleValue)
        case let value as NSNumber:
            self = .int(value.int64Value)
        default:
            return nil
        }
    }
}
