import SwiftUI
import ARKit
import CoreImage

private func matrix(_ m: simd_float4x4) -> [[Float]] {
    (0..<4).map { r in (0..<4).map { c in m[c][r] } }
}

private func packed(_ buffer: CVPixelBuffer, _ format: OSType, _ bytes: Int) throws -> Data {
    guard CVPixelBufferGetPixelFormatType(buffer) == format,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw CocoaError(.fileReadCorruptFile) }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw CocoaError(.fileReadCorruptFile) }
    var data = Data()
    for row in 0..<CVPixelBufferGetHeight(buffer) {
        data.append(base.advanced(by: row * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self), count: CVPixelBufferGetWidth(buffer) * bytes)
    }
    return data
}

private func plane(_ anchor: ARPlaneAnchor) -> [String:Any] {
    let label: String
    switch anchor.classification {
    case .floor: label = "floor"
    case .ceiling: label = "ceiling"
    case .wall: label = "wall"
    case .window: label = "window"
    case .door: label = "door"
    default: label = "other"
    }
    let g = anchor.geometry
    let boundary = (0..<g.boundaryVertexCount).map { i -> [Float] in
        let v = g.boundaryVertices[i]
        return [v.x,v.y,v.z]
    }
    return ["id":anchor.identifier.uuidString,"label":label,"transform":matrix(anchor.transform),"boundary":boundary]
}

private let encoder = CIContext()
private func writeFrame(_ f: ARFrame, _ kind: String, _ url: URL) throws {
    guard let depth = f.sceneDepth, let confidence = depth.confidenceMap else { throw CocoaError(.fileReadCorruptFile) }
    let d = depth.depthMap, k = f.camera.intrinsics
    let w = CVPixelBufferGetWidth(d), h = CVPixelBufferGetHeight(d)
    guard CVPixelBufferGetWidth(confidence) == w, CVPixelBufferGetHeight(confidence) == h else { throw CocoaError(.fileReadCorruptFile) }
    let metadata: [String:Any] = [
        "version":1,"timestamp":f.timestamp,"focus":kind,"width":w,"height":h,
        "K":[k[0].x,k[1].y,k[2].x,k[2].y],"pose":matrix(f.camera.transform),
        "planes":f.anchors.compactMap { $0 as? ARPlaneAnchor }.map(plane)
    ]
    let tmp = url.appendingPathExtension("partial")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
    try packed(d,kCVPixelFormatType_DepthFloat32,4).write(to: tmp.appendingPathComponent("depth.bin"))
    try packed(confidence,kCVPixelFormatType_OneComponent8,1).write(to: tmp.appendingPathComponent("confidence.bin"))
    try encoder.writeJPEGRepresentation(of: CIImage(cvPixelBuffer:f.capturedImage), to:tmp.appendingPathComponent("rgb.jpg"), colorSpace:CGColorSpace(name:CGColorSpace.sRGB)!)
    try JSONSerialization.data(withJSONObject:metadata).write(to:tmp.appendingPathComponent("frame.json"))
    try FileManager.default.moveItem(at:tmp,to:url)
}

@MainActor final class Recorder: ObservableObject {
    @Published var status = "Ready"
    @Published var active = false
    @Published var busy = false
    private var folder: URL?
    private var count = 0
    private var last = -Double.infinity
    private var reason = ""
    func start() {
        guard !busy, !active else { return }
        do {
            let root = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            let url = root.appendingPathComponent("Scan-" + UUID().uuidString)
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
            folder = url
            count = 0
            last = -Double.infinity
            active = true
            status = "Waiting for tracking"
        } catch { status = error.localizedDescription }
    }
    func stop(_ why:String) {
        guard active else { return }
        active = false
        reason = why
        status = busy ? "Finishing frame" : why + " • Saved frames: " + String(count)
    }
    func sample(_ frame: ARFrame?, _ kind:String) {
        guard active, !busy, let folder else { return }
        guard let frame, case .normal = frame.camera.trackingState,
              frame.timestamp > last, CACurrentMediaTime()-frame.timestamp < 0.5,
              frame.sceneDepth?.confidenceMap != nil else {
            if count > 0 { stop("Tracking or depth lost") }
            else { status = "Waiting for tracking and depth" }
            return
        }
        let url = folder.appendingPathComponent(String(format:"%06d",count))
        last = frame.timestamp
        busy = true
        DispatchQueue.global(qos:.userInitiated).async {
            let result = Result { try writeFrame(frame,kind,url) }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success:
                    self.count += 1
                    self.status = (self.active ? "Recording" : self.reason) + " • Saved frames: " + String(self.count)
                case .failure(let error):
                    self.active = false
                    self.status = "Stopped: " + error.localizedDescription
                }
            }
        }
    }
}
