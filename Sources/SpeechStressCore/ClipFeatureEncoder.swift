import Foundation

/// Optional supervised detector contract. Clip scores never imply event-level localization.
public enum ClipFeatureEncoder {
    public static let version = "clip-acoustic-1.1"
    public static let names = ["levelMeanDb", "levelSDDb", "clippingMean", "zcrMean", "zcrSD", "speechFraction", "voicedFraction", "pitchMeanHz", "pitchCV", "longestPauseSeconds"] + (0..<6).map { "bandMean\($0)" } + (0..<6).map { "bandSD\($0)" }
    public static func encode(_ audio: [AudioObservation]) -> [Double]? {
        guard !audio.isEmpty, audio.allSatisfy({ $0.bands.count == 6 && $0.bands.allSatisfy(\.isFinite) && $0.db.isFinite && $0.clipping.isFinite && $0.zcr.isFinite && $0.duration.isFinite && $0.duration > 0 && ($0.pitch?.isFinite ?? true) }) else { return nil }
        // A clip's speech mask must not inherit a threshold fitted to its parent recording.
        // Match the Python waveform encoder using only this clip's frame measurements.
        let levels = audio.map(\.db).sorted(), threshold = max(-55,min(-38,levels[levels.count/5]+9))
        var mask = audio.map { $0.db > threshold && $0.usable }
        let original = mask
        for i in audio.indices where !original[i] && audio[i].db > -65 {
            let lo = max(0,i-5), hi = min(audio.count-1,i+5)
            if original[lo...i].contains(true) && original[i...hi].contains(true) { mask[i] = true }
        }
        let pitches = audio.compactMap(\.pitch), pitchMean = Math.mean(pitches)
        var longest = 0.0, run = 0.0
        for (i,o) in audio.enumerated() { if !mask[i] { run += o.duration; longest = max(longest,run) } else { run = 0 } }
        var values: [Double] = [Math.mean(audio.map(\.db)), Math.sd(audio.map(\.db))]
        values += [Math.mean(audio.map(\.clipping)), Math.mean(audio.map(\.zcr)), Math.sd(audio.map(\.zcr))]
        values += [Double(mask.filter { $0 }.count)/Double(audio.count), Double(pitches.count)/Double(audio.count)]
        values += [pitchMean, pitchMean > 0 ? Math.sd(pitches)/pitchMean : 0, longest]
        values += (0..<6).map { b in Math.mean(audio.map { $0.bands[b] }) }
        values += (0..<6).map { b in Math.sd(audio.map { $0.bands[b] }) }
        return values.allSatisfy(\.isFinite) ? values : nil
    }
}
