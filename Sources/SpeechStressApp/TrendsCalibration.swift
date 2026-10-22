import SwiftUI
import Charts
import SpeechStressCore

private struct TrendPoint: Identifiable {
    var id = UUID()
    var date: Date
    var value: Double
    var series: String
    var weight: Double
    var count: Int
    var sessionID: UUID?
}
struct TrendsView: View {
    @EnvironmentObject var model: AppModel
    @State private var days = 30
    @State private var tag = "All tags"
    @State private var metric = "stress"
    @State private var aggregation = "Sessions"
    @State private var scope: RatingScope = .session
    @State private var version = ""
    @State private var selectedDate: Date?
    private var filtered: [RecordingSession] {
        model.sessions.filter { s in (days == 0 || s.createdAt >= Date().addingTimeInterval(-Double(days)*86400)) && (tag == "All tags" || s.tags.contains(tag)) }
    }
    private var tags: [String] { ["All tags"]+Array(Set(model.sessions.flatMap(\.tags))).sorted() }
    private var versions: [String] { Array(Set(model.estimates.map(\.modelVersion))).sorted() }
    private var points: [TrendPoint] {
        var result: [TrendPoint] = []
        for s in filtered {
            if metric == "stress" {
                for r in s.ratings where r.scope == scope {
                    result.append(TrendPoint(date:s.createdAt.addingTimeInterval((r.start+r.end)/2),value:r.value,series:"Reported",weight:r.end-r.start,count:1,sessionID:s.id))
                }
                for e in model.estimates where e.sessionID == s.id && e.modelVersion == version && e.scope == scope {
                    result.append(TrendPoint(date:s.createdAt.addingTimeInterval((e.start+e.end)/2),value:e.value,series:"Estimated · \(e.modelVersion)",weight:e.end-e.start,count:1,sessionID:s.id))
                }
            } else {
                let w = s.summary()
                let value: Double?
                switch metric { case "candidates": value = w.candidateRate; case "confirmed": value = w.reviewedRate; default: value = w.features[metric] }
                if let value {
                    let weight: Double
                    switch metric {
                    case "candidates", "confirmed": weight = w.speechSeconds
                    case "mouthMovement", "headMotion": weight = (w.faceCoverage ?? 0)*(w.end-w.start)
                    case "pitchHz": weight = w.speechSeconds*(w.features["voicedFraction"] ?? 0)
                    default: weight = w.audioCoverage*(w.end-w.start)
                    }
                    if weight > 0 { result.append(TrendPoint(date:s.createdAt,value:value,series:metricTitle,weight:weight,count:1,sessionID:s.id)) }
                }
            }
        }
        guard aggregation != "Sessions" else { return result.sorted { $0.date < $1.date } }
        let calendar = Calendar.current
        func date(_ p: TrendPoint) -> Date { aggregation == "Days" ? calendar.startOfDay(for:p.date) : calendar.dateInterval(of:.weekOfYear,for:p.date)!.start }
        let groups = Dictionary(grouping:result) { "\(date($0).timeIntervalSince1970)|\($0.series)" }
        return groups.values.compactMap { group in
            guard let first = group.first, let value = Math.weighted(group.map { ($0.value,$0.weight) }) else { return nil }
            return TrendPoint(date:date(first),value:value,series:first.series,weight:group.reduce(0) { $0+$1.weight },count:group.count,sessionID:nil)
        }.sorted { $0.date < $1.date }
    }
    private var metricTitle: String {
        switch metric { case "stress": return "Stress · 0–10"; case "candidates": return "Acoustic candidates / speech minute"; case "confirmed": return "Confirmed disruptions / speech minute"; case "pauseFraction": return "Pause fraction"; case "pitchHz": return "Mean voiced pitch · Hz"; case "levelDb": return "Voice level · dBFS"; case "mouthMovement": return "Mouth opening variation · ratio"; default: return "Head motion · face widths/s" }
    }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:22) {
                SectionHeading(title:"Patterns, over time.",subtitle:"Reported experience and observed signals, with room for the gaps.")
                Card {
                    HStack {
                        Picker("Date",selection:$days) { Text("Past week").tag(7); Text("Past month").tag(30); Text("All time").tag(0) }
                        Picker("Tag",selection:$tag) { ForEach(tags,id:\.self) { Text($0).tag($0) } }
                        Picker("Group",selection:$aggregation) { Text("Sessions").tag("Sessions"); Text("Days").tag("Days"); Text("Weeks").tag("Weeks") }
                    }
                    Picker("Show",selection:$metric) {
                        Text("Reported & estimated stress").tag("stress"); Text("Acoustic candidate rate").tag("candidates"); Text("Confirmed disruption rate").tag("confirmed"); Text("Pause fraction").tag("pauseFraction"); Text("Voice level").tag("levelDb"); Text("Pitch").tag("pitchHz"); Text("Mouth movement").tag("mouthMovement"); Text("Head movement").tag("headMotion")
                    }
                    if metric == "stress" {
                        HStack {
                            Picker("Rating scope",selection:$scope) { ForEach(RatingScope.allCases,id:\.self) { Text($0.rawValue).tag($0) } }
                            if !versions.isEmpty { Picker("Estimate version",selection:$version) { Text("No estimates").tag(""); ForEach(versions,id:\.self) { Text($0).tag($0) } } }
                        }
                    }
                }
                Card {
                    Text(metricTitle).font(.headline)
                    if points.isEmpty {
                        ContentUnavailableView("No observations in this view",systemImage:"chart.xyaxis.line",description:Text(metric == "stress" ? "Add reported ratings in session review. Personal estimates need a model that passes held-out evaluation." : "Record and analyze a session, or adjust your filters. Missing signals stay missing.")).frame(height:270)
                    } else {
                        Chart(points) { point in
                            PointMark(x:.value("Date",point.date),y:.value(metricTitle,point.value)).foregroundStyle(by:.value("Series",point.series)).symbol(by:.value("Series",point.series)).symbolSize(65)
                        }.chartYScale(domain:yDomain).chartXSelection(value:$selectedDate).chartLegend(position:.bottom).frame(height:300)
                        .onChange(of:selectedDate) { _,date in
                            guard aggregation == "Sessions", let date, let nearest = points.min(by:{ abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }), let id = nearest.sessionID, let s = model.sessions.first(where:{ $0.id == id }) else { return }
                            model.open(s)
                        }
                    }
                    HStack {
                        Metric(title:"Sessions in filter",value:"\(filtered.count)")
                        Metric(title:"Usable speech",value:timeString(filtered.reduce(0) { $0+$1.summary().speechSeconds }))
                        Metric(title:"Plotted observations",value:"\(points.reduce(0) { $0+$1.count })",note:aggregation == "Sessions" ? "Click a point to review" : "Duration-weighted groups")
                    }
                    Text("Points represent recorded sessions or selected groups. No all-day trace is inferred. Stress groups weight the actual rated interval; event rates weight usable speech time. Whole-session and interval models remain separate.").font(.caption).foregroundStyle(.secondary)
                    if aggregation != "Sessions" {
                        ForEach(points) { p in HStack { Text(p.date.formatted(date:.abbreviated,time:.omitted)); Text(p.series).foregroundStyle(.secondary); Spacer(); Text(String(format:"%.2f",p.value)); Text("n=\(p.count) · \(timeString(p.weight)) usable").foregroundStyle(.secondary) }.font(.caption) }
                    }
                }
                Card {
                    Text("Included sessions").font(.headline)
                    ForEach(filtered) { s in Button { model.open(s) } label: { HStack { Text(s.title); Spacer(); Text(s.createdAt.formatted(date:.abbreviated,time:.shortened)); Image(systemName:"chevron.right") } }.buttonStyle(.plain).padding(.vertical,5) }
                    if filtered.isEmpty { Text("Your first recording will appear here.").foregroundStyle(.secondary) }
                }
            }.padding(30)
        }.onAppear { if version.isEmpty { version = model.models.first(where:{ m in model.estimates.contains { $0.modelID == m.id } })?.version ?? "" } }
    }
    private var yDomain: ClosedRange<Double> {
        if metric == "stress" { return 0...10 }
        let values = points.map(\.value)
        guard let lo = values.min(), let hi = values.max() else { return 0...1 }
        let padding = max(0.05,(hi-lo)*0.15)
        return (metric == "levelDb" ? lo-padding : max(0,lo-padding))...(hi+padding)
    }
}
struct CalibrationView: View {
    @EnvironmentObject var model: AppModel
    @State private var scope: RatingScope = .session
    @State private var configuration = ""
    private var configurations: [String] { var seen = Set<String>(); return model.sessions.filter { $0.analysisVersion != nil && seen.insert($0.captureConfiguration).inserted }.map(\.captureConfiguration) }
    private var examples: [TrainingExample] { CalibrationTrainer.examples(model.sessions,scope:scope,configuration:configuration) }
    private var relevantModels: [PersonalModel] { model.models.filter { $0.scope == scope && $0.configuration == configuration } }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:22) {
                SectionHeading(title:"Learn your own patterns.",subtitle:"A small personal model, trained on your ratings and tested on later days.")
                Card {
                    Label("Speech review and stress prediction are separate",systemImage:"slider.horizontal.3").font(.headline)
                    Text("Confirming speech events improves annotation-backed summaries. Stress models learn only from your reported ratings and measured features. Neither task provides a diagnosis.").foregroundStyle(.secondary)
                    Picker("Predict from",selection:$scope) { ForEach(RatingScope.allCases,id:\.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
                    Picker("Recording setup",selection:$configuration) {
                        Text("Choose an analyzed setup").tag("")
                        ForEach(configurations,id:\.self) { config in
                            if let s = model.sessions.first(where:{ $0.captureConfiguration == config }) { Text("\(s.hasCamera ? "Camera + microphone" : "Microphone only") · setup used \(s.createdAt.formatted(date:.abbreviated,time:.omitted))").tag(config) }
                        }
                    }
                    Text("Models are specific to the exact microphone/camera setup and analysis version. Changing devices starts a separate calibration; missing camera features are never filled with zeros.").font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing:16) {
                    Card { Metric(title:"Independent usable sessions",value:"\(Set(examples.map(\.sessionID)).count) / \(model.readinessRules.minimumSessions)") }
                    Card { Metric(title:"Labelled coverage",value:timeString(examples.reduce(0) { $0+$1.end-$1.start }),note:"Earlier training split needs \(Int(model.readinessRules.minimumLabelledSeconds)) s") }
                    Card { Metric(title:"Usable ratings",value:"\(examples.count)",note:"\(scope.rawValue)") }
                }
                Card {
                    Text("Calibration evidence").font(.headline)
                    Text("Each eligible rating needs at least 20 seconds, 5 seconds of speech, 80% usable audio coverage, low clipping, and measurable pitch variation. The latest quarter of UTC days is held out in full. At least three earlier and two later sessions are required, across at least three days.").font(.callout).foregroundStyle(.secondary)
                    Text("Readiness also requires earlier-label variation (SD ≥ \(String(format:"%.2f",model.readinessRules.minimumRatingSD))), held-out MAE ≤ \(String(format:"%.2f",model.readinessRules.maximumMAE)) points, and at least \(Int(model.readinessRules.minimumImprovement*100))% improvement over a constant based on the training mean. These are adjustable engineering defaults, not clinical sample requirements.").font(.callout).foregroundStyle(.secondary)
                    Text("A single held-out split can pass by chance. Keep collecting ratings and reevaluate on later sessions; passing the gate does not establish reliable accuracy.").font(.caption).foregroundStyle(.secondary)
                    HStack { Button("Train & evaluate") { model.train(scope:scope,configuration:configuration) }.buttonStyle(.borderedProminent).disabled(configuration.isEmpty || model.busy != nil || model.capture.isRecording); Spacer(); Button("Readiness settings") { model.settingsPresented = true } }
                    if relevantModels.isEmpty { Label("Still calibrating · record, review, and rate at your own pace.",systemImage:"leaf").foregroundStyle(.teal) }
                }
                ForEach(relevantModels) { m in
                    Card {
                        HStack { Label(m.invalidated != nil ? "Retraining needed" : (m.ready ? "Personal estimates available" : "Not yet predictive"),systemImage:m.ready && m.invalidated == nil ? "checkmark.circle" : "circle.dotted").font(.headline).foregroundStyle(m.ready && m.invalidated == nil ? .teal : .orange); Spacer(); Text(m.featureNames.count > 5 ? "Audio + camera" : "Audio only").font(.caption).foregroundStyle(.secondary) }
                        Text(m.invalidated ?? m.reason).font(.callout)
                        HStack {
                            Metric(title:"Held-out MAE",value:String(format:"%.2f / 10",m.evaluation.mae))
                            Metric(title:"Constant baseline MAE",value:String(format:"%.2f / 10",m.evaluation.baselineMAE))
                            Metric(title:"Evaluation sessions",value:"\(m.evaluation.testSessions)",note:"\(m.evaluation.testCount) ratings")
                        }
                        if let paired = m.evaluation.pairedAudioMAE { Text(String(format:"Matched audio-only MAE: %.2f. Camera comparison uses the same labelled subset and split.",paired)).font(.caption).foregroundStyle(.secondary) }
                        Text("\(m.version) · \(m.createdAt.formatted())\n\(m.evaluation.trainingSessions) training sessions, \(m.evaluation.trainCount) ratings. Held out from \(m.evaluation.cutoff.formatted(.iso8601)) UTC. MAE is weighted by rating duration; training weights each session equally.").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Estimate compatible saved recordings") { model.generateEstimates(model:m) }.disabled(!m.ready || m.invalidated != nil || model.busy != nil || model.capture.isRecording)
                    }
                }
            }.padding(30)
        }.onAppear { if configuration.isEmpty { configuration = configurations.first ?? "" } }
    }
}
