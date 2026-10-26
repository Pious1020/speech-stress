import XCTest
@testable import SpeechStressApp
@testable import SpeechStressCore

@MainActor
final class AppWorkflowTests: XCTestCase {
    private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() {
            if Date() > deadline { throw DataError.invalid("App coordinator did not finish: timeout") }
            try await Task.sleep(nanoseconds:10_000_000)
        }
    }
    func testCoordinatorLoadsTrainsPredictsCorrectsRetrainsAndDeletesInIsolatedStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = AppModel(dataRoot:root)
        try await until { model.isReady || model.error != nil }
        XCTAssertNil(model.error); XCTAssertEqual(model.root,root)
        let store = try XCTUnwrap(model.store)
        for i in 0..<16 {
            let rating = 1.0+Double(i % 7)
            var s = RecordingSession(title:"SYNTHETIC coordinator \(i)",hasCamera:false,microphoneID:"fixture")
            s.status = .complete; s.duration = 60; s.analysisVersion = AppInfo.analysisVersion
            s.createdAt = Date(timeIntervalSince1970:1_700_000_000+Double(i/2)*86400)
            s.audio = (0..<60).map { j in
                let db = j < 45 ? -40.0+rating*3.0 : -65.0
                let pitch: Double? = j < 45 ? 150.0+rating*15.0*sin(Double(j)) : nil
                return AudioObservation(time:Double(j),duration:1,db:db,pitch:pitch,speech:j<45)
            }
            s.ratings = [StressRating(start:0,end:60,value:rating,scope:.session)]; s.refreshSummaries()
            try await store.save(s)
        }
        try await model.reload()
        XCTAssertEqual(model.sessions.count,16)
        let configuration = model.sessions[0].captureConfiguration
        model.train(scope:.session,configuration:configuration)
        try await until { model.busy == nil }
        XCTAssertNil(model.error)
        let trained = try XCTUnwrap(model.models.first)
        XCTAssertTrue(trained.ready)
        model.generateEstimates(model:trained)
        try await until { model.busy == nil }
        XCTAssertEqual(model.estimates.count,16)
        model.generateEstimates(model:trained)
        try await until { model.busy == nil }
        XCTAssertEqual(model.estimates.count,16)
        var corrected = model.sessions[0]; corrected.ratings[0].value = 8
        model.save(corrected)
        try await until { model.busy == nil }
        XCTAssertNotNil(model.models.first?.invalidated)
        XCTAssertEqual(model.estimates.count,16,"Historical provenance survives correction")
        model.train(scope:.session,configuration:configuration)
        try await until { model.busy == nil }
        XCTAssertEqual(model.models.count,2)
        XCTAssertNotEqual(model.models[0].id,trained.id)
        model.open(corrected)
        XCTAssertEqual(model.page,.sessions); XCTAssertEqual(model.selectedSessionID,corrected.id)
        model.delete(corrected)
        try await until { model.busy == nil }
        XCTAssertEqual(model.sessions.count,15); XCTAssertTrue(model.models.isEmpty); XCTAssertTrue(model.estimates.isEmpty)
        model.deleteAll()
        try await until { model.busy == nil }
        XCTAssertTrue(model.sessions.isEmpty); XCTAssertNil(model.error)
    }
}
