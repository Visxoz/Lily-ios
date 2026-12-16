#!/usr/bin/env swift
import Foundation

// Compare serial release runs from the same Mac, with YTM_BENCH=1
struct Sample {
    let batch: String
    let median: Double
    let p95: Double
    let checksum: String
}

func stop(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

func read(_ path: String) -> [String: Sample] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { stop("Cannot read \(path)") }
    var samples: [String: Sample] = [:]
    for line in text.split(whereSeparator: \.isNewline) {
        if line.contains("✘ Test run") || line.contains("error: Build failed") {
            stop("Failed run in \(path)\n\(line)")
        }
        guard let marker = line.range(of: "[BENCH] ") else { continue }
        let fields = line[marker.upperBound...].components(separatedBy: " | ")
        func value(_ key: String) -> String? {
            fields.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1).prefix { $0 != " " }) }
        }
        let batch = value("n") ?? ""
        let counts = batch.split(separator: "x", omittingEmptySubsequences: false)
        guard let name = fields.first, !name.isEmpty, let checksum = value("chk"),
              counts.count == 2, counts.allSatisfy({ (Int($0) ?? 0) > 0 }),
              Double(checksum)?.isFinite == true,
              let median = value("median").flatMap(Double.init), let p95 = value("p95").flatMap(Double.init),
              median.isFinite, median >= 0, p95.isFinite, p95 >= median else { stop("Malformed result in \(path)\n\(line)") }
        guard samples[name] == nil else { stop("Duplicate result for \(name) in \(path)") }
        samples[name] = Sample(batch: batch, median: median, p95: p95, checksum: checksum)
    }
    guard !samples.isEmpty else { stop("No benchmark results in \(path)") }
    return samples
}

/// An odd number of runs keeps each median an actual observation, even when another build interrupts one run
func aggregate(_ paths: ArraySlice<String>) -> [String: Sample] {
    guard !paths.count.isMultiple(of: 2) else { stop("Use an odd number of runs for each version") }
    let runs = paths.map(read)
    guard let first = runs.first, runs.allSatisfy({ $0.keys == first.keys }) else {
        stop("Benchmark names changed within the same version")
    }
    var results = first
    for (name, sample) in first {
        let values = runs.compactMap { $0[name] }
        guard values.allSatisfy({ $0.batch == sample.batch && $0.checksum == sample.checksum }) else {
            stop("Inconsistent sample counts or checksums for \(name) within the same version")
        }
        results[name] = Sample(
            batch: sample.batch, median: values.map(\.median).sorted()[runs.count / 2],
            p95: values.map(\.p95).sorted()[runs.count / 2], checksum: sample.checksum
        )
    }
    return results
}

let files = CommandLine.arguments.dropFirst()
let baseline: [String: Sample]
let candidate: [String: Sample]
if let divider = files.firstIndex(of: "--") {
    baseline = aggregate(files[..<divider])
    candidate = aggregate(files[(divider + 1)...])
} else {
    guard files.count == 2 else { stop("Usage – swift scripts/compare-benchmarks.swift before.log after.log") }
    baseline = read(CommandLine.arguments[1])
    candidate = read(CommandLine.arguments[2])
}
var failures = 0
for name in baseline.keys.sorted() {
    guard let old = baseline[name], let new = candidate[name] else { stop("Missing result for \(name)") }
    guard old.batch == new.batch else { stop("Different sample counts for \(name)") }
    if old.checksum != new.checksum {
        print("CHECKSUM  \(name)  \(old.checksum) → \(new.checksum)")
        failures += 1
    }
    // Require a shift in both the median and tail, with a small floor for clock noise
    let slower = new.median > old.median * 1.25 && new.median - old.median >= 1 && new.p95 > old.p95 * 1.25
    if slower { failures += 1 }
    let label = slower ? "RECHECK" : "       "
    print("\(label)  \(name)  median \(old.median) → \(new.median) µs  p95 \(old.p95) → \(new.p95) µs")
}
print("\(baseline.count) compared, \(candidate.count - baseline.count) new, \(failures) flagged")
exit(failures == 0 ? 0 : 1)
