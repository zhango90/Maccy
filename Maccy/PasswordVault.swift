import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import Security

// The owner's password vault on their hub (stuff.zhango.it), searchable from
// Maccy. The vault is encrypted with a key only the owner's passkey unwraps.
// Maccy cannot use that passkey itself (it would need an Apple developer
// account), so it opens the hub's /vault/unlock page in a system browser
// sheet; after the passkey the page sends the key back encrypted to a
// one-time key of Maccy's. The key and the decrypted entries live only in
// memory and are forgotten after a few minutes without use.
@MainActor
@Observable
final class PasswordVault: NSObject, ASWebAuthenticationPresentationContextProviding {
  static let shared = PasswordVault()

  static let hubURL = URL(string: "https://stuff.zhango.it")!
  static let callbackScheme = "maccy-vault"
  /// The login keychain item install.sh of the hub's backup script created.
  static let tokenService = "stuff-vault-backup"
  static let autoLockAfter: TimeInterval = 5 * 60
  /// Marks the rows this file adds to the history list; they are never stored.
  static let entryMarker = "it.zhango.maccy.vault.entry"
  static let unlockMarker = "it.zhango.maccy.vault.unlock"
  static let infoMarker = "it.zhango.maccy.vault.info"
  /// Username and site rows: copied like the password, also kept out of the history.
  static let fieldMarker = "it.zhango.maccy.vault.field"

  private static let handoffInfo = Data("stuff-vault/handoff/v1".utf8)
  private static let minimumQueryLength = 2

  struct Entry {
    let name: String
    let url: String
    let username: String
    let password: String
    let group: String
  }

  enum State: Equatable {
    case locked
    case unlocking
    case unlocked
    case failed(String)
  }

  private(set) var state: State = .locked {
    didSet { Self.log("state \(state)") }
  }
  @ObservationIgnored private var entries: [Entry] = []
  @ObservationIgnored private var lockTimer: Timer?
  @ObservationIgnored private var session: ASWebAuthenticationSession?

  // MARK: - Rows for Maccy's search

  /// The rows to show under the history results for `query`.
  func rows(for query: String) -> [HistoryItemDecorator] {
    let query = query.trimmingCharacters(in: .whitespaces)
    guard query.count >= Self.minimumQueryLength else { return [] }

    switch state {
    case .unlocked:
      let found = entries.filter { entry in
        [entry.name, entry.url, entry.username, entry.group]
          .contains { $0.localizedCaseInsensitiveContains(query) }
      }
      // Says the vault is open, so an empty result is not mistaken for a locked one.
      guard !found.isEmpty else {
        return [Self.marked(Self.infoMarker, title: "🔑 Nessuna password per \"\(query)\" (\(entries.count) nel vault)")]
      }
      return found.flatMap(Self.rows(for:))
    case .unlocking:
      return [Self.marked(Self.unlockMarker, title: "🔑 Sblocco password in corso…")]
    case .locked:
      return [Self.marked(Self.unlockMarker, title: "🔑 Cerca \"\(query)\" nelle password (sblocca con la passkey)")]
    case .failed(let reason):
      return [Self.marked(Self.unlockMarker, title: "🔑 Sblocco non riuscito (\(reason)): riprova")]
    }
  }

  /// Handles a selected vault row. Returns true when Maccy should not copy it.
  func handleSelection(of item: HistoryItem) -> Bool {
    switch item.application {
    case Self.unlockMarker:
      unlock()
      return true
    case Self.entryMarker, Self.fieldMarker:
      restartLockTimer()
      return false
    case Self.infoMarker:
      return true
    default:
      return false
    }
  }

  static func isVaultRow(_ item: HistoryItem) -> Bool {
    [entryMarker, fieldMarker, unlockMarker, infoMarker].contains(item.application)
  }

  /// The password, then the username and the site when the entry has them.
  /// Clipboard.copy marks all of them concealed (http://nspasteboard.org).
  private static func rows(for entry: Entry) -> [HistoryItemDecorator] {
    let details = [entry.username, host(of: entry.url)].filter { !$0.isEmpty }.joined(separator: " · ")
    var rows = [
      copyRow(
        entry.password, marker: entryMarker,
        title: details.isEmpty ? "🔑 \(entry.name)" : "🔑 \(entry.name) — \(details)"
      )
    ]
    if !entry.username.isEmpty {
      rows.append(copyRow(entry.username, marker: fieldMarker, title: "👤 \(entry.name): \(entry.username)"))
    }
    if !entry.url.isEmpty {
      rows.append(copyRow(entry.url, marker: fieldMarker, title: "🌐 \(entry.name): \(entry.url)"))
    }
    return rows
  }

  private static func copyRow(_ text: String, marker: String, title: String) -> HistoryItemDecorator {
    let item = HistoryItem(contents: [
      HistoryItemContent(type: NSPasteboard.PasteboardType.string.rawValue, value: Data(text.utf8))
    ])
    item.title = title
    item.application = marker
    return HistoryItemDecorator(item)
  }

  private static func marked(_ marker: String, title: String) -> HistoryItemDecorator {
    let item = HistoryItem(contents: [])
    item.title = title
    item.application = marker
    return HistoryItemDecorator(item)
  }

  private static func host(of url: String) -> String {
    URL(string: url)?.host() ?? url
  }

  /// Steps and errors only, never a key or a password.
  nonisolated static func log(_ line: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appending(path: "Library/Logs/maccy-vault.log")
    let text = "\(Date.now.ISO8601Format()) \(line)\n"
    if let handle = try? FileHandle(forWritingTo: url) {
      handle.seekToEndOfFile()
      handle.write(Data(text.utf8))
      try? handle.close()
    } else {
      try? Data(text.utf8).write(to: url)
    }
  }

  // MARK: - Lock

  func lock() {
    entries = []
    lockTimer?.invalidate()
    lockTimer = nil
    state = .locked
    History.shared.refreshVaultRows()
  }

  private func restartLockTimer() {
    lockTimer?.invalidate()
    lockTimer = Timer.scheduledTimer(withTimeInterval: Self.autoLockAfter, repeats: false) { @Sendable _ in
      Task { @MainActor in PasswordVault.shared.lock() }
    }
  }

  // MARK: - Unlock

  func unlock() {
    guard state != .unlocking else { return }
    state = .unlocking
    History.shared.refreshVaultRows()
    Task {
      do {
        let vault = try await download()
        try handOff(vault)
      } catch {
        fail(error)
      }
    }
  }

  private func fail(_ error: Error) {
    session = nil
    let reason = (error as? VaultError)?.reason ?? error.localizedDescription
    state = .failed(reason)
    History.shared.refreshVaultRows()
    Notifier.notify(body: "Sblocco password non riuscito: \(reason)", sound: .knock)
  }

  private func download() async throws -> StoredVault {
    var request = URLRequest(url: Self.hubURL.appending(path: "api/backup/vault"))
    request.setValue("Bearer \(try Self.backupToken())", forHTTPHeaderField: "Authorization")
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    Self.log("backup download \(status), \(data.count) bytes")
    guard status == 200 else { throw VaultError("l'hub risponde \(status)") }
    let backup = try JSONDecoder().decode(Backup.self, from: data)
    // The hub keeps one vault per admin; the owner is the only one with a vault.
    guard let vault = backup.vaults.first, !vault.keys.isEmpty else {
      throw VaultError("nessun vault sull'hub")
    }
    return vault
  }

  private func handOff(_ vault: StoredVault) throws {
    guard let stored = vault.keys.first else { throw VaultError("nessuna passkey") }
    let oneTimeKey = P256.KeyAgreement.PrivateKey()
    var url = URLComponents(url: Self.hubURL.appending(path: "vault/unlock"), resolvingAgainstBaseURL: false)!
    url.queryItems = [
      URLQueryItem(name: "pub", value: oneTimeKey.publicKey.x963Representation.base64URL),
      URLQueryItem(name: "cred", value: stored.credentialId.base64ToURL),
      URLQueryItem(name: "salt", value: stored.prfSalt.base64ToURL),
      URLQueryItem(name: "wrapped", value: stored.wrappedKey.base64ToURL),
      URLQueryItem(name: "iv", value: stored.iv.base64ToURL)
    ]
    // macOS calls this on a background queue: a @Sendable closure, not one
    // isolated to the main actor (Swift traps on that mismatch).
    let session = ASWebAuthenticationSession(url: url.url!, callbackURLScheme: Self.callbackScheme) {
      @Sendable callback, error in
      Task { @MainActor in
        PasswordVault.shared.finishHandOff(callback, error, oneTimeKey: oneTimeKey, vault: vault)
      }
    }
    session.presentationContextProvider = self
    // No hub cookies are needed, and a private sheet asks no "wants to sign in" question.
    session.prefersEphemeralWebBrowserSession = true
    self.session = session
    NSApp.activate(ignoringOtherApps: true)
    Self.log("passkey sheet starting")
    guard session.start() else { throw VaultError("impossibile aprire la finestra della passkey") }
  }

  private func finishHandOff(
    _ callback: URL?,
    _ error: Error?,
    oneTimeKey: P256.KeyAgreement.PrivateKey,
    vault: StoredVault
  ) {
    session = nil
    Self.log("sheet returned: host \(callback?.host() ?? "none"), error \(error.map { String(describing: $0) } ?? "none")")
    do {
      if let error {
        if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
          throw VaultError("annullato")
        }
        throw error
      }
      guard let callback,
            let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems
      else { throw VaultError("nessuna risposta") }
      let value = { (name: String) in query.first { $0.name == name }?.value ?? "" }
      if callback.host() == "error" { throw VaultError(value("msg")) }

      let vaultKey = try Self.open(
        epk: value("epk"), iv: value("iv"), ct: value("ct"), with: oneTimeKey
      )
      entries = try vault.entries.map { try Self.decrypt($0, with: vaultKey) }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
      state = .unlocked
      restartLockTimer()
      History.shared.refreshVaultRows()
      Notifier.notify(body: "Password sbloccate: \(entries.count)", sound: .knock)
    } catch {
      fail(error)
    }
  }

  nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    MainActor.assumeIsolated {
      NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow()
    }
  }

  // MARK: - Crypto (mirrors the hub's vault-handoff.ts and vault-crypto.ts)

  private static func open(
    epk: String, iv: String, ct: String, with oneTimeKey: P256.KeyAgreement.PrivateKey
  ) throws -> SymmetricKey {
    guard let epk = Data(base64URL: epk), let iv = Data(base64URL: iv),
          let ct = Data(base64URL: ct), ct.count > 16
    else { throw VaultError("risposta incompleta") }
    let shared = try oneTimeKey.sharedSecretFromKeyAgreement(
      with: P256.KeyAgreement.PublicKey(x963Representation: epk)
    )
    let key = shared.hkdfDerivedSymmetricKey(
      using: SHA256.self, salt: Data(), sharedInfo: handoffInfo, outputByteCount: 32
    )
    return SymmetricKey(data: try openGCM(ciphertextAndTag: ct, iv: iv, key: key))
  }

  private static func decrypt(_ stored: StoredEntry, with key: SymmetricKey) throws -> Entry {
    guard let ct = Data(base64Encoded: stored.ciphertext), let iv = Data(base64Encoded: stored.iv), ct.count > 16
    else { throw VaultError("voce illeggibile") }
    let secret = try JSONDecoder().decode(Secret.self, from: openGCM(ciphertextAndTag: ct, iv: iv, key: key))
    return Entry(
      name: secret.name, url: secret.url, username: secret.username,
      password: secret.password, group: secret.group ?? ""
    )
  }

  /// WebCrypto's AES-GCM output is the ciphertext followed by the 16-byte tag.
  private static func openGCM(ciphertextAndTag: Data, iv: Data, key: SymmetricKey) throws -> Data {
    let box = try AES.GCM.SealedBox(
      nonce: AES.GCM.Nonce(data: iv),
      ciphertext: ciphertextAndTag.dropLast(16),
      tag: ciphertextAndTag.suffix(16)
    )
    return try AES.GCM.open(box, using: key)
  }

  private static func backupToken() throws -> String {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: tokenService,
      kSecAttrAccount as String: NSUserName(),
      kSecReturnData as String: true
    ]
    var result: AnyObject?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8)
    else { throw VaultError("token di backup assente nel Portachiavi (\(status))") }
    return token
  }
}

// MARK: - Wire formats

private struct Backup: Decodable { let vaults: [StoredVault] }

struct StoredVault: Decodable, Sendable {
  let keys: [StoredKey]
  let entries: [StoredEntry]
}

struct StoredKey: Decodable, Sendable {
  let credentialId: String
  let prfSalt: String
  let wrappedKey: String
  let iv: String
}

struct StoredEntry: Decodable, Sendable {
  let ciphertext: String
  let iv: String
}

private struct Secret: Decodable {
  let name: String
  let url: String
  let username: String
  let password: String
  // Entries saved before groups existed have none.
  let group: String?
}

struct VaultError: Error {
  let reason: String
  init(_ reason: String) { self.reason = reason }
}

private extension Data {
  var base64URL: String {
    base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  init?(base64URL text: String) {
    var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    self.init(base64Encoded: base64)
  }
}

private extension String {
  /// The vault stores standard base64; URLs carry base64url.
  var base64ToURL: String {
    replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }
}
