import XCTest
@testable import SpeechStressCore

final class ModelStressTests: XCTestCase {
    private func fixture(_ scenario: String, seed: UInt64) -> [RecordingSession] {
        var rng = StressRandom(seed:seed)
        return (0..<32).map { i in
            let signal = rng.next(), independent = rng.next()
            let camera = scenario.hasPrefix("camera")
            var target = 1+8*signal
            if scenario == "unrelated" { target = 1+8*independent }
            if scenario == "constant" { target = 5 }
            if scenario == "step" { target = signal < 0.5 ? 1 : 9 }
            if scenario == "nonlinear" { target = 1+8*pow(sin(2 * .pi*signal),2) }
            if scenario == "later_drift", i >= 24 { target = 10-target }
            let audioSignal = scenario == "camera_informative" ? 0.5 : signal
            var s = RecordingSession(title:"SYNTHETIC \(scenario) \(seed) \(i)",hasCamera:camera,microphoneID:"synthetic",cameraID:camera ? "synthetic-camera" : nil)
            s.createdAt = Date(timeIntervalSince1970:1_700_006_400+Double(i/2)*86400)
            s.duration = 60; s.status = .complete; s.analysisVersion = AppInfo.analysisVersion
            s.audio = (0..<60).map { j -> AudioObservation in
                let level: Double = j < 45 ? -55.0+30.0*audioSignal : -65.0
                let pitch: Double? = j < 45 ? 160.0+12.0*sin(Double(j)) : nil
                return AudioObservation(time:Double(j),duration:1,db:level,pitch:pitch,speech:j<45)
            }
            if camera {
                let amplitude = scenario == "camera_informative" ? 0.02+0.2*signal : 0.05
                s.faces = (0..<300).map { f in FaceObservation(time:Double(f)*0.2,eyeOpening:0.2,mouthOpening:0.4+amplitude*sin(Double(f)*0.3),headMotion:0.1,quality:1,usable:true) }
            }
            s.ratings = [StressRating(start:0,end:60,value:target,scope:.session)]
            s.refreshSummaries(); return s
        }
    }
    func testModelBenchmarksAcrossSignalNoiseDriftConstantAndCamera() async throws {
        var records: [[String:Any]] = []
        for scenario in ["linear","unrelated","later_drift","constant","camera_informative","camera_redundant","step","nonlinear"] {
            var ready = 0, maes: [Double] = [], baseline: [Double] = []
            for seed in 1...10 {
                let sessions = fixture(scenario,seed:UInt64(seed))
                if scenario == "linear", seed == 1, let path = ProcessInfo.processInfo.environment["SPEECHSTRESS_UI_FIXTURE"] {
                    let store = try RecordingStore(root:URL(fileURLWithPath:path))
                    for session in sessions { try await store.save(session) }
                }
                let config = sessions[0].captureConfiguration
                let result = try CalibrationTrainer.train(sessions:sessions,scope:.session,configuration:config)
                XCTAssertFalse(result.models.isEmpty)
                for model in result.models {
                    XCTAssertTrue(model.evaluation.mae.isFinite)
                    XCTAssertTrue(Set(model.trainingIDs).isDisjoint(with:Set(model.heldOutIDs)))
                    XCTAssertEqual(model.evaluation.trainingSessions,24)
                    XCTAssertEqual(model.evaluation.testSessions,8)
                    let examples = CalibrationTrainer.examples(sessions,scope:.session,configuration:config)
                    func rows(_ ids: [UUID]) -> [[String:Any]] { examples.filter { ids.contains($0.ratingID) }.map { ["features":$0.features,"y":$0.value,"seconds":$0.end-$0.start] } }
                    // Raw synthetic features permit an independent NumPy solver to check the native implementation.
                    records.append(["scenario":scenario,"seed":seed,"schema":model.featureNames,"ready":model.ready,"native_mae":model.evaluation.mae,"baseline_mae":model.evaluation.baselineMAE,"paired_audio_mae":model.evaluation.pairedAudioMAE as Any? ?? NSNull(),"means":model.means,"scales":model.scales,"weights":model.weights,"intercept":model.intercept,"train":rows(model.trainingIDs),"test":rows(model.heldOutIDs)])
                    if scenario == "constant" { XCTAssertFalse(model.ready) }
                    if scenario == "camera_redundant", model.featureNames.count == 7 { XCTAssertFalse(model.ready) }
                }
                let preferred = result.models.last(where: { $0.ready }) ?? result.models[0]
                ready += preferred.ready ? 1 : 0; maes.append(preferred.evaluation.mae); baseline.append(preferred.evaluation.baselineMAE)
            }
            if scenario == "linear" || scenario == "camera_informative" { XCTAssertEqual(ready,10) }
            print("MODEL_BENCH \(scenario): enabled \(ready)/10, MAE \(Math.mean(maes)), constant MAE \(Math.mean(baseline))")
        }
        if let path = ProcessInfo.processInfo.environment["SPEECHSTRESS_BENCHMARK_JSON"] {
            try JSONSerialization.data(withJSONObject:records,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:path),options:.atomic)
        }
    }
    func testUnratedSessionsAndMissingQualityCannotBecomeLabels() throws {
        var s = fixture("linear",seed:19)
        let config = s[0].captureConfiguration
        for i in s.indices {
            if i % 2 == 0 { s[i].ratings = [] }
            else { s[i].audio = s[i].audio.map { o in var changed = o; changed.usable = false; return changed } }
        }
        XCTAssertTrue(CalibrationTrainer.examples(s,scope:.session,configuration:config).isEmpty)
        XCTAssertTrue(try CalibrationTrainer.train(sessions:s,scope:.session,configuration:config).models.isEmpty)
    }
    func testHeldOutLabelsAndFeaturesNeverChangeFitAcrossTenSeeds() throws {
        for seed in 1...10 {
            var s = fixture("linear",seed:UInt64(seed))
            let original = try XCTUnwrap(CalibrationTrainer.train(sessions:s,scope:.session,configuration:s[0].captureConfiguration).models.first)
            for i in 24..<32 {
                s[i].ratings[0].value = 10-s[i].ratings[0].value
                for j in s[i].audio.indices { s[i].audio[j].db += 70 }
            }
            let changed = try XCTUnwrap(CalibrationTrainer.train(sessions:s,scope:.session,configuration:s[0].captureConfiguration).models.first)
            XCTAssertEqual(original.weights,changed.weights); XCTAssertEqual(original.means,changed.means); XCTAssertEqual(original.scales,changed.scales)
            XCTAssertEqual(original.intercept,changed.intercept)
        }
    }
}
