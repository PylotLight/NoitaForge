import Darwin
import Foundation

/// The completed download is a sibling of the destination, so POSIX rename
/// atomically replaces an existing file. A failed rename leaves it untouched.
func installSteamDownload(_ temporary: String, at destination: String) throws {
    if rename(temporary, destination) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
