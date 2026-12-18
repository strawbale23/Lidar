import SwiftUI
import ARKit
import SceneKit
import UniformTypeIdentifiers

struct SurveyFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(_ points: [[Float]]) throws {
        data = try JSONSerialization.data(withJSONObject: ["name": "Captured room", "points": points] as [String: Any])
    }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct Camera: UIViewRepresentable {
    let view: ARSCNView
    func makeUIView(context: Context) -> ARSCNView {
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics.insert(.sceneDepth)
        config.planeDetection = [.horizontal, .vertical]
        view.session.run(config)
        return view
    }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
    static func dismantleUIView(_ uiView: ARSCNView, coordinator: ()) { uiView.session.pause() }
}

struct ContentView: View {
    @StateObject private var recorder = Recorder()
    @Environment(\.scenePhase) private var phase
    @State private var kind = "Room"
    @State private var view = ARSCNView(frame: .zero)
    @State private var points: [[Float]] = []
    @State private var message = "Aim at each visible corner in order. Do not repeat the first."
    @State private var file: SurveyFile?
    @State private var exporting = false
    var body: some View {
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            VStack {
                Text("SURVEY   /   " + String(points.count) + " corners").bold()
                Camera(view: view).overlay(Text("⊕").font(.largeTitle).foregroundColor(.white).shadow(radius: 2).allowsHitTesting(false))
                Text(recorder.status).font(.caption)
                    .onChange(of: phase) { state in
                        if state != .active { recorder.stop("App inactive") }
                    }
                    .onDisappear { recorder.stop("Camera closed") }
                HStack {
                    Picker("Focus", selection: $kind) {
                        ForEach(["Room","Floor","Ceiling","Window reveal","Door reveal","Opening"], id: \.self) { Text($0) }
                    }
                    Button(recorder.active ? "Stop" : "Record") {
                        if recorder.active { recorder.stop("Finished") }
                        else { recorder.start() }
                    }.disabled(recorder.busy && !recorder.active)
                }
                .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
                    recorder.sample(view.session.currentFrame, kind)
                }
                Text(message).frame(minHeight: 65).padding(.horizontal)
                HStack {
                    Button("Undo") { points.removeLast(); message = "Last corner removed" }.disabled(points.isEmpty)
                    Button("Mark corner") { mark() }.disabled(points.count >= 26)
                    Button("Save") {
                        do { file = try SurveyFile(points); exporting = true }
                        catch { message = error.localizedDescription }
                    }.disabled(points.count < 3)
                }.buttonStyle(.borderedProminent)
            }.fileExporter(isPresented: $exporting, document: file, contentType: .json, defaultFilename: "Room") { result in
                if case .failure(let error) = result { message = error.localizedDescription }
            }
        } else { Text("Requires a LiDAR device with scene depth.") }
    }

    private func mark() {
        guard let frame = view.session.currentFrame, case .normal = frame.camera.trackingState,
              CACurrentMediaTime() - frame.timestamp < 0.3,
              let depth = frame.sceneDepth, let confidence = depth.confidenceMap else {
            message = "Tracking unavailable. Hold still and retry."
            return
        }
        let map = depth.depthMap
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        guard CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map), let quality = CVPixelBufferGetBaseAddress(confidence),
              CVPixelBufferGetWidth(confidence) == w, CVPixelBufferGetHeight(confidence) == h else { return }
        let x = w/2, y = h/2
        let score = quality.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(confidence) + x, as: UInt8.self)
        let z = base.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(map) + x * 4, as: Float.self)
        guard Int(score) == ARConfidenceLevel.high.rawValue, z.isFinite, z > 0 else {
            message = "Uncertain depth. Change angle and retry."
            return
        }
        let k = frame.camera.intrinsics, size = frame.camera.imageResolution
        let u = (Float(x)+0.5)*Float(size.width)/Float(w)
        let v = (Float(y)+0.5)*Float(size.height)/Float(h)
        let local = SIMD4<Float>((u-k[2].x)*z/k[0].x, -(v-k[2].y)*z/k[1].y, -z, 1)
        let world = frame.camera.transform * local
        let p = [world.x * 1000, -world.z * 1000]
        if points.contains(where: { hypot($0[0]-p[0], $0[1]-p[1]) < 30 }) {
            message = "Point already marked or within 30 mm."
            return
        }
        points.append(p)
        message = "Marked " + String("ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { $0 }[points.count-1])
    }
}
