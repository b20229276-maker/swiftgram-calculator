load("@build_bazel_rules_swift//swift:swift_library", "swift_library")

swift_library(
    name = "SGStoryStealth",
    module_name = "SGStoryStealth",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//Swiftgram/SGSimpleSettings:SGSimpleSettings",
    ],
    visibility = [
        "//visibility:public",
    ],
)
