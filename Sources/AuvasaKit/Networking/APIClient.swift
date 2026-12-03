import Foundation

/// HTTP client for making API requests
public actor APIClient {
    private let session: URLSession
    private let timeout: TimeInterval
    private let endpointConfiguration: APIEndpointConfiguration

    /// Creates a new API client
    /// - Parameters:
    ///   - configuration: URL session configuration
    ///   - timeout: Request timeout in seconds (default: 30)
    ///   - endpointConfiguration: API endpoint configuration (default: .default)
    public init(
        configuration: URLSessionConfiguration = .default,
        timeout: TimeInterval = 30,
        endpointConfiguration: APIEndpointConfiguration = .default
    ) {
        self.timeout = timeout
        self.endpointConfiguration = endpointConfiguration

        var config = configuration
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        self.session = URLSession(configuration: config)
    }

    /// Fetches raw data from an endpoint
    /// - Parameter endpoint: The API endpoint to fetch from
    /// - Returns: Raw data from the response
    /// - Throws: NetworkError if the request fails
    public func fetch(from endpoint: APIEndpoint) async throws -> Data {
        let url = endpoint.url(with: endpointConfiguration)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout

        do {
            return try await perform(request)
        } catch NetworkError.noConnection where !Task.isCancelled {
            // A connection dropped while the app was suspended fails once on resume: retry once
            try await Task.sleep(nanoseconds: 1_000_000_000)
            return try await perform(request)
        } catch NetworkError.serverError(let statusCode) where [502, 503, 504].contains(statusCode) {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            return try await perform(request)
        }
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw NetworkError.invalidResponse
            }

            switch httpResponse.statusCode {
            case 200..<300:
                return data
            case 408:
                throw NetworkError.timeout
            case 400..<600:
                throw NetworkError.serverError(statusCode: httpResponse.statusCode)
            default:
                throw NetworkError.invalidResponse
            }
        } catch let error as NetworkError {
            throw error
        } catch let error as URLError {
            // A cancelled task is not a network failure: let callers see the cancellation. URLSession
            // reports it as URLError.cancelled, whether the task was cancelled before or during the request
            if error.code == .cancelled, Task.isCancelled {
                throw CancellationError()
            }
            throw mapURLError(error)
        } catch {
            throw NetworkError.unknown(error)
        }
    }

    /// Maps URLError to NetworkError
    private func mapURLError(_ error: URLError) -> NetworkError {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            .noConnection
        case .timedOut:
            .timeout
        case .cancelled:
            .cancelled
        default:
            .unknown(error)
        }
    }
}
