import Foundation

/// Reads Windows' language-independent file version without loading or executing
/// the DLL. Only a bounded RT_VERSION resource with a valid VS_FIXEDFILEINFO is
/// accepted; unrelated strings and the PE linker version are not file versions.
nonisolated enum PEFileVersion {
    static let maximumFileSize = 32 * 1024 * 1024

    static func read(at url: URL) -> String? {
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize,
              (64...maximumFileSize).contains(size),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumFileSize + 1) else { return nil }
        return version(in: data)
    }

    static func version(in data: Data) -> String? {
        guard (64...maximumFileSize).contains(data.count) else { return nil }
        let reader = Reader(data: data)
        guard reader.u16(0) == 0x5A4D, let peValue = reader.u32(0x3C) else { return nil }
        let pe = Int(peValue)
        guard pe >= 64, reader.u32(pe) == 0x00004550,
              let sectionCount = reader.u16(pe + 6), (1...96).contains(sectionCount),
              let optionalSize = reader.u16(pe + 20) else { return nil }
        let optional = pe + 24
        let directoryOffset: Int
        switch reader.u16(optional) {
        case 0x20B: directoryOffset = 112 // PE32+
        case 0x10B: directoryOffset = 96 // PE32
        default: return nil
        }
        guard Int(optionalSize) >= directoryOffset + 24,
              reader.contains(optional, Int(optionalSize)),
              let directoryCount = reader.u32(optional + directoryOffset - 4), directoryCount >= 3,
              let resourceRVA = reader.u32(optional + directoryOffset + 16), resourceRVA > 0,
              let resourceSize = reader.u32(optional + directoryOffset + 20), resourceSize >= 16 else { return nil }

        var sections: [Section] = []
        for index in 0..<Int(sectionCount) {
            let offset = optional + Int(optionalSize) + index * 40
            guard reader.contains(offset, 40),
                  let virtualSize = reader.u32(offset + 8), let address = reader.u32(offset + 12),
                  let rawSize = reader.u32(offset + 16), let rawOffset = reader.u32(offset + 20) else { return nil }
            sections.append(Section(address: Int(address), virtualSize: Int(virtualSize),
                                    rawOffset: Int(rawOffset), rawSize: Int(rawSize)))
        }
        func fileOffset(rva: Int, length: Int) -> Int? {
            for section in sections {
                let delta = rva - section.address
                guard delta >= 0, delta < max(section.virtualSize, section.rawSize),
                      length >= 0, delta <= section.rawSize, length <= section.rawSize - delta else { continue }
                let offset = section.rawOffset + delta
                if reader.contains(offset, length) { return offset }
            }
            return nil
        }
        guard let root = fileOffset(rva: Int(resourceRVA), length: Int(resourceSize)) else { return nil }

        // Resource offsets are relative to the resource root, not file offsets.
        // Bound every directory to the advertised resource range and walk only
        // the fixed type -> name -> language depth, so cycles cannot recurse.
        func entries(at relative: Int) -> [(name: UInt32, target: UInt32)]? {
            guard relative >= 0, relative <= Int(resourceSize) - 16,
                  let named = reader.u16(root + relative + 12),
                  let ids = reader.u16(root + relative + 14) else { return nil }
            let count = Int(named) + Int(ids)
            guard count <= 4096, count * 8 <= Int(resourceSize) - relative - 16 else { return nil }
            return (0..<count).compactMap { index in
                let offset = root + relative + 16 + index * 8
                guard let name = reader.u32(offset), let target = reader.u32(offset + 4) else { return nil }
                return (name, target)
            }
        }
        guard let rootEntries = entries(at: 0),
              let versionEntry = rootEntries.first(where: { $0.name == 16 }),
              versionEntry.target & 0x80000000 != 0,
              let names = entries(at: Int(versionEntry.target & 0x7FFFFFFF)) else { return nil }
        for name in names.prefix(32) where name.target & 0x80000000 != 0 {
            guard let languages = entries(at: Int(name.target & 0x7FFFFFFF)) else { continue }
            for language in languages.prefix(64) where language.target & 0x80000000 == 0 {
                let entry = Int(language.target)
                guard entry <= Int(resourceSize) - 16,
                      let rva = reader.u32(root + entry), let length = reader.u32(root + entry + 4),
                      length >= 92, length <= 65535,
                      Int(rva) >= Int(resourceRVA),
                      Int(rva) + Int(length) <= Int(resourceRVA) + Int(resourceSize),
                      let offset = fileOffset(rva: Int(rva), length: Int(length)),
                      let version = fixedVersion(reader: reader, offset: offset, size: Int(length)) else { continue }
                return version
            }
        }
        return nil
    }

    private static func fixedVersion(reader: Reader, offset: Int, size: Int) -> String? {
        guard let length = reader.u16(offset), Int(length) >= 92, Int(length) <= size,
              reader.u16(offset + 2) == 52, reader.u16(offset + 4) == 0 else { return nil }
        let key = Array("VS_VERSION_INFO".utf16) + [0]
        for (index, character) in key.enumerated() where reader.u16(offset + 6 + index * 2) != character { return nil }
        // VS_VERSION_INFO's header and key occupy 38 bytes; the fixed value
        // begins on the next DWORD boundary (offset 40).
        let value = offset + 40
        guard reader.u32(value) == 0xFEEF04BD,
              reader.u32(value + 4) == 0x00010000,
              let high = reader.u32(value + 8), let low = reader.u32(value + 12) else { return nil }
        return "\(high >> 16).\(high & 0xFFFF).\(low >> 16).\(low & 0xFFFF)"
    }

    private struct Section {
        let address: Int
        let virtualSize: Int
        let rawOffset: Int
        let rawSize: Int
    }

    private struct Reader {
        let data: Data

        func contains(_ offset: Int, _ length: Int) -> Bool {
            offset >= 0 && length >= 0 && offset <= data.count && length <= data.count - offset
        }
        func u16(_ offset: Int) -> UInt16? {
            guard contains(offset, 2) else { return nil }
            let i = data.startIndex + offset
            return UInt16(data[i]) | UInt16(data[i + 1]) << 8
        }
        func u32(_ offset: Int) -> UInt32? {
            guard contains(offset, 4) else { return nil }
            let i = data.startIndex + offset
            return UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
        }
    }
}
