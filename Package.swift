// swift-tools-version: 6.1
import PackageDescription

let package = Package(
  name: "imsg",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "IMsgCore", targets: ["IMsgCore"]),
    .library(name: "IMsgRPC", targets: ["IMsgRPC"]),
    .library(name: "RelayCore", targets: ["RelayCore"]),
    .library(name: "IMsgRelayCore", targets: ["IMsgRelayCore"]),
    .library(name: "PhotosRelayCore", targets: ["PhotosRelayCore"]),
    .library(name: "AdditionalSourcesCore", targets: ["AdditionalSourcesCore"]),
    .library(name: "RelayReadModel", targets: ["RelayReadModel"]),
    .library(name: "RelayMCP", targets: ["RelayMCP"]),
    .executable(name: "imsg", targets: ["imsg"]),
    .executable(name: "IMsgRelayApp", targets: ["IMsgRelayApp"]),
  ],
  dependencies: [
    .package(url: "https://github.com/steipete/Commander.git", from: "0.3.0"),
    .package(url: "https://github.com/stephencelis/SQLite.swift.git", from: "0.17.0"),
    .package(url: "https://github.com/stephencelis/CSQLite", from: "3.50.4"),
    .package(url: "https://github.com/PhoneNumberKit/PhoneNumberKit.git", from: "5.0.13"),
    .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.0"),
  ],
  targets: {
    var targets: [Target] = [
      .target(
        name: "IMsgCore",
        dependencies: [
          .product(name: "SQLite", package: "SQLite.swift"),
          .product(
            name: "SQLiteSwiftCSQLite", package: "CSQLite", condition: .when(platforms: [.linux])),
          .product(name: "PhoneNumberKit", package: "PhoneNumberKit"),
        ],
        linkerSettings: [
          .linkedFramework("ScriptingBridge", .when(platforms: [.macOS])),
          .linkedFramework("Contacts", .when(platforms: [.macOS])),
        ]
      ),
      .target(
        name: "IMsgRPC",
        dependencies: [
          "IMsgCore"
        ],
        linkerSettings: [
          .linkedFramework("ImageIO", .when(platforms: [.macOS])),
          .linkedFramework("LinkPresentation", .when(platforms: [.macOS])),
          .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.macOS])),
        ]
      ),
      .target(
        name: "RelayCore",
        dependencies: [
          .product(name: "SQLite", package: "SQLite.swift"),
          .product(
            name: "SQLiteSwiftCSQLite", package: "CSQLite", condition: .when(platforms: [.linux])),
        ],
        linkerSettings: [
          .linkedFramework("Security", .when(platforms: [.macOS])),
          .linkedFramework("NetFS", .when(platforms: [.macOS])),
          .linkedFramework("Network", .when(platforms: [.macOS])),
          .linkedFramework("IOKit", .when(platforms: [.macOS])),
        ]
      ),
      .target(
        name: "IMsgRelayCore",
        dependencies: [
          "IMsgCore",
          "RelayCore",
          .product(name: "SQLite", package: "SQLite.swift"),
          .product(name: "PhoneNumberKit", package: "PhoneNumberKit"),
        ],
        linkerSettings: [
          .linkedFramework("Security", .when(platforms: [.macOS])),
          .linkedFramework("Contacts", .when(platforms: [.macOS])),
          .linkedFramework("ImageIO", .when(platforms: [.macOS])),
          .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.macOS])),
          .linkedFramework("Network", .when(platforms: [.macOS])),
        ]
      ),
      .target(
        name: "PhotosRelayCore",
        dependencies: [
          "RelayCore",
          .product(name: "SQLite", package: "SQLite.swift"),
          .product(
            name: "SQLiteSwiftCSQLite", package: "CSQLite", condition: .when(platforms: [.linux])),
        ],
        linkerSettings: [
          .linkedFramework("Photos", .when(platforms: [.macOS])),
          .linkedFramework("ImageIO", .when(platforms: [.macOS])),
          .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.macOS])),
          .linkedFramework("CoreLocation", .when(platforms: [.macOS])),
        ]
      ),
      .target(
        name: "AdditionalSourcesCore",
        dependencies: [
          "RelayCore",
          "IMsgRelayCore",
          .product(name: "SQLite", package: "SQLite.swift"),
          .product(
            name: "SQLiteSwiftCSQLite", package: "CSQLite", condition: .when(platforms: [.linux])),
        ],
        linkerSettings: [
          .linkedFramework("Contacts", .when(platforms: [.macOS]))
        ]
      ),
      .target(
        name: "RelayReadModel",
        dependencies: [
          "IMsgCore",
          "RelayCore",
          "IMsgRelayCore",
          "PhotosRelayCore",
          "AdditionalSourcesCore",
          .product(name: "SQLite", package: "SQLite.swift"),
          .product(
            name: "SQLiteSwiftCSQLite", package: "CSQLite", condition: .when(platforms: [.linux])),
        ],
        linkerSettings: [
          .linkedFramework("Security", .when(platforms: [.macOS])),
          .linkedFramework("Contacts", .when(platforms: [.macOS])),
          .linkedFramework("Photos", .when(platforms: [.macOS])),
          .linkedFramework("ImageIO", .when(platforms: [.macOS])),
          .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.macOS])),
        ]
      ),
      .target(
        name: "RelayMCP",
        dependencies: [
          "RelayReadModel",
          "RelayCore",
          "IMsgRelayCore",
        ],
        linkerSettings: [
          .linkedFramework("Security", .when(platforms: [.macOS])),
          .linkedFramework("IOKit", .when(platforms: [.macOS])),
        ]
      ),
      .executableTarget(
        name: "IMsgRelayApp",
        dependencies: [
          "RelayCore",
          "IMsgRelayCore",
          "PhotosRelayCore",
          "AdditionalSourcesCore",
          "IMsgCore",
          "RelayReadModel",
          "RelayMCP",
          .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS])),
        ]
      ),
      .executableTarget(
        name: "imsg",
        dependencies: [
          "IMsgCore",
          "IMsgRPC",
          "RelayCore",
          "IMsgRelayCore",
          "PhotosRelayCore",
          "AdditionalSourcesCore",
          "RelayReadModel",
          "RelayMCP",
          .product(name: "Commander", package: "Commander"),
        ],
        exclude: [
          "Resources/Info.plist"
        ],
        linkerSettings: [
          .linkedFramework("ImageIO", .when(platforms: [.macOS])),
          .linkedFramework("LinkPresentation", .when(platforms: [.macOS])),
          .linkedFramework("UniformTypeIdentifiers", .when(platforms: [.macOS])),
          .unsafeFlags(
            [
              "-Xlinker", "-sectcreate",
              "-Xlinker", "__TEXT",
              "-Xlinker", "__info_plist",
              "-Xlinker", "Sources/imsg/Resources/Info.plist",
            ],
            .when(platforms: [.macOS])
          ),
        ]
      ),
    ]

    targets.append(.testTarget(name: "IMsgRPCTests", dependencies: ["IMsgRPC"]))

    #if os(macOS)
      targets.append(contentsOf: [
        .testTarget(
          name: "IMsgCoreTests",
          dependencies: [
            "IMsgCore"
          ],
          resources: [.copy("Fixtures")]
        ),
        .testTarget(
          name: "IMsgRelayCoreTests",
          dependencies: [
            "IMsgRelayCore",
            "RelayCore",
            "IMsgCore",
          ]
        ),
        .testTarget(
          name: "RelayCoreTests",
          dependencies: [
            "RelayCore",
            "IMsgRelayCore",
            "PhotosRelayCore",
          ]
        ),
        .testTarget(
          name: "PhotosRelayCoreTests",
          dependencies: [
            "PhotosRelayCore",
            "RelayCore",
            "IMsgRelayCore",
            "IMsgCore",
          ]
        ),
        .testTarget(
          name: "AdditionalSourcesCoreTests",
          dependencies: [
            "AdditionalSourcesCore",
            "RelayCore",
            "IMsgRelayCore",
          ]
        ),
        .testTarget(
          name: "RelayReadModelTests",
          dependencies: [
            "RelayReadModel",
            "IMsgCore",
            "RelayCore",
            "IMsgRelayCore",
            "PhotosRelayCore",
            "AdditionalSourcesCore",
          ]
        ),
        .testTarget(
          name: "RelayMCPTests",
          dependencies: [
            "RelayMCP",
            "RelayReadModel",
            "RelayCore",
            "IMsgRelayCore",
          ]
        ),
        .testTarget(
          name: "imsgTests",
          dependencies: [
            "imsg",
            "IMsgCore",
            "IMsgRPC",
            "RelayReadModel",
            "RelayMCP",
          ],
          exclude: [
            "README-live.md"
          ]
        ),
      ])
    #else
      targets.append(
        .testTarget(
          name: "IMsgLinuxTests",
          dependencies: [
            "imsg",
            "IMsgCore",
            "IMsgRPC",
            .product(name: "SQLite", package: "SQLite.swift"),
          ],
          path: "TestsLinux"
        ))
    #endif

    return targets
  }()
)
