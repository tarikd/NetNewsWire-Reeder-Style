// swift-tools-version:6.2
import PackageDescription

let package = Package(
	name: "ArticleExtractor",
	platforms: [.macOS(.v15), .iOS(.v18)],
	products: [
		.library(
			name: "ArticleExtractor",
			type: .dynamic,
			targets: ["ArticleExtractor"])
	],
	dependencies: [
		.package(path: "../RSWeb")
	],
	targets: [
		.target(
			name: "ArticleExtractor",
			dependencies: [
				"RSWeb"
			],
			swiftSettings: [
				.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
				.enableUpcomingFeature("InferIsolatedConformances"),
				.unsafeFlags(["-warnings-as-errors"])
			]
		),
		.testTarget(
			name: "ArticleExtractorTests",
			dependencies: ["ArticleExtractor"],
			swiftSettings: [.swiftLanguageMode(.v6)]
		)
	]
)
