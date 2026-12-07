load("@build_bazel_rules_swift//swift:swift_library", "swift_library")

swift_library(
    name = "SGHiddenAccounts",
    module_name = "SGHiddenAccounts",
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
