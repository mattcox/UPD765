//
//  FloppyDrive.swift
//  UPD765
//
//  Created by Matt Cox on 10/12/2026.
//  Copyright © 2026 Matt Cox. All rights reserved.
//

/// A floppy drive on a µPD765: the disk in it, where its head is, and its
/// motor.
///
/// A drive is ready once its motor has run for 400 ms with a disk in, and
/// stays ready for 300 ms after the motor stops. Times are counted as the
/// controller counts them.
///
public struct FloppyDrive: Equatable, Sendable {
/// The disk in the drive, or `nil` if it is empty.
///
	public private(set) var disk: DiskImage?

/// Whether the drive is plugged in: a drive that may be added, such as the
/// +3's drive B, isn't until a disk is put in it.
///
	public var isConnected: Bool

/// The number of sides the drive's heads read: 1, as for the +3's 3-inch
/// drive, whose disks are turned over by hand, or 2.
///
	public let sideCount: Int

/// The furthest cylinder the head can step to.
///
	public let lastCylinder: Int

/// The cylinder the head is over.
///
	public internal(set) var cylinder = 0

/// The bytes a turn of the disk holds, which times how long the disk takes
/// to turn from one place to another.
///
	public private(set) var trackLength = 1

/// Whether the disk has been written to since it was put in.
///
	public internal(set) var isModified = false

/// Whether the motor is on.
///
	public private(set) var isMotorOn = false

// The time the motor reaches speed, if it is on.
//
	private var readyCycle = 0

// The time the disk stops spinning, after the motor is turned off.
//
	private var stopCycle = 0

/// Initialize a new drive, empty, with its head at cylinder 0.
///
/// - Parameters:
///   - isConnected: Whether the drive is plugged in.
///   - sideCount: The number of sides the head reads.
///   - lastCylinder: The furthest cylinder the head can step to.
///
	public init(isConnected: Bool, sideCount: Int, lastCylinder: Int) {
		self.isConnected = isConnected
		self.sideCount = sideCount
		self.lastCylinder = lastCylinder
	}

/// Puts a disk in the drive, or takes it out for `nil`.
///
/// - Parameters:
///   - disk: The disk.
///
	public mutating func insert(_ disk: DiskImage?) {
		self.disk = disk
		trackLength = disk?.trackLength ?? 1
		isModified = false
	}

/// Whether the drive signals it is ready at a time.
///
/// - Parameters:
///   - cycle: The time, in host clock cycles.
///
/// - Returns: Whether it is ready.
///
	public func isReady(at cycle: Int) -> Bool {
		guard isConnected && disk != nil else {
			return false
		}
		return isMotorOn ? cycle >= readyCycle : cycle < stopCycle
	}

/// Whether the head is over cylinder 0, as the drive's track 0 sensor
/// says.
///
	public var isAtTrack0: Bool {
		isConnected && cylinder == 0
	}

/// Whether the drive refuses writes: an empty drive does, as its sensor
/// sees no disk.
///
	public var isWriteProtected: Bool {
		isConnected && (disk?.isWriteProtected ?? true)
	}

/// Turns the motor on or off.
///
/// - Parameters:
///   - isOn: Whether the motor runs.
///   - cycle: The time, in host clock cycles.
///   - cpuClockHz: The clock times are counted in.
///
	public mutating func setMotor(_ isOn: Bool, at cycle: Int, cpuClockHz: Int) {
		guard isOn != isMotorOn else {
			return
		}
		if isOn {
			readyCycle = cycle &+ cpuClockHz * 2 / 5
		}
		else {
			// A disk up to speed spins on for a while.
			//
			stopCycle = cycle >= readyCycle ? cycle &+ cpuClockHz * 3 / 10 : cycle
		}
		isMotorOn = isOn
	}

/// Moves the head a cylinder in or out, as far as it will go.
///
/// - Parameters:
///   - inward: Whether to step towards the centre, to a higher cylinder.
///
	public mutating func step(inward: Bool) {
		guard isConnected else {
			return
		}
		cylinder = inward ? min(cylinder + 1, lastCylinder) : max(cylinder - 1, 0)
	}

/// The track under the head, or `nil` if there is no disk or no track
/// there.
///
/// - Parameters:
///   - head: The head the controller selected.
///
/// - Returns: The track.
///
	public func track(head: Int) -> DiskImage.Track? {
		disk?.track(cylinder: cylinder, side: sideCount > 1 ? head : 0)
	}

/// Replaces the track under the head, and marks the disk changed.
///
/// - Parameters:
///   - track: The new track.
///   - head: The head the controller selected.
///
	public mutating func setTrack(_ track: DiskImage.Track, head: Int) {
		disk?.setTrack(track, cylinder: cylinder, side: sideCount > 1 ? head : 0)
		isModified = true
		// Formatting a blank disk gives it its first track, which sets how
		// long a turn of the disk is.
		//
		trackLength = disk?.trackLength ?? 1
	}

/// Moves every time back by a frame, as the host starts its count of cycles
/// again.
///
/// - Parameters:
///   - cycles: The frame's length.
///
	public mutating func frameDidEnd(cycles: Int) {
		// Times long past are kept from running below the range of Int.
		//
		readyCycle = max(readyCycle &- cycles, -cycles)
		stopCycle = max(stopCycle &- cycles, -cycles)
	}
}

#if !hasFeature(Embedded)
// Codable isn't available in Embedded Swift; desktop builds save drives in
// snapshots.
//
extension FloppyDrive: Codable {
}
#endif
