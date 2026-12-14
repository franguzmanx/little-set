/// Distribution policy, not proof of purchase. Official builds still verify the signed plan.
struct BuildPolicy {
    let isPackagedApp: Bool
    let bundleIdentifier: String?

    var isOfficialBuild: Bool {
        isPackagedApp && (bundleIdentifier == "com.littleset.app" || bundleIdentifier == "com.littleset.preview")
    }

    func callCameraOverride(setting: String?) -> Bool {
        !isOfficialBuild && setting != "0"
    }

    func allowsUpdater(productUI: Bool, capturing: Bool, hasFeed: Bool) -> Bool {
        isOfficialBuild && productUI && !capturing && hasFeed
    }
}

// Tests import the executable without running main.swift. Keep this flag lazily initialized.
enum DistributionCheck {
    static let requested = CommandLine.arguments.contains("--check-distribution")
}
