import Foundation

nonisolated enum ID3 {
    struct Tags {
        var original = ""
        var release = ""
        var albumArtist = ""
        var disc = 0
        var genre = ""
    }

    private static let recorded: UInt32 = 0x5444_5243
    private static let year: UInt32 = 0x5459_4552
    private static let original: UInt32 = 0x5444_4F52
    private static let originalYear: UInt32 = 0x544F_5259
    private static let part: UInt32 = 0x5450_4F53
    private static let band: UInt32 = 0x5450_4532
    private static let content: UInt32 = 0x5443_4F4E
    private static let userText: UInt32 = 0x5458_5858
    private static let mbidName = Array("MUSICBRAINZ ARTIST ID".utf8)

    static func read(_ url: URL) -> Tags {
        let file = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY) }
        guard file >= 0 else { return Tags() }
        defer { close(file) }

        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { buffer -> Tags in
            guard pread(file, buffer.baseAddress, 10, 0) == 10,
                  buffer[0] == 0x49, buffer[1] == 0x44, buffer[2] == 0x33,
                  buffer[3] == 3 || buffer[3] == 4 else { return Tags() }

            var result = Tags()

            let version = buffer[3]
            let end = 10 + syncsafe(buffer, 6)
            var offset = 10

            if buffer[5] & 0x40 != 0, pread(file, buffer.baseAddress, 4, 10) == 4 {
                offset += version == 4 ? syncsafe(buffer, 0) : Int(UInt32(bigEndian: buffer.loadUnaligned(as: UInt32.self))) + 4
            }

            while offset + 10 <= end, pread(file, buffer.baseAddress, 10, off_t(offset)) == 10, buffer[0] != 0 {
                let id = UInt32(bigEndian: buffer.loadUnaligned(as: UInt32.self))
                let size = version == 4 ? syncsafe(buffer, 4) : Int(UInt32(bigEndian: buffer.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))

                if id == part {
                    let count = pread(file, buffer.baseAddress, min(size, 16), off_t(offset + 10))
                    result.disc = Int(String(decoding: buffer.prefix(max(count, 0)).drop { !(0x30...0x39).contains($0) }.prefix { (0x30...0x39).contains($0) }, as: UTF8.self)) ?? 0
                } else if id == band {
                    result.albumArtist = text(file, off_t(offset + 10), size)
                } else if id == content {
                    result.genre = Genre.name(text(file, off_t(offset + 10), size))
                } else if id == recorded || id == year || id == original || id == originalYear {
                    let count = pread(file, buffer.baseAddress, min(size, 16), off_t(offset + 10))
                    let digits = String(decoding: buffer.prefix(max(count, 0)).filter { (0x30...0x39).contains($0) }.prefix(4), as: UTF8.self)

                    if id == original || id == originalYear {
                        result.original = digits
                    } else {
                        result.release = digits
                    }
                }

                offset += 10 + size
            }

            return result
        }
    }

    private static func text(_ file: Int32, _ offset: off_t, _ size: Int) -> String {
        let count = min(size, 512)
        guard count > 1 else { return "" }

        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { bytes in
            let read = pread(file, bytes.baseAddress, count, offset)
            guard read > 1 else { return "" }

            let body = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(bytes)[1..<read])
            let encoding: String.Encoding = switch bytes[0] {
            case 1: .utf16
            case 2: .utf16BigEndian
            case 3: .utf8
            default: .isoLatin1
            }

            return String(bytes: body, encoding: encoding)?.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces)) ?? ""
        }
    }

    static func syncsafe(_ bytes: some RandomAccessCollection<UInt8>, _ offset: Int) -> Int {
        let start = bytes.index(bytes.startIndex, offsetBy: offset)
        return bytes[start...].prefix(4).reduce(0) { $0 << 7 | Int($1 & 0x7F) }
    }

    static func artistMBID(_ url: URL) -> String? {
        let file = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY) }
        guard file >= 0 else { return nil }
        defer { close(file) }

        return withUnsafeTemporaryAllocation(byteCount: 16, alignment: 4) { buffer -> String? in
            guard pread(file, buffer.baseAddress, 10, 0) == 10,
                  buffer[0] == 0x49, buffer[1] == 0x44, buffer[2] == 0x33,
                  buffer[3] == 3 || buffer[3] == 4 else { return nil }

            let version = buffer[3]
            let end = 10 + syncsafe(buffer, 6)
            var offset = 10

            if buffer[5] & 0x40 != 0, pread(file, buffer.baseAddress, 4, 10) == 4 {
                let extra = version == 4 ? syncsafe(buffer, 0) : Int(UInt32(bigEndian: buffer.loadUnaligned(as: UInt32.self))) + 4
                guard extra >= 0, extra <= end - offset else { return nil }
                offset += extra
            }

            while offset <= end - 10, pread(file, buffer.baseAddress, 10, off_t(offset)) == 10, buffer[0] != 0 {
                let id = UInt32(bigEndian: buffer.loadUnaligned(as: UInt32.self))
                let size = version == 4 ? syncsafe(buffer, 4) : Int(UInt32(bigEndian: buffer.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
                guard size > 0, size <= end - offset - 10 else { break }

                if id == userText, size > 1, size <= 512, let found = userMBID(file, off_t(offset + 10), size) {
                    return found
                }

                offset += 10 + size
            }

            return nil
        }
    }

    private static func userMBID(_ file: Int32, _ offset: off_t, _ size: Int) -> String? {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: size) { bytes in
            let read = pread(file, bytes.baseAddress, size, offset)
            guard read > 1 else { return nil }

            let encoding = bytes[0]
            if encoding == 0 || encoding == 3 {
                var sep = 1
                while sep < read, bytes[sep] != 0 { sep += 1 }
                guard sep < read, sep - 1 == mbidName.count else { return nil }
                for index in 0..<mbidName.count {
                    let expected = mbidName[index]
                    let actual = bytes[1 + index]
                    guard expected == actual & 0xDF || (expected == 0x20 && actual == 0x20) else { return nil }
                }
                let start = sep + 1
                guard start < read else { return nil }
                let body = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(bytes)[start..<read])
                let text = String(bytes: body, encoding: encoding == 3 ? .utf8 : .isoLatin1) ?? ""
                return uuid(text)
            }

            if encoding == 1 || encoding == 2 {
                var sep = 1
                while sep + 1 < read, !(bytes[sep] == 0 && bytes[sep + 1] == 0) { sep += 2 }
                guard sep + 1 < read else { return nil }
                let codec: String.Encoding = encoding == 1 ? .utf16 : .utf16BigEndian
                let raw = UnsafeRawBufferPointer(bytes)
                let desc = String(bytes: UnsafeRawBufferPointer(rebasing: raw[1..<sep]), encoding: codec) ?? ""
                guard desc.caseInsensitiveCompare("MusicBrainz Artist Id") == .orderedSame else { return nil }
                let start = sep + 2
                guard start < read else { return nil }
                let text = String(bytes: UnsafeRawBufferPointer(rebasing: raw[start..<read]), encoding: codec) ?? ""
                return uuid(text)
            }

            return nil
        }
    }

    static func uuid(_ text: String) -> String? {
        var bytes = text.utf8[...]
        while let first = bytes.first, first == 0 || first == 0x20 || first == 0x09 || first == 0x0A || first == 0x0D {
            bytes = bytes.dropFirst()
        }
        var end = bytes.startIndex
        while end < bytes.endIndex {
            let byte = bytes[end]
            if byte == 0 || byte == 0x3B || byte == 0x2F { break }
            end = bytes.index(after: end)
        }
        bytes = bytes[..<end]
        while let last = bytes.last, last == 0 || last == 0x20 || last == 0x09 || last == 0x0A || last == 0x0D {
            bytes = bytes.dropLast()
        }
        guard bytes.count == 36 else { return nil }

        var valid = true
        let result = String(unsafeUninitializedCapacity: 36) { out in
            var position = 0
            for byte in bytes {
                if position == 8 || position == 13 || position == 18 || position == 23 {
                    guard byte == 0x2D else { valid = false; return 0 }
                    out[position] = 0x2D
                } else if (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte) {
                    out[position] = byte
                } else if (0x41...0x46).contains(byte) {
                    out[position] = byte | 0x20
                } else {
                    valid = false
                    return 0
                }
                position += 1
            }
            return 36
        }

        return valid ? result : nil
    }
}
