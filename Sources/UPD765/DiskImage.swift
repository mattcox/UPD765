//
//  DiskImage.swift
//  UPD765
//
//  Created by Matt Cox on 10/12/2026.
//  Copyright © 2026 Matt Cox. All rights reserved.
//

/// A floppy disk's tracks and sectors, parsed from a `.dsk` file in either
/// the standard or the extended CPCEMU format.
///
/// Each track keeps its sectors in the order they pass under the head, with
/// the IDs and status bytes the file records. The extended format can also
/// record what copy protection relies on: sectors whose ID doesn't match
/// where they are, sizes that don't match their ID, CRC errors, deleted data,
/// and weak sectors that read differently each time, stored as several
/// copies.
///
public struct DiskImage: Equatable, Sendable {
	private static let standardSignature = Array("MV - CPC".utf8)
	private static let extendedSignature = Array("EXTENDED".utf8)
	private static let trackSignature = Array("Track-Info".utf8)
	private static let headerLength = 0x100
	private static let maximumSizeCode: UInt8 = 8

/// A sector: its ID, the status the controller reported when the disk was
/// read, and its data.
///
	public struct Sector: Equatable, Sendable {
/// The cylinder in the sector's ID.
///
		public var cylinder: UInt8

/// The head in the sector's ID.
///
		public var head: UInt8

/// The sector number in the sector's ID.
///
		public var record: UInt8

/// The size code in the sector's ID: the sector holds 128 << N bytes.
///
		public var sizeCode: UInt8

/// The controller's status register 1 when the sector was read.
///
		public var status1: UInt8

/// The controller's status register 2 when the sector was read.
///
		public var status2: UInt8

/// The data: one copy, or for a weak sector several copies, one after the
/// other, each ``copyLength`` bytes long.
///
		public var data: [UInt8]

/// The length of each copy of the data.
///
		public var copyLength: Int

/// Initialize a new sector.
///
/// - Parameters:
///   - cylinder: The cylinder in its ID.
///   - head: The head in its ID.
///   - record: The sector number in its ID.
///   - sizeCode: The size code in its ID.
///   - status1: Status register 1 when it was read.
///   - status2: Status register 2 when it was read.
///   - data: The data: one copy, or several of `copyLength` bytes.
///   - copyLength: The length of each copy, or `nil` for one copy.
///
		public init(cylinder: UInt8, head: UInt8, record: UInt8, sizeCode: UInt8, status1: UInt8 = 0, status2: UInt8 = 0, data: [UInt8], copyLength: Int? = nil) {
			self.cylinder = cylinder
			self.head = head
			self.record = record
			self.sizeCode = sizeCode
			self.status1 = status1
			self.status2 = status2
			self.data = data
			self.copyLength = copyLength ?? data.count
		}

/// The number of bytes the sector's size code says it holds.
///
		public var size: Int {
			128 << Int(min(sizeCode, DiskImage.maximumSizeCode))
		}

/// The number of copies of the data: more than one for a weak sector.
///
		public var copyCount: Int {
			copyLength == 0 ? 1 : max(1, data.count / copyLength)
		}

/// Whether the sector's ID has a CRC error, so the controller can't
/// find it.
///
		public var hasIDError: Bool {
			status1 & 0x20 != 0 && status2 & 0x20 == 0
		}

/// Whether the sector's data has a CRC error.
///
		public var hasDataError: Bool {
			status1 & 0x20 != 0 && status2 & 0x20 != 0
		}

/// Whether the sector has no data field after its ID.
///
		public var isMissingData: Bool {
			status2 & 0x01 != 0
		}

/// Whether the sector's data is marked as deleted.
///
		public var isDeleted: Bool {
			status2 & 0x40 != 0
		}

/// One copy of the data, as the controller reads it: the copy picked by
/// `read`, cut or padded to `length` bytes.
///
/// - Parameters:
///   - read: How many times the sector has been read, which picks the
///   copy of a weak sector.
///   - length: The bytes to return.
///
/// - Returns: The bytes.
///
		public func bytes(forRead read: Int, length: Int) -> [UInt8] {
			let copy = read % copyCount
			let start = copy * copyLength
			let available = min(copyLength, data.count - start)
			var bytes = [UInt8](repeating: 0x4E, count: length)
			if available > 0 {
				let count = min(available, length)
				bytes.replaceSubrange(0..<count, with: data[start..<(start + count)])
			}
			return bytes
		}
	}

/// A track: its sectors in the order they pass under the head.
///
	public struct Track: Equatable, Sendable {
/// The sectors, in the order they pass under the head. Empty for an
/// unformatted track.
///
		public var sectors: [Sector]

/// The gap between sectors the track was formatted with, in bytes.
///
		public var gapLength: UInt8

/// The byte the track was formatted with.
///
		public var filler: UInt8

/// Initialize a new track.
///
/// - Parameters:
///   - sectors: The sectors, in the order they pass under the head.
///   - gapLength: The gap between sectors, in bytes.
///   - filler: The byte the track was formatted with.
///
		public init(sectors: [Sector] = [], gapLength: UInt8 = 0x4E, filler: UInt8 = 0xE5) {
			self.sectors = sectors
			self.gapLength = gapLength
			self.filler = filler
		}
	}

/// The number of cylinders.
///
	public private(set) var cylinderCount: Int

/// The number of sides: 1 or 2.
///
	public private(set) var sideCount: Int

/// The tracks, cylinder by cylinder, then side by side.
///
	public private(set) var tracks: [Track]

/// Whether the disk refuses writes.
///
	public var isWriteProtected = false

/// Initialize a new disk of unformatted tracks.
///
/// - Parameters:
///   - cylinderCount: The number of cylinders.
///   - sideCount: The number of sides: 1 or 2.
///
	public init(cylinderCount: Int = 40, sideCount: Int = 1) {
		self.cylinderCount = cylinderCount
		self.sideCount = max(1, min(2, sideCount))
		tracks = [Track](repeating: Track(), count: cylinderCount * self.sideCount)
	}

/// Parses a `.dsk` file, standard or extended.
///
/// - Parameters:
///   - bytes: The whole file.
///
/// - Throws: ``DiskImageError`` if the file isn't a disk image or is
/// cut short.
///
	public init(bytes: [UInt8]) throws(DiskImageError) {
		guard bytes.count >= Self.headerLength else {
			throw DiskImageError(reason: "The file is too short for a disk image's header.")
		}
		let isExtended: Bool
		if bytes.starts(with: Self.extendedSignature) {
			isExtended = true
		}
		else if bytes.starts(with: Self.standardSignature) {
			isExtended = false
		}
		else {
			throw DiskImageError(reason: "The file isn't a .dsk disk image.")
		}

		cylinderCount = Int(bytes[0x30])
		sideCount = Int(bytes[0x31])
		guard (1...2).contains(sideCount) else {
			throw DiskImageError(reason: "The disk image has \(sideCount) sides.")
		}
		tracks = []
		tracks.reserveCapacity(cylinderCount * sideCount)

		var offset = Self.headerLength
		for index in 0..<(cylinderCount * sideCount) {
			// The standard format gives one size for every track, the extended
			// format the high byte of each track's size, 0 for an unformatted
			// track.
			//
			let length = isExtended ? Int(bytes[0x34 + index]) << 8 : Int(bytes[0x32]) | Int(bytes[0x33]) << 8
			guard length > 0 else {
				tracks.append(Track())
				continue
			}
			guard offset + length <= bytes.count || offset + Self.headerLength <= bytes.count else {
				throw DiskImageError(reason: "Track \(index) runs past the end of the file, at byte \(offset).")
			}
			tracks.append(try Self.parseTrack(bytes, at: offset, length: length, isExtended: isExtended))
			offset += length
		}
	}

/// The bytes a turn of the disk holds, as Fuse lays the tracks out: enough
/// for the longest track, with a 32-byte gap after the index hole, each
/// sector's ID, data and the gaps between them, and a short gap at the end.
/// A disk with no formatted tracks holds what a real double density track
/// does.
///
	public var trackLength: Int {
		var longest = 0
		for track in tracks where !track.sectors.isEmpty {
			var length = DiskImage.postIndexGap + DiskImage.endGap
			for sector in track.sectors {
				length += DiskImage.sectorOverhead + min(sector.copyLength, sector.size)
			}
			longest = max(longest, length)
		}
		return longest == 0 ? DiskImage.unformattedTrackLength : longest
	}

/// The bytes a double density track holds: 250,000 bits a second, at 300
/// turns a minute.
///
	public static let unformattedTrackLength = 6250

/// The gap after the index hole, in bytes.
///
	public static let postIndexGap = 32

/// The bytes from the start of a sector to the end of its ID field: sync
/// bytes, the address mark, the ID and its CRC.
///
	public static let idFieldLength = 22

/// The bytes from the end of a sector's ID field to the start of its data:
/// the gap, sync bytes and the data mark.
///
	public static let dataMarkLength = 38

/// The bytes after a sector's data: its CRC and the gap to the next sector.
///
	public static let dataTrailerLength = 26

/// The bytes in a sector besides its data.
///
	public static let sectorOverhead = idFieldLength + dataMarkLength + dataTrailerLength

/// The gap at the end of the longest track, in bytes.
///
	public static let endGap = 6

/// The track under a head, or `nil` if the disk hasn't one there.
///
/// - Parameters:
///   - cylinder: The cylinder.
///   - side: The side.
///
/// - Returns: The track.
///
	public func track(cylinder: Int, side: Int) -> Track? {
		guard cylinder >= 0 && cylinder < cylinderCount && side >= 0 && side < sideCount else {
			return nil
		}
		return tracks[cylinder * sideCount + side]
	}

/// Replaces the track under a head. A track beyond the last cylinder adds
/// cylinders, as formatting it would.
///
/// - Parameters:
///   - track: The new track.
///   - cylinder: The cylinder.
///   - side: The side.
///
	public mutating func setTrack(_ track: Track, cylinder: Int, side: Int) {
		guard cylinder >= 0 && side >= 0 && side < sideCount else {
			return
		}
		while cylinderCount <= cylinder {
			tracks += [Track](repeating: Track(), count: sideCount)
			cylinderCount += 1
		}
		tracks[cylinder * sideCount + side] = track
	}

/// The disk as an extended `.dsk` file, with every copy of a weak sector
/// and every status byte.
///
/// - Returns: The file.
///
	public func encodedBytes() -> [UInt8] {
		var header = [UInt8](repeating: 0, count: Self.headerLength)
		let signature = Array("EXTENDED CPC DSK File\r\nDisk-Info\r\n".utf8)
		header.replaceSubrange(0..<signature.count, with: signature)
		let creator = Array("UPD765".utf8)
		header.replaceSubrange(0x22..<(0x22 + creator.count), with: creator)
		header[0x30] = UInt8(truncatingIfNeeded: cylinderCount)
		header[0x31] = UInt8(truncatingIfNeeded: sideCount)

		var body: [UInt8] = []
		for (index, track) in tracks.enumerated() where !track.sectors.isEmpty {
			var block = [UInt8](repeating: 0, count: Self.headerLength)
			block.replaceSubrange(0..<Self.trackSignature.count, with: Self.trackSignature)
			block[0x0A] = 0x0D
			block[0x0B] = 0x0A
			block[0x10] = UInt8(truncatingIfNeeded: index / sideCount)
			block[0x11] = UInt8(truncatingIfNeeded: index % sideCount)
			block[0x14] = track.sectors.first?.sizeCode ?? 2
			block[0x15] = UInt8(truncatingIfNeeded: min(track.sectors.count, 29))
			block[0x16] = track.gapLength
			block[0x17] = track.filler
			for (number, sector) in track.sectors.prefix(29).enumerated() {
				let entry = 0x18 + number * 8
				block[entry] = sector.cylinder
				block[entry + 1] = sector.head
				block[entry + 2] = sector.record
				block[entry + 3] = sector.sizeCode
				block[entry + 4] = sector.status1
				block[entry + 5] = sector.status2
				block[entry + 6] = UInt8(truncatingIfNeeded: sector.data.count)
				block[entry + 7] = UInt8(truncatingIfNeeded: sector.data.count >> 8)
				block += sector.data
			}
			// Each track's length is a whole number of 256-byte units.
			//
			block += [UInt8](repeating: 0, count: (256 - block.count % 256) % 256)
			header[0x34 + index] = UInt8(truncatingIfNeeded: block.count >> 8)
			body += block
		}
		return header + body
	}

// Parses one track's Track-Info block and its sectors' data.
//
// - Parameters:
//   - bytes: The whole file.
//   - offset: Where the track's block starts.
//   - length: The block's length, from the disk's header.
//   - isExtended: Whether the file is in the extended format, where each
//     sector gives its own length.
//
// - Returns: The track.
//
// - Throws: ``DiskImageError`` if the block is malformed.
//
	private static func parseTrack(_ bytes: [UInt8], at offset: Int, length: Int, isExtended: Bool) throws(DiskImageError) -> Track {
		guard bytes[offset..<(offset + trackSignature.count)].elementsEqual(trackSignature) else {
			throw DiskImageError(reason: "No Track-Info block at byte \(offset).")
		}
		let sizeCode = bytes[offset + 0x14]
		let sectorCount = min(Int(bytes[offset + 0x15]), 29)
		var track = Track(gapLength: bytes[offset + 0x16], filler: bytes[offset + 0x17])
		let end = min(bytes.count, offset + length)
		var dataOffset = offset + headerLength
		for number in 0..<sectorCount {
			let entry = offset + 0x18 + number * 8
			var sector = Sector(
				cylinder: bytes[entry],
				head: bytes[entry + 1],
				record: bytes[entry + 2],
				sizeCode: bytes[entry + 3],
				status1: bytes[entry + 4],
				status2: bytes[entry + 5],
				data: []
			)

			// The standard format stores each sector at the track's size. The
			// extended format gives each sector's length: longer than the size
			// in its ID, and a multiple of it, for the copies of a weak sector.
			//
			let stored = isExtended ? Int(bytes[entry + 6]) | Int(bytes[entry + 7]) << 8 : 128 << Int(min(sizeCode, 6))
			let count = max(0, min(stored, end - dataOffset))
			sector.data = Array(bytes[dataOffset..<(dataOffset + count)])
			if count > sector.size && count % sector.size == 0 {
				sector.copyLength = sector.size
			}
			else {
				sector.copyLength = count
			}
			track.sectors.append(sector)
			dataOffset += stored
		}
		return track
	}
}

/// Why a disk image couldn't be parsed.
///
public struct DiskImageError: Error, Equatable, Sendable {
/// What is wrong, and at which byte of the file.
///
	public let reason: String

/// Initialize a new error.
///
/// - Parameters:
///   - reason: What is wrong, and at which byte of the file.
///
	public init(reason: String) {
		self.reason = reason
	}
}

#if !hasFeature(Embedded)
// Codable isn't available in Embedded Swift; desktop builds save disks in
// snapshots.
//
extension DiskImage.Sector: Codable {
}

extension DiskImage.Track: Codable {
}

extension DiskImage: Codable {
}
#endif
