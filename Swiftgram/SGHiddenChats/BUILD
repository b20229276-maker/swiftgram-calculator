load("@build_bazel_rules_swift//swift:swift_library", "swift_library")

swift_library(
    name = "SGHiddenChats",
    module_name = "SGHiddenChats",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//Swiftgram/SGAppGroupIdentifier:SGAppGroupIdentifier",
    ],
    visibility = [
        "//visibility:public",
    ],
)
