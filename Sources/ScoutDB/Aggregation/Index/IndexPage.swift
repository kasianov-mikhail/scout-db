//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

struct IndexPage: Codable, Equatable {
    static let key = "b_00"

    let weeks: [Int64]
    let groups: [String]
    let shards: [String: Int]
    let sealed: Bool

    enum CodingKeys: String, CodingKey {
        case weeks
        case groups
        case sealed
        case shards
    }

    func weeks(range: Range<Date>?) -> [Date] {
        weeks.map(Date.init(millisecondsSince1970:)).filter { week in
            range.map(week.covers) ?? true
        }
    }

    init(weeks: [Int64], groups: [String], shards: [String: Int] = [:], sealed: Bool = false) {
        self.weeks = weeks
        self.groups = groups
        self.shards = shards
        self.sealed = sealed
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        weeks = try container.decode([Int64].self, forKey: .weeks)
        // Older readers require groups. Reject incomplete reads once this page has children.
        sealed = container.contains(.sealed)
        groups = try container.decode([String].self, forKey: sealed ? .sealed : .groups)
        shards = try container.decodeIfPresent([String: Int].self, forKey: .shards) ?? [:]
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encode(weeks, forKey: .weeks)
        try container.encode(groups, forKey: sealed ? .sealed : .groups)

        if !shards.isEmpty {
            try container.encode(shards, forKey: .shards)
        }
    }
}

extension CKRecord {
    var indexPage: IndexPage? {
        get {
            guard let data = self[IndexPage.key] as? Data else {
                return nil
            }
            return try? JSONDecoder().decode(IndexPage.self, from: data)
        }
        set {
            do {
                self[IndexPage.key] = try newValue.map { try JSONEncoder().encode($0) }
            } catch {
                print("Failed to encode the index page: \(error)")
                self[IndexPage.key] = nil
            }
        }
    }

    func indexPage(id: CKRecord.ID) throws -> IndexPage {
        guard let page = indexPage else {
            throw SchemaError.malformedRecord(id.recordName)
        }
        return page
    }
}
