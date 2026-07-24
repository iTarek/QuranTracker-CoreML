import Foundation

/// Engine-side console logging. On by default so integration problems are
/// visible immediately; host apps can silence it in production.
public enum QuranTrackerLog {
    nonisolated(unsafe) public static var isEnabled = true
}

@inline(__always)
func tqLog(_ message: @autoclosure () -> String) {
    guard QuranTrackerLog.isEnabled else { return }
    print("TQKit| \(message())")
}
