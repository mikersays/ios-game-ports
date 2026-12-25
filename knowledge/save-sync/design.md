---
type: Architecture
title: Design of the save sync
description: How the shared code syncs saves through iCloud, which files each game syncs, how it decides which set is newest, and how it protects progress.
tags: [ios, icloud, saves, sync]
status: draft
generated:
  by: "claude-code/opus-5.6"
  at: "2026-12-25T18:45:00Z"
sources:
  - id: engine
    resource: ../../shared/SaveSync/Sources/SyncEngine.swift
    title: SyncEngine.swift
  - id: app
    resource: ../../shared/SaveSync/Sources/SaveSync.swift
    title: SaveSync.swift
  - id: store
    resource: ../../shared/SaveSync/Sources/ICloudStore.swift
    title: ICloudStore.swift
  - id: omori
    resource: ../../games/omori/App/Sources/SaveRules+Omori.swift
    title: SaveRules+Omori.swift
  - id: undertale
    resource: ../../games/undertale/App/Sources/SaveRules+Undertale.swift
    title: SaveRules+Undertale.swift
  - id: tests
    resource: ../../shared/SaveSync/Tests/SyncEngineTests.swift
    title: SyncEngineTests.swift
---

# One set, one file per device

A set is all save files of a game at one moment. The files depend on each other,
so the sync never handles them separately. Each device writes only its own file
in the store, `<random device ID>.saveset`, which holds a whole set and a
checksum. Two devices never write the same file, so iCloud creates no conflict
copies and never selects a winner.[^engine]

| Game | Syncs | Stays on the device |
| --- | --- | --- |
| OMORI[^omori] | `save/*.rpgsave`, `save/TITLEDATA`, `data/OMORI/CUTSCENE.json` | `config.rpgsave` (options), `nwcompat.json` (button layout and achievements), `.bak` files, cheat backups |
| Undertale[^undertale] | All of `save/` | `config.ini`, `options.ini` |

- `global.rpgsave` lists the slots of OMORI, and `TITLEDATA` selects its title
  screen.
- OMORI writes `CUTSCENE.json`, the list of cutscenes that the player can skip,
  also without a save. It is a *companion*: it travels with a set, but its change
  alone is not progress.
- Starting Undertale writes no save file, so a launch never counts as a change.

# Why iCloud Documents

The key-value store holds 1 MB for each app. One OMORI slot has 55 KB in the
opening of the game, and a set has up to six slots. Every device stores its own
set, so two devices need about 660 KB before the saves grow. An Undertale set has
2.3 KB, but one method for all games is simpler.

# Which set is newest

Each set has a version: a count of changes for each device. A set is newer if its
version contains every count of the other one. The sync never compares
clocks.[^engine]

| Situation | Result |
| --- | --- |
| Only one side changed | The other side gets the set. |
| Both sides changed | The player chooses. The answer is a new version, so it also settles the question on the other device. |
| Both sides have equal files | Their histories merge without a question. |
| A new game without a save | It has no version, so any other set replaces it. It is never uploaded. |
| Something outside the game removed all saves | The device starts as a new one and gets the saves back. |
| The running game deleted its saves | This is a normal change. The other device asks before it loses progress. |
| A file is missing, damaged, not downloaded, or from a later format | It is never a deletion. The other sets still count. |

# How a replacement works

1. The code checks that the local files and version did not change since the
   question.
2. It copies every set that loses to `Library/Application Support/SaveSync/backups/`.
3. It writes a journal with the new set, the old set, and the old state.
4. It changes the files one by one, checks the result, and deletes the journal.

If the app ends during step 4, the next launch finishes the copy. If a write
fails, for example on a full disk, the old saves come back. If that fails too, the
game does not start until one of the two succeeds. An independent review on
2026-12-25 found that an earlier version started the game on such a mix.

The game is never running during a replacement. OMORI's page and Undertale's
engine stop first, because both games keep saves in memory.

# Facts that are easy to miss

- The state of the sync is not in device backups. A restored device starts as a
  new one, so that it cannot reuse counts that the store already has.
- The app reads the saves on the main thread. Both games write there, so the copy
  is never torn. Undertale's engine does not write atomically.
- The sync waits until the files are unchanged for two seconds, because one save
  writes several files.
- If the rules of a game change, raise `SaveSet.format`. Otherwise, an older build
  drops the files that it does not know.
- iOS reports only a general device name, such as "iPhone", to apps.

# Known limits

- If a game deletes all its files and iOS ends the app within about four seconds,
  the old saves come back at the next launch.
- OMORI's achievements do not sync, because they share a file with the button
  layout.
- If you install a build without the sync after an interrupted replacement, the
  game starts on the mix. The next build with the sync finishes the copy, and it
  backs up the progress that you made in between.

# Signing

The feature is off by default, because a free Apple Account cannot use iCloud.
`SAVE_SYNC = YES` in the ignored `Signing.local.xcconfig` selects the
entitlements and sets `SaveSyncEnabled` in `Info.plist`. The container is
`iCloud.<bundle ID>`, so no committed file names it. A wildcard profile cannot
grant iCloud, so Xcode must be signed in to create a profile for each bundle ID.

For the tests, see [the README](../../shared/SaveSync/README.md).[^tests]

[^engine]: SyncEngine.swift
[^omori]: SaveRules+Omori.swift
[^undertale]: SaveRules+Undertale.swift
[^tests]: SyncEngineTests.swift
