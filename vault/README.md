# Maccy + the hub's password vault

A personal fork of [Maccy](https://github.com/p0deje/Maccy) that also searches
the owner's password vault on stuff.zhango.it.

- Type at least two letters in Maccy: matching vault entries appear below the
  history: 🔑 the password, 👤 the username, 🌐 the site. Enter copies it marked as
  concealed, so Maccy and other clipboard managers do not record it.
- While the vault is locked, the row "Cerca … nelle password" opens the hub's
  `/vault/unlock` page in a system browser sheet: confirm with the passkey
  (Touch ID). The vault key comes back encrypted to a one-time key, lives only
  in memory and is forgotten after 5 minutes without use.
- Entries are downloaded with the hub's backup token, read from the login
  keychain item `stuff-vault-backup` (created by the hub's
  `scripts/vault-backup/install.sh`).

Build and install (no Apple developer account): signed with the self-signed
"Maccy Local Signing" identity when the login keychain has it, so macOS keeps
the app's permissions across builds; ad-hoc otherwise.

```sh
vault/build.sh   # installs ~/Applications/Maccy.app
```

Differences from upstream: `Maccy/PasswordVault.swift`, hooks in
`Observables/History.swift`, no App Sandbox, Sparkle updates off (this build
must never update itself to the official Maccy). After each rebuild macOS asks
again for the keychain item: choose "Always Allow".

To update from upstream: `git fetch upstream && git rebase upstream/master`.
