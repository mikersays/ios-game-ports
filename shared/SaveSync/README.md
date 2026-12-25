# Save sync

This folder keeps the saves of a game the same on your iPhone and your iPad
through iCloud. Every game in this repository compiles `Sources/` into its app.

[The design](../../knowledge/save-sync/design.md) explains the rules and the
reasons for them.

## Turn it on

You need a paid Apple Developer membership, because a free Apple Account cannot
use iCloud. Without this step, the apps build as before and show no sync status.

1. Save your team ID: `scripts/configure.sh <team ID>`
2. Turn on the sync for all games: `scripts/configure.sh --save-sync on`
3. Sign in to your team in **Xcode > Settings > Accounts**. Xcode registers the
   iCloud container during the build.
4. Build and install the game on both devices with the shared scripts.

Both devices must use the same Apple Account, and iCloud Drive must be on.

## What you see

- **At launch:** the app looks for newer saves for up to 12 seconds. To start at
  once, tap **Play without waiting**.
- **On the title screen:** the status is at the top. Tap it to check now or to
  restore a backup.
- **Newer saves on the other device:** the app loads them at launch. If the game
  already runs, the app asks you on the title screen.
- **Progress on both devices:** the app asks which saves to keep. The others
  become a backup. Each device keeps its newest 10 backups.

Save in the game before you change devices. The app uploads a save about four
seconds after the game writes it, and also when you leave the app.

## Files

| Path | Purpose |
| --- | --- |
| `Sources/SyncEngine.swift` | Decides which set is newest, and replaces the local set |
| `Sources/SaveSet.swift` | One set of saves, its version counts, and its file format |
| `Sources/SaveFolder.swift` | The rules of a game, and access to its save files |
| `Sources/ICloudStore.swift` | The iCloud container |
| `Sources/SaveSync.swift` | The status, the questions, and the timing in the app |
| `SaveSync.entitlements` | The iCloud entitlements. Signing uses them only if the sync is on. |

## Test

Run the tests with two simulated devices on the Mac. They take a few seconds:

```bash
cd shared/SaveSync && swift test
```

In the Simulator, a folder on the Mac can stand in for iCloud. Set
`SAVESYNC_FOLDER` to its path when you launch a game that you built with
`SAVE_SYNC=YES`. To act as a second device, delete the app and install it again.
`UITests/SaveSyncUITests.swift` taps the answers. Its comments explain the
settings.
