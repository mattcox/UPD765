//
//  UPD765.swift
//  UPD765
//
//  Created by Matt Cox on 10/12/2026.
//  Copyright © 2026 Matt Cox. All rights reserved.
//

import EmulatorKit

/// The NEC µPD765A floppy disk controller, and the drives wired to it, as
/// in the Spectrum +3 and the Amstrad CPC and PCW.
///
/// The CPU talks to it through two registers: the main status register,
/// and the data register. A command is a command byte and its parameters,
/// written to the data register while the status register asks for them.
/// Most commands then execute, passing sector data a byte at a time through
/// the data register, and end with result bytes to read.
///
/// The host can wire the chip's other lines, or leave them, as the +3 and
/// the CPC do:
///
/// - The interrupt line, ``isInterruptRequested(at:)``, rises as a command
///   reaches its result phase, as a seek or recalibration ends, and in
///   non-DMA mode as each byte of sector data is wanted.
/// - With DMA wired, ``hasDMA``, the specify command can choose DMA mode, in
///   which the DMA controller passes sector data instead of the CPU, through
///   ``isDMARequested(at:)``, ``acknowledgeDMARead(at:)`` and
///   ``acknowledgeDMAWrite(_:at:)``.
/// - With the terminal count line wired, ``hasTerminalCount``, raising it
///   with ``setTerminalCount(_:at:)`` ends a read, write, scan or format
///   normally. Without it, a read or write always ends at the end of the
///   cylinder, with that error, as on the +3 and the CPC, whose software
///   expects it.
///
/// The chip's polling of the drives' ready lines after a reset, which
/// raises an interrupt for each drive, isn't modelled.
///
/// The drives' motors are worked from outside the chip, with
/// ``setMotor(_:at:)``. Units a command picks beyond the drives wrap round
/// to them, as when only the US0 line is wired: with two drives, units 2
/// and 3 are drives 0 and 1 again.
///
/// Each drive keeps its place on the track, which moves on only as the
/// controller reads: a search for a sector takes as long as the disk takes
/// to turn from there to the sector's ID, at 200 ms a turn, but the disk
/// doesn't turn while the CPU is busy between commands. Each sector's place
/// on the track is worked out from the sizes of the sectors before it and
/// the gaps between them. Sector data passes to and from the CPU as fast as
/// it reads or writes it. This is how Fuse times the +3's disks.
///
/// Times are counted in cycles of the host's clock, usually the CPU's, and
/// the host may start its count again at the end of each frame, with
/// ``frameDidEnd(cycles:)``. The controller catches up to the time of each
/// access to its registers.
///
public struct UPD765: Resettable, Sendable {
	private static let requestForMaster: UInt8 = 0x80
	private static let dataToCPU: UInt8 = 0x40
	private static let executionMode: UInt8 = 0x20
	private static let controllerBusy: UInt8 = 0x10

/// The drives, for units 0 to 3: one to four of them.
///
	public var drives: [FloppyDrive]

/// Whether the host wires the DMA request and acknowledge lines. Without
/// them the CPU passes every byte, whatever mode the specify command asks
/// for.
///
	public let hasDMA: Bool

/// Whether the host wires the terminal count line. With it, the controller
/// waits for each sector's CRC to pass under the head before moving on, as
/// the chip does, so that the host can raise the line after the sector's
/// last byte. Without it, the controller moves on at once, as Fuse has it.
///
	public let hasTerminalCount: Bool

// Whether the specify command chose DMA mode, with DMA wired.
//
	private var isDMAMode = false

// Whether the host holds the terminal count line high.
//
	private var isTerminalCountRaised = false

// The clock times are counted in.
//
	private let cpuClockHz: Int

// The controller's own clock, which scales the times the specify command
// sets: they are in milliseconds at 8 MHz.
//
	private let clockHz: Int

// How far round each drive's disk is, in bytes after the index hole.
//
	private var positions: [Int]

// The drive the controller last selected, whose head rests on its disk.
//
	private var selectedDrive = 0

// The main status register.
//
	private var mainStatus = UPD765.requestForMaster

// What the controller is doing.
//
	private var phase = Phase.command

// The command being taken, run, or reported on.
//
	private var command = Command.invalid

// The command byte, whose top bits are options.
//
	private var commandByte: UInt8 = 0

// The parameters after the command byte.
//
	private var parameters = [UInt8](repeating: 0, count: 8)

// The parameters written so far.
//
	private var parameterCount = 0

// The result bytes, and the next to read.
//
	private var results: [UInt8] = []
	private var resultIndex = 0

// Status registers 0 to 2 for the command running.
//
	private var status0: UInt8 = 0
	private var status1: UInt8 = 0
	private var status2: UInt8 = 0

// The step rate, head load and head unload times the specify command set.
//
	private var stepCycles: Int
	private var headLoadCycles: Int
	private var headUnloadCycles: Int

// Whether the head is loaded against the disk, and when it lifts.
//
	private var isHeadLoaded = false
	private var headUnloadCycle = Int.max

// What happens next during a command's execution, and when.
//
	private var pendingAction = Action.none
	private var pendingCycle = Int.max

// Each unit's present cylinder, as the controller counts it.
//
	private var presentCylinders = [Int](repeating: 0, count: 4)

// Each unit's seek or recalibration.
//
	private var seeks = [Seek](repeating: Seek(), count: 4)

// The sector data passing to or from the CPU, and the next byte.
//
	private var buffer: [UInt8] = []
	private var bufferIndex = 0

// The sector being read or written, by its place on the track.
//
	private var sectorIndex = 0

// The times the index hole can pass before the search for a sector gives
// up: it gives up as the hole passes a second time.
//
	private var indexPassesLeft = 0

// Reads of a weak sector, which pick what it returns.
//
	private var weakReads = 0

// What the controller is doing.
//
	fileprivate enum Phase: Equatable, Sendable {
		case command
		case execution
		case result
	}

// The commands the controller knows.
//
	fileprivate enum Command: Equatable, Sendable {
		case readData
		case readTrack
		case writeData
		case formatTrack
		case scan
		case readID
		case recalibrate
		case seek
		case senseInterruptStatus
		case specify
		case senseDriveStatus
		case invalid

		// Whether the command reads, writes or looks at the disk, and so has an
		// execution phase, and raises the interrupt line as it reaches its
		// result phase.
		//
		var hasExecutionPhase: Bool {
			switch self {
				case .readData, .readTrack, .writeData, .formatTrack, .scan, .readID:
					true
				default:
					false
			}
		}

		// Identifies a command byte.
		//
		init(_ byte: UInt8) {
			switch byte {
				case _ where byte & 0x1F == 0x06 || byte & 0x1F == 0x0C:
					self = .readData
				case _ where byte & 0x9F == 0x02:
					self = .readTrack
				case _ where byte & 0x3F == 0x05 || byte & 0x3F == 0x09:
					self = .writeData
				case _ where byte & 0xBF == 0x0D:
					self = .formatTrack
				case _ where byte & 0x1F == 0x11 || byte & 0x1F == 0x19 || byte & 0x1F == 0x1D:
					self = .scan
				case _ where byte & 0xBF == 0x0A:
					self = .readID
				case 0x07:
					self = .recalibrate
				case 0x0F:
					self = .seek
				case 0x08:
					self = .senseInterruptStatus
				case 0x03:
					self = .specify
				case 0x04:
					self = .senseDriveStatus
				default:
					self = .invalid
			}
		}

		// The number of parameters after the command byte.
		//
		var parameterCount: Int {
			switch self {
				case .readData, .readTrack, .writeData, .scan:
					8
				case .formatTrack:
					5
				case .readID, .recalibrate, .senseDriveStatus:
					1
				case .seek, .specify:
					2
				case .senseInterruptStatus, .invalid:
					0
			}
		}
	}

// What happens next during a command's execution.
//
	fileprivate enum Action: Equatable, Sendable {
		case none
		case headLoaded
		case foundID(Int)
		case notFound
		case sectorEnded
	}

// A unit's seek or recalibration.
//
	fileprivate struct Seek: Equatable, Sendable {
		// Whether the unit is recalibrating, and the cylinder it is seeking.
		//
		var isRecalibration = false
		var targetCylinder = 0

		// The present cylinder before a recalibration, put back if it fails.
		//
		var savedCylinder = 0

		// The time of the next step.
		//
		var nextCycle = Int.max

		// Status register 0 for a finished seek, until sense interrupt status
		// reads it.
		//
		var finishedStatus: UInt8?
	}

/// Initialize a new controller, reset, with its drives.
///
/// Until the specify command sets them, the step rate is 16 ms, the head
/// load time 254 ms and the head unload time 240 ms, as Fuse has them.
///
/// - Parameters:
///   - drives: The drives, for units 0 to 3: one to four of them.
///   - clockHz: The controller's own clock: 4 MHz on the +3 and the CPC,
///   for 3-inch and 5.25-inch drives, or 8 MHz for 8-inch drives.
///   - cpuClockHz: The clock times are counted in, usually the CPU's.
///   - hasDMA: Whether the host wires the DMA request and acknowledge
///   lines.
///   - hasTerminalCount: Whether the host wires the terminal count line.
///
	public init(drives: [FloppyDrive], clockHz: Int = 4_000_000, cpuClockHz: Int, hasDMA: Bool = false, hasTerminalCount: Bool = false) {
		precondition((1...4).contains(drives.count), "The µPD765 drives one to four units")
		self.drives = drives
		self.hasDMA = hasDMA
		self.hasTerminalCount = hasTerminalCount
		self.clockHz = clockHz
		self.cpuClockHz = cpuClockHz
		positions = [Int](repeating: 0, count: drives.count)
		stepCycles = 16 * cpuClockHz / 1000
		headLoadCycles = 254 * cpuClockHz / 1000
		headUnloadCycles = 240 * cpuClockHz / 1000
	}

/// Resets the controller, as its reset line does. The drives keep their
/// disks and their heads stay where they are; their motors stop. The
/// controller leaves DMA mode, and the terminal count line stays as the host
/// holds it.
///
	public mutating func reset() {
		var reset = UPD765(drives: drives, clockHz: clockHz, cpuClockHz: cpuClockHz, hasDMA: hasDMA, hasTerminalCount: hasTerminalCount)
		reset.positions = positions
		reset.isTerminalCountRaised = isTerminalCountRaised
		for index in reset.drives.indices {
			reset.drives[index].setMotor(false, at: 0, cpuClockHz: cpuClockHz)
		}
		self = reset
	}

/// Puts a disk in a drive, or takes it out for `nil`. Putting one in plugs
/// the drive in, if it wasn't.
///
/// - Parameters:
///   - disk: The disk.
///   - drive: The drive's index in ``drives``.
///
	public mutating func insert(_ disk: DiskImage?, drive: Int) {
		guard drives.indices.contains(drive) else {
			return
		}
		drives[drive].insert(disk)
		positions[drive] = 0
		if disk != nil {
			drives[drive].isConnected = true

			// The disk has turned while it went in and the head settled on it.
			//
			turnWhileIdle(drive: drive, by: 2)
			if drive == selectedDrive {
				turnWhileIdle(drive: drive, by: 16)
			}
		}
	}

// Turns a disk on by a fraction of a turn, for the time something other
// than reading took: putting the disk in (a half), loading the head (a
// sixteenth), or a step (a thirty-fourth). Fuse adds a random tenth either
// way; this is the average.
//
// - Parameters:
//   - drive: The drive.
//   - fraction: The fraction of a turn, as its denominator.
//
	private mutating func turnWhileIdle(drive: Int, by fraction: Int) {
		guard drives[drive].disk != nil else {
			return
		}
		let length = drives[drive].trackLength
		positions[drive] = (positions[drive] + length / fraction) % length
	}

/// Turns every drive's motor on or off: the drives share one motor line.
///
/// - Parameters:
///   - isOn: Whether the motors run.
///   - cycle: The time, in host clock cycles.
///
	public mutating func setMotor(_ isOn: Bool, at cycle: Int) {
		catchUp(to: cycle)
		for index in drives.indices {
			drives[index].setMotor(isOn, at: cycle, cpuClockHz: cpuClockHz)
		}
	}

/// Reads the main status register.
///
/// - Parameters:
///   - cycle: The time, in host clock cycles.
///
/// - Returns: The register.
///
	public mutating func readStatus(at cycle: Int) -> UInt8 {
		catchUp(to: cycle)
		return visibleStatus
	}

// The main status register as the CPU sees it. In DMA mode, the DMA
// controller passes the sector data, so the register doesn't ask the CPU
// for it, nor show the execution phase.
//
	private var visibleStatus: UInt8 {
		guard isDMAMode && phase == .execution else {
			return mainStatus
		}
		return mainStatus & ~(Self.requestForMaster | Self.executionMode)
	}

// Whether the controller wants a byte of sector data passed.
//
	private var isByteRequested: Bool {
		phase == .execution && mainStatus & Self.requestForMaster != 0
	}

/// Whether the interrupt line is raised. It rises as a command that reads,
/// writes or looks at the disk reaches its result phase, and falls as the
/// first result is read. It rises as a seek or recalibration ends, and falls
/// as sense interrupt status reports it. In non-DMA mode, it is raised
/// while the controller wants a byte of sector data passed.
///
/// - Parameters:
///   - cycle: The time, in host clock cycles.
///
/// - Returns: Whether the line is raised.
///
	public mutating func isInterruptRequested(at cycle: Int) -> Bool {
		catchUp(to: cycle)
		switch phase {
			case .result:
				if resultIndex == 0 && command.hasExecutionPhase {
					return true
				}
			case .execution:
				if !isDMAMode && isByteRequested {
					return true
				}
			case .command:
				break
		}
		return seeks.contains { $0.finishedStatus != nil }
	}

/// Whether the DMA request line is raised: in DMA mode, while the
/// controller wants a byte of sector data passed.
///
/// - Parameters:
///   - cycle: The time, in host clock cycles.
///
/// - Returns: Whether the line is raised.
///
	public mutating func isDMARequested(at cycle: Int) -> Bool {
		catchUp(to: cycle)
		return isDMAMode && isByteRequested
	}

/// Passes a byte of sector data to the DMA controller, as it acknowledges a
/// request to read. Ignored unless the controller is asking for one.
///
/// - Parameters:
///   - cycle: The time, in host clock cycles.
///
/// - Returns: The byte, or `FF` if the controller has nothing to pass.
///
	public mutating func acknowledgeDMARead(at cycle: Int) -> UInt8 {
		catchUp(to: cycle)
		now = cycle
		guard isDMAMode && isByteRequested && mainStatus & Self.dataToCPU != 0 else {
			return 0xFF
		}
		return transferByteOut(at: cycle)
	}

/// Takes a byte of sector data from the DMA controller, as it acknowledges
/// a request to write. Ignored unless the controller is asking for one.
///
/// - Parameters:
///   - value: The byte.
///   - cycle: The time, in host clock cycles.
///
	public mutating func acknowledgeDMAWrite(_ value: UInt8, at cycle: Int) {
		catchUp(to: cycle)
		now = cycle
		guard isDMAMode && isByteRequested && mainStatus & Self.dataToCPU == 0 else {
			return
		}
		transferByteIn(value, at: cycle)
	}

/// Raises or lowers the terminal count line. Ignored unless
/// ``hasTerminalCount`` says it is wired.
///
/// Raised while a read, write, scan or format runs, it ends the command
/// normally, after the bytes already passed, with the ID of the sector
/// after the last one passed. The sector under the head carries on to its
/// end, and a write fills the rest of it with zeros. The host raises it
/// after the last byte it wants, as a DMA controller does as its count runs
/// out, before that sector's CRC has passed. While the line stays raised,
/// every such command ends after its first sector.
///
/// - Parameters:
///   - isRaised: Whether the line is raised.
///   - cycle: The time, in host clock cycles.
///
	public mutating func setTerminalCount(_ isRaised: Bool, at cycle: Int) {
		guard hasTerminalCount else {
			return
		}
		catchUp(to: cycle)
		now = cycle
		isTerminalCountRaised = isRaised
		guard isRaised, phase == .execution else {
			return
		}
		switch command {
			case .readData, .readTrack, .writeData, .scan:
				if pendingAction == .sectorEnded {
					// The last byte has passed, and its sector's CRC is passing.
					//
					schedule(.none, at: Int.max)
					endByTerminalCount()
				}
				else if isByteRequested && bufferIndex < buffer.count {
					// The sector being passed carries on under the head to its end.
					// A scan ignores the bytes it wasn't sent, as it does FF.
					//
					if command == .scan {
						buffer.replaceSubrange(bufferIndex..., with: repeatElement(0xFF, count: buffer.count - bufferIndex))
					}
					bufferIndex = buffer.count
					finishTransfer(at: cycle)
				}
				else {
					// Between sectors: the ID has already moved on to the next.
					//
					schedule(.none, at: Int.max)
					finishWithResults()
				}
			case .formatTrack:
				schedule(.none, at: Int.max)
				if !formatted.sectors.isEmpty {
					drives[driveIndex].setTrack(formatted, head: head)
					positions[driveIndex] = 0
				}
				finishWithResults(id: formatID)
			default:
				break
		}
	}

/// Reads the data register: a byte of sector data or a result,
/// or `FF` if the controller has nothing for the CPU.
///
/// - Parameters:
///   - cycle: The time, in host clock cycles.
///
/// - Returns: The byte.
///
	public mutating func readData(at cycle: Int) -> UInt8 {
		catchUp(to: cycle)
		now = cycle
		guard visibleStatus & (Self.requestForMaster | Self.dataToCPU) == Self.requestForMaster | Self.dataToCPU else {
			return 0xFF
		}
		switch phase {
			case .execution:
				return transferByteOut(at: cycle)
			case .result:
				let byte = results[resultIndex]
				resultIndex += 1
				if resultIndex == results.count {
					phase = .command
					mainStatus = Self.requestForMaster | mainStatus & 0x0F
				}
				return byte
			case .command:
				return 0xFF
		}
	}

/// Writes the data register: a command or parameter byte, or
/// a byte of sector data. Ignored unless the controller is asking for one.
///
/// - Parameters:
///   - value: The byte.
///   - cycle: The time, in host clock cycles.
///
	public mutating func writeData(_ value: UInt8, at cycle: Int) {
		catchUp(to: cycle)
		now = cycle
		guard visibleStatus & (Self.requestForMaster | Self.dataToCPU) == Self.requestForMaster else {
			return
		}
		if phase == .execution {
			transferByteIn(value, at: cycle)
			return
		}

		if parameterCount == 0 && mainStatus & Self.controllerBusy == 0 {
			commandByte = value
			command = Command(value)
			mainStatus |= Self.controllerBusy
		}
		else {
			parameters[parameterCount] = value
			parameterCount += 1
		}
		if parameterCount == command.parameterCount {
			parameterCount = 0
			execute(at: cycle)
		}
	}

// Passes the next byte of sector data out, to the CPU or the DMA
// controller.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
// - Returns: The byte.
//
	private mutating func transferByteOut(at cycle: Int) -> UInt8 {
		let byte = buffer[bufferIndex]
		bufferIndex += 1
		if bufferIndex == buffer.count {
			finishTransfer(at: cycle)
		}
		return byte
	}

// Takes the next byte of sector data in, from the CPU or the DMA
// controller.
//
// - Parameters:
//   - value: The byte.
//   - cycle: The time, in host clock cycles.
//
	private mutating func transferByteIn(_ value: UInt8, at cycle: Int) {
		buffer[bufferIndex] = value
		bufferIndex += 1
		if bufferIndex == buffer.count {
			finishTransfer(at: cycle)
		}
	}

/// Moves every time back by a frame, as the host starts its count of cycles
/// again.
///
/// - Parameters:
///   - cycles: The frame's length.
///
	public mutating func frameDidEnd(cycles: Int) {
		catchUp(to: cycles)
		pendingCycle = Self.shifted(pendingCycle, by: cycles)
		headUnloadCycle = Self.shifted(headUnloadCycle, by: cycles)
		for unit in seeks.indices {
			seeks[unit].nextCycle = Self.shifted(seeks[unit].nextCycle, by: cycles)
		}
		for index in drives.indices {
			drives[index].frameDidEnd(cycles: cycles)
		}
	}

// A time moved back a frame, leaving "never" as it is.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//   - cycles: The frame's length.
//
// - Returns: The moved time.
//
	private static func shifted(_ cycle: Int, by cycles: Int) -> Int {
		cycle == Int.max ? cycle : max(cycle - cycles, -cycles)
	}

// Does everything due up to a time, in order: seek steps, the
// head lifting, and the steps of a command's execution.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func catchUp(to cycle: Int) {
		while true {
			var next = pendingCycle
			for seek in seeks where seek.nextCycle < next {
				next = seek.nextCycle
			}
			next = min(next, headUnloadCycle)
			guard next <= cycle else {
				return
			}
			now = next
			if next == headUnloadCycle {
				isHeadLoaded = false
				headUnloadCycle = Int.max
			}
			else if next == pendingCycle {
				let action = pendingAction
				pendingAction = .none
				pendingCycle = Int.max
				perform(action, at: next)
			}
			else if let unit = seeks.firstIndex(where: { $0.nextCycle == next }) {
				seeks[unit].nextCycle = Int.max
				stepSeek(unit: unit, at: next)
			}
		}
	}

// Schedules the next step of a command's execution.
//
// - Parameters:
//   - action: The step.
//   - cycle: When it happens.
//
	private mutating func schedule(_ action: Action, at cycle: Int) {
		pendingAction = action
		pendingCycle = cycle
	}

// The unit the command selected: 0 to 3.
//
	private var unit: Int {
		Int(parameters[0] & 0x03)
	}

// The head the command selected.
//
	private var head: Int {
		Int(parameters[0] >> 2) & 1
	}

// The index of the drive the command selected: units beyond the drives
// wrap round to them.
//
	private var driveIndex: Int {
		unit % drives.count
	}

// The drive the command selected.
//
	private var drive: FloppyDrive {
		drives[driveIndex]
	}

// The cycles a time the specify command sets takes, at the controller's
// clock.
//
// - Parameters:
//   - milliseconds: The time at 8 MHz, in milliseconds.
//
// - Returns: The cycles.
//
	private func specifiedCycles(_ milliseconds: Int) -> Int {
		milliseconds * (8_000_000 / clockHz) * cpuClockHz / 1000
	}

// Starts a command once all its parameters are in.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func execute(at cycle: Int) {
		now = cycle
		switch command {
			case .specify, .senseInterruptStatus, .invalid:
				break
			default:
				// Selecting another drive lifts the head off one disk and loads it
				// onto the other.
				//
				if driveIndex != selectedDrive {
					turnWhileIdle(drive: selectedDrive, by: 16)
					selectedDrive = driveIndex
					turnWhileIdle(drive: selectedDrive, by: 16)
				}
		}
		status0 = UInt8(unit) | UInt8(head) << 2
		status1 = 0
		status2 = 0
		switch command {
			case .specify:
				// The step rate is 16 less the high nibble, in ms; the head unload
				// time is the low nibble in units of 16 ms, and the head load time
				// the second byte's top 7 bits, in units of 2 ms. 0 means the most.
				// These are at 8 MHz, and longer at a slower clock.
				//
				stepCycles = specifiedCycles(Int(16 - parameters[0] >> 4))
				let unload = Int(parameters[0] & 0x0F) << 4
				headUnloadCycles = specifiedCycles(unload == 0 ? 128 : unload)
				let load = Int(parameters[1] & 0xFE)
				headLoadCycles = specifiedCycles(load == 0 ? 256 : load)

				// Bit 0 is ND: clear asks for DMA mode, if DMA is wired.
				//
				isDMAMode = hasDMA && parameters[1] & 0x01 == 0
				finish()
			case .senseDriveStatus:
				var status3 = status0
				status3 |= drive.isWriteProtected ? 0x40 : 0
				status3 |= drive.isReady(at: cycle) ? 0x20 : 0
				status3 |= drive.isAtTrack0 ? 0x10 : 0
				finish(results: [status3])
			case .senseInterruptStatus:
				if let unit = seeks.firstIndex(where: { $0.finishedStatus != nil }), let status = seeks[unit].finishedStatus {
					seeks[unit].finishedStatus = nil
					finish(results: [status, UInt8(truncatingIfNeeded: presentCylinders[unit])])
				}
				else {
					// With no interrupt to report, the command is invalid.
					//
					finish(results: [0x80])
				}
			case .invalid:
				finish(results: [0x80])
			case .seek, .recalibrate:
				startSeek(at: cycle)
			case .readData, .readTrack, .writeData, .scan, .formatTrack, .readID:
				if command == .writeData || command == .formatTrack, drive.isWriteProtected {
					status0 |= 0x40
					status1 |= 0x02
					finishWithResults()
					return
				}
				phase = .execution
				mainStatus = Self.controllerBusy | Self.executionMode | mainStatus & 0x0F
				if isHeadLoaded {
					headUnloadCycle = Int.max
					perform(.headLoaded, at: cycle)
				}
				else {
					schedule(.headLoaded, at: cycle &+ headLoadCycles)
				}
		}
	}

// Ends a command, with results for the CPU to read or none.
//
// - Parameters:
//   - results: The result bytes.
//
	private mutating func finish(results: [UInt8] = []) {
		self.results = results
		resultIndex = 0
		if results.isEmpty {
			phase = .command
			mainStatus = Self.requestForMaster | mainStatus & 0x0F
		}
		else {
			phase = .result
			mainStatus = Self.requestForMaster | Self.dataToCPU | Self.controllerBusy | mainStatus & 0x0F
		}
	}

// Ends a command that reads or writes the disk, with the status registers
// and the sector ID it reached, and starts the head unload time.
//
// - Parameters:
//   - id: The sector ID to report: C, H, R and N.
//
	private mutating func finishWithResults(id: [UInt8]? = nil) {
		let id = id ?? Array(parameters[1...4])
		finish(results: [status0, status1, status2] + id)
		if isHeadLoaded {
			headUnloadCycle = now &+ headUnloadCycles
		}
	}

// The time the controller has caught up to, which timings that
// start from now count from.
//
	private var now = 0

// Starts a seek or recalibration. The controller isn't busy while the head
// steps, so it can take commands for the other drive.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func startSeek(at cycle: Int) {
		finish()
		let unit = unit
		guard mainStatus & (1 << UInt8(unit)) == 0 else {
			return
		}
		mainStatus |= 1 << UInt8(unit)
		var seek = Seek()
		if command == .recalibrate {
			// The controller steps out up to 77 times, looking for track 0.
			//
			seek.isRecalibration = true
			seek.savedCylinder = presentCylinders[unit]
			presentCylinders[unit] = 77
			seek.targetCylinder = 0
		}
		else {
			seek.targetCylinder = Int(parameters[1])
		}
		seeks[unit] = seek
		stepSeek(unit: unit, at: cycle)
	}

// Takes a seek's next step, or ends it.
//
// - Parameters:
//   - unit: The unit seeking.
//   - cycle: The time, in host clock cycles.
//
	private mutating func stepSeek(unit: Int, at cycle: Int) {
		let drive = drives[unit % drives.count]
		var seek = seeks[unit]
		let base = UInt8(unit)
		if seek.isRecalibration && presentCylinders[unit] == 0 && !drive.isAtTrack0 {
			// 77 steps and still no track 0: the drive isn't working.
			//
			endSeek(unit: unit, status: base | 0x70)
			return
		}
		if presentCylinders[unit] == seek.targetCylinder || (seek.isRecalibration && drive.isAtTrack0) {
			if seek.isRecalibration {
				presentCylinders[unit] = 0
			}
			endSeek(unit: unit, status: base | 0x20)
			return
		}
		if !drive.isReady(at: cycle) {
			if seek.isRecalibration {
				presentCylinders[unit] = seek.savedCylinder - (77 - presentCylinders[unit])
			}
			endSeek(unit: unit, status: base | 0xE8)
			return
		}
		let inward = presentCylinders[unit] < seek.targetCylinder
		drives[unit % drives.count].step(inward: inward)
		turnWhileIdle(drive: unit % drives.count, by: 34)
		presentCylinders[unit] += inward ? 1 : -1
		seek.nextCycle = cycle &+ stepCycles
		seeks[unit] = seek
	}

// Ends a seek, leaving its status for sense interrupt status.
//
// - Parameters:
//   - unit: The unit.
//   - status: Status register 0.
//
	private mutating func endSeek(unit: Int, status: UInt8) {
		seeks[unit] = Seek()
		seeks[unit].finishedStatus = status
		mainStatus &= ~(1 << UInt8(unit))
	}

// Where each sector of a track is, in bytes after the index hole: the end
// of its ID field, the start of its data, and the end of the data's CRC, as
// Fuse lays tracks out.
//
// - Parameters:
//   - track: The track.
//
// - Returns: Each sector's place.
//
	private func layout(of track: DiskImage.Track) -> [(idEnd: Int, dataStart: Int, dataEnd: Int)] {
		var places: [(idEnd: Int, dataStart: Int, dataEnd: Int)] = []
		var position = DiskImage.postIndexGap
		for sector in track.sectors {
			let idEnd = position + DiskImage.idFieldLength
			let dataStart = idEnd + DiskImage.dataMarkLength
			let dataEnd = dataStart + min(sector.copyLength, sector.size) + 2
			places.append((idEnd, dataStart, dataEnd))
			position = dataEnd + DiskImage.dataTrailerLength - 2
		}
		return places
	}

// The T-states the disk takes to turn on by some bytes, to the whole
// millisecond below, as Fuse times it: a turn is 200 ms.
//
// - Parameters:
//   - bytes: The bytes the head passes.
//
// - Returns: The T-states.
//
	private func delay(passing bytes: Int) -> Int {
		let milliseconds = bytes * 200 / drive.trackLength
		return milliseconds * cpuClockHz / 1000
	}

// Performs a step of a command's execution.
//
// - Parameters:
//   - action: The step.
//   - cycle: When it happens.
//
	private mutating func perform(_ action: Action, at cycle: Int) {
		now = cycle
		switch action {
			case .none:
				break
			case .headLoaded:
				isHeadLoaded = true
				startSearch(at: cycle)
			case .foundID(let index):
				foundID(index, at: cycle)
			case .notFound:
				status0 |= 0x40
				finishWithResults()
			case .sectorEnded:
				sectorPassed(at: cycle)
		}
	}

// Starts looking for what the command wants under the head: the next
// sector ID, the sector it names, or the index hole.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func startSearch(at cycle: Int) {
		guard drive.isReady(at: cycle), drive.track(head: head) != nil else {
			// No disk, or not spinning: nothing is found. With no disk at all,
			// the controller waits a turn for an index hole that never comes.
			//
			status1 |= 0x05
			schedule(.notFound, at: drive.disk == nil ? cycle &+ cpuClockHz / 5 : cycle)
			return
		}
		switch command {
			case .readTrack, .formatTrack:
				// These start at the index hole, which the drive finds at once.
				//
				positions[driveIndex] = 0
				sectorIndex = -1
				indexReached(at: cycle)
			default:
				indexPassesLeft = 2
				searchForSector(at: cycle)
		}
	}

// Turns the disk to the next sector ID, or on past the index hole, giving
// up as the hole passes a second time. Turning to the index hole takes no
// time, as in Fuse.
//
// - Parameters:
//   - cycle: The time to look from.
//
	private mutating func searchForSector(at cycle: Int) {
		guard let track = drive.track(head: head) else {
			status0 |= 0x40
			status1 |= 0x05
			finishWithResults()
			return
		}
		let drive = driveIndex
		let places = layout(of: track)
		while true {
			let position = positions[drive]
			if let index = places.firstIndex(where: { $0.idEnd > position }) {
				positions[drive] = places[index].idEnd
				schedule(.foundID(index), at: cycle &+ delay(passing: places[index].idEnd - position))
				return
			}
			positions[drive] = 0
			indexPassesLeft -= 1
			if indexPassesLeft <= 0 {
				// An unformatted track has no address marks at all, which the
				// datasheet flags as a missing address mark alone. +3DOS takes
				// that as a blank disk it may format, where no data would stop
				// it. Fuse adds no data, and formats new disks to hide that.
				//
				status1 |= track.sectors.isEmpty ? 0x01 : 0x04
				schedule(.notFound, at: cycle)
				return
			}
		}
	}

// Handles a sector ID as it passes under the head.
//
// - Parameters:
//   - index: The sector's place on the track.
//   - cycle: When its ID field ends.
//
	private mutating func foundID(_ index: Int, at cycle: Int) {
		guard let track = drive.track(head: head), index < track.sectors.count else {
			status0 |= 0x40
			status1 |= 0x05
			finishWithResults()
			return
		}
		let sector = track.sectors[index]
		if command == .readID {
			if sector.hasIDError {
				status0 |= 0x40
				status1 |= 0x24
			}
			finishWithResults(id: [sector.cylinder, sector.head, sector.record, sector.sizeCode])
			return
		}

		// The ID must match the command's C, H, R and N, with a good CRC.
		//
		let wanted = (parameters[1], parameters[2], parameters[3], parameters[4])
		if sector.hasIDError || sector.cylinder != wanted.0 || sector.head != wanted.1 || sector.record != wanted.2 || sector.sizeCode != wanted.3 {
			if sector.cylinder != wanted.0 && !sector.hasIDError {
				status2 |= sector.cylinder == 0xFF ? 0x12 : 0x10
			}
			searchForSector(at: cycle)
			return
		}
		status2 &= ~0x12
		if sector.isMissingData {
			status0 |= 0x40
			status1 |= 0x01
			status2 |= 0x01
			finishWithResults()
			return
		}
		positions[driveIndex] = layout(of: track)[index].dataStart
		startTransfer(of: index, at: cycle)
	}

// Wants deleted data: read deleted data and write deleted data.
//
	private var wantsDeletedData: Bool {
		commandByte & 0x1F == 0x0C || commandByte & 0x3F == 0x09
	}

// The bytes each sector passes to or from the CPU: 128 << N, or for N of 0
// the data length parameter.
//
	private var transferLength: Int {
		let sizeCode = command == .formatTrack ? parameters[1] : parameters[4]
		if sizeCode == 0 && parameters[7] < 128 && command != .formatTrack {
			return max(Int(parameters[7]), 1)
		}
		return 128 << Int(min(sizeCode, 8))
	}

// Starts passing a sector's data, once its data field reaches the head.
//
// - Parameters:
//   - index: The sector's place on the track.
//   - cycle: When its data field starts.
//
	private mutating func startTransfer(of index: Int, at cycle: Int) {
		guard let track = drive.track(head: head), index < track.sectors.count else {
			status0 |= 0x40
			status1 |= 0x04
			finishWithResults()
			return
		}
		let sector = track.sectors[index]
		sectorIndex = index

		if command == .readData && sector.isDeleted != wantsDeletedData {
			// The wrong kind of data: skipped if the command asks, otherwise
			// read and the command ends after it.
			//
			status2 |= 0x40
			if commandByte & 0x20 != 0 {
				positions[driveIndex] = layout(of: track)[index].dataEnd
				sectorPassed(at: cycle, skipped: true)
				return
			}
		}

		let length = transferLength
		switch command {
			case .readData, .readTrack:
				var bytes = sector.bytes(forRead: weakReads, length: length)
				if sector.hasDataError {
					// A weak sector reads differently each time. With only one copy
					// recorded, every 29th byte is changed on reads after the first.
					//
					if sector.copyCount == 1 && weakReads > 0 {
						for offset in stride(from: 28, to: bytes.count, by: 29) {
							bytes[offset] ^= UInt8(truncatingIfNeeded: weakReads &* 0x5B &+ offset)
						}
					}
					weakReads &+= 1
				}
				buffer = bytes
				mainStatus = Self.requestForMaster | Self.dataToCPU | Self.executionMode | Self.controllerBusy | mainStatus & 0x0F
			case .writeData, .scan:
				buffer = [UInt8](repeating: 0, count: length)
				mainStatus = Self.requestForMaster | Self.executionMode | Self.controllerBusy | mainStatus & 0x0F
			default:
				break
		}
		bufferIndex = 0
	}

// Handles the last byte of a sector passing to or from the CPU, which takes
// the head to the end of the sector.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func finishTransfer(at cycle: Int) {
		mainStatus = Self.controllerBusy | Self.executionMode | mainStatus & 0x0F
		switch command {
			case .writeData:
				writeSector()
			case .scan:
				compareSector()
			case .formatTrack:
				formatSector(at: cycle)
				return
			default:
				break
		}
		if let track = drive.track(head: head), sectorIndex < track.sectors.count {
			positions[driveIndex] = layout(of: track)[sectorIndex].dataEnd
		}
		if isTerminalCountRaised {
			endByTerminalCount()
			return
		}
		if hasTerminalCount {
			// The sector's CRC passes under the head before the controller moves
			// on, and until then the terminal count line can end the command.
			//
			schedule(.sectorEnded, at: cycle &+ 2 * cpuClockHz / 5 / drive.trackLength)
			return
		}
		sectorPassed(at: cycle)
	}

// Ends a command normally as a sector passes with the terminal count line
// raised, with the ID of the sector after it: the next record, or the first
// on the other side for a multi-track command, or the first of the next
// cylinder. A sector read with a bad data CRC still ends with that error.
//
	private mutating func endByTerminalCount() {
		if let track = drive.track(head: head), sectorIndex < track.sectors.count, command == .readData || command == .readTrack, track.sectors[sectorIndex].hasDataError {
			status0 |= 0x40
			status1 |= 0x20
			status2 |= 0x20
			finishWithResults()
			return
		}
		let isMultiTrack = commandByte & 0x80 != 0
		if parameters[3] < parameters[5] {
			parameters[3] &+= 1
		}
		else {
			parameters[3] = 1
			if isMultiTrack {
				parameters[2] ^= 1
			}
			if !isMultiTrack || parameters[2] == 0 {
				parameters[1] &+= 1
			}
		}
		finishWithResults()
	}

// Writes the sector the CPU has just sent, replacing its data and status.
//
	private mutating func writeSector() {
		guard var track = drive.track(head: head), sectorIndex < track.sectors.count else {
			return
		}
		var sector = track.sectors[sectorIndex]
		var data = sector.bytes(forRead: 0, length: sector.size)
		data.replaceSubrange(0..<min(buffer.count, data.count), with: buffer.prefix(data.count))
		sector.data = data
		sector.copyLength = data.count
		sector.status1 = 0
		sector.status2 = wantsDeletedData ? 0x40 : 0
		track.sectors[sectorIndex] = sector
		drives[driveIndex].setTrack(track, head: head)
	}

// Compares the sector with the bytes the CPU has just sent, for a scan:
// equal, low or equal, or high or equal.
//
	private mutating func compareSector() {
		guard let track = drive.track(head: head), sectorIndex < track.sectors.count else {
			return
		}
		let data = track.sectors[sectorIndex].bytes(forRead: 0, length: buffer.count)
		let kind = commandByte & 0x0C
		var satisfied = true
		var equal = true
		for (disk, cpu) in zip(data, buffer) where cpu != 0xFF {
			equal = equal && disk == cpu
			switch kind {
				case 0x08:
					satisfied = satisfied && disk <= cpu
				case 0x0C:
					satisfied = satisfied && disk >= cpu
				default:
					satisfied = satisfied && disk == cpu
			}
		}
		status2 &= ~0x0C
		if equal {
			status2 |= 0x08
		}
		else if !satisfied {
			status2 |= 0x04
		}
	}

// Moves on once a sector has passed under the head: to the next sector, or
// to the result.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//   - skipped: Whether the sector was skipped, not transferred.
//
	private mutating func sectorPassed(at cycle: Int, skipped: Bool = false) {
		guard let track = drive.track(head: head), sectorIndex < track.sectors.count else {
			status0 |= 0x40
			finishWithResults()
			return
		}
		let sector = track.sectors[sectorIndex]

		if command == .readTrack {
			// A track read carries on to the next sector in order, whatever its
			// ID, until it has read as many as the end of track parameter.
			//
			let wanted = (parameters[1], parameters[2], parameters[3], parameters[4])
			if sector.cylinder != wanted.0 || sector.head != wanted.1 || sector.record != wanted.2 || sector.sizeCode != wanted.3 {
				status1 |= 0x04
			}
			if sector.hasDataError {
				status1 |= 0x20
				status2 |= 0x20
			}
			parameters[3] &+= 1
			parameters[5] &-= 1
			if parameters[5] == 0 {
				finishWithResults()
			}
			else {
				indexReached(at: cycle)
			}
			return
		}

		if !skipped && command == .readData && sector.hasDataError {
			status0 |= 0x40
			status1 |= 0x20
			status2 |= 0x20
			finishWithResults()
			return
		}
		if command == .scan && status2 & 0x0C != 0x04 {
			finishWithResults()
			return
		}
		if command == .readData && !skipped && status2 & 0x40 != 0 {
			// After reading the wrong kind of data, the command ends there.
			//
			if parameters[5] > parameters[3] {
				status0 |= 0x40
			}
			finishWithResults()
			return
		}

		// On to the next sector, or the other side for a multi-track command,
		// or the end of the cylinder. With no terminal count, a
		// command that reads to the last sector always ends with that error.
		//
		if parameters[3] < parameters[5] {
			parameters[3] &+= command == .scan ? max(parameters[7], 1) : 1
		}
		else if commandByte & 0x80 != 0 && parameters[2] == 0 && drive.sideCount > 1 {
			parameters[0] |= 0x04
			status0 |= 0x04
			parameters[2] = 1
			parameters[3] = 1
		}
		else {
			if status0 & 0x40 == 0 && status1 == 0 {
				status0 |= 0x40
				status1 |= 0x80
			}
			finishWithResults()
			return
		}
		indexPassesLeft = 2
		searchForSector(at: cycle)
	}

// Handles the index hole passing, or the next sector in order, for the
// commands that work through a track from the index: read track and format
// track.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func indexReached(at cycle: Int) {
		if command == .formatTrack {
			// The CPU sends each sector's ID, C, H, R and N, and the sectors are
			// written with the filler byte, until the index hole comes round.
			//
			buffer = [UInt8](repeating: 0, count: 4)
			bufferIndex = 0
			formatted = DiskImage.Track(gapLength: parameters[3], filler: parameters[4])
			mainStatus = Self.requestForMaster | Self.executionMode | Self.controllerBusy | mainStatus & 0x0F
			return
		}
		guard let track = drive.track(head: head), sectorIndex + 1 < track.sectors.count else {
			status0 |= 0x40
			status1 |= 0x80
			finishWithResults()
			return
		}
		sectorIndex += 1
		positions[driveIndex] = layout(of: track)[sectorIndex].dataStart
		startTransfer(of: sectorIndex, at: cycle)
	}

// The track being formatted.
//
	private var formatted = DiskImage.Track()

// The last sector ID formatted, for the result.
//
	private var formatID: [UInt8] = [0, 0, 0, 0]

// Adds a sector to the track being formatted, from the ID the CPU has just
// sent, and writes the track once all its sectors are in.
//
// - Parameters:
//   - cycle: The time, in host clock cycles.
//
	private mutating func formatSector(at cycle: Int) {
		let sizeCode = parameters[1]
		let size = 128 << Int(min(sizeCode, 8))
		formatted.sectors.append(DiskImage.Sector(
			cylinder: buffer[0],
			head: buffer[1],
			record: buffer[2],
			sizeCode: buffer[3],
			data: [UInt8](repeating: parameters[4], count: size)
		))
		formatID = Array(buffer[0...3])
		if !isTerminalCountRaised, formatted.sectors.count < Int(parameters[2]) || parameters[2] == 0 && formatted.sectors.isEmpty {
			buffer = [UInt8](repeating: 0, count: 4)
			bufferIndex = 0
			mainStatus = Self.requestForMaster | Self.executionMode | Self.controllerBusy | mainStatus & 0x0F
			return
		}
		drives[driveIndex].setTrack(formatted, head: head)
		positions[driveIndex] = 0
		finishWithResults(id: formatID)
	}
}

#if !hasFeature(Embedded)
// Codable isn't available in Embedded Swift; desktop builds save the
// controller in snapshots.
//
extension UPD765.Phase: Codable {
}

extension UPD765.Command: Codable {
}

extension UPD765.Action: Codable {
}

extension UPD765.Seek: Codable {
}

extension UPD765: Codable {
/// Initialize a controller from a saved one. Saves made before the
/// controller had DMA and terminal count lines load with neither wired.
///
/// - Parameters:
///   - decoder: The decoder to read from.
///
/// - Throws: Any error the decoder throws.
///
	public init(from decoder: any Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		func value<Value: Decodable>(_ key: CodingKeys) throws -> Value {
			try container.decode(Value.self, forKey: key)
		}
		drives = try value(.drives)
		hasDMA = try container.decodeIfPresent(Bool.self, forKey: .hasDMA) ?? false
		hasTerminalCount = try container.decodeIfPresent(Bool.self, forKey: .hasTerminalCount) ?? false
		isDMAMode = try container.decodeIfPresent(Bool.self, forKey: .isDMAMode) ?? false
		isTerminalCountRaised = try container.decodeIfPresent(Bool.self, forKey: .isTerminalCountRaised) ?? false
		cpuClockHz = try value(.cpuClockHz)
		clockHz = try value(.clockHz)
		positions = try value(.positions)
		selectedDrive = try value(.selectedDrive)
		mainStatus = try value(.mainStatus)
		phase = try value(.phase)
		command = try value(.command)
		commandByte = try value(.commandByte)
		parameters = try value(.parameters)
		parameterCount = try value(.parameterCount)
		results = try value(.results)
		resultIndex = try value(.resultIndex)
		status0 = try value(.status0)
		status1 = try value(.status1)
		status2 = try value(.status2)
		stepCycles = try value(.stepCycles)
		headLoadCycles = try value(.headLoadCycles)
		headUnloadCycles = try value(.headUnloadCycles)
		isHeadLoaded = try value(.isHeadLoaded)
		headUnloadCycle = try value(.headUnloadCycle)
		pendingAction = try value(.pendingAction)
		pendingCycle = try value(.pendingCycle)
		presentCylinders = try value(.presentCylinders)
		seeks = try value(.seeks)
		buffer = try value(.buffer)
		bufferIndex = try value(.bufferIndex)
		sectorIndex = try value(.sectorIndex)
		indexPassesLeft = try value(.indexPassesLeft)
		weakReads = try value(.weakReads)
		now = try value(.now)
		formatted = try value(.formatted)
		formatID = try value(.formatID)
	}
}
#endif
