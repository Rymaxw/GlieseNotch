import Foundation

actor YouTubeMusicAuthManager {
    private var accessToken: String?
    private var authenticationTask: Task<String, Error>?
    private let httpClient: YouTubeMusicHTTPClient
    
    init(httpClient: YouTubeMusicHTTPClient) {
        self.httpClient = httpClient
    }
    
    var currentToken: String? {
        accessToken
    }
    
    func authenticate() async throws -> String {
        if let token = accessToken {
            return token
        }
        
        if let task = authenticationTask {
            return try await task.value
        }
        
        let taskID = UUID()
        let task = Task<String, Error> {
            do {
                let token = try await httpClient.authenticate()
                try Task.checkCancellation()
                await setToken(token, taskID: taskID)
                return token
            } catch {
                await clearAuthenticationTask(taskID: taskID)
                throw error
            }
        }
        
        activeTaskID = taskID
        authenticationTask = task
        return try await task.value
    }
    
    func invalidateToken() async {
        accessToken = nil
        activeTaskID = nil
        authenticationTask?.cancel()
        authenticationTask = nil
    }
    
    private var activeTaskID: UUID?
    
    private func setToken(_ token: String, taskID: UUID) async {
        guard activeTaskID == taskID else { return }
        accessToken = token
        activeTaskID = nil
        authenticationTask = nil
    }
    
    private func clearAuthenticationTask(taskID: UUID) async {
        guard activeTaskID == taskID else { return }
        activeTaskID = nil
        authenticationTask = nil
    }
}

enum AuthenticationState: Sendable {
    case unauthenticated
    case authenticating
    case authenticated(String)
    case failed(Error)
    
    var isAuthenticated: Bool {
        if case .authenticated = self {
            return true
        }
        return false
    }
    
    var token: String? {
        if case .authenticated(let token) = self {
            return token
        }
        return nil
    }
}