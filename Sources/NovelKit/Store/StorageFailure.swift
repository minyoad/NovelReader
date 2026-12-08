import Foundation

public struct StorageFailure: LocalizedError, Sendable, Equatable {
    public let path: String
    public let operation: String
    public var errorDescription: String? { "\(path)\(operation)失败，已保留现有文件。请检查存储空间和文件权限。" }
    public init(path: String, operation: String) { self.path = path; self.operation = operation }
}
