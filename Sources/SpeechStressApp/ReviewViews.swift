import SwiftUI
import AVKit
import Charts
import SpeechStressCore

struct SessionsView: View {
    @EnvironmentObject var model: AppModel
    @State private var search = ""
    var filtered: [RecordingSession] { model.sessions.filter { search.isEmpty || ($0.title+" "+$0.tags.joined(separator:" ")).localizedCaseInsensitiveContains(search) } }
    var body: some View {
        if model.sessions.isEmpty {
            ContentUnavailableView { Label("Your sessions start here",systemImage:"rectangle.stack") } description: { Text("Record your first session to replay speech, review candidates, and add a stress rating.") } actions: { Button("Go to Record") { model.page = .record } }
        } else {
            HSplitView {
                VStack(alignment:.leading,spacing:8) {
                    Text("Sessions").font(.title2.bold()).padding([.horizontal,.top])
                    TextField("Search titles or tags",text:$search).textFieldStyle(.roundedBorder).padding(.horizontal)
                    List(filtered,selection:$model.selectedSessionID) { s in
                        VStack(alignment:.leading,spacing:6) {
                            Text(s.title).font(.headline).lineLimit(2)
                            Text(s.createdAt.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
                            HStack { Label(timeString(s.duration),systemImage:s.hasCamera ? "video" : "mic"); Spacer(); if s.status != .complete { Text(s.status.rawValue).foregroundStyle(.orange) } }.font(.caption)
                            if !s.tags.isEmpty { Text(s.tags.joined(separator:" · ")).font(.caption).foregroundStyle(.teal).lineLimit(1) }
                        }.padding(.vertical,6).tag(s.id)
                    }
                }.frame(minWidth:190,idealWidth:230,maxWidth:300)
                Group {
                    if let s = model.selected { ReviewView(session:s).id(s.id) }
                    else { ContentUnavailableView("Choose a session",systemImage:"play.rectangle",description:Text("Your recordings and annotations stay on this Mac.")) }
                }.frame(minWidth:540,maxWidth:.infinity,maxHeight:.infinity)
            }.onAppear { if model.selectedSessionID == nil { model.selectedSessionID = filtered.first?.id } }
        }
    }
}
final class PlaybackController: ObservableObject {
    let player = AVPlayer()
    @Published var time: Double = 0
    private var observer: Any?
    init() {
        observer = player.addPeriodicTimeObserver(forInterval:CMTime(seconds:0.1,preferredTimescale:600),queue:.main) { [weak self] time in self?.time = max(0,time.seconds.isFinite ? time.seconds : 0) }
    }
    deinit { if let observer { player.removeTimeObserver(observer) } }
    func load(_ url: URL?) { player.pause(); player.replaceCurrentItem(with:url.map { AVPlayerItem(url:$0) }); time = 0 }
    func seek(_ seconds: Double) { player.seek(to:CMTime(seconds:max(0,seconds),preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero); time = seconds }
}
// AppKit's player avoids an OS 26.5 metadata crash in the SwiftUI VideoPlayer overlay.
struct NativePlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}
struct ReviewView: View {
    @EnvironmentObject var model: AppModel
    let session: RecordingSession
    private let summary: FeatureWindow
    @StateObject private var playback = PlaybackController()
    @State private var title: String
    @State private var tags: String
    @State private var notes: String
    @State private var feature = "levelDb"
    @State private var eventFilter = "All"
    @State private var editingEvent: SpeechEvent?
    @State private var eventSheet = false
    @State private var ratingScope: RatingScope = .session
    @State private var ratingStart = 0.0
    @State private var ratingEnd = 0.0
    @State private var ratingValue = 5.0
    @State private var ratingID: UUID?
    @State private var deleteDialog = false
    @State private var reanalyzeDialog = false
    @State private var estimateVersion = ""
    init(session: RecordingSession) {
        self.session = session; summary = session.summary()
        _title = State(initialValue:session.title); _tags = State(initialValue:session.tags.joined(separator:", ")); _notes = State(initialValue:session.notes); _ratingEnd = State(initialValue:session.duration)
    }
    var events: [SpeechEvent] { session.events.filter { eventFilter == "All" || $0.state.rawValue.capitalized == eventFilter } }
    var versions: [String] { let ids = Set(model.estimates.filter { $0.sessionID == session.id }.map(\.modelID)); return model.models.filter { ids.contains($0.id) }.map(\.version) }
    var shownEstimates: [StressEstimate] { model.estimates.filter { $0.sessionID == session.id && $0.modelVersion == estimateVersion } }
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:20) {
                header
                if let failure = session.failure { Label(failure,systemImage:"exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
                if let media = model.store?.mediaURL(session), FileManager.default.fileExists(atPath:media.path) {
                    NativePlayerView(player:playback.player).frame(height:session.hasCamera ? 260 : 115).clipShape(RoundedRectangle(cornerRadius:12))
                    HStack { Text(timeString(playback.time)).monospacedDigit(); Slider(value:Binding(get:{ min(session.duration,playback.time) },set:{ playback.seek($0) }),in:0...max(0.1,session.duration)).accessibilityLabel("Playback position"); Text(timeString(session.duration)).monospacedDigit() }.font(.caption)
                } else { Label("Media is unavailable. Saved observations and annotations remain available.",systemImage:"externaldrive.badge.questionmark").foregroundStyle(.secondary) }
                HStack(spacing:16) {
                    Metric(title:"Usable speech",value:timeString(summary.speechSeconds),note:"\(Int(summary.audioCoverage*100))% audio coverage")
                    Metric(title:"Acoustic candidates",value:"\(session.events.filter { $0.source != .manual }.count)",note:rate(summary.candidateRate))
                    Metric(title:"Confirmed disruptions",value:"\(session.events.filter { $0.state == .confirmed && $0.label != .pause && $0.label != .unsure }.count)",note:rate(summary.reviewedRate))
                }.padding(16).background(.teal.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
                observationsChart
                stressChart
                eventsCard
                ratingsCard
                detailsCard
            }.padding(24)
        }
        .task(id:session.mediaFile) { playback.load(model.store?.mediaURL(session)); if estimateVersion.isEmpty { estimateVersion = versions.first ?? "" } }
        .onChange(of:versions) { _,new in if estimateVersion.isEmpty { estimateVersion = new.first ?? "" } }
        .onDisappear { playback.player.pause() }
        .sheet(isPresented:$eventSheet) { EventEditor(session:session,original:editingEvent,position:playback.time).environmentObject(model) }
        .confirmationDialog("Delete this session? Its media will be removed, and all trained models and estimates will be cleared to remove retained training material.",isPresented:$deleteDialog,titleVisibility:.visible) { Button("Delete session",role:.destructive) { model.delete(session) } }
        .confirmationDialog("Analyze again? Observations and unreviewed candidates will be replaced. Reviewed annotations remain. Models trained with this session will require retraining; historical estimates retain their version.",isPresented:$reanalyzeDialog,titleVisibility:.visible) { Button("Analyze recording") { model.analyze(session) } }
    }
    private var header: some View {
        HStack(alignment:.top) {
            VStack(alignment:.leading,spacing:6) { Text(session.title).font(.title.bold()); Text(session.createdAt.formatted(date:.long,time:.shortened)).foregroundStyle(.secondary) }
            Spacer()
            Menu { Button("Analyze recording again…") { reanalyzeDialog = true }.disabled(session.mediaFile == nil || model.busy != nil || model.capture.isRecording); Divider(); Button("Delete session…",role:.destructive) { deleteDialog = true }.disabled(model.busy != nil || model.capture.isRecording) } label: { Image(systemName:"ellipsis.circle").font(.title2) }.menuStyle(.borderlessButton).frame(width:30)
        }
    }
    private var observationsChart: some View {
        Card {
            HStack { Text("Observed signals").font(.headline); Spacer(); Picker("Signal",selection:$feature) {
                Text("Voice level · dBFS").tag("levelDb"); Text("Pitch · Hz").tag("pitchHz"); Text("Pause fraction").tag("pauseFraction"); Text("Mouth opening").tag("mouthOpening"); Text("Head motion · face widths/s").tag("headMotion"); Text("Noise-like audio fraction").tag("noiseLikeFraction"); Text("Quiet level estimate · dBFS").tag("quietLevelDb")
            }.labelsHidden().frame(maxWidth:260) }
            Chart {
                if feature == "levelDb" {
                    ForEach(Array(session.audio.enumerated()).filter { $0.offset % max(1,session.audio.count/800) == 0 && $0.element.usable },id:\.offset) { _,o in
                        RuleMark(x:.value("Time",o.time),yStart:.value("Floor",-80),yEnd:.value("dBFS",max(-80,o.db))).foregroundStyle(.teal.opacity(o.speech ? 0.7 : 0.2))
                    }
                } else {
                    ForEach(session.windows) { w in if let v = w.features[feature] { PointMark(x:.value("Time",(w.start+w.end)/2),y:.value("Observed",v)).foregroundStyle(.teal) } }
                }
                RuleMark(x:.value("Playback",playback.time)).foregroundStyle(.primary.opacity(0.4))
            }.chartXScale(domain:0...max(1,session.duration)).chartXAxisLabel("Seconds from recording start · click to seek").frame(height:160)
            .chartOverlay { proxy in GeometryReader { geometry in Rectangle().fill(.clear).contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onChanged { value in
                if let frame = proxy.plotFrame, let time: Double = proxy.value(atX:value.location.x-geometry[frame].origin.x) { playback.seek(min(session.duration,max(0,time))) }
            }) } }
            Text("Voice level is descriptive audio energy. Gaps indicate unavailable or unusable observations. Face geometry is not a direct measure of stress.").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var stressChart: some View {
        Card {
            HStack { Text("Reported & estimated stress").font(.headline); Spacer(); if !versions.isEmpty { Picker("Model version",selection:$estimateVersion) { ForEach(versions,id:\.self) { Text($0).tag($0) } }.frame(maxWidth:240) } }
            if session.ratings.isEmpty && shownEstimates.isEmpty { Label("Add your rating below. No stress estimate is available yet.",systemImage:"bubble.left.and.text.bubble.right").font(.callout).foregroundStyle(.secondary) }
            Chart {
                ForEach(session.ratings) { r in
                    RuleMark(xStart:.value("Start",r.start),xEnd:.value("End",r.end),y:.value("Stress",r.value)).lineStyle(StrokeStyle(lineWidth:r.scope == .session ? 2 : 4)).foregroundStyle(by:.value("Series",r.scope == .session ? "Reported · whole session" : "Reported · interval"))
                    PointMark(x:.value("Time",(r.start+r.end)/2),y:.value("Stress",r.value)).foregroundStyle(.teal)
                }
                ForEach(shownEstimates) { e in RuleMark(xStart:.value("Start",e.start),xEnd:.value("End",e.end),y:.value("Stress",e.value)).lineStyle(StrokeStyle(lineWidth:3,dash:[5,4])).foregroundStyle(by:.value("Series","Estimated · \(e.scope.rawValue)")) }
            }.chartXScale(domain:0...max(1,session.duration)).chartYScale(domain:0...10).chartYAxisLabel("Stress · 0–10").frame(height:150)
            if let m = model.models.first(where:{ $0.version == estimateVersion }), m.invalidated != nil { Text("Historical model: training material has since changed. These saved estimates retain their original version.").font(.caption).foregroundStyle(.orange) }
        }
    }
    private var eventsCard: some View {
        Card {
            HStack { Text("Speech review").font(.headline); Spacer(); Picker("Review filter",selection:$eventFilter) { ForEach(["All","Unreviewed","Confirmed","Rejected"],id:\.self) { Text($0) } }.labelsHidden().frame(width:150); Button("Add event") { editingEvent = nil; eventSheet = true } }
            Text("Automatic candidates are acoustic suggestions. Confirm only what you hear; pause and unsure labels do not count as confirmed disruptions.").font(.caption).foregroundStyle(.secondary)
            if events.isEmpty { Text("No events in this view. You can mark an event at the current playback position.").foregroundStyle(.secondary).padding(.vertical,8) }
            ForEach(events) { e in
                VStack(alignment:.leading,spacing:7) {
                    HStack {
                        Button("\(eventTimeString(e.start))–\(eventTimeString(e.end))") { playback.seek(e.start) }.buttonStyle(.link).monospacedDigit()
                        Text(e.label.rawValue).fontWeight(.medium)
                        Spacer()
                        Text(e.state.rawValue.capitalized).font(.caption).padding(.horizontal,8).padding(.vertical,3).background(stateColor(e.state).opacity(0.12),in:Capsule()).foregroundStyle(stateColor(e.state))
                    }
                    Text("\(e.source.rawValue) · \(e.detectorVersion) · \(String(format:"%.2f",e.granularity)) s resolution").font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(e.evidence).font(.caption).foregroundStyle(.secondary)
                    if let score = e.score { Text(String(format:"Acoustic %@: %.3f · not a probability",e.source == .learned ? "clip score" : (e.label == .repetition ? "similarity" : "periodicity"),score)).font(.caption2).foregroundStyle(.secondary) }
                    HStack {
                        Button("Confirm") { setState(e,.confirmed) }.disabled(e.state == .confirmed)
                        Button("Reject") { setState(e,.rejected) }.disabled(e.state == .rejected)
                        Button("Edit label / timing") { editingEvent = e; eventSheet = true }
                        Spacer()
                        Button(role:.destructive) { var s = session; s.events.removeAll { $0.id == e.id }; s.refreshSummaries(); model.save(s) } label: { Image(systemName:"trash") }.accessibilityLabel("Delete event")
                    }.font(.caption).disabled(model.busy != nil || model.capture.isRecording)
                    Divider()
                }
            }
        }.disabled(session.status == .analyzing)
    }
    private var ratingsCard: some View {
        Card {
            Text(ratingID == nil ? "Your reported stress" : "Correct rating").font(.headline)
            Picker("Rating describes",selection:$ratingScope) { ForEach(RatingScope.allCases,id:\.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
            if ratingScope == .interval {
                HStack {
                    Text("From"); TextField("Start seconds",value:$ratingStart,format:.number.precision(.fractionLength(1))).textFieldStyle(.roundedBorder)
                    Text("to"); TextField("End seconds",value:$ratingEnd,format:.number.precision(.fractionLength(1))).textFieldStyle(.roundedBorder); Text("seconds")
                    Button("Last 30 s at playhead") { ratingEnd = min(session.duration,playback.time); ratingStart = max(0,ratingEnd-30) }.disabled(playback.time < 1)
                }.font(.callout)
            }
            HStack { Text("\(Int(ratingValue))/10").font(.title2).monospacedDigit().frame(width:70); Slider(value:$ratingValue,in:0...10,step:1); Text("High").foregroundStyle(.secondary) }
            HStack { Button(ratingID == nil ? "Save rating" : "Save correction") { saveRating() }.buttonStyle(.borderedProminent).disabled(session.duration <= 0); if ratingID != nil { Button("Cancel edit") { ratingID = nil } }; Spacer() }
            Text("A whole-session rating is one training example. Interval labels stay separate and cannot overlap each other; they train a separate model.").font(.caption).foregroundStyle(.secondary)
            ForEach(session.ratings.sorted { $0.start < $1.start }) { r in
                HStack {
                    Text("\(Int(r.value))/10").fontWeight(.semibold).foregroundStyle(.teal).frame(width:50)
                    Text(r.scope == .session ? "Whole session" : "\(timeString(r.start))–\(timeString(r.end))")
                    Spacer()
                    Button("Edit") { ratingID = r.id; ratingScope = r.scope; ratingStart = r.start; ratingEnd = r.end; ratingValue = r.value }
                    Button(role:.destructive) { var s = session; s.ratings.removeAll { $0.id == r.id }; model.save(s) } label: { Image(systemName:"trash") }.accessibilityLabel("Delete rating")
                }.font(.callout)
            }
        }.disabled(model.busy != nil || model.capture.isRecording)
    }
    private var detailsCard: some View {
        Card {
            Text("Details & reflections").font(.headline)
            TextField("Session title",text:$title).textFieldStyle(.roundedBorder)
            TextField("Tags, separated by commas",text:$tags).textFieldStyle(.roundedBorder)
            TextEditor(text:$notes).font(.body).frame(height:90).overlay(RoundedRectangle(cornerRadius:5).stroke(.quaternary)).accessibilityLabel("Session notes")
            Button("Save details") { var s = session; s.title = title; s.tags = AppModel.tags(tags); s.notes = notes; model.save(s) }
        }.disabled(model.busy != nil || model.capture.isRecording)
    }
    private func rate(_ v: Double?) -> String { v.map { String(format:"%.1f / speech min",$0) } ?? "No usable speech denominator" }
    private func stateColor(_ s: ReviewState) -> Color { s == .confirmed ? .teal : (s == .rejected ? .secondary : .orange) }
    private func setState(_ event: SpeechEvent, _ state: ReviewState) { var s = session; var e = event; e.state = state; do { try s.upsertEvent(e); model.save(s) } catch { model.error = error.localizedDescription } }
    private func saveRating() {
        var s = session
        var r = StressRating(start:ratingScope == .session ? 0 : ratingStart,end:ratingScope == .session ? s.duration : ratingEnd,value:ratingValue,scope:ratingScope)
        if let id = ratingID { r.id = id }
        do { try s.upsertRating(r); model.save(s); ratingID = nil } catch { model.error = error.localizedDescription }
    }
}
struct EventEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let session: RecordingSession
    let original: SpeechEvent?
    @State private var start: Double
    @State private var end: Double
    @State private var label: EventLabel
    @State private var state: ReviewState
    @State private var validation: String?
    init(session: RecordingSession, original: SpeechEvent?, position: Double) {
        self.session = session; self.original = original
        _start = State(initialValue:original?.start ?? min(position,max(0,session.duration-0.5)))
        _end = State(initialValue:original?.end ?? min(session.duration,position+0.5))
        _label = State(initialValue:original?.label ?? .unsure); _state = State(initialValue:original?.state ?? .confirmed)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:20) {
            Text(original == nil ? "Mark a speech event" : "Edit speech event").font(.title2.bold())
            Form {
                TextField("Start (seconds)",value:$start,format:.number.precision(.fractionLength(2)))
                TextField("End (seconds)",value:$end,format:.number.precision(.fractionLength(2)))
                Picker("Label",selection:$label) { ForEach(EventLabel.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Review state",selection:$state) { ForEach(ReviewState.allCases,id:\.self) { Text($0.rawValue.capitalized).tag($0) } }
            }
            Text("Possible block is a user review label. The acoustic detector cannot establish blocks. Original candidate provenance is preserved when you correct it.").font(.callout).foregroundStyle(.secondary)
            if let validation { Text(validation).foregroundStyle(.red) }
            HStack { Button("Cancel") { dismiss() }; Spacer(); Button("Save event") {
                var s = session; var e = original ?? SpeechEvent(start:start,end:end,label:label,evidence:"Manually marked during review.")
                if original == nil { e.source = .manual; e.detectorVersion = "user-review-1"; e.granularity = 0.01 }
                e.start = start; e.end = end; e.label = label; e.state = state
                do { try s.upsertEvent(e); model.save(s); dismiss() } catch { validation = error.localizedDescription }
            }.buttonStyle(.borderedProminent) }
        }.padding(26).frame(width:500)
    }
}
