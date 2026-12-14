import CryptoKit
import Foundation
import NaturalLanguage

actor SemanticRecall {
    static let shared = SemanticRecall()
    private var language: NLLanguage?
    private var model: NLEmbedding?
    private var vectors: [SHA256.Digest: [Double]] = [:]

    nonisolated func ranked(_ documents: [String], query: String) async -> [Int] {
        let original = Array(documents.indices)
        guard !query.isEmpty, !documents.isEmpty, !Task.isCancelled else { return original }
        let (stream, continuation) = AsyncStream<[Int]>.makeStream()
        let inference = Task.detached(priority: .userInitiated) {
            let result = await self.order(documents, query: query)
            continuation.yield(result)
            continuation.finish()
        }
        let deadline = Task.detached {
            try? await Task.sleep(for: .milliseconds(800))
            continuation.finish()
        }
        defer { inference.cancel(); deadline.cancel() }
        for await result in stream { return result }
        return original
    }

    private func order(_ documents: [String], query: String) -> [Int] {
        let original = Array(documents.indices)
        guard !Task.isCancelled, let detected = NLLanguageRecognizer.dominantLanguage(for: query) else { return original }
        if language != detected {
            vectors.removeAll()
            language = detected
            model = NLEmbedding.sentenceEmbedding(for: detected)
        }
        guard let model, let target = unitVector(query, model: model) else { return original }
        var scores = Array(repeating: -Double.infinity, count: documents.count)
        for (index, text) in documents.enumerated() {
            guard !Task.isCancelled else { return original }
            let key = SHA256.hash(data: Data(text.utf8))
            guard let vector = vectors[key] ?? unitVector(text, model: model), vector.count == target.count else { continue }
            if vectors.count >= 512 && vectors[key] == nil { vectors.removeAll(keepingCapacity: true) }
            vectors[key] = vector
            scores[index] = zip(target, vector).reduce(0.0) { $0 + $1.0 * $1.1 }
        }
        return original.sorted { scores[$0] > scores[$1] }
    }

    private func unitVector(_ text: String, model: NLEmbedding) -> [Double]? {
        guard let vector = model.vector(for: text) else { return nil }
        let norm = sqrt(vector.reduce(0.0) { $0 + $1 * $1 })
        return norm.isFinite && norm > 0 ? vector.map { $0 / norm } : nil
    }
}
