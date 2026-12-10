//
//  UPD765Tests.swift
//  UPD765Tests
//
//  Created by Matt Cox on 10/12/2026.
//  Copyright © 2026 Matt Cox. All rights reserved.
//

import Foundation
import Testing
import UPD765

// A disk of `cylinders` tracks of nine 512-byte sectors, numbered 1 to 9,
// each filled with its cylinder and sector number.
//
// - Parameters:
//   - cylinders: The number of cylinders.
//
// - Returns: The disk.
//
private func plus3Disk(cylinders: Int = 40) -> DiskImage {
	var disk = DiskImage(cylinderCount: cylinders, sideCount: 1)
	for cylinder in 0..<cylinders {
		let sectors = (1...9).map { record in
			DiskImage.Sector(cylinder: UInt8(cylinder), head: 0, record: UInt8(record), sizeCode: 2, data: [UInt8](repeating: UInt8(truncatingIfNeeded: cylinder << 4 | record), count: 512))
		}
		disk.setTrack(DiskImage.Track(sectors: sectors, gapLength: 0x2A), cylinder: cylinder, side: 0)
	}
	return disk
}

// A `.dsk` file's 256-byte header.
//
// - Parameters:
//   - extended: Whether it is in the extended format.
//   - cylinders: The number of cylinders.
//   - trackLength: The standard format's length for every track.
//
// - Returns: The header.
//
private func dskHeader(extended: Bool, cylinders: Int, trackLength: Int = 0) -> [UInt8] {
	var header = [UInt8](repeating: 0, count: 256)
	let signature = Array((extended ? "EXTENDED CPC DSK File\r\nDisk-Info\r\n" : "MV - CPCEMU Disk-File\r\nDisk-Info\r\n").utf8)
	header.replaceSubrange(0..<signature.count, with: signature)
	header[0x30] = UInt8(cylinders)
	header[0x31] = 1
	header[0x32] = UInt8(trackLength & 0xFF)
	header[0x33] = UInt8(trackLength >> 8)
	return header
}

// A Track-Info block with its sectors' IDs, and status bytes and lengths
// for the extended format.
//
// - Parameters:
//   - cylinder: The track's cylinder.
//   - sizeCode: The track's sector size code.
//   - sectors: Each sector's C, H, R, N, ST1, ST2 and stored length.
//
// - Returns: The block's 256 bytes.
//
private func trackInfo(cylinder: UInt8, sizeCode: UInt8, sectors: [(UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, Int)]) -> [UInt8] {
	var block = [UInt8](repeating: 0, count: 256)
	block.replaceSubrange(0..<12, with: Array("Track-Info\r\n".utf8))
	block[0x10] = cylinder
	block[0x14] = sizeCode
	block[0x15] = UInt8(sectors.count)
	block[0x16] = 0x4E
	block[0x17] = 0xE5
	for (index, sector) in sectors.enumerated() {
		let entry = 0x18 + index * 8
		block.replaceSubrange(entry..<(entry + 8), with: [sector.0, sector.1, sector.2, sector.3, sector.4, sector.5, UInt8(sector.6 & 0xFF), UInt8(sector.6 >> 8)])
	}
	return block
}

@Suite("Disk images")
struct DiskImageTests {
	@Test("A standard .dsk stores each sector at the track's size")
	func standard() throws {
		var file = dskHeader(extended: false, cylinders: 1, trackLength: 256 + 2 * 512)
		file += trackInfo(cylinder: 0, sizeCode: 2, sectors: [(0, 0, 0xC1, 2, 0, 0, 0), (0, 0, 0xC2, 2, 0, 0, 0)])
		file += [UInt8](repeating: 0x11, count: 512) + [UInt8](repeating: 0x22, count: 512)

		let disk = try DiskImage(bytes: file)

		#expect(disk.cylinderCount == 1 && disk.sideCount == 1)
		let track = try #require(disk.track(cylinder: 0, side: 0))
		#expect(track.sectors.map(\.record) == [0xC1, 0xC2])
		#expect(track.sectors[1].data == [UInt8](repeating: 0x22, count: 512))
		#expect(disk.track(cylinder: 1, side: 0) == nil)
	}

	@Test("An extended .dsk gives each sector's length, status, and weak copies")
	func extended() throws {
		var file = dskHeader(extended: true, cylinders: 2)
		file[0x34] = UInt8((256 + 512 + 1024 + 256) >> 8)
		file[0x35] = 0
		file += trackInfo(cylinder: 0, sizeCode: 2, sectors: [
			(0, 0, 1, 2, 0, 0x40, 512),
			(0, 0, 2, 2, 0x20, 0x20, 1024),
			(0, 0, 3, 2, 0x20, 0x00, 256),
		])
		file += [UInt8](repeating: 0x11, count: 512)
		file += [UInt8](repeating: 0xAA, count: 512) + [UInt8](repeating: 0xBB, count: 512)
		file += [UInt8](repeating: 0x33, count: 256)

		let disk = try DiskImage(bytes: file)

		let track = try #require(disk.track(cylinder: 0, side: 0))
		#expect(track.sectors[0].isDeleted && !track.sectors[0].hasDataError)
		#expect(track.sectors[1].hasDataError && track.sectors[1].copyCount == 2)
		#expect(track.sectors[1].bytes(forRead: 0, length: 512).allSatisfy { $0 == 0xAA })
		#expect(track.sectors[1].bytes(forRead: 1, length: 512).allSatisfy { $0 == 0xBB })
		#expect(track.sectors[2].hasIDError && track.sectors[2].copyLength == 256)
		#expect(disk.track(cylinder: 1, side: 0)?.sectors.isEmpty == true, "Track 1 is unformatted")

		let saved = try DiskImage(bytes: disk.encodedBytes())
		#expect(saved == disk, "Saving keeps every copy and status byte")
	}

	@Test("A file that isn't a disk image is refused")
	func refused() {
		#expect(throws: DiskImageError.self) {
			try DiskImage(bytes: [UInt8](repeating: 0, count: 512))
		}
	}
}

// The Spectrum +3's CPU clock and frame, which the tests count time in.
//
private let cpuClockHz = 3_546_900
private let cyclesPerFrame = 70_908

// Drives a disk controller by its registers, keeping the time in the frame.
//
private struct DiskDriver {
	var controller: UPD765
	var cycle = 0

	// A controller with a +3's two drives.
	//
	// - Parameters:
	//   - hasDMA: Whether the DMA lines are wired.
	//   - hasTerminalCount: Whether the terminal count line is wired.
	//
	init(hasDMA: Bool = false, hasTerminalCount: Bool = false) {
		controller = UPD765(
			drives: [
				FloppyDrive(isConnected: true, sideCount: 1, lastCylinder: 42),
				FloppyDrive(isConnected: false, sideCount: 2, lastCylinder: 82),
			],
			cpuClockHz: cpuClockHz,
			hasDMA: hasDMA,
			hasTerminalCount: hasTerminalCount
		)
	}

	// Lets time pass, ending frames as the machine would.
	//
	mutating func wait(_ cycles: Int) {
		cycle += cycles
		let frame = cyclesPerFrame
		while cycle >= frame {
			controller.frameDidEnd(cycles: frame)
			cycle -= frame
		}
	}

	// Polls the status register until the controller asks for a byte, and
	// returns it, or nil after a second.
	//
	mutating func waitForRequest() -> UInt8? {
		for _ in 0..<35_000 {
			let status = controller.readStatus(at: cycle)
			if status & 0x80 != 0 {
				return status
			}
			wait(100)
		}
		return nil
	}

	// Sends a command and its parameters.
	//
	mutating func send(_ bytes: [UInt8]) {
		for byte in bytes {
			_ = waitForRequest()
			controller.writeData(byte, at: cycle)
			wait(40)
		}
	}

	// Reads bytes the controller passes to the CPU: sector data or results,
	// until it stops passing them.
	//
	mutating func read() -> [UInt8] {
		var bytes: [UInt8] = []
		while let status = waitForRequest(), status & 0x40 != 0 {
			bytes.append(controller.readData(at: cycle))
			wait(30)
		}
		return bytes
	}

	// Reads sector data the controller passes to the CPU, raising the
	// terminal count line after the last byte wanted.
	//
	// - Parameters:
	//   - count: The bytes wanted.
	//
	// - Returns: The bytes.
	//
	mutating func read(count: Int) -> [UInt8] {
		var bytes: [UInt8] = []
		while bytes.count < count, let status = waitForRequest(), status & 0x60 == 0x60 {
			bytes.append(controller.readData(at: cycle))
			wait(30)
		}
		controller.setTerminalCount(true, at: cycle)
		controller.setTerminalCount(false, at: cycle)
		return bytes
	}

	// Waits for the DMA request line, or a second.
	//
	// - Returns: Whether it rose.
	//
	mutating func waitForDMARequest() -> Bool {
		for _ in 0..<35_000 {
			if controller.isDMARequested(at: cycle) {
				return true
			}
			wait(100)
		}
		return false
	}

	// Turns the motor on and waits for the drive to be ready.
	//
	mutating func spinUp() {
		controller.setMotor(true, at: cycle)
		wait(cpuClockHz / 2)
	}

	// Sends a seek or recalibration, waits for it, and returns sense interrupt
	// status's results.
	//
	mutating func seek(_ command: [UInt8]) -> [UInt8] {
		send(command)
		for _ in 0..<200 {
			send([0x08])
			let results = read()
			if results != [0x80] {
				return results
			}
			wait(10_000)
		}
		return []
	}
}

@Suite("Disk controller")
struct UPD765Tests {
	@Test("Commands with no disk: drive status, recalibration, and sense interrupt with nothing to report")
	func noDisk() {
		var driver = DiskDriver()
		#expect(driver.controller.readStatus(at: 0) == 0x80, "Ready for a command")
		driver.send([0x04, 0x00])
		#expect(driver.read() == [0x50], "Drive A: write protected with no disk, at track 0, not ready")
		driver.send([0x04, 0x01])
		#expect(driver.read() == [0x01], "Drive B: unplugged")

		driver.send([0x08])
		#expect(driver.read() == [0x80], "No interrupt to report")
		#expect(driver.seek([0x07, 0x00]) == [0x20, 0], "Already at track 0")
		#expect(driver.seek([0x07, 0x01]) == [0xE9, 0], "Drive B isn't ready")
		driver.send([0x17])
		#expect(driver.read() == [0x80], "An invalid command")
	}

	@Test("Seeks step the head, and units 2 and 3 are drives A and B")
	func seeks() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		#expect(driver.seek([0x0F, 0x00, 5]) == [0x20, 5])
		#expect(driver.controller.drives[0].cylinder == 5)
		#expect(driver.seek([0x0F, 0x02, 7]) == [0x22, 7], "Unit 2 is drive A")
		#expect(driver.controller.drives[0].cylinder == 12, "The controller counts unit 2's cylinder from 0, so steps 7 more")
		#expect(driver.seek([0x07, 0x00]) == [0x20, 0])
		#expect(driver.controller.drives[0].cylinder == 0)
	}

	@Test("Two drives seek at once, each stepping its own head")
	func overlappingSeeks() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.controller.insert(plus3Disk(cylinders: 80), drive: 1)
		driver.spinUp()
		driver.send([0x0F, 0x00, 30])
		driver.send([0x0F, 0x01, 10])
		var finished: [[UInt8]] = []
		for _ in 0..<400 where finished.count < 2 {
			driver.send([0x08])
			let results = driver.read()
			if results != [0x80] {
				finished.append(results)
			}
			driver.wait(10_000)
		}
		#expect(finished == [[0x21, 10], [0x20, 30]], "Drive B arrives first, with fewer steps to take")
		#expect(driver.controller.drives.map(\.cylinder) == [30, 10])
	}

	@Test("Read data passes the sectors from R to the end of track, then ends with end of cylinder")
	func readData() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		_ = driver.seek([0x0F, 0x00, 3])

		driver.send([0x46, 0x00, 3, 0, 4, 2, 5, 0x2A, 0xFF])
		let bytes = driver.read()

		#expect(bytes.count == 2 * 512 + 7)
		#expect(bytes[0..<512].allSatisfy { $0 == 0x34 } && bytes[512..<1024].allSatisfy { $0 == 0x35 })
		#expect(Array(bytes[1024...]) == [0x40, 0x80, 0x00, 3, 0, 5, 2], "End of cylinder, as there's no terminal count")
	}

	@Test("A sector that isn't there isn't found, after two turns of the disk")
	func notFound() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()

		driver.send([0x46, 0x00, 0, 0, 12, 2, 12, 0x2A, 0xFF])
		let start = driver.cycle
		let results = driver.read()

		#expect(results == [0x40, 0x04, 0x00, 0, 0, 12, 2], "No data")
		#expect(driver.cycle - start < cpuClockHz, "Within a second")
	}

	@Test("Read ID returns each sector's ID in turn as the disk turns")
	func readID() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		var records: [UInt8] = []
		for _ in 0..<10 {
			driver.send([0x4A, 0x00])
			let results = driver.read()
			#expect(results.count == 7 && results[0] == 0x00)
			records.append(results[5])
		}
		let first = Int(records[0]) - 1
		#expect(records == (0..<10).map { UInt8((first + $0) % 9 + 1) })
	}

	@Test("Write data replaces a sector, and the disk is marked changed")
	func writeData() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()

		driver.send([0x45, 0x00, 0, 0, 6, 2, 6, 0x2A, 0xFF])
		for index in 0..<512 {
			_ = driver.waitForRequest()
			driver.controller.writeData(UInt8(index & 0xFF), at: driver.cycle)
			driver.wait(30)
		}
		#expect(driver.read() == [0x40, 0x80, 0x00, 0, 0, 6, 2])
		#expect(driver.controller.drives[0].isModified)
		#expect(driver.controller.drives[0].disk?.track(cylinder: 0, side: 0)?.sectors[5].data == (0..<512).map { UInt8($0 & 0xFF) })

		var protected = plus3Disk()
		protected.isWriteProtected = true
		driver.controller.insert(protected, drive: 0)
		driver.send([0x45, 0x00, 0, 0, 6, 2, 6, 0x2A, 0xFF])
		#expect(driver.read() == [0x40, 0x02, 0x00, 0, 0, 6, 2], "Not writable")
	}

	@Test("Format track lays down new sectors filled with the filler byte")
	func formatTrack() {
		var driver = DiskDriver()
		driver.controller.insert(DiskImage(cylinderCount: 40), drive: 0)
		driver.spinUp()

		driver.send([0x4D, 0x00, 2, 3, 0x52, 0xE5])
		for record in 1...3 {
			for byte in [0, 0, UInt8(record), 2] as [UInt8] {
				_ = driver.waitForRequest()
				driver.controller.writeData(byte, at: driver.cycle)
				driver.wait(30)
			}
		}
		#expect(driver.read() == [0x00, 0x00, 0x00, 0, 0, 3, 2])

		let track = driver.controller.drives[0].disk?.track(cylinder: 0, side: 0)
		#expect(track?.sectors.map(\.record) == [1, 2, 3])
		#expect(track?.sectors[2].data == [UInt8](repeating: 0xE5, count: 512))

		driver.send([0x46, 0x00, 0, 0, 3, 2, 3, 0x2A, 0xFF])
		let start = driver.cycle
		let bytes = driver.read()
		#expect(bytes.count == 512 + 7 && bytes[512] == 0x40 && bytes[513] == 0x80, "The new track reads back")
		#expect(driver.cycle - start < cpuClockHz / 2, "A turn of the disk is a new track's length")
	}

	@Test("Read ID on a blank disk finds no address mark, which +3DOS takes as a disk to format")
	func blankDisk() {
		var driver = DiskDriver()
		driver.controller.insert(DiskImage(cylinderCount: 40), drive: 0)
		driver.spinUp()
		driver.send([0x4A, 0x00])
		#expect(driver.read() == [0x40, 0x01, 0x00, 0, 0, 0, 0])
	}

	@Test("Deleted data is skipped when the command asks, and a weak sector reads differently each time")
	func protection() throws {
		var disk = plus3Disk()
		var track = try #require(disk.track(cylinder: 0, side: 0))
		track.sectors[1].status2 = 0x40
		track.sectors[2].status1 = 0x20
		track.sectors[2].status2 = 0x20
		disk.setTrack(track, cylinder: 0, side: 0)
		var driver = DiskDriver()
		driver.controller.insert(disk, drive: 0)
		driver.spinUp()

		driver.send([0x66, 0x00, 0, 0, 1, 2, 2, 0x2A, 0xFF])
		let skipped = driver.read()
		#expect(skipped.count == 512 + 7 && skipped[512...].first == 0x40)
		#expect(skipped[514] & 0x40 != 0, "Control mark: a deleted sector was skipped")

		driver.send([0x46, 0x00, 0, 0, 3, 2, 3, 0x2A, 0xFF])
		let first = driver.read()
		driver.send([0x46, 0x00, 0, 0, 3, 2, 3, 0x2A, 0xFF])
		let second = driver.read()
		#expect(Array(first[512...]) == [0x40, 0x20, 0x20, 0, 0, 3, 2], "Data error")
		#expect(first[..<512] != second[..<512], "Weak")
	}

	@Test("The interrupt line rises for each byte, for the result, and as a seek ends")
	func interrupts() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		var isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(!isInterrupting)

		driver.send([0x0F, 0x00, 2])
		driver.wait(cpuClockHz / 10)
		isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(isInterrupting, "The seek has ended")
		driver.send([0x08])
		#expect(driver.read() == [0x20, 2])
		isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(!isInterrupting, "Sense interrupt status reported it")

		driver.send([0x46, 0x00, 2, 0, 1, 2, 1, 0x2A, 0xFF])
		_ = driver.waitForRequest()
		isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(isInterrupting, "A byte is wanted")
		for _ in 0..<512 {
			_ = driver.waitForRequest()
			_ = driver.controller.readData(at: driver.cycle)
			driver.wait(30)
		}
		_ = driver.waitForRequest()
		isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(isInterrupting, "The result is ready")
		_ = driver.controller.readData(at: driver.cycle)
		isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(!isInterrupting, "Reading the first result lowers it")

		driver.send([0x04, 0x00])
		_ = driver.waitForRequest()
		isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(!isInterrupting, "Sense drive status has no execution phase")
	}

	@Test("Terminal count ends a read normally, with the ID of the sector after the last", arguments: [
		(UInt8(4), UInt8(5), [UInt8](arrayLiteral: 0x00, 0x00, 0x00, 3, 0, 6, 2)),
		(8, 9, [0x00, 0x00, 0x00, 4, 0, 1, 2]),
	])
	func terminalCountRead(record: UInt8, last: UInt8, results: [UInt8]) {
		var driver = DiskDriver(hasTerminalCount: true)
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		_ = driver.seek([0x0F, 0x00, 3])

		driver.send([0x46, 0x00, 3, 0, record, 2, 9, 0x2A, 0xFF])
		let count = Int(last - record + 1) * 512
		let bytes = driver.read(count: count)

		#expect(bytes.count == count)
		#expect(bytes.last == 0x30 | last)
		#expect(driver.read() == results, "Normal termination at the next sector, or the next cylinder's first")
	}

	@Test("Terminal count partway through a write fills the rest of the sector with zeros")
	func terminalCountWrite() {
		var driver = DiskDriver(hasTerminalCount: true)
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()

		driver.send([0x45, 0x00, 0, 0, 2, 2, 9, 0x2A, 0xFF])
		for _ in 0..<100 {
			_ = driver.waitForRequest()
			driver.controller.writeData(0x77, at: driver.cycle)
			driver.wait(30)
		}
		driver.controller.setTerminalCount(true, at: driver.cycle)
		driver.controller.setTerminalCount(false, at: driver.cycle)

		#expect(driver.read() == [0x00, 0x00, 0x00, 0, 0, 3, 2])
		let data = driver.controller.drives[0].disk?.track(cylinder: 0, side: 0)?.sectors[1].data
		#expect(data == [UInt8](repeating: 0x77, count: 100) + [UInt8](repeating: 0, count: 412))
	}

	@Test("In DMA mode, the DMA controller passes the data and the CPU sees no requests")
	func dma() {
		var driver = DiskDriver(hasDMA: true, hasTerminalCount: true)
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		driver.send([0x03, 0xAF, 0x02])

		driver.send([0x46, 0x00, 0, 0, 7, 2, 9, 0x2A, 0xFF])
		var bytes: [UInt8] = []
		while bytes.count < 512, driver.waitForDMARequest() {
			let status = driver.controller.readStatus(at: driver.cycle)
			#expect(status & 0xA0 == 0, "No request to the CPU, and no execution phase shown")
			let isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
			#expect(!isInterrupting, "No interrupt for each byte")
			bytes.append(driver.controller.acknowledgeDMARead(at: driver.cycle))
			driver.wait(30)
		}
		driver.controller.setTerminalCount(true, at: driver.cycle)
		driver.controller.setTerminalCount(false, at: driver.cycle)

		#expect(bytes == [UInt8](repeating: 0x07, count: 512))
		let isInterrupting = driver.controller.isInterruptRequested(at: driver.cycle)
		#expect(isInterrupting, "The result is ready")
		#expect(driver.read() == [0x00, 0x00, 0x00, 0, 0, 8, 2])
	}

	@Test("Without DMA wired, specify's DMA mode is ignored and the CPU passes the data")
	func dmaNotWired() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()
		driver.send([0x03, 0xAF, 0x02])

		driver.send([0x46, 0x00, 0, 0, 9, 2, 9, 0x2A, 0xFF])
		let isRequesting = driver.controller.isDMARequested(at: driver.cycle)
		#expect(!isRequesting)
		#expect(driver.read().count == 512 + 7)
	}

	@Test("A controller saved before the DMA and terminal count lines loads with neither")
	func olderSave() throws {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		var saved = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(driver.controller)) as? [String: Any])
		for key in ["hasDMA", "hasTerminalCount", "isDMAMode", "isTerminalCountRaised"] {
			let removed = saved.removeValue(forKey: key)
			#expect(removed != nil)
		}

		let controller = try JSONDecoder().decode(UPD765.self, from: JSONSerialization.data(withJSONObject: saved))

		#expect(!controller.hasDMA && !controller.hasTerminalCount)
		#expect(controller.drives == driver.controller.drives)
	}

	@Test("Without the terminal count line wired, raising it does nothing and reads end at the end of the cylinder")
	func terminalCountNotWired() {
		var driver = DiskDriver()
		driver.controller.insert(plus3Disk(), drive: 0)
		driver.spinUp()

		driver.send([0x46, 0x00, 0, 0, 9, 2, 9, 0x2A, 0xFF])
		let bytes = driver.read(count: 512)

		#expect(bytes.count == 512)
		#expect(driver.read() == [0x40, 0x80, 0x00, 0, 0, 9, 2])
	}
}
