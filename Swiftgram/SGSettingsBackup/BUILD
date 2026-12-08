load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "SGSettingsBackup",
    module_name = "SGSettingsBackup",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//Swiftgram/SGAppGroupIdentifier:SGAppGroupIdentifier",
        "//Swiftgram/SGFavoriteMessages:SGFavoriteMessages",
        "//Swiftgram/SGHiddenAccounts:SGHiddenAccounts",
        "//Swiftgram/SGHiddenChats:SGHiddenChats",
        "//Swiftgram/SGLogging:SGLogging",
        "//Swiftgram/SGSimpleSettings:SGSimpleSettings",
    ],
    visibility = [
        "//visibility:public",
    ],
)
