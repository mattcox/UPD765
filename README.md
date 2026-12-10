# UPD765

<p align="center">
    <img src="https://img.shields.io/badge/Swift-orange.svg" alt="Swift" />
    <a href="https://swift.org/package-manager">
        <img src="https://img.shields.io/badge/swiftpm-compatible-brightgreen.svg?style=flat" alt="Swift Package Manager" />
    </a>
</p>

Welcome to **UPD765**, a Swift package that emulates the NEC µPD765A floppy disk controller and the drives wired to it, and reads and writes `.dsk` disk images.

The µPD765 and its compatibles, such as the Intel 8272, control the floppy drives of the ZX Spectrum +3, the Amstrad CPC and PCW, the IBM PC and many others. This package has every command the chip knows: read and write data and deleted data, read track, read ID, format track, the scans, seek, recalibrate, specify, and sense drive and interrupt status.

It models the disk turning under the head, so searches take as long as they would on a real drive. It handles the tricks copy protection relies on: deleted data, CRC errors, missing address marks, and weak sectors that read differently each time. It has no dependency on Foundation and builds in Embedded Swift.

## Usage

### Wiring the controller to a machine

The controller is created with its drives and the clock its times are counted in, usually the CPU's. The CPU talks to it through two registers, the main status register and the data register:

```swift
import UPD765

var fdc = UPD765(
	drives: [
		FloppyDrive(isConnected: true, sideCount: 1, lastCylinder: 42),
	],
	cpuClockHz: 4_000_000
)

fdc.insert(try DiskImage(bytes: dskFileBytes), drive: 0)

// In the machine's I/O handlers, at the T-state of each access:
let status = fdc.readStatus(at: cycle)
fdc.writeData(value, at: cycle)
let byte = fdc.readData(at: cycle)

// The drives' motor line, wherever the machine wires it:
fdc.setMotor(true, at: cycle)
```

A machine that restarts its cycle count at the end of each frame calls `frameDidEnd(cycles:)` as it does.

### The chip's other lines

How much of the chip a machine wires varies, so each line is the host's choice:

| Line | How to use it | Wired on |
|---|---|---|
| Interrupt | `isInterruptRequested(at:)` says whether it's raised: for the result phase, as a seek ends, and in non-DMA mode for each byte of sector data. | The Amstrad PCW, the IBM PC |
| DMA | Create the controller with `hasDMA: true`. When the specify command chooses DMA mode, the DMA controller passes sector data with `isDMARequested(at:)`, `acknowledgeDMARead(at:)` and `acknowledgeDMAWrite(_:at:)`. | The IBM PC |
| Terminal count | Create the controller with `hasTerminalCount: true`, and raise it with `setTerminalCount(_:at:)` after the last byte wanted. It ends a read, write, scan or format normally. | The Amstrad PCW, the IBM PC |

Machines that wire none of them, such as the Spectrum +3 and the Amstrad CPC, poll the status register, and their reads and writes end at the end of the cylinder, as their software expects.

### Disk images

`DiskImage` reads standard and extended `.dsk` files, and writes extended ones:

```swift
let disk = try DiskImage(bytes: dskFileBytes)
let blank = DiskImage(cylinderCount: 40, sideCount: 1)
let saved = fdc.drives[0].disk?.encodedBytes()
```

A drive's `isModified` says whether anything has been written to its disk.

## Documentation

The documentation is at [mattcox.github.io/UPD765](https://mattcox.github.io/UPD765/).

## Installation

UPD765 is distributed using the [Swift Package Manager](https://swift.org/package-manager). To install it within another Swift package, add it as a dependency within your `Package.swift` manifest:

```swift
let package = Package(
    // . . .
    dependencies: [
        .package(url: "https://github.com/mattcox/UPD765.git", branch: "main")
    ],
    // . . .
)
```

Import UPD765 wherever you'd like to use it:

```swift
import UPD765
```

UPD765 requires a Swift 6 toolchain. It depends on [EmulatorKit](https://github.com/mattcox/EmulatorKit).

## Limitations

- After a reset, the real chip polls the drives' ready lines and raises an interrupt for each. This isn't modelled.
- Disks turn at 300 rpm with double-density timing.

## Acknowledgements

- NEC's µPD765A/µPD7265 data sheet, for the commands, their results and the status registers.
- [Fuse](https://fuse-emulator.sourceforge.net), the Free Unix Spectrum Emulator, whose disk controller emulation by Gergely Szász was a reference for timing, how the disk turns under the head, and how the +3's software uses the chip.
- The `.dsk` formats: the standard format from Marco Vieth's CPCEMU, and the extended format by Ulrich Doewich.

## License

UPD765 is available under the MIT License. See [LICENSE](LICENSE).
