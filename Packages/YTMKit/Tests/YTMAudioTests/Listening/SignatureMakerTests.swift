import Foundation
import Testing
import zlib
@testable import YTMAudio

@Suite struct SignatureMakerTests {
    /// Struck notes, each with one loudest moment
    private func notes(_ struck: [(at: Double, hertz: Double)], seconds: Double) -> [Float] {
        let rate = SignatureMaker.rate
        return (0..<Int(seconds * rate)).map { sample in
            let now = Double(sample) / rate
            return Float(struck.reduce(0.0) { (sum: Double, note) -> Double in
                let since = now - note.at
                guard since >= 0 else { return sum }
                let ring: Double = sin(2 * Double.pi * note.hertz * since)
                return sum + 0.5 * exp(-12 * since) * ring
            })
        }
    }

    private func signature(of sound: [Float], pieces: Int) throws -> AudioSignature {
        let maker = try #require(SignatureMaker())
        sound.withUnsafeBufferPointer { sound in
            guard let base = sound.baseAddress else { return }
            for start in stride(from: 0, to: sound.count, by: pieces) {
                maker.add(base + start, count: min(pieces, sound.count - start))
            }
        }
        return maker.signature
    }

    private func word(_ data: Data, _ offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    @Test func packsEachNoteInItsBand() throws {
        let sound = notes([(0.3, 400), (0.8, 1_000), (1.3, 2_000), (1.8, 4_000)], seconds: 2.8)
        let made = try signature(of: sound, pieces: 4_000)
        let data = made.data
        #expect(made.milliseconds == 2_800)
        // The header, then a band's marker and length ahead of its one padded peak, four times
        try #require(data.count == 56 + 4 * 16)
        #expect(word(data, 0) == 0xCAFE_2580)
        let checksum = data.dropFirst(8).withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        #expect(word(data, 4) == UInt32(checksum))
        #expect(word(data, 8) == UInt32(data.count - 48))
        #expect(word(data, 12) == 0x9411_9C00)
        #expect(word(data, 28) == 3 << 27, "16 kHz")
        #expect(word(data, 40) == 44_800 + 3_840)
        #expect(word(data, 44) == 0x7C_0000)
        #expect(word(data, 48) == 0x4000_0000)
        #expect(word(data, 52) == UInt32(data.count - 48))
        let expected: [(pass: Int, hertz: Double)] = [(49, 400), (111, 1_000), (174, 2_000), (236, 4_000)]
        for (band, note) in expected.enumerated() {
            let at = 56 + band * 16
            #expect(word(data, at) == 0x6003_0040 + UInt32(band))
            #expect(word(data, at + 4) == 5)
            #expect(abs(Int(data[at + 8]) - note.pass) <= 1)
            let spot = Int(data[at + 11]) | Int(data[at + 12]) << 8
            #expect(abs(Double(spot) * 16_000 / 2_048 / 64 - note.hertz) < 1)
            #expect(data[(at + 13)..<(at + 16)].allSatisfy { $0 == 0 })
        }
    }

    @Test func isTheSameHoweverTheSoundArrives() throws {
        let sound = notes([(0.2, 700), (0.9, 1_900), (1.1, 330)], seconds: 2)
        let whole = try signature(of: sound, pieces: sound.count)
        #expect(try signature(of: sound, pieces: sound.count) == whole)
        #expect(try signature(of: sound, pieces: 777) == whole)
    }

    @Test func aLongGapNamesThePassItself() throws {
        let data = try signature(of: notes([(0.3, 1_000), (3, 1_000)], seconds: 3.8), pieces: 4_000).data
        try #require(data.count == 56 + 8 + 16)
        #expect(word(data, 60) == 15)
        #expect(data[69] == 255)
        #expect(abs(Int(word(data, 70)) - 386) <= 1)
        #expect(data[74] == 0)
    }

    @Test func silenceHasNoPeaks() throws {
        #expect(try signature(of: [Float](repeating: 0, count: 32_000), pieces: 4_000).data.count == 56)
    }
}
