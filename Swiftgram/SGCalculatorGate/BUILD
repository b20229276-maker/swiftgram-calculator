load("@build_bazel_rules_swift//swift:swift_library", "swift_library")

swift_library(
    name = "SGCalculatorGate",
    module_name = "SGCalculatorGate",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/Display:Display",
    ],
    visibility = [
        "//visibility:public",
    ],
)
