load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

sgsrcs = [
    "//Swiftgram/SGStatus:SGStatus"
]

swift_library(
    name = "TelegramUIPreferences",
    module_name = "TelegramUIPreferences",
    srcs = sgsrcs + glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/TelegramCore:TelegramCore",
        "//Swiftgram/SGHiddenChats:SGHiddenChats", # MARK: Swiftgram — hidden chats badge (07-F8)
        "//submodules/SSignalKit/SwiftSignalKit:SwiftSignalKit",
    ],
    visibility = [
        "//visibility:public",
    ],
)
