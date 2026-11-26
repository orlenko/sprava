// swift-tools-version: 6.2
import PackageDescription

// The targets and their layers: docs/code-structure.md. A target depends only on targets in lower layers.
let package = Package(
    name: "Sprava",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "sprava-extract", targets: ["sprava-extract"]),
    ],
    targets: [
        .binaryTarget(name: "Sparkle",
                      url: "https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-for-Swift-Package-Manager.zip",
                      checksum: "4c2e48a3e50ebcc2c88a58a4c7264a1a99c3c31857ce754357afb9cdb323022a"),
        // Layer 0: JSON, atomic files, state files, dates, ids, paths.
        .target(name: "SpravaKit"),
        .testTarget(name: "SpravaKitTests", dependencies: ["SpravaKit", "SpravaTestSupport"]),
        // Layer 0: the one SQLite setting Swift cannot reach (sqlite3_db_config is a variadic C call).
        .target(name: "SQLiteDefensive", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "AgentSandboxProbe"),
        // The invented fixtures and helpers several test targets share.
        .target(name: "SpravaTestSupport", dependencies: ["SpravaKit"],
                path: "Tests/SpravaTestSupport", resources: [.copy("Fixtures")]),

        // Layer 1: reading a binder.
        .target(name: "BinderFormat", dependencies: ["SpravaKit"]),
        .testTarget(name: "BinderFormatTests", dependencies: ["BinderFormat", "SpravaTestSupport", "SpravaKit"]),
        // Layer 1: companion protocol; binder access arrives through higher-layer adapters.
        .target(name: "Companion", dependencies: ["SpravaKit"]),
        .testTarget(name: "CompanionTests", dependencies: ["Companion", "SpravaKit"]),

        // Layer 2: writing a binder.
        .target(name: "BinderStore", dependencies: ["BinderFormat", "SpravaKit"], resources: [.copy("ProjectTemplates")]),
        .testTarget(name: "BinderStoreTests", dependencies: ["BinderStore", "BinderFormat", "SpravaTestSupport", "SpravaKit"]),

        // Layer 3: which binders exist here; reading files; the clerk.
        .target(name: "Shelf", dependencies: ["BinderStore", "BinderFormat", "SpravaKit"]),
        .testTarget(name: "ShelfTests", dependencies: ["Shelf", "SpravaTestSupport"]),
        .target(name: "Extract", dependencies: ["BinderFormat", "SpravaKit"]),
        .testTarget(name: "ExtractTests", dependencies: ["Extract", "BinderFormat"]),
        .target(name: "Clerk", dependencies: ["Extract", "Shelf", "BinderStore", "BinderFormat", "SpravaKit"]),
        .testTarget(name: "ClerkTests", dependencies: ["Clerk", "ClerkTestSupport", "Extract", "SpravaTestSupport", "SpravaKit"]),
        .target(name: "ClerkTestSupport", dependencies: ["Clerk", "SpravaKit"], path: "Tests/ClerkTestSupport"),

        // Layer 4: capture, the hub lane, backup, brains.
        .target(name: "Capture", dependencies: ["Clerk", "Extract", "Shelf", "BinderStore", "BinderFormat", "Companion", "SpravaKit"]),
        .testTarget(name: "CaptureTests", dependencies: ["Capture", "Companion", "CaptureTestSupport", "ClerkTestSupport", "Clerk", "Extract",
                                                         "Hub", "Shelf", "BinderStore", "BinderFormat", "SpravaTestSupport", "SpravaKit"]),
        .target(name: "CaptureTestSupport", dependencies: ["Capture", "BinderStore", "SpravaKit"],
                path: "Tests/CaptureTestSupport"),
        .target(name: "Hub", dependencies: ["Shelf", "BinderStore", "BinderFormat", "SpravaKit"]),
        .testTarget(name: "HubTests", dependencies: ["Hub", "Shelf", "BinderStore", "BinderFormat", "SpravaTestSupport",
                                                     "SpravaKit"]),

        // Layer 4: each binder's search index (docs/conversation.md §9.1).
        .target(name: "Retrieval", dependencies: ["Extract", "BinderFormat", "SQLiteDefensive", "SpravaKit"]),
        .testTarget(name: "RetrievalTests", dependencies: ["Retrieval", "BinderFormat", "SpravaKit"]),

        // Backup capabilities arrive in small, independently tested increments.
        .target(name: "Backup", dependencies: ["Hub", "Shelf", "BinderStore", "BinderFormat", "SpravaKit"]),
        .testTarget(name: "BackupTests", dependencies: ["Backup", "BinderStore", "BinderFormat", "SpravaTestSupport", "SpravaKit"]),

        // Registered brain clients, before the MCP transport and tools are added.
        .target(name: "Brains", dependencies: ["AgentSandboxProbe", "Capture", "Extract", "Shelf", "BinderStore", "BinderFormat", "SpravaKit"]),
        .testTarget(name: "BrainsTests", dependencies: ["Brains", "CaptureTestSupport", "Capture", "Extract", "Shelf", "BinderStore", "BinderFormat",
                                                        "SpravaTestSupport", "SpravaKit"]),

        // Runtime services arrive separately from commands and scheduling.
        // Remote/Pages: the remote door's static pages (docs/remote.md), served by the runtime.
        .target(name: "Services", dependencies: ["Retrieval", "Companion", "Brains", "Backup", "Hub", "Capture", "Clerk", "Extract", "Shelf", "BinderStore",
                                                 "BinderFormat", "SpravaKit"], resources: [.copy("Remote/Pages")]),
        .testTarget(name: "ServicesTests", dependencies: ["Services", "Retrieval", "Companion", "Backup", "Brains", "CaptureTestSupport", "Capture",
                                                          "ClerkTestSupport", "Clerk", "Extract", "Hub", "Shelf", "BinderStore",
                                                          "BinderFormat", "SpravaTestSupport", "SpravaKit"]),

        // Layer 6: executables.
        // A sandboxed command-line tool needs an embedded Info.plist, or the sandbox stops it at launch.
        .executableTarget(name: "sprava", dependencies: ["Services", "Brains", "Hub", "Capture", "Clerk", "Extract", "Shelf",
                                                         "BinderStore", "BinderFormat", "SpravaKit"]),
        .executableTarget(name: "SpravaApp", dependencies: ["Sparkle", "Extract", "Services", "Shelf", "BinderStore", "BinderFormat", "SpravaKit"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "SpravaAppTests", dependencies: ["SpravaApp", "Services", "Shelf", "SpravaTestSupport", "SpravaKit"]),
        .executableTarget(name: "sprava-runtime", dependencies: ["Services", "Backup", "Brains", "Clerk", "Capture", "Shelf", "BinderStore", "SpravaKit"]),
        .executableTarget(name: "sprava-mcp", dependencies: ["Brains", "SpravaKit"]),
        .executableTarget(name: "sprava-extract", dependencies: ["Extract", "SpravaKit"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                                         "-Xlinker", "Resources/sprava-extract-Info.plist"])]),
    ]
)
