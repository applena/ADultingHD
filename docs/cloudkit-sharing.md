# CloudKit Household Sharing

End-to-end notes for the CKShare-based household sharing feature — how
it works, how it was set up, and what to do when it breaks.

## What it does

A household owner in ADultingHD taps **Invite Someone** on the Household
screen (Settings → Household & Members, or Manage Household… in the
household switcher). The app creates a
`CKShare` over a root record in the user's private CloudKit container,
then presents Apple's native `UICloudSharingController` sheet. The
owner picks one or more contacts by name/email/phone or sends via
Messages/Mail/AirDrop. Every recipient reviews the invited household before
joining. Existing users see a dedicated invitation page with **Add this
household** and **Merge chores into this household** choices. A first-time
recipient sees the household and inviter, enters a display name, and can
choose an owned home to bring shared chores from before joining, or create a
separate household without accepting the share.

Adding keeps all existing homes separate. Merging copies missing shared
chores from a selected owned home, retaining destination edits and clearing
assignees who are not members of the invited home. Personal chores are skipped,
and stock is not copied for supplies used only by them. The original home
stays available as a backup; membership and completion history are not copied,
and XP is not duplicated. The merge copies supply stock only for supplies used
by shared chores. Those levels are not part of the merge upload, which sends
only chores; they reach the invited household's `SupplyStock` records with its
next change push, like any other shared level. The merge does not move
personal-only levels from the source home, and pushes filter out supplies that
no shared chore uses, so those levels stay off the share.

After joining, recipients can use the household switcher → **Bring chores into
this home…** to merge shared chores from an owned home. This is available
without Pro and without another invitation. Reopening an invitation also
allows merging into a previously joined home. A successful merge is confirmed
on screen; a failed upload keeps both homes intact and can be retried.

A join finishes only after the invited snapshot has loaded and the local
workspace/index have been written successfully. Failed acceptance, loading,
upload, or persistence leaves the invitation available for retry and preserves
the original home. Duplicate deliveries are queued by stable share identity.

Every `Household` row maps to a single custom CKRecordZone. Owned
households live in `privateCloudDatabase`; joined households live in
`sharedCloudDatabase` and carry `ownerUserRecordName` so the zone
ID resolves correctly across app restarts. Records in the zone
(`HouseholdTask`, `TaskCompletion`, `MemberProfile`, `SupplyStock`, `HouseholdRoot`)
sync cross-device via private-zone subscriptions for owners and one shared-
database subscription for joined homes. The supported scene delegate captures
cold-launch `connectionOptions.cloudKitShareMetadata` and warm acceptance
callbacks. App delegate, user-activity and validated HTTPS iCloud URL paths
feed the same inbox. CloudKit resumes after loading, foregrounding, and switches.

Tasks marked **Personal** remain on the user's own devices and are never
shared with household members. Privacy lives on the record: `HouseholdTask.isPersonal`
and `TaskCompletion.isPersonal` (set when the completion is recorded). When a
shared task is made personal, its record and this household's completions of
it are deleted from the zone, so housemates' devices drop them like any
deleted record; the completions are marked personal locally. A personal task
made shared again is pushed as a changed task; its earlier completions stay
personal. Builds before #110 step 5 wrote UUID-only `PersonalTaskTombstone`
records; they stay in old zones, unread.

`HouseholdTask.createdAt` and `scheduledOverrideDate` remain local model fields
and are not uploaded as custom CloudKit fields because the production schema
predates them. Existing local values are preserved when a matching cloud task
is merged; a newly joined device falls back to CloudKit's stable system
`creationDate` for records without local recurrence metadata. Checklist data
keeps its original array wire format for older clients.

Task planning fields migrate additively. New clients prefer the optional
freeform `room` field and `scheduleFrequency` (which includes `No Schedule`),
while continuing to dual-write the legacy `category` and `frequency` fields.
Known legacy categories map to room names, legacy `General` maps to no room,
and unknown legacy category strings remain readable as custom rooms. An
unscheduled task writes `Weekly` only as its legacy frequency fallback; new
clients use `scheduleFrequency` and therefore keep it out of recurring due
calculations. Deploy the `room` and `scheduleFrequency` fields from Development
to Production before shipping a build that writes them. Also deploy
`planningSchemaVersion`, `legacyCategorySnapshot`, and
`legacyFrequencySnapshot`; the snapshots identify later legacy-client edits so
the additive fields cannot shadow a room or schedule change made by an older
build. Deploy the optional `TaskCompletion.oneTimeDueDate` field as well; it
lets completion undo restore a one-time task's prior due date exactly.

The iCloud Documents path uses the same compatibility principle for its
whole-file `tasks.json` sync. New builds also write `task_planning.json`, a
per-household sidecar containing the additive room/schedule values and their
legacy fallbacks. If an older build rewrites `tasks.json` without the additive
keys, a newer build restores unchanged planning values from the sidecar while
still honoring an intentional edit to the legacy category or frequency field.
Older builds ignore the sidecar, so it remains available across mixed-version
device updates.

## Code map

| File | Role |
|---|---|
| `ADultingHD/Storage/CloudKitSync.swift` | `CloudKitSync` singleton: per-household zone+database routing, record push/pull, `createOrFetchShare(for:)` that saves the root + CKShare atomically, and `removeHouseholdCloudData(for:)` for owner revocation or participant leave. `uploadInitialShareSnapshot(...)` validates every required record before invite presentation. `acceptShare(from:)` returns `HouseholdShareInfo` including owner and inviter identity |
| `ADultingHD/Storage/DataStore+CloudSync.swift` | `prepareHouseholdShare()` creates the share and awaits a fail-closed initial snapshot upload before returning `PreparedHouseholdShare` |
| `ADultingHD/Storage/DataStore+Invitations.swift` | `stagePendingOnboardingShare(...)` previews first-launch metadata without accepting it; `acceptPendingOnboardingShare(...)` commits the chosen invite and display name |
| `ADultingHD/Models/Household.swift` | `Household` value type with explicit `.owned` / `.joined(ownerUserRecordName:inviterName:)` ownership. `HouseholdIndex.currentSchemaVersion = 5` |
| `ADultingHD/Views/Household/CloudShareSheet.swift` | Native participant management using `UICloudSharingController` on iOS and `NSSharingService.cloudSharing` on macOS; invite-only read/write access |
| `ADultingHD/Views/Household/HouseholdScreen.swift` | Settings path: "Invite someone" button → presents `CloudShareSheet` |
| `ADultingHD/Views/Welcome/WelcomeView.swift` | Coordinates action-first create and join onboarding. Invite recipients enter their name on page one and can decline into the default house-creation route |
| `ADultingHD/App/AppDelegate.swift` | Implements `userDidAcceptCloudKitShareWith` on iOS and macOS. Enqueues into `IncomingShareInbox` so cold-launch invites aren't lost before SwiftUI's `.task` runs. Also defines `ShareAcceptance.activityType` for the warm-launch `onContinueUserActivity` path |
| `ADultingHD/App/ADultingHDApp.swift` | Drains the deduplicated metadata/URL inbox after load, stages invitations, and resumes sharing |

## Reset and deletion lifecycle

CloudKit zone identity is the sharing boundary. New households use a unique
`Household-<UUID>` zone; `HouseholdZone` is retained only when migrating an
existing pre-multi-household account. The owner must delete the private zone
before the local household row is removed. CloudKit then removes the records,
share, and every participant together. A participant deleting a joined row
leaves the share by deleting its share record in the shared database.

`DataStore.resetAll()` applies that cleanup to every known household before
removing local files. If CloudKit is unavailable while a *confirmed* share
needs revoking, the reset is cancelled so an invited person cannot remain
attached to server data that the owner can no longer manage locally (see
below for what counts as confirmed vs. best-effort). Accounts that reset on
an older build are detected during onboarding invite preparation; their
legacy zone is revoked before a new share is created.

`Household.shareRecordName` wasn't persisted by builds before this cleanup
existed, and `isHouseholdSharingEnabled` is local `UserDefaults` — not synced
via iCloud — so neither reliably proves an owned household was never shared:
the field can be `nil` for a real legacy share, and the flag can be unset on
a second device or after a reinstall even though the household is shared
from elsewhere. `DataStore.householdCloudKitCleanupTargets(from:)` therefore
splits households into two groups instead of guessing from either signal:
- `confirmed` — `shareRecordName` is set, or the household is joined (a
  joined household only exists because it was shared; the participant-leave
  path re-derives the share directly from the zone, not this field). A
  failure to reach CloudKit for a confirmed household blocks the deletion.
- `ambiguous` — every other owned household. Resolved with a best-effort,
  read-only `CloudKitSync.hasCloudZone` check (a zone left without a share
  still holds records): attempted whenever
  CloudKit is reachable (so a legacy or cross-device zone isn't silently
  left stranded when it's possible to check), but skipped rather than
  blocking when it isn't — most owned households were never shared at all,
  so an ordinary offline local deletion must not be held hostage by one that
  almost certainly has nothing to clean up.

A confirmed share still guarantees revocation before local deletion, exactly
as before; only the ambiguous, likely-never-shared case is best-effort.

Removing a household also erases the copies kept outside its folder: its
completions in the global history and in the copies set aside beside it
(`completions.json.pre-split`, `.bootstrap-*`), and, for the household that
migration created, the flat files it came from. `households.json` records the
id in `removedHouseholdIDs`, and a reset records every household. Each of the
user's devices erases those ids' files on its next load, which also covers
iCloud files left behind while iCloud Drive was stalled. A household that is
only missing from the index keeps its files, since a replaced index is
recovered from them ([#99](https://github.com/applena/ADultingHD/issues/99)).
The same load drops the cached zone of every unlisted household; CloudKit
refills that cache if the household comes back.

A reset is cancelled before anything is deleted while iCloud Drive is stalled,
because its synced files could not be erased. Unreadable files preserved as
`*.recovery-*` stay on the device until a reset there.

### Unsent invites and Stop Sharing

When the invite sheet closes without sending, or after Stop Sharing,
`reconcileShareAfterInvite()` pulls once, then checks the share found through
the zone's root record. If nobody besides the owner is in it (pending
invitations count) and it has no public link, the app deletes the whole zone,
resets the household's `CloudSyncState` and zone cache, and only then
clears `shareRecordName`. Local data stays. If CloudKit can't be read or the
deletion fails, the name stays so a later invite sheet, deletion or reset can
clean up.

CloudKit then no longer carries the home's shared records, so before the index
is saved, `saveSharingChangeWhileSerialized` writes its full tasks, history and
supply levels to iCloud Documents (`TaskStore.saveFullCopy`). They replace full
files left from before the home was shared, downloaded or not. **Keep a private
copy** does the same, for the open home or another one. A device that never
received the home's zone or its personal records, or can't read its copy of
them, writes no full files then, so it can't replace another device's list with
a partial one.

Preparing an invite for a household with no `shareRecordName` likewise deletes
a leftover zone that nobody is in before creating the share, so records
deleted while unshared are never uploaded to a new invitee.

## Invite flow (owner side)

```
User taps Invite
  ↓
DataStore.prepareHouseholdShare()
  ├── AppDelegate.registerForRemoteNotifications()
  ├── ckSync.setup()                              ← account status check
  ├── isolateLegacyOnboardingHouseholdWhileSerialized() ← revoke stale reset share
  ├── discardUnsharedZone(of:)                    ← unshared home: drop an empty-share zone
  ├── ckSync.createOrFetchShare(for: target)
  │    ├── ensureOwnedZoneExists(for:)            ← idempotent zone create
  │    └── modifyRecords(saving: [root, share],   ← atomic both-or-nothing
  │                      savePolicy=.allKeys, atomically=true)
  ├── recordShareWhileSerialized(share, target.id)
  ├── UserDefaults[householdSharingEnabled] = true
  ├── ckSync.setupSubscriptions(for: target)
  ├── ckSync.uploadInitialShareSnapshot(...)       ← awaited, every record checked
  └── returns PreparedHouseholdShare
  ↓
CloudShareSheet wraps UICloudSharingController
  ↓
User picks recipient → OS sends invite via Messages/Mail/AirDrop
```

## Accept flow (recipient side)

```
Recipient taps icloud.com/share/... link
  ↓
iOS cloud-share service decodes metadata
  ↓
Looks up container → App ID mapping in Apple's routing DB
  ├── App installed + routing registered → open app, deliver via
  │   scene connectionOptions.cloudKitShareMetadata (cold-launch)
  │   or windowScene.userDidAcceptCloudKitShareWith (warm-launch)
  └── Otherwise → "Get the latest app from the App Store"
     (see App Store Connect Gate section below)
  ↓
IncomingShareInbox.enqueue(metadata)             ← cold-launch buffer
  └── ADultingHDApp.task drains after DataStore.load()
OR
onContinueUserActivity(ShareAcceptance.activityType)
  ↓
ADultingHDApp.handleIncomingHouseholdShare(metadata)
  ├── Existing user → stageHouseholdInvitation → review Add / Merge → explicit acceptance
  └── First launch → DataStore.stagePendingOnboardingShare(metadata)
       ├── Welcome shows household + inviter and asks for display name
       ├── "Create my own household instead" clears the staged metadata
       │    and starts the default create-a-household onboarding
       └── Join → acceptPendingOnboardingShare(id:displayName:)
            ├── ckSync.acceptShare(from:) → HouseholdShareInfo
            ├── replace only a revalidated pristine bootstrap, otherwise preserve it
            ├── activate the stable joined-zone row
            ├── setup subscriptions and pull that exact household
            └── save the entered profile name and clear the matching staged invite
```

## Sync model

- **Push only what changed.** `CloudSyncState.baseline`
  (`households/<id>/cloud_state.json`, local only) is the only record of what
  the zone holds: a SHA-256 fingerprint per task covering only the fields
  `HouseholdTask.toCKRecord` writes (excluding local-only fields such as
  `createdAt`, `scheduledOverrideDate`, `templateID`, and `createdBy`), sent
  completion ids, supply levels, and a profile fingerprint. It changes when a
  push lands, a pull is recorded, or the initial share snapshot is recorded.
  Each save gives `HouseholdSyncCoordinator` the household's latest snapshot
  and queues one push; pushes run in order outside the workspace lock. When a
  push starts, it compares the latest snapshot with the baseline and sends the
  difference: changed tasks, new completions (one batched request), the
  profile, supply stock, and the deletions queued before that snapshot. Only
  the records that landed are added to the baseline, so a failure changes
  nothing and the next save or pull sends just what is still missing.
  Resetting or removing a household drops its queued pushes, and one already
  running records nothing. Until a baseline exists (for example, on the first
  launch after upgrading from a build without one), saves hold task,
  completion, profile, and supply-stock pushes until the first pull records a
  baseline; pending deletions still run, and `forgetMirror(of:)` clears the
  stored baseline while marking `pendingFullPush` so a restored backup still
  uploads in full.
- **Delta pulls.** A pull fetches only what changed in the zone since the
  last pull (`recordZoneChanges` with a server change token), applies it to
  `CloudKitZoneCache`, and merges the whole cached zone. The cache and token
  live per zone in Application Support (`ADultingHD/CloudKitZones/`, never iCloud)
  and hold only the app's record types. Each file is an LZFSE-compressed
  property list; files from earlier builds, which were uncompressed, still
  load, and a file that can't be decoded starts a full fetch.
  With no token, a lost cache, or an expired token, the zone is fetched in
  full and replaces the cache. A pull with no remote changes transfers no
  records. Reading and writing the cache, and decoding its records into the
  pulled payload, grow with the zone, so they run off the main actor; a zone
  removed while it is being read or written stays removed. The cache mirrors the server, not this device's merge, so it can be
  saved as soon as it is fetched: a failed local save just merges again next
  time.
- **Pulls don't write back, but send unsent edits first.** Once a household has
  a confirmed baseline, a pull enqueues any changes that differ from it and
  waits for queued pushes before reading the zone. On the first pull without a
  baseline (for example after upgrading), content pushes are held until the pull
  fetches and records the zone baseline, after which any held local edits are
  uploaded. Tasks and shareable supplies still unsent locally (for
  example, after a failed push) keep their local copy in `CloudMerge`, are not
  marked as synced by `recordPull` (which records the fetched zone values so
  reverting back to an older value still uploads), and keep
  that household's `cloudSyncProblems` entry `.unsentChanges` until they
  land. A pull saves only tasks,
  completions, supply stock, and the household index; it never rewrites
  `profile.json` and never re-uploads pulled records.
- **Taps don't wait for a pull's download**, except for the last-resort fetch
  described below. `pullFromCloudKit()` takes the workspace lock twice, and
  uses the network in between without it:
  1. With the lock: check that the active home is shared, and queue a push of
     its unsent changes.
  2. Without the lock: wait for queued pushes, then fetch the zone. Chores can
     be completed, edited or deleted, and homes switched, meanwhile.
  3. With the lock again: merge and save. If the active home was switched,
     stopped being shared or moved to another zone, the result is dropped,
     including a failed fetch's error.

  A change uploaded during step 2 may be missing from what was fetched, and no
  longer counts as unsent, so merging would undo it. The pull therefore starts
  over if the home's `HouseholdSyncCoordinator.revision(of:)` changed since the
  fetch began (a push or deletion landed, or another operation recorded the
  zone), or if a push of that home is still queued or running. A dropped fetch
  loses nothing: the zone cache already holds it, so the next fetch transfers
  only newer changes. After three outdated fetches in a row, one more holds the
  lock throughout, so a pull always ends; a tap waits for that one. Joining a
  home, preparing or cleaning up a share, and deleting a home still hold the
  lock during their network work.
- **Other shared homes retry on resume.** After the active home pulls,
  `resumeHouseholdSharing` reads each other shared home's saved tasks and
  supplies and queues one push for any with unsent work, so a failed upload
  doesn't wait for that home to be active again. Sync problems are kept per
  household, so one home's pull never clears another's warning.
- **One merge.** Every read of a zone into local tasks and supplies goes through
  `CloudMerge.apply`, with its input built by `DataStore.cloudMergeInput`: pulls,
  accepting an invitation again, and bringing chores into a joined home. Each
  waits for queued pushes first, and keeps unsent edits and unconfirmed
  deletions. Inviting someone else to an already shared home pulls first, then
  uploads only the chores, completions and supplies the zone lacks.
- **Deletions.** Deleting a task or undoing a completion adds its id to the
  household's `CloudSyncState.pendingDeletions`, and drops the record from the
  baseline and the latest snapshot; the push of the save that follows deletes
  the record. Each pull records the zone's task and completion ids in
  `seenRecordIDs`; an id seen before and missing now was deleted by someone
  and is removed locally. `CloudSyncState` is per device and stored only
  locally (`households/<id>/cloud_state.json`), never in the synced index. Older builds still re-upload what they hold,
  so every member needs a build with this change for deletes to stick.
- **One channel per task.** A cloud-backed household's shared tasks reach the
  user's other devices through CloudKit only (the owner's other devices pull
  the zone from the private database). Its iCloud Documents copy holds only
  its personal tasks, in `private_tasks.json` and `private_task_planning.json`
  (`TaskMirror`), so a whole-file iCloud reload can't undo a CloudKit pull.
  Shared tasks load from the local copy alone; personal ones from whichever of
  the local copy and the private iCloud copy is newer, and a personal copy
  wins over a local shared copy of the same task (it was made personal on
  another device). The partial copy has its own name so a device that still
  treats the household as unshared never loads it as the whole list.
  Completion history follows the same rule: each household keeps its own
  `households/<id>/completions.json`, and a cloud-backed one mirrors only its
  personal completions (`private_completions.json`; everything in it loads as
  personal). Supply stock follows the same rule too: local
  `households/<id>/supply_stock.json` holds the full map, while a cloud-backed
  household mirrors only supplies not referenced by any shared task to
  `private_supply_stock.json`. On upgrade before `private_supply_stock.json`
  exists, a cloud-backed load falls back once to legacy iCloud
  `supply_stock.json` for personal supplies and any shared supply missing
  locally (preserving existing local shared-supply values) until the private
  copy is written. Once `private_supply_stock.json` exists, shared-task
  supplies load from the local copy alone (synced via CloudKit), and
  personal-only supplies load from whichever of local and
  `private_supply_stock.json` is newer. The profile is still mirrored whole,
  newest copy wins. A save that
  changes nothing locally never replaces a newer iCloud copy, so switching
  households or joining can't roll back XP earned on another device; one that
  changes something [loads the newer copy first](#loading-before-a-change). The
  exception is `private_supply_stock.json`. A local task edit that changes
  which supplies are shared first takes the personal levels from a newer copy,
  then rewrites it. A backup restore replaces it. A CloudKit pull does neither.
- **Personal tasks across the user's devices.** Making a shared task personal
  on device A deletes it from the zone and writes it to the `private_*` iCloud
  files. Device B (same Apple ID) loads those before it merges a pull, so the
  task and its completions stay there as personal. If the files arrive after
  the pull, B removes the task as deleted; its save changes its local files but
  not its personal records, so it leaves A's newer `private_*` files alone (and
  keeps its local files' old dates), and B's next load takes the task and its
  completions back from them.
  A `.privateOnly` save mirrors only when its personal records changed or the
  iCloud copy is not newer.
- **Migration from id sets.** Builds before #110 step 5 kept privacy in
  `Household.personalTaskIDs`, `cloudPersonalTaskIDs`,
  `pendingPersonalTaskReleases` and `HouseholdIndex.orphanedPersonalTaskIDs`.
  They are still decoded; the first load marks those tasks' completions
  personal, saves them, and drops the sets from `households.json`. Every
  device and household member needs this build.
- **Members.** The zone cache keeps the household's `CKShare`. A member
  whose `MemberProfile` was written by someone no longer accepted in the share
  is a former member (`Household.formerMemberIDs`). Former members leave the
  assignee pickers and weekly leaderboards, keep their history and all-time
  rank, and the owner's device unassigns their chores. If any accepted
  participant's identity is unknown, membership is left unchanged.
- **Lost access.** When a joined household's zone is gone or refuses this
  user (`zoneNotFound`, `userDeletedZone`, `unknownItem`, `permissionFailure`),
  `CloudSyncProblemRow` says so and offers "Keep a private copy"
  (`Household.detachFromCloud`: owned, new zone, private tasks kept) or
  "Remove".
- **Status.** `DataStore.cloudSyncProblem` explains when a shared home isn't
  syncing (iCloud unavailable, failed push or pull); `CloudSyncProblemRow`
  shows it with Retry.
- **Supply stock** is shared per supply (`SupplyStock` records). A change
  sends only that supply; a pull takes the zone's levels except for supplies
  whose local level is still unsent (for example, after a failed push), which
  keep their local value until they land.
- **Active household is per device**, stored in a local-only
  `device_state.json`, so switching homes on one device doesn't switch others.

### Loading before a change

Every save writes whole files from memory. Opening the app schedules a reload,
but the user can act before it runs, so each user action first checks whether
another device has saved something this one hasn't loaded
(`DataStore.withCurrentWorkspace`). `TaskStore` remembers the modification date
of each iCloud file when it reads or writes it, and compares the index, the
profile, every home's history, and the open home's tasks, planning and supplies.
If a date differs, the workspace reloads under the same lock and the action
runs on the result. Otherwise the check costs a few `stat` calls.

- Work that waits on the network (pulls, joining, deleting a home, inviting)
  checks again before it saves.
- A missing file is no change, and each copy asks for one reload only.
- If a file loaded earlier can't be read now (not downloaded, or damaged), the
  reload is skipped rather than treating it as empty or falling back to an
  older local copy. A newer copy the action then has to replace is kept beside
  it as `.recovery-<id>`. Once the unreadable file is
  [held](#files-this-device-hasnt-read), reloading is safe again.
- Nothing is checked while iCloud Drive is stalled.
- Saving an edit form applies only the fields changed in it
  (`HouseholdTask.applyingEdit`), so a completion, undo or other edit that
  arrived while it was open stays. The schedule counts as one field.

This works only for copies that have reached this device. Edits made on two
devices that were both offline still resolve to the newest file.

### iCloud Documents recovery

On a clean install, the app skips legacy migration and waits up to eight
seconds for an undownloaded index, profile, and the open home's tasks and
supplies. An empty container adds no wait. The loading screen says **Looking for
your data in iCloud…** and offers **Start fresh (local only)** to enter
setup sooner. iCloud recovery continues, and the app switches to the
existing household when its index arrives. With iCloud configured, a new
bootstrap or a migration from real flat files sets `.cloud-reconciliation-pending`
before writing defaults. Until reconciliation, saves of the index, profile
and global history stay local across relaunches. Joining a household pauses
before share acceptance so the user can retry after reconciliation.

A valid downloaded index wins even if older. After the initial metadata
scan, the store can mirror the local files if it finds no remote index or
placeholder. Importing a backup waits for this too, since the synced index
would replace the home imported into.

#### Files this device hasn't read

A save never writes over an iCloud copy this device hasn't read: one that isn't
downloaded, one that can't be read, or any while iCloud Drive is stalled. It
saves locally and records a hold, `.cloud-pending/<path>` in the app's local
folder, before the local write. The hold survives a relaunch and keeps what this
device had before its first such save. The first load that can read iCloud's
copy joins the two (`UnreadCloudMerge`), writes both and ends the hold:

- **Tasks, supplies, history and the index** keep everything in iCloud's copy and
  add what was added here. If this device already had the file, its edits and
  deletions apply too. Something it had that is now missing from iCloud counts
  as deleted elsewhere only if this device had read it from iCloud; after a
  relaunch without the file it can't tell, and keeps it.
- **The profile** from iCloud replaces one made up on a new device, which is kept
  as `profile.json.bootstrap-<id>`. XP earned on the stand-in isn't added; its
  chores and completions become the user's. A real profile replaced on another
  device is kept the same way, but its chores and completions stay its own. If
  both sides changed the same user's profile, the one with more XP wins.
- **A damaged copy** is kept as `.recovery-<id>` and this device's copy is used.
- **Shared homes** hold and join only their `private_*.json` records, with one
  exception: until `private_supply_stock.json` exists, supply levels join with
  the older `supply_stock.json`. The result goes to the private file, which
  gets personal supplies only.

Until the user's own profile arrives, the stand-in isn't added to existing homes
or sent to CloudKit, and joining a home waits. A home whose files are still
missing can't be shared and doesn't count as an unused first home. A restored
backup or Reset All Data replaces unread copies and removes their holds.
A restore still waits while any home's history is downloading. A home with no
local history file yet has its own rule: its completions stay in the global file
until the download, and those added meanwhile are also kept in
`device_state.json` until the home's own file has been saved with them.

The join writes iCloud first, so a failure leaves the hold and this device's
copy as they were and the next load starts over. A profile that iCloud hasn't
even listed yet can't be told from one that doesn't exist; the signed check
below covers that order of arrival.

When iCloud Drive stalls, `CloudPathProbe` limits the first folder probe
to two seconds. The app uses local copies until the folder responds, then
reloads. Loads prefer the newest valid copy and preserve unreadable bytes
before overwriting them. `ICloudMonitor` requests missing downloads after the
initial scan and on every later change, debounces changes and defers reloads
past recent local writes so a simultaneous remote edit still gets picked up.
See [StorageRecoveryTests](../ADultingHDTests/StorageRecoveryTests.swift),
[UnreadCloudFilesTests](../ADultingHDTests/UnreadCloudFilesTests.swift)
and [CloudPathProbeTests](../ADultingHDTests/CloudPathProbeTests.swift).

#### Signed fresh-install check ([#99](https://github.com/applena/ADultingHD/issues/99))

Use two physical devices with the same disposable Apple ID, iCloud Drive
enabled and the same signed, debuggable build with CloudDocuments. This
tests same-account files independently of CKShare. Never use personal
data or the app's reset command, which also deletes synced data.

1. On A, use a Pro test entitlement to create two unshared homes with
   distinct tasks, completions and stock. Wait for upload. Save an offline
   copy and record household IDs, active ID, profile ID, XP and per-home
   counts. Compare local and iCloud `Documents/ADultingHD/households.json`
   before launching B.
2. Use a clean install on B with no local files or migration preferences.
   Throttle B's network to keep the index pending beyond the eight-second
   wait. Check that B shows **Looking for your data in iCloud…**, explains
   that the app will switch to an existing household, and offers **Start
   fresh (local only)**. Tap it and confirm setup opens while the index is
   still pending. Use auto-continuing Xcode breakpoints to log the first
   `loadHouseholdIndex()` result during migration, download status or
   `.households.json.icloud`, marker state and each `mirrorToCloud`
   destination. Capture the initial gather and any download requests in
   Console. Avoid opening pending files.
3. Quit and relaunch B while the index is pending, without completing
   setup or editing anything. Restore connectivity, wait for reload and
   relaunch both apps. Compare both devices with A's baseline before
   switching homes to inspect each workspace. On each device, break in
   `TaskStore.loadValid` when `cloud` points to the downloaded index.
   Inspect `NSFileVersion.unresolvedConflictVersionsOfItem(at: cloud!)`
   and preserve any versions for diagnosis.
4. Repeat with a clean install on B, leaving the wait screen alone.
   Cover both automatic paths by letting the index arrive during the wait
   and by keeping it pending through the timeout. In the first case,
   verify automatic adoption. In the second, verify that setup opens and
   the later download still restores the existing homes.
5. As a control, use a separate empty test account. Time first launch
   to usable setup and verify it proceeds without the iCloud wait screen
   when there is no pending index.

Record a redacted timeline in #99 with build, OS versions, network
conditions, first read, writes, before/after index contents, conflict
counts, control timing and verdict. Hold release for premature default
writes, missing or replaced data, unresolved conflicts, a pending wait
without the escape option, or a control that stalls beyond a few seconds. A pass
requires observed delayed delivery and intact data on both devices.
If the index was already downloaded or evidence is missing, record
**inconclusive** and repeat. Temporary-directory tests cannot establish
iCloud delivery order or version conflicts.

### Legacy task fields

Task records still carry `planningSchemaVersion` and the pre-#54 `category` / `frequency` fields so older builds can read them. They can be dropped once every build older than the first one containing #54 has expired (see `HouseholdTask+LegacyCategory.swift` and #124). Never drop the decode fallbacks.

## Setup prerequisites

These are one-time configuration steps. `CloudKitSync.runtimeSupportsCloudKit`
keeps unsigned and test builds away from `CKContainer(identifier:)`, which traps
when the container entitlement is missing from the signed profile.

### 1. Apple Developer portal

- Navigate to **Identifiers → App IDs → ADultingHD (net.shadowpuppet.ADultingHD)**
  under team **TYQ32QCF6K (ShadowPuppet, LLC)**
- iCloud capability enabled with **Include CloudKit support** checked
- Container `iCloud.net.shadowpuppet.ADultingHD` assigned
- Push Notifications capability (required for CloudKit silent pushes)
- App Groups capability with `group.net.shadowpuppet.ADultingHD`
- A second App ID, **net.shadowpuppet.ADultingHD.widget**, for the iOS
  widget extension, with App Groups enabled and the same group assigned.
  Without it, export cannot provision the embedded widget and the iOS
  upload fails.

### 2. CloudKit Console

- Schema deployed to Development (auto-creates on first debug-build
  record push, or imported via CKML — see `/tmp/adulting-schema.ckdb`
  backup or re-export from the Console)
- Schema deployed to **Production** — TestFlight + App Store both use
  Production. Every time the schema changes in Dev (new record type,
  new field, new index) you must **Deploy Schema Changes…** to push
  to Production before shipping a TestFlight build that relies on it
- `cloudkit.share` system type must exist in both environments — it
  auto-creates when the first CKShare is saved in Development. Always
  re-deploy Dev → Production after first local share creation
- Team selector gotcha: the CloudKit Console defaults to team
  `H67CLQW4PB` (personal team) but the container lives under
  `TYQ32QCF6K`. Switch via the Account Menu

#### Production schema inventory

Deploy the complete Development schema rather than selecting only the field
named by the first server error. CloudKit stops validating a rejected record
at an invalid field, so fixing fields one at a time only reveals the next
missing field on the following attempt.

| Record type | Custom fields and CloudKit types |
|---|---|
| `HouseholdTask` | `name` String; `taskDescription` String; `room` String; `category` String; `scheduleFrequency` String; `frequency` String; `planningSchemaVersion` Int64; `legacyCategorySnapshot` String; `legacyFrequencySnapshot` String; `estimatedMinutes` Int64; `difficulty` Int64; `supplies` String List; `isActive` Int64; `lastCompleted` Date/Time; `defaultAssigneeId` String; `isPersonal` Int64; `scheduledWeekdays` Int64 List; `scheduledDayOfMonth` Int64; `scheduledMonth` Int64; `checklist` Bytes |
| `TaskCompletion` | `taskId` String; `taskName` String; `completedAt` Date/Time; `xpEarned` Int64; `streakBonus` Int64; `notes` String; `profileId` String; `oneTimeDueDate` Date/Time; `periodBonuses` Bytes (JSON `{period: xp}`) |
| `MemberProfile` | `name` String; `avatar` String; `totalXP` Int64; `coins` Int64; `currentStreak` Int64; `longestStreak` Int64; `totalTasksCompleted` Int64; `joinDate` Date/Time; `lastActiveDate` Date/Time; `unlockedAchievements` String List; `avatarState` Bytes |
| `HouseholdRoot` | `title` String |
| `SupplyStock` | `supply` String; `stock` String (`SupplyStock` raw value). One record per supply, named `supply-<sha256 of the name>` |
| `PersonalTaskTombstone` | `taskId` String. No longer written or read (#110); kept in the schema because records may remain in old zones |

`HouseholdTask`, `MemberProfile`, `PersonalTaskTombstone`, `SupplyStock`, and
`TaskCompletion` each have a **QUERYABLE** index on system `recordName` (`___recordID`) in
Production. The app no longer runs record queries (pulls and joins use
zone-change fetches, and personal-task cleanup deletes by id); the indexes stay
deployed for older builds, where a missing one causes “Type is not marked
indexable.” The first four were
verified deployed on September 5, 2026. `SupplyStock` (type, fields and index)
and `TaskCompletion.periodBonuses` were deployed to Production on December 4, 2026.

The system-created `cloudkit.share` record type must also exist in both
environments. Deploy all pending record types, fields, indexes, and security
role changes together. Do not reset either environment or manually delete
Production records while repairing a schema mismatch.

### 3. Entitlements

In `ADultingHD/App/ADultingHD.entitlements` (and mirrored in `project.yml`
so xcodegen writes them consistently):

```xml
<key>com.apple.developer.icloud-container-identifiers</key>
<array><string>iCloud.net.shadowpuppet.ADultingHD</string></array>
<key>com.apple.developer.icloud-services</key>
<array>
    <string>CloudDocuments</string>
    <string>CloudKit</string>
</array>
<key>aps-environment</key>
<string>development</string>   <!-- flipped to production by deploy.sh re-sign -->
```

## deploy.sh re-sign dance (iOS) {#deploysh-re-sign-dance-ios}

macOS follows the same unsigned-archive → seed → authenticated export →
verify path (`build_platform` in `deploy.sh`), using the macOS spellings
`com.apple.application-identifier` and `com.apple.developer.aps-environment`.
Both platforms are exported and verified before either is uploaded.

### Why it exists

Our App Store Connect API key has Upload-only scope. That means
`xcodebuild archive -allowProvisioningUpdates` fails with "Authentication
failed" when it tries to register new capabilities (documented in the
sister skill `xcodebuild-appgroup-provisioning-auth-failure`). The
workaround is to archive **unsigned** with `CODE_SIGNING_ALLOWED=NO`
and sign during `xcodebuild -exportArchive`.

But that workaround has its own gotcha: `-exportArchive` rebuilds the
entitlements dict from scratch using only the profile's team identifier,
dropping every capability entitlement from `ADultingHD.entitlements`.
The resulting binary has the CloudKit profile embedded but claims no
CloudKit entitlements, so `CKContainer(identifier:)` traps at runtime
as if the entitlement wasn't granted.

### The fix in `deploy.sh`

Earlier revisions of this script re-signed the *exported IPA* after the
fact, using a hardcoded local `Apple Distribution: ShadowPuppet, LLC
(TYQ32QCF6K)` identity. That broke the day a release machine had
authenticated-export access (via the App Store Connect API key) but not
the Distribution private key itself — export succeeded, the post-export
`codesign` step failed with "no identity found", and there was no safe
fallback (uploading the un-re-signed IPA ships a binary with only
minimal entitlements). See issue #28.

The script now seeds entitlements into the **archive**, before export,
instead of re-signing the exported IPA after:

1. `xcodebuild archive` produces the unsigned `.xcarchive` as before.
2. `deploy.sh` locates a local codesigning identity — preferring "Apple
   Development", falling back to "Apple Distribution" if present, or
   `DEPLOY_SEED_SIGN_IDENTITY` from `.env` if set. When the keychain has no
   identity (as on an ephemeral GitHub-hosted runner), it uses an ad-hoc
   signature. The seed signature never becomes the distributed signature.
3. It writes a **production iOS entitlements plist** (built from
   `$TEAM_ID` in `.env`, not hardcoded — see the heredoc in `deploy.sh`)
   and `codesign`s the archive's `.app` bundle in place with it. The
   values are deliberately literal/non-wildcarded because the profile's
   raw grants contain wildcards and dev-only keys that App Store Connect
   validation rejects: `icloud-services=*`,
   `ubiquity-kvstore-identifier=TEAMID.*`,
   `icloud-container-development-container-identifiers`.
4. `xcodebuild -exportArchive` runs as before, authenticated via the
   App Store Connect API key. Because the archive now carries concrete
   entitlement values instead of nothing, the Distribution-signed export
   carries them through too.
5. `deploy.sh` unpacks the **exported IPA or pkg** and verifies, before upload:
   - `codesign -dvvv` shows `Authority=Apple Distribution: …` and
     `TeamIdentifier=$TEAM_ID` (the export step, not the seed step,
     determines the final signing authority)
   - `codesign -d --entitlements :-` carries every key from the seed
     plist with its seeded value (only the `keychain-access-groups`
     wildcard may be rewritten by export)
   - Any failed check `exit 1`s before the upload step runs

The macOS seed plist is derived from `ADultingHD/App/ADultingHD.entitlements`
with `plutil` overrides for the production values, so a capability added there
reaches macOS release builds. **The iOS seed is still a heredoc in
`deploy.sh`: if you change the iOS capabilities, update it too.** It stays
literal because the shared entitlements file carries macOS-only sandbox keys
and App Store Connect validation rejects the wildcard/dev-only values Apple's
own provisioning profile grants (see the cheat sheet below). Verification
always checks against whichever seed was used, so it cannot drift from it.

The iOS app embeds the widget extension (`PlugIns/ADultingHDWidget.appex`).
`deploy.sh` seeds it with `ADultingHDWidget/ADultingHDWidget.entitlements`
plus the production signing keys (`WIDGET_ENTITLEMENTS`) before seeding the app, so the app's
signature seals the seeded extension, and verifies every exported extension
the same way it verifies the app. An app that embeds an extension without an
extension plist, or the reverse, aborts before export.

### Prerequisites

- The App Store Connect API key in `.env`
  (`APPSTORE_API_PRIVATE_KEY_PATH` / `APPSTORE_API_KEY_ID` /
  `APPSTORE_ISSUER_ID`) still needs Upload scope, same as before.
- No Apple signing certificate/key is required on the machine running
  `deploy.sh`. When no local identity exists, an ad-hoc signature seeds the
  entitlements; Apple Distribution signing happens during the authenticated
  `-exportArchive` call.
- Nothing in the seed/verify steps prints private key material or API
  key contents; only the resolved identity's *name* when one is used (a
  certificate common name, not a secret) and codesign/entitlements metadata
  are logged.

### What's been verified by execution vs. inspection only

Build 38 validated steps 1-5 above end-to-end on a real release machine:
unsigned archive → Apple Development seed → authenticated export →
Apple Distribution-signed IPA with full production entitlements → passed
upload. The GitHub Actions adaptation was then validated with **zero local
signing identities**: unsigned build 51 → ad-hoc entitlement seed →
authenticated export → Apple Distribution-signed IPA with the expected
team, production entitlements, and build number. That build was export-only
and was not uploaded during validation.

### The validation error cheat sheet

| Error from App Store Connect upload | Fix |
|---|---|
| `icloud-container-environment` not supported (empty value) | Add `<key>com.apple.developer.icloud-container-environment</key><string>Production</string>` to re-sign entitlements |
| `icloud-services` value `*` not supported | Replace with specific array `[CloudDocuments, CloudKit]` |
| `ubiquity-kvstore-identifier` wildcard `TEAMID.*` not supported | Remove or set specific value |
| `icloud-container-development-container-identifiers` not supported | Remove — it's development-only |
| `application-groups` not granted | Either enable App Groups capability on the App ID, or remove from re-sign entitlements (widget's shared UserDefaults will silently break) |

## App Store Connect submission gate

`icloud.com/share/...` URLs route to installed apps based on a
**container → App ID → App Store app** mapping maintained by Apple's
routing service. Until the app is at least submitted for App Store
review (state: "Waiting for Review", "In Review", or "Ready for Sale"),
recipients tapping a share URL see "Get the latest app from the App
Store" even when they have the TestFlight build installed.

This is not a bug in our code — it's how Apple's share-link routing
works for unreleased apps. To unblock cross-device testing with real
recipients, submit the app for review. It doesn't need to be approved;
just submitted.

TestFlight-internal testers on the owner's device will still be able
to create shares and see the UICloudSharingController sheet correctly.
The block is only on the recipient's "accept" step.

## Testing the sharing flow locally

### Automated tests (one simulator, Development CloudKit)

`ADultingHDTests/CloudKitIntegrationTests.swift` covers the owner side:
zone setup, share creation, idempotency, and recipient-side metadata fetch.
Enable with an env var so CI skips them.
To set the variable in Xcode, use Edit Scheme → Test → Arguments → Environment
Variables. On the command line, `xcodebuild` passes a variable to the test
process only if its name starts with `TEST_RUNNER_`, so use the prefix:

```bash
xcodegen generate
TEST_RUNNER_CLOUDKIT_INTEGRATION_TESTS=1 xcodebuild test \
    -scheme ADultingHD_iOS \
    -destination 'platform=iOS Simulator,name=<installed simulator signed in to iCloud>' \
    -only-testing ADultingHDTests_iOS/CloudKitIntegrationTests
```

All four tests must report Passed. If they report Skipped with "CloudKit
integration tests disabled", the variable did not reach the test process.

`testShareURL_metadataFetchable` is the key regression test — it calls
`CKFetchShareMetadataOperation` with the live share URL, which is exactly
what iOS does when a recipient taps the link. If this test passes in
Development, the schema is correct and the recipient-side routing will work
in Production once the App Store submission gate is cleared.

### Two-simulator cross-account test

The full accept flow — two different Apple IDs, one inviting the other —
cannot be automated in a single process because `CKShare.Metadata` has no
public initializer and `userDidAcceptCloudKitShareWith` is triggered by
Apple's OS-level URL router, not by app code.

The semi-automated script at `scripts/test-sharing.sh` handles the
mechanical parts: it builds a signed app, installs it on two simulators,
monitors Simulator A's logs for the share URL, and fires it at Simulator B
via `xcrun simctl openurl` — which triggers iOS's native "Join Household?"
sheet and then calls `userDidAcceptCloudKitShareWith` in the app.

```bash
./scripts/test-sharing.sh

# Override simulator names if needed:
SIM_A_NAME="iPhone 16 Pro" SIM_B_NAME="iPhone 16" ./scripts/test-sharing.sh
```

See [`docs/test-accounts.md`](test-accounts.md) for one-time setup:
creating two test Apple IDs and signing them into the simulators.

Run this test before any release that touches the sharing flow.

## Verification boundaries

Deterministic unit tests exercise the real invitation transaction and file
store, with injected CloudKit responses for failures and retries. iOS UI tests
exercise an isolated DEBUG-only invitation fixture. Neither proves Apple's live
Messages routing or Production participation across two Apple IDs; those need
the signed two-account acceptance pass above.

## Cross-references

- [`CLAUDE.md`](../CLAUDE.md) — top-level project guide; links here
  from the "CloudKit Sharing" section
- [`README.md`](../README.md) — user-facing project overview
- [`deploy.sh`](../deploy.sh) — the re-sign logic this doc describes
- [`scripts/test-sharing.sh`](../scripts/test-sharing.sh) — two-simulator cross-account test runner
- [`docs/test-accounts.md`](test-accounts.md) — setting up test Apple IDs for the two-simulator test
- `ADultingHDTests/CloudKitIntegrationTests.swift` — automated one-simulator tests

## Completion privacy and test isolation

Completion history is split per household (see the storage section above). The
global `completions.json` keeps only history that belongs to no listed
household. Each completion now carries local `householdId` provenance. New completions use the current
household; records fetched from CloudKit use the receiving zone's local home.
Legacy history is attributed only when its task belongs to exactly one known
home. Ambiguous history stays local. Both normal uploads and initial invitation
snapshots filter by household provenance and leave out personal completions.

Shared task IDs are not a household boundary: catalog chores may have the same
UUID in several homes. Pulls reject completions unrelated to the fetched tasks.
Other members' completions cannot be undone on this device, and personal XP/
streak calculations exclude their activity. Remote member snapshots update
names and avatars even when XP has not increased.

Unsigned tests never initialize CKContainer. `project.yml` generates
`CloudKitSigningExpected` from the signing build setting; the unsigned archive
phase in `deploy.sh` explicitly overrides it because that archive is signed
later. The export gate verifies the final flag and actual CloudKit container
entitlements. macOS additionally checks runtime entitlements with SecTask.
Signed simulator integration tests still require `CLOUDKIT_INTEGRATION_TESTS=1`
in the Xcode scheme, or `TEST_RUNNER_CLOUDKIT_INTEGRATION_TESTS=1` on the
`xcodebuild` command line.

TaskStore defaults to an isolated temporary directory with no system iCloud
when XCTest is loaded. Storage recovery and invitation transaction tests also
inject explicit temporary directories. Destructive storage tests must never use
the user's Documents or iCloud container.

Required device checks: tap a Messages invitation while the recipient app is
terminated and while already running; exercise Add, Merge, cancel, an expired
invite, a network failure and retry, then relaunch both accounts and complete a
shared chore. Simulator tests verify local lifecycle/transaction behavior;
actual Apple invitation routing and Production access require two signed-in
Apple IDs on signed builds.
