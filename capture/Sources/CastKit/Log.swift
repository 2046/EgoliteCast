import Foundation

/// 库里的日志走 stderr，App 里可以再用 onLog 收到同一份。
func logStderr(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
