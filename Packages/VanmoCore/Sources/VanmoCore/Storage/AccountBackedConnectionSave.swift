import Foundation
import SwiftData

/// Saves an OAuth or Plex login onto the CloudStore row that identity collapse will keep.
/// The new credential is written to that row's Keychain slot. Secrets are not stored on the model.
@MainActor
public enum AccountBackedConnectionSave {
    public static func saveOAuthConnection(
        name: String,
        type: ConnectionType,
        credential: OAuthCredential,
        editing: SavedConnection? = nil,
        in context: ModelContext,
        session: URLSession = .shared
    ) async throws -> (connection: SavedConnection, reused: Bool) {
        let accountKey = await OAuthAccountIdentity.fetchAccountKey(
            type: type,
            credential: credential,
            session: session
        )
        return try save(
            name: name,
            type: type,
            host: "oauth",
            port: type.defaultPort,
            username: nil,
            path: nil,
            accountKey: accountKey,
            editing: editing,
            in: context,
            storeCredential: { connectionID in
                try OAuthCredentialStore.save(credential, connectionId: connectionID)
            }
        )
    }

    public static func savePlexConnection(
        name: String,
        serverClientIdentifier: String,
        endpointURI: String,
        port: Int,
        username: String?,
        token: String,
        alternateEndpoints: [(uri: String, port: Int)] = [],
        editing: SavedConnection? = nil,
        in context: ModelContext
    ) throws -> (connection: SavedConnection, reused: Bool) {
        let accountKey = ConnectionIdentity.plexAccountKey(
            serverClientIdentifier: serverClientIdentifier,
            accountName: username
        )
        if let accountKey {
            var endpoints = alternateEndpoints.map { (host: $0.uri, port: $0.port) }
            endpoints.append((host: endpointURI, port: port))
            ConnectionIdentity.adoptLegacyPlexRows(
                accountKey: accountKey,
                username: username,
                endpoints: endpoints,
                in: context
            )
        }
        return try save(
            name: name,
            type: .plex,
            host: endpointURI,
            port: port,
            username: username,
            path: nil,
            accountKey: accountKey,
            editing: editing,
            in: context,
            storeCredential: { connectionID in
                try PlexCredentialStore.saveToken(token, forConnectionId: connectionID)
            }
        )
    }

    private static func save(
        name: String,
        type: ConnectionType,
        host: String,
        port: Int,
        username: String?,
        path: String?,
        accountKey: String?,
        editing: SavedConnection?,
        in context: ModelContext,
        storeCredential: (UUID) throws -> Void
    ) throws -> (connection: SavedConnection, reused: Bool) {
        if let editing, let accountKey = ConnectionIdentity.normalizedAccountKey(accountKey) {
            editing.accountKey = accountKey
        }
        let resolved = ConnectionIdentity.resolveForSave(
            name: name,
            type: type,
            host: host,
            port: port,
            username: username,
            path: path,
            bookmarkData: nil,
            accountKey: accountKey,
            in: context
        )
        let winner = ConnectionIdentity.collapseWinner(
            type: type,
            host: host,
            port: port,
            username: username,
            accountKey: accountKey,
            in: context
        ) ?? resolved.connection
        applyLoginFields(
            to: winner,
            name: name,
            host: host,
            port: port,
            username: username,
            accountKey: accountKey
        )
        ConnectionVisibility.removeTombstone(for: winner.id, in: context)
        do {
            try storeCredential(winner.id)
        } catch {
            if !resolved.reused {
                context.delete(resolved.connection)
            }
            throw error
        }
        _ = ConnectionIdentity.collapseDuplicates(in: context)
        CloudSyncCoordinator.shared.markConnectionChanged(winner)
        let reused = resolved.reused || winner.id != resolved.connection.id
        return (winner, reused)
    }

    private static func applyLoginFields(
        to connection: SavedConnection,
        name: String,
        host: String,
        port: Int,
        username: String?,
        accountKey: String?
    ) {
        connection.name = name
        connection.host = host
        connection.port = port
        connection.username = username
        if let accountKey = ConnectionIdentity.normalizedAccountKey(accountKey) {
            connection.accountKey = accountKey
        }
    }
}

/// Fills `accountKey` on rows this device can already authenticate.
/// Rows without a local token stay unchanged until the next login.
@MainActor
public enum AccountKeyBackfill {
    public static func fillMissingAccountKeys(
        in context: ModelContext,
        session: URLSession = .shared
    ) async -> Int {
        let connections = ((try? context.fetch(FetchDescriptor<SavedConnection>())) ?? [])
            .filter { $0.deletedAt == nil && ConnectionIdentity.normalizedAccountKey($0.accountKey) == nil }
        var filled = 0
        for connection in connections {
            if Task.isCancelled { break }
            let key: String?
            if connection.type.supportsOAuthLogin {
                key = await oauthAccountKey(for: connection, session: session)
            } else if connection.type == .plex {
                key = await plexAccountKey(for: connection, session: session)
            } else {
                key = nil
            }
            guard let key else { continue }
            connection.accountKey = key
            filled += 1
            let connectionType = connection.type.rawValue
            VanmoLogger.storage.info("[CloudKit] accountKey filled type=\(connectionType, privacy: .public)")
        }
        return filled
    }

    private static func oauthAccountKey(for connection: SavedConnection, session: URLSession) async -> String? {
        guard let credential = try? OAuthCredentialStore.load(connectionId: connection.id) else { return nil }
        return await OAuthAccountIdentity.fetchAccountKey(
            type: connection.type,
            credential: credential,
            session: session
        )
    }

    private static func plexAccountKey(
        for connection: SavedConnection,
        session: URLSession
    ) async -> String? {
        guard let token = PlexCredentialStore.token(forConnectionId: connection.id), !token.isEmpty else {
            return nil
        }
        let servers: [PlexServerResource]
        do {
            servers = try await PlexAuthAPI(session: session).fetchServers(token: token)
        } catch {
            return nil
        }
        let savedHost = ConnectionIdentity.normalizeHost(connection.host)
        let savedPort = ConnectionIdentity.normalizePort(connection.port, type: .plex)
        guard !savedHost.isEmpty,
              let server = servers.first(where: { candidate in
                  candidate.connections.contains { endpoint in
                      ConnectionIdentity.normalizeHost(endpoint.uri) == savedHost
                          && ConnectionIdentity.normalizePort(endpoint.port, type: .plex) == savedPort
                  }
              }) else {
            return nil
        }
        let storedName = connection.username?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let accountName: String?
        if !storedName.isEmpty {
            accountName = storedName
        } else {
            accountName = try? await PlexAuthAPI(session: session).fetchAccount(token: token)?.username
        }
        return ConnectionIdentity.plexAccountKey(
            serverClientIdentifier: server.clientIdentifier,
            accountName: accountName
        )
    }
}
