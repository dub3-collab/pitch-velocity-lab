// swift-tools-version: 5.9

// An App Playground: open PitchLab.swiftpm in Xcode (15 or later) and run it on your iPhone.
import PackageDescription
import AppleProductTypes

let package = Package(
    name: "PitchLab",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .iOSApplication(
            name: "PitchLab",
            targets: ["AppModule"],
            bundleIdentifier: "com.pitchlab.velocity",
            teamIdentifier: "",
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .placeholder(icon: .camera),
            accentColor: .presetColor(.yellow),
            supportedDeviceFamilies: [
                .phone
            ],
            supportedInterfaceOrientations: [
                .landscapeRight
            ],
            capabilities: [
                .camera(purposeString: "PitchLab films the pitcher at 240 fps to measure each pitch.")
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "."
        )
    ]
)
