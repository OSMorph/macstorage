#!/usr/bin/env swift
// Checks one appearance folder of the demo screenshot tour against a checked-in list of states.
// Usage: check-snapshots.swift <folder> <light|dark> <states file>
// The folder must hold exactly <state>-<appearance>.png and <state>-min-<appearance>.png for each
// state (one per line, # starts a comment) and nothing else. Each must be a regular file that
// ImageIO reads as a complete PNG and fully decodes to an image with positive dimensions.
import Foundation
import ImageIO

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
    return nil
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
print("check-snapshots: \(folder) has all \(expected.count) \(appearance) screenshots (\(states.count) states), each a decoded PNG")
