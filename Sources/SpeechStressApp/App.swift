import SwiftUI
import AVFoundation
import SpeechStressCore

@main
struct SpeechStressApp: App {
    @NSApplicationDelegateAdaptor(RecordingAppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup("Speech & Stress") {
            RootView().environmentObject(model).frame(minWidth:1000,minHeight:700).tint(.teal)
        }.defaultSize(width:1200,height:850)
        .commands {
            CommandGroup(replacing:.newItem) {
                Button("New Recording") { model.page = .record }.keyboardShortcut("n")
                Button("Export Archive…") { model.export() }.disabled(model.busy != nil || model.capture.isRecording)
            }
        }
        Settings { SettingsView().environmentObject(model).frame(width:650,height:680).tint(.teal) }
    }
}
struct RootView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        NavigationSplitView {
            VStack(alignment:.leading,spacing:22) {
                VStack(alignment:.leading,spacing:5) {
                    Image(systemName:"waveform.path").font(.largeTitle).foregroundStyle(.teal)
                    Text("Speech & Stress").font(.title2.bold())
                    Text("A little more self-understanding.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }.padding(.horizontal,16).padding(.top,16)
                List(selection:$model.page) {
                    ForEach(AppModel.Page.allCases) { page in Label(page.rawValue,systemImage:page.icon).tag(page).padding(.vertical,7) }
                }.listStyle(.sidebar)
                VStack(alignment:.leading,spacing:8) {
                    Label("Stored on this Mac",systemImage:"lock.shield").font(.caption.weight(.medium))
                    Text("Record, reflect, and learn from your own reported stress.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Button { model.settingsPresented = true } label: { Label("Settings",systemImage:"gearshape") }.buttonStyle(.plain).padding(.top,7)
                }.padding(16)
            }.navigationSplitViewColumnWidth(min:210,ideal:230,max:280)
        } detail: {
            VStack(spacing:0) {
                if let busy = model.busy {
                    HStack(spacing:12) {
                        ProgressView().controlSize(.small)
                        Text(busy).font(.callout)
                        Spacer()
                        if model.progress > 0 { ProgressView(value:model.progress).frame(width:140) }
                    }.padding(12).background(.teal.opacity(0.08))
                }
                Group {
                    switch model.page ?? .record {
                    case .record: RecordView(capture:model.capture)
                    case .sessions: SessionsView()
                    case .trends: TrendsView()
                    case .calibration: CalibrationView()
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
                if let notice = model.notice {
                    HStack(alignment:.top) {
                        Image(systemName:"info.circle").foregroundStyle(.teal)
                        Text(notice).font(.callout).textSelection(.enabled)
                        Spacer(); Button { model.notice = nil } label: { Image(systemName:"xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss message")
                    }.padding(12).background(.quaternary.opacity(0.4))
                }
            }.background(Color(nsColor:.windowBackgroundColor))
        }
        .alert("Speech & Stress",isPresented:Binding(get:{ model.error != nil },set:{ if !$0 { model.error = nil } })) { Button("OK") { model.error = nil } } message: { Text(model.error ?? "") }
        .sheet(isPresented:$model.settingsPresented) { SettingsView().environmentObject(model).frame(width:650,height:680).tint(.teal) }
    }
}
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { VStack(alignment:.leading,spacing:14) { content }.padding(20).frame(maxWidth:.infinity,alignment:.leading).background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:16)).overlay(RoundedRectangle(cornerRadius:16).stroke(.primary.opacity(0.06))) }
}
struct SectionHeading: View {
    let title: String; let subtitle: String
    var body: some View { VStack(alignment:.leading,spacing:7) { Text(title).font(.largeTitle.bold()); Text(subtitle).foregroundStyle(.secondary) }.frame(maxWidth:.infinity,alignment:.leading) }
}
struct Metric: View {
    let title: String; let value: String; var note: String = ""
    var body: some View { VStack(alignment:.leading,spacing:5) { Text(title).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true); Text(value).font(.title2.weight(.semibold)).monospacedDigit(); if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) } }.frame(maxWidth:.infinity,alignment:.leading) }
}
struct RecordView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var capture: CaptureService
    @State private var title = ""
    @State private var tags = ""
    @State private var microphone = ""
    @State private var camera = ""
    @State private var cameraEnabled = false
    @State private var stress: Double = 5
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:22) {
                SectionHeading(title:"Make room to reflect.",subtitle:"Record a session, review your speech, and tell the story in your own words.")
                HStack(alignment:.top,spacing:20) {
                    VStack(spacing:18) {
                        ZStack {
                            RoundedRectangle(cornerRadius:18).fill(LinearGradient(colors:[Color.teal.opacity(0.18),Color.blue.opacity(0.08)],startPoint:.topLeading,endPoint:.bottomTrailing))
                            if cameraEnabled && capture.isRecording { CameraPreview(session:capture.session).clipShape(RoundedRectangle(cornerRadius:18)) }
                            else { VStack(spacing:16) {
                                Image(systemName:cameraEnabled ? "video" : "waveform").font(.system(size:50,weight:.ultraLight)).foregroundStyle(.teal)
                                Text(capture.isRecording ? "Listening to you" : (cameraEnabled ? "Camera preview starts with recording" : "Your voice is enough")).font(.title3.weight(.medium))
                                Text(cameraEnabled ? "Face geometry is measured locally." : "Audio-only sessions are fully supported.").font(.callout).foregroundStyle(.secondary)
                            }.padding() }
                            if capture.isRecording { VStack { HStack { Label("RECORDING",systemImage:"record.circle.fill").font(.caption.bold()).foregroundStyle(.white).padding(9).background(.red,in:Capsule()); Spacer() }; Spacer() }.padding(14) }
                        }.frame(height:280)
                        Card {
                            HStack { Text(timeString(capture.elapsed)).font(.system(size:46,weight:.light,design:.monospaced)); Spacer(); Text(capture.isRecording ? "In progress" : "Ready when you are").foregroundStyle(.secondary) }
                            ProgressView(value:capture.level).tint(capture.level > 0.95 ? .orange : .teal).accessibilityLabel("Microphone level").accessibilityValue("\(Int(capture.level*100)) percent")
                            HStack {
                                Text("Microphone level · live during recording").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                                Spacer()
                                if capture.isRecording {
                                    Button(role:.destructive) { capture.stop() } label: { Label("Stop & save",systemImage:"stop.fill") }.buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
                                } else {
                                    Button { model.start(title:title,tags:tags,microphone:microphone,camera:cameraEnabled ? camera : nil) } label: { Label("Start recording",systemImage:"record.circle") }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!model.isReady || model.busy != nil || microphone.isEmpty || (cameraEnabled && camera.isEmpty))
                                }
                            }
                        }
                    }.frame(maxWidth:.infinity)
                    VStack(spacing:18) {
                        Card {
                            Label("Session details",systemImage:"square.and.pencil").font(.headline)
                            TextField("Session title (optional)",text:$title).textFieldStyle(.roundedBorder)
                            TextField("Tags, separated by commas",text:$tags).textFieldStyle(.roundedBorder)
                            Divider()
                            Picker("Microphone",selection:$microphone) { Text("Choose microphone").tag(""); ForEach(capture.microphones,id:\.uniqueID) { Text($0.localizedName).tag($0.uniqueID) } }
                            Toggle("Include camera",isOn:$cameraEnabled)
                            if cameraEnabled { Picker("Camera",selection:$camera) { Text("Choose camera").tag(""); ForEach(capture.cameras,id:\.uniqueID) { Text($0.localizedName).tag($0.uniqueID) } } }
                            Button("Refresh devices") { capture.refreshDevices(); chooseDefaults() }.font(.callout)
                            Text("Permissions are requested when you start. Sessions stop automatically after one hour.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }.disabled(capture.isRecording || capture.isPreparing)
                        if capture.isRecording {
                            Card {
                                Text("How did the last 30 seconds feel?").font(.headline)
                                HStack { Text("Reported stress"); Spacer(); Text("\(Int(stress))/10").monospacedDigit() }
                                Slider(value:$stress,in:0...10,step:1)
                                Button("Rate recent interval") { model.rateRecent(value:stress) }.disabled(capture.elapsed < 5)
                                Text("Describes the available time since start, up to the last 30 seconds. An overlapping recent rating is extended and replaced.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                            }
                        } else {
                            Card {
                                Label("Your baseline comes first",systemImage:"leaf").font(.headline)
                                Text("Recording and review work immediately. Personal estimates appear only after your ratings support a model that improves on a simple baseline.").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }.frame(width:300)
                }
            }.padding(30).frame(maxWidth:1300)
        }.onAppear { chooseDefaults() }
    }
    private func chooseDefaults() { if microphone.isEmpty { microphone = AVCaptureDevice.default(for:.audio)?.uniqueID ?? capture.microphones.first?.uniqueID ?? "" }; if camera.isEmpty { camera = AVCaptureDevice.default(for:.video)?.uniqueID ?? capture.cameras.first?.uniqueID ?? "" } }
}
