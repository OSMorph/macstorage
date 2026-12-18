#!/usr/bin/env swift
// Checks one appearance folder of the demo screenshot tour against a checked-in list of states.
// Usage: check-snapshots.swift <folder> <light|dark> <states file>
// The folder must hold exactly <state>-<appearance>.png and <state>-min-<appearance>.png for each
// state (one per line, # starts a comment) and nothing else. Each must be a regular file that
// ImageIO reads as a complete PNG and fully decodes to an image with positive dimensions, and
// whose rows all use a defined filter type: ImageIO accepts an undefined one without complaint.
import Foundation
import ImageIO
import zlib

func fail(_ message: String, status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("check-snapshots: \(message)\n".utf8))
    exit(status)
}

/// Why the file at `path` isn't a readable screenshot, or nil when it is.
func problem(_ path: String) -> String? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)  // doesn't follow symlinks
    guard attributes?[.type] as? FileAttributeType == .typeRegular else { return "not a regular file" }
    guard ((attributes?[.size] as? NSNumber)?.int64Value ?? 0) > 0 else { return "empty" }
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return "can't be opened" }
    guard let type = CGImageSourceGetType(source), type as String == "public.png" else { return "not a PNG" }
    guard CGImageSourceGetStatus(source) == .statusComplete else { return "incomplete or invalid PNG data" }
    let decodeNow = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, decodeNow),
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
          let pixels = image.dataProvider?.data, CFDataGetLength(pixels) >= image.bytesPerRow * image.height
    else { return "image data doesn't decode" }
    guard image.width > 0, image.height > 0 else { return "no pixels (\(image.width)×\(image.height))" }
    guard let data = FileManager.default.contents(atPath: path) else { return "can't be read" }
    return rowProblem(data, width: image.width, height: image.height)
}

/// ImageIO can ignore invalid filter bytes. Check the scanlines in the non-interlaced
/// 8-bit RGB and RGBA format used by the tour and its controls.
func rowProblem(_ png: Data, width: Int, height: Int) -> String? {
    let bytes = [UInt8](png)
    func uint32(_ at: Int) -> Int { bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
    // The first chunk after the eight-byte signature is the 13-byte image header.
    guard bytes.count >= 33, uint32(8) == 13, bytes[12..<16].elementsEqual("IHDR".utf8),
          uint32(16) == width, uint32(20) == height else { return "invalid image header" }
    guard bytes[24] == 8, let channels = [2: 3, 6: 4][Int(bytes[25])], bytes[28] == 0 else {
        return "expected non-interlaced 8-bit RGB or RGBA"
    }
    var compressed: [UInt8] = [], at = 33
    while at + 12 <= bytes.count {
        let length = uint32(at), kind = String(decoding: bytes[at + 4..<at + 8], as: UTF8.self)
        guard length <= bytes.count - at - 12 else { return "\(kind) chunk runs past the end" }
        if kind == "IDAT" { compressed += bytes[at + 8..<at + 8 + length] }
        if kind == "IEND" { break }
        at += length + 12
    }
    let stride = 1 + width * channels
    guard height <= (1 << 28) / stride else { return "too large to check rows (\(width)×\(height))" }
    let size = stride * height
    var rows = [UInt8](repeating: 0, count: size + 1), inflated = uLongf(rows.count)
    let status = uncompress(&rows, &inflated, compressed, uLong(compressed.count))
    guard status == Z_OK else { return "image data doesn't inflate (zlib status \(status))" }
    guard inflated == size else { return "image data inflates to \(inflated) bytes, not \(size)" }
    guard let row = (0..<height).first(where: { rows[$0 * stride] > 4 }) else { return nil }
    return "row \(row + 1) of \(height) has undefined filter type \(rows[row * stride])"
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 3 else { fail("usage: check-snapshots.swift <folder> <light|dark> <states file>", status: 64) }
let (folder, appearance, statesFile) = (args[0], args[1], args[2])
guard appearance == "light" || appearance == "dark" else { fail("appearance must be light or dark, not '\(appearance)'") }
var isFolder: ObjCBool = false
guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { fail("no folder \(folder)") }
guard let text = try? String(contentsOfFile: statesFile, encoding: .utf8) else { fail("can't read states file \(statesFile)") }

let states = text.components(separatedBy: .newlines)
    .map { line in line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty }
guard !states.isEmpty else { fail("\(statesFile) lists no states") }
let invalid = states.filter { $0.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) == nil }
guard invalid.isEmpty else { fail("invalid state names in \(statesFile): \(invalid.joined(separator: ", "))") }
let names = states.flatMap { ["\($0)-\(appearance).png", "\($0)-min-\(appearance).png"] }
let duplicates = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +).filter { $0.value > 1 }.keys.sorted()
guard duplicates.isEmpty else { fail("\(statesFile) yields duplicate names: \(duplicates.joined(separator: ", "))") }

guard let listing = try? FileManager.default.contentsOfDirectory(atPath: folder) else { fail("can't list \(folder)") }
let expected = Set(names), actual = Set(listing)
let missing = expected.subtracting(actual).sorted()
let unexpected = actual.subtracting(expected).sorted()
let unreadable = expected.intersection(actual).sorted().compactMap { name in
    problem((folder as NSString).appendingPathComponent(name)).map { "\(name) (\($0))" }
}
let problems = missing.map { "missing \($0)" } + unexpected.map { "unexpected \($0)" } + unreadable.map { "unreadable \($0)" }
guard problems.isEmpty else {
    FileHandle.standardError.write(Data(problems.map { "check-snapshots: \(folder): \($0)\n" }.joined().utf8))
    exit(1)
}
print("check-snapshots: \(folder) has all \(expected.count) \(appearance) screenshots (\(states.count) states), each a decoded PNG with defined row filters")
