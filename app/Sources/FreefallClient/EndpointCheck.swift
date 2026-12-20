import Foundation
import FreefallCore

/// Asks a model endpoint which models it has, when the user presses Check.
/// Redirects are not followed: the key was meant for that address only.
public final class EndpointCheck: NSObject, URLSessionTaskDelegate {
    public static func run(_ endpoint: ModelEndpoint, key: String?) async -> ModelEndpoint.Check {
        guard let request = endpoint.modelsRequest(key: key) else { return .failed(endpoint.problem ?? "Check the address.") }
        let config = URLSessionConfiguration.ephemeral
        if endpoint.onThisMac { config.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: config, delegate: EndpointCheck(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let answer = try? await session.data(for: request)
        return ModelEndpoint.result(status: (answer?.1 as? HTTPURLResponse)?.statusCode, data: answer?.0)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest) async -> URLRequest? { nil }
}
