load("@build_bazel_rules_swift//swift:swift_library", "swift_library")

swift_library(
    name = "SGProForward",
    module_name = "SGProForward",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    # Deliberately dependency-free (Foundation only): the helpers in this
    # module are engine-agnostic pure value types + planners. The wiring
    # patch proposals (analysis/patches/w15-*.patch.txt) supply the
    # TelegramCore / TelegramUI calls at the call sites, so this module
    # stays buildable and unit-testable without the app graph.
    deps = [],
    visibility = [
        "//visibility:public",
    ],
)
