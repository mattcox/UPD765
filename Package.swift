// swift-tools-version: 5.10

import PackageDescription

let package = Package(
	name: "UPD765",
	platforms: [
		.macOS(.v14),
		.iOS(.v17),
		.tvOS(.v17),
		.macCatalyst(.v17),
		.visionOS(.v1)
	],
	products: [
		.library(
			name: "UPD765",
			targets: [
				"UPD765"
			]
		)
	],
	dependencies: [
		// Builds the documentation, with `swift package generate-documentation`.
		.package(
			url: "https://github.com/swiftlang/swift-docc-plugin",
			from: Version(1, 4, 0)
		),
		.package(
			url: "https://github.com/mattcox/EmulatorKit",
			from: Version(0, 1, 0)
		)
	],
	targets: [
		// No Foundation, so it builds in Embedded Swift.
		.target(
			name: "UPD765",
			dependencies: [
				"EmulatorKit"
			]
		),
		.testTarget(
			name: "UPD765Tests",
			dependencies: [
				"UPD765"
			]
		)
	]
)
