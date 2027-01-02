import Foundation

#if os(macOS)
public extension URLSession {
    /// Keep structured error bodies unless this endpoint uses only the status.
    func boundedControlResponse(for request: URLRequest, limit: Int, statusOnlyOnError: Bool = false) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await bytes(for: request)
        if statusOnlyOnError, let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            bytes.task.cancel()
            return (Data(), response)
        }
        var data = Data()
        do {
            for try await byte in bytes {
                guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return (data, response)
        } catch {
            bytes.task.cancel()
            throw error
        }
    }
}
#endif
