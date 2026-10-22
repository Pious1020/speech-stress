import Foundation
import CoreML
import CryptoKit
import SpeechStressCore

/// Opt-in adapter for independently verified/licensed models from detector/train.py.
/// Not enabled by the shipping UI: no human-speech-validated weights are supplied.
final class CoreMLClipDetector: SpeechEventDetecting {
    let version: String
    private let model: MLModel
    private let classes: [String]
    private let compiledURL: URL
    init(url: URL) throws {
        guard url.pathExtension == "mlmodel" else { throw DataError.invalid("Expected the exported .mlmodel file.") }
        let hash = SHA256.hash(data:try Data(contentsOf:url)).map { String(format:"%02x",$0) }.joined()
        version = "learned-clip-1.1-\(hash.prefix(12))"
        let compiled = try MLModel.compileModel(at:url)
        compiledURL = compiled
        var keepCompiled = false
        defer { if !keepCompiled { try? FileManager.default.removeItem(at:compiled) } }
        let config = MLModelConfiguration(); config.computeUnits = .cpuOnly
        model = try MLModel(contentsOf:compiled,configuration:config)
        let metadata = model.modelDescription.metadata[.creatorDefinedKey] as? [String:String] ?? [:]
        guard metadata["feature_version"] == ClipFeatureEncoder.version,
              let text = metadata["classes"], let data = text.data(using:.utf8), let classes = try? JSONDecoder().decode([String].self,from:data), classes.count >= 2, Set(classes).count == classes.count,
              classes.allSatisfy({ ["fluent","ordinary_pause","repetition","prolongation","possible_block"].contains($0) }),
              model.modelDescription.inputDescriptionsByName["clip_features"]?.multiArrayConstraint?.shape.map(\.intValue) == [22],
              model.modelDescription.outputDescriptionsByName["clip_scores"]?.multiArrayConstraint?.shape.map(\.intValue) == [classes.count] else { throw DataError.invalid("Learned detector input/output schema or feature version does not match \(ClipFeatureEncoder.version).") }
        self.classes = classes; keepCompiled = true
    }
    deinit { try? FileManager.default.removeItem(at:compiledURL) }
    func detect(_ observations: [AudioObservation]) throws -> [SpeechEvent] {
        guard let first = observations.first, let last = observations.last else { return [] }
        var result: [SpeechEvent] = []
        for start in stride(from:first.time,to:last.time+last.duration,by:1.5) {
            let end = min(start+3,last.time+last.duration)
            guard end-start >= 2.5 else { continue }
            let clip = observations.filter { $0.time >= start && $0.time < end }
            guard clip.filter(\.usable).reduce(0,{ $0+$1.duration })/(end-start) >= 0.8, let features = ClipFeatureEncoder.encode(clip) else { continue }
            let array = try MLMultiArray(shape:[22],dataType:.float32)
            for i in features.indices { array[i] = NSNumber(value:features[i]) }
            let input = try MLDictionaryFeatureProvider(dictionary:["clip_features":MLFeatureValue(multiArray:array)])
            let prediction = try model.prediction(from:input)
            guard let output = prediction.featureValue(for:"clip_scores")?.multiArrayValue, output.count == classes.count else { throw DataError.invalid("Learned detector returned an invalid score array.") }
            let scores = (0..<output.count).map { output[$0].doubleValue }
            guard scores.allSatisfy({ $0.isFinite && (0...1).contains($0) }), abs(scores.reduce(0,+)-1) < 0.001,
                  let best = scores.indices.max(by:{ scores[$0] < scores[$1] }), scores[best] >= 0.8 else { continue }
            let label: EventLabel
            switch classes[best] { case "repetition": label = .repetition; case "prolongation": label = .prolongation; case "possible_block": label = .block; case "ordinary_pause": label = .pause; default: continue }
            var event = SpeechEvent(start:start,end:end,label:label,evidence:"Learned classification of this entire clip. The bounds are not precise event localization; scores are uncalibrated.",score:scores[best])
            event.source = .learned; event.detectorVersion = version; event.granularity = 3
            result.append(event)
        }
        return SpeechEventDetector.merge(result)
    }
}
