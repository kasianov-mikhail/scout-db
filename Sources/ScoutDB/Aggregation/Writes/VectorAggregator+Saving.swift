//
// Copyright 2026 Mikhail Kasianov
//
// Use of this source code is governed by an MIT-style
// license that can be found in the LICENSE file or at
// https://opensource.org/licenses/MIT.

import CloudKit
import Foundation

private let baseBackoff = 0.1
private let maxBackoff = 2.0
let maxSaveRetry = 6

func conflictBackoff(attempt: Int) -> Duration {
    let window = min(maxBackoff, baseBackoff * pow(2, Double(attempt - 1)))
    return .seconds(Double.random(in: 0..<window))
}

extension VectorAggregator {
    struct Outcome {
        let lost: [CKRecord.ID: Int]
        let stranded: CKRecord?
    }

    func save(_ vectors: [CKRecord], prepare: ([CKRecord], Int) async throws -> [CKRecord]) async throws -> Outcome {
        var pending = vectors
        var lost: [CKRecord.ID: Int] = [:]

        for attempt in 0..<maxSaveRetry where !pending.isEmpty {
            if attempt > 0 {
                try await Task.sleep(for: conflictBackoff(attempt: attempt))
            }

            let prepared = try await prepare(pending, attempt)
            pending = []

            for chunk in prepared.chunked(size: maxBatchSize) {
                let results = try await database.saveIfUnchanged(chunk)
                guard results.count == chunk.count, Set(results.map(\.0)) == Set(chunk.map(\.recordID)) else {
                    throw CKError(.partialFailure)
                }

                for (id, result) in results {
                    switch result {
                    case .success(let saved):
                        await slots.keep(record: saved)
                    case .failure(let error):
                        guard let conflict = RecordConflictError(error: error) else {
                            throw error
                        }

                        await slots.keep(record: conflict.serverRecord)
                        lost[id, default: 0] += 1
                        pending.append(conflict.serverRecord)
                    }
                }
            }
        }

        return Outcome(lost: lost, stranded: pending.first)
    }
}
