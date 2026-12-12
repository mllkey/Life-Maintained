// Frame analyzer for the schedule-generation harness. No app changes are needed for any of this:
// it reads what is on screen (Vision OCR) and samples pixels (progress segments, status line,
// particle zone) from the simulator's screen recording and screenshots.
//
//   analyze video  <scene.mp4> <geometry.json> <out.json> [ocrFps]
//   analyze frames <framesDir> <geometry.json> <out.json>
//   analyze export <scene.mp4> <seconds> <out.png>
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

struct Geometry: Decodable {
  let segY: Double      // progress row centre, fraction of height
  let segX: [Double]    // three segment centres, fraction of width
  let status: [Double]  // status line rect [x, y, w, h], fractions, origin top-left
  let stage: [Double]   // orbit/particle zone rect, excluding the status line and Ready badge
}

struct FrameOut: Encodable {
  var t: Double                // video: seconds from recording start; frames: epoch ms from the file name
  var file: String?
  var seg: [[Int]]             // mean RGB at each progress segment centre
  var statusMax: Int           // brightest pixel in the status rect (white text => opacity proxy)
  var white: Int               // near-white pixels in the stage rect (particles are the only white there)
  var stageDiff: Double        // mean abs luminance change vs previous frame in the stage rect
  var ocr: [String]?           // recognised lines, top to bottom; nil when OCR was skipped
}

struct Output: Encodable {
  var mode: String
  var width: Int
  var height: Int
  var frames: [FrameOut]
}

func fail(_ message: String) -> Never {
  FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
  exit(1)
}

final class Sampler {
  let g: Geometry
  var prev: [UInt8] = []
  init(_ g: Geometry) { self.g = g }

  // `base` is BGRA, 8 bits per channel.
  func sample(base: UnsafePointer<UInt8>, w: Int, h: Int, bpr: Int) -> (seg: [[Int]], statusMax: Int, white: Int, stageDiff: Double) {
    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
      let p = base + y * bpr + x * 4
      return (Int(p[2]), Int(p[1]), Int(p[0]))
    }
    func rect(_ r: [Double]) -> (Int, Int, Int, Int) {
      let x0 = max(0, min(w - 1, Int(r[0] * Double(w))))
      let y0 = max(0, min(h - 1, Int(r[1] * Double(h))))
      let x1 = max(x0 + 1, min(w, Int((r[0] + r[2]) * Double(w))))
      let y1 = max(y0 + 1, min(h, Int((r[1] + r[3]) * Double(h))))
      return (x0, y0, x1, y1)
    }

    var seg: [[Int]] = []
    let cy = Int(g.segY * Double(h))
    for fx in g.segX {
      let cx = Int(fx * Double(w))
      var (sr, sg, sb, n) = (0, 0, 0, 0)
      for dy in -1...1 {
        for dx in -6...6 {
          let (r, gg, b) = rgb(max(0, min(w - 1, cx + dx)), max(0, min(h - 1, cy + dy)))
          sr += r; sg += gg; sb += b; n += 1
        }
      }
      seg.append([sr / n, sg / n, sb / n])
    }

    var statusMax = 0
    let (sx0, sy0, sx1, sy1) = rect(g.status)
    var y = sy0
    while y < sy1 {
      var x = sx0
      while x < sx1 {
        let (r, gg, b) = rgb(x, y)
        let lum = (r + gg + b) / 3
        if lum > statusMax { statusMax = lum }
        x += 1
      }
      y += 1
    }

    var white = 0
    var cur: [UInt8] = []
    let (tx0, ty0, tx1, ty1) = rect(g.stage)
    cur.reserveCapacity(((tx1 - tx0) / 4 + 1) * ((ty1 - ty0) / 4 + 1))
    y = ty0
    while y < ty1 {
      var x = tx0
      while x < tx1 {
        let (r, gg, b) = rgb(x, y)
        if min(r, min(gg, b)) >= 200 { white += 1 }
        if (x - tx0) % 4 == 0 && (y - ty0) % 4 == 0 { cur.append(UInt8((r + gg + b) / 3)) }
        x += 1
      }
      y += 1
    }
    var diff = 0.0
    if prev.count == cur.count && !cur.isEmpty {
      var total = 0
      for i in 0..<cur.count { total += abs(Int(cur[i]) - Int(prev[i])) }
      diff = Double(total) / Double(cur.count)
    }
    prev = cur
    return (seg, statusMax, white, diff)
  }
}

func recognise(_ handler: VNImageRequestHandler) -> [String] {
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = .accurate
  request.usesLanguageCorrection = false // model names must not be "corrected"
  do { try handler.perform([request]) } catch { return [] }
  let observations = request.results ?? []
  let sorted = observations.sorted { a, b in
    if abs(a.boundingBox.maxY - b.boundingBox.maxY) > 0.008 { return a.boundingBox.maxY > b.boundingBox.maxY }
    return a.boundingBox.minX < b.boundingBox.minX
  }
  return sorted.compactMap { $0.topCandidates(1).first?.string }
}

func loadGeometry(_ path: String) -> Geometry {
  guard let data = FileManager.default.contents(atPath: path),
        let g = try? JSONDecoder().decode(Geometry.self, from: data) else { fail("cannot read geometry \(path)") }
  return g
}

func write(_ output: Output, to path: String) {
  let encoder = JSONEncoder()
  guard let data = try? encoder.encode(output) else { fail("cannot encode output") }
  FileManager.default.createFile(atPath: path, contents: data)
}

func analyseVideo(_ videoPath: String, _ geometryPath: String, _ outPath: String, ocrFps: Double) async {
  let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
  guard let track = try? await asset.loadTracks(withMediaType: .video).first else { fail("no video track in \(videoPath)") }
  guard let reader = try? AVAssetReader(asset: asset) else { fail("cannot open \(videoPath)") }
  let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
  trackOutput.alwaysCopiesSampleData = false
  reader.add(trackOutput)
  reader.startReading()

  let sampler = Sampler(loadGeometry(geometryPath))
  var out = Output(mode: "video", width: 0, height: 0, frames: [])
  var nextOcr = 0.0
  while let sample = trackOutput.copyNextSampleBuffer() {
    guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
    out.width = w; out.height = h
    var frame = FrameOut(t: pts, file: nil, seg: [], statusMax: 0, white: 0, stageDiff: 0, ocr: nil)
    if let address = CVPixelBufferGetBaseAddress(buffer) {
      let m = sampler.sample(base: address.assumingMemoryBound(to: UInt8.self), w: w, h: h, bpr: CVPixelBufferGetBytesPerRow(buffer))
      frame.seg = m.seg; frame.statusMax = m.statusMax; frame.white = m.white; frame.stageDiff = m.stageDiff
    }
    CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    if pts >= nextOcr {
      frame.ocr = recognise(VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]))
      nextOcr = pts + 1.0 / ocrFps
    }
    out.frames.append(frame)
  }
  write(out, to: outPath)
}

func analyseFrames(_ dir: String, _ geometryPath: String, _ outPath: String) {
  let sampler = Sampler(loadGeometry(geometryPath))
  let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".png") }.sorted()
  var out = Output(mode: "frames", width: 0, height: 0, frames: [])
  for name in names {
    let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
    let w = image.width, h = image.height
    out.width = w; out.height = h
    let bpr = w * 4
    var pixels = [UInt8](repeating: 0, count: bpr * h)
    let stamp = Double(name.dropFirst(2).dropLast(4)) ?? 0
    var frame = FrameOut(t: stamp, file: name, seg: [], statusMax: 0, white: 0, stageDiff: 0, ocr: nil)
    pixels.withUnsafeMutableBytes { raw in
      guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      let m = sampler.sample(base: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), w: w, h: h, bpr: bpr)
      frame.seg = m.seg; frame.statusMax = m.statusMax; frame.white = m.white; frame.stageDiff = m.stageDiff
    }
    frame.ocr = recognise(VNImageRequestHandler(cgImage: image, options: [:]))
    out.frames.append(frame)
  }
  write(out, to: outPath)
}

func exportFrame(_ videoPath: String, seconds: Double, _ outPath: String) async {
  let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
  let generator = AVAssetImageGenerator(asset: asset)
  generator.requestedTimeToleranceBefore = .zero
  generator.requestedTimeToleranceAfter = .zero
  let time = CMTime(seconds: seconds, preferredTimescale: 600)
  guard let image = try? await generator.image(at: time).image else { fail("cannot export frame at \(seconds)s") }
  guard let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil) else { fail("cannot write \(outPath)") }
  CGImageDestinationAddImage(destination, image, nil)
  CGImageDestinationFinalize(destination)
}

@main
struct Analyze {
  static func main() async {
    let argv = CommandLine.arguments
    guard argv.count >= 2 else { fail("usage: analyze video|frames|export ...") }
    switch argv[1] {
    case "video":
      guard argv.count >= 5 else { fail("usage: analyze video <mp4> <geometry.json> <out.json> [ocrFps]") }
      await analyseVideo(argv[2], argv[3], argv[4], ocrFps: argv.count > 5 ? (Double(argv[5]) ?? 6) : 6)
    case "frames":
      guard argv.count >= 5 else { fail("usage: analyze frames <dir> <geometry.json> <out.json>") }
      analyseFrames(argv[2], argv[3], argv[4])
    case "export":
      guard argv.count >= 5, let seconds = Double(argv[3]) else { fail("usage: analyze export <mp4> <seconds> <out.png>") }
      await exportFrame(argv[2], seconds: seconds, argv[4])
    default:
      fail("unknown mode \(argv[1])")
    }
  }
}
