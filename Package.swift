// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BetterLyrics",
    platforms: [.macOS(.v14)],
    products: [
        // A droplet is a loadable bundle, so its product is a dynamic library.
        .library(name: "BetterLyrics", type: .dynamic, targets: ["BetterLyrics"])
    ],
    dependencies: [
        .package(url: "https://gitlab.com/droppyformac1/droppykit.git", from: "1.36.0")
    ],
    targets: [
        .target(
            name: "BetterLyrics",
            dependencies: [.product(name: "DroppyKit", package: "droppykit")],
            exclude: ["Localizable.xcstrings"]
        ),
        .executableTarget(
            name: "BetterLyricsHarness",
            dependencies: [
                "BetterLyrics",
                .product(name: "DroppyKitHarness", package: "droppykit")
            ]
        )
    ]
)
