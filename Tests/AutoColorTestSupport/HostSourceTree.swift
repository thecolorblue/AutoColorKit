import Foundation

/// Tests that read or regenerate committed fixtures through `#filePath` need the host source tree. The iOS Simulator
/// cannot read it (macOS privacy protection blocks the user's Documents folder), so those suites are skipped there;
/// the same data is covered by bundle-resource tests.
public enum HostSourceTree {
    public static var available: Bool {
        #if targetEnvironment(simulator) || os(iOS)
        return false
        #else
        return true
        #endif
    }
}
