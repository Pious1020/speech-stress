import SwiftUI
import SpeechStressCore

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @AppStorage("retentionDays") private var retention = 0
    @AppStorage("similarity") private var similarity = 0.965
    @AppStorage("sustained") private var sustained = 1.4
    @AppStorage("pauseThreshold") private var pause = 0.8
    @AppStorage("minSessions") private var minSessions = 8
    @AppStorage("minSeconds") private var minSeconds = 600.0
    @AppStorage("minSD") private var minSD = 1.0
    @AppStorage("improvement") private var improvement = 0.1
    @AppStorage("maxMAE") private var maxMAE = 2.5
    @State private var erase = false
    @State private var eraseModels = false
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack { Text("Settings").font(.title2.bold()); Spacer(); Button("Done") { dismiss() } }.padding(22)
            Form {
                Section("Privacy & storage") {
                    Text("Your media, annotations, and personal models stay in Application Support on this Mac. No account, server, or API key is used.")
                    LabeledContent("Location") { Text(model.root.path).font(.caption).textSelection(.enabled) }
                    Button("Show data folder") { NSWorkspace.shared.open(model.root) }
                    Picker("Keep recordings",selection:$retention) { Text("Until I delete them").tag(0); Text("7 days").tag(7); Text("30 days").tag(30); Text("90 days").tag(90) }
                    Text("Retention removes older media at launch or when applied. Measurements, ratings, and annotations remain; removed media cannot be replayed or reanalyzed.").font(.caption).foregroundStyle(.secondary)
                    Button("Apply retention now") { model.applyRetention() }
                    HStack {
                        Button("Microphone privacy") { openPrivacy("Microphone") }
                        Button("Camera privacy") { openPrivacy("Camera") }
                    }
                }
                Section("Acoustic candidates") {
                    LabeledContent("Repeated-pattern similarity",value:String(format:"%.3f",similarity))
                    Slider(value:$similarity,in:0.94...0.995,step:0.001)
                    LabeledContent("Minimum sustained voice",value:String(format:"%.1f seconds",sustained))
                    Slider(value:$sustained,in:0.8...3,step:0.1)
                    LabeledContent("Minimum pause candidate",value:String(format:"%.1f seconds",pause))
                    Slider(value:$pause,in:0.4...2,step:0.1)
                    Text("Changes apply on the next analysis. Existing sessions change only when you explicitly reanalyze them. Scores describe acoustic similarity or periodicity, not event probabilities. Analysis uses 16 kHz audio, 40 ms frames / 20 ms steps, 30 s summaries, and approximately 5 camera frames/s.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Personal-model readiness") {
                    Stepper("Independent sessions: \(minSessions)",value:$minSessions,in:4...50)
                    LabeledContent("Earlier labelled coverage",value:"\(Int(minSeconds)) seconds")
                    Slider(value:$minSeconds,in:120...3600,step:60)
                    LabeledContent("Earlier rating variation (SD)",value:String(format:"%.2f",minSD))
                    Slider(value:$minSD,in:0.25...2.5,step:0.05)
                    LabeledContent("Required baseline improvement",value:"\(Int(improvement*100))%")
                    Slider(value:$improvement,in:0.05...0.5,step:0.05)
                    LabeledContent("Maximum held-out MAE",value:String(format:"%.1f points",maxMAE))
                    Slider(value:$maxMAE,in:0.5...4,step:0.1)
                    Text("Engineering gates, not clinical thresholds. These settings are saved in each new model. Changing them requires explicit retraining; estimates retain their original versions.").font(.caption).foregroundStyle(.secondary)
                    Button("Restore analysis & readiness defaults") { similarity = 0.965; sustained = 1.4; pause = 0.8; minSessions = 8; minSeconds = 600; minSD = 1; improvement = 0.1; maxMAE = 2.5 }
                }
                Section("Exports") {
                    Button("Export JSON & CSV archive…") { model.export() }
                    Button("Export confirmed event WAV clips…") { model.export(clips:true) }
                    Text("Archives include observations, rating intervals, event provenance, model artifacts, and versioned estimates. Clips include a grouped JSONL manifest for the optional Python detector pipeline. Review exports before sharing.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Delete data") {
                    Text("Deleting one session clears all models and estimates so deleted training material is not retained. Deleting models alone keeps recordings and annotations. App preferences remain when personal data is cleared.").font(.caption).foregroundStyle(.secondary)
                    Button("Delete models & estimates…",role:.destructive) { eraseModels = true }
                    Button("Delete all personal data…",role:.destructive) { erase = true }
                }
                Section("About") {
                    Text("Speech & Stress 1.0 · Local personal reflection\nBaseline candidates have not been validated as a human stuttering detector. Pitch and energy/context speech measurements are acoustic heuristics. Camera geometry can vary with pose and lighting. Personal estimates describe reported stress and are not a diagnosis.").font(.caption).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped).disabled(model.busy != nil || model.capture.isRecording)
        }
        .confirmationDialog("Delete all recordings, observations, annotations, ratings, models, and estimates? This cannot be undone.",isPresented:$erase,titleVisibility:.visible) { Button("Delete all personal data",role:.destructive) { model.deleteAll() } }
        .confirmationDialog("Delete all trained models and their estimates? Recordings and ratings will remain.",isPresented:$eraseModels,titleVisibility:.visible) { Button("Delete models & estimates",role:.destructive) { model.deleteModels() } }
    }
    private func openPrivacy(_ pane: String) { if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") { NSWorkspace.shared.open(url) } }
}
