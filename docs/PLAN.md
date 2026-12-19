# macstorage: plan

**Status.** M0 is done. M1 (UI/UX design) settled over five review rounds. Versions 0.1.0 to 0.1.2 cover the first implementation of M2–M5. **R1 (cleanup receipts with free-space readings), R2 (caches that grew back) and R3 (reviewed diagnostics export) passed CI on Linux and macOS. R4 (direct Nix roots) is in progress. All four are unreleased.** Checks on a managed (MDM) Mac are still open. Personal project, shared publicly with no support commitment (see "Repository").

## Goal

A native macOS app for developer Macs that answers "where did my disk go?" in more detail than System Settings, which lumps most of it into "System Data" and "Developer". It shows which tool or project owns each item, estimates how much could be removed and explains the risks. It can then clean up, after showing exactly what it will delete.

No LLM or network calls at runtime. All recommendations come from built-in rules.

## Decisions

| Topic | Decision |
|---|---|
| Form | Native SwiftUI window app. No CLI product. Menu-bar extra maybe later. |
| Primary view | Grouped by who owns the space (tool or project), with a folder view as a second tab. |
| Sizes | Each tool's own accounting where it exists. Filesystem numbers made APFS-aware. Always show "on disk" next to "reclaimable". |
| Recommendations | Rule-based, in four tiers (below). Every item shows the reason and the exact command or action. |
| Cleanup | Built in (milestone 5). It always shows a preview that lists every item and command before anything runs. Files go to the Trash, tools clean up through their own commands. Nothing is off-limits beyond what the tiers say. |
| History | Store every scan. Show what grew, how fast, and what keeps coming back. |
| Target | Developer Macs on a current macOS release, including MDM-managed ones. Not the App Store, not sandboxed. Minimum macOS 15. |
| Distribution | GitHub Actions builds the app on a macOS runner and publishes it to GitHub Releases, where it's downloaded from. Signing: option A (self-signed) first, option B (Developer ID + notarization) only if A is blocked. |
| Tools to support first | Docker Desktop, OrbStack, podman machine, colima, Nix, Xcode + simulators, Homebrew, Go, Node (npm/pnpm/yarn/bun/volta), Python (pip/uv), Rust (cargo/rustup), JVM (Gradle/Maven), CocoaPods. |

## Managed Macs and signing

The app is installed by downloading it from GitHub Releases, and it has to work on MDM-managed Macs. Two consequences:

- **Gatekeeper.** A downloaded app is marked as quarantined. macOS opens it normally only if it's signed with an Apple **Developer ID** and **notarized** by Apple, which needs the paid Apple Developer Program ($99/year). Without that, macOS refuses to open it until the quarantine mark is removed, either with "Open Anyway" in System Settings → Privacy & Security, if MDM allows it, or with `xattr -dr com.apple.quarantine <app>` after each download.
- **Full Disk Access.** macOS ties this permission to the app's signature. If CI signs ad hoc, every new version looks like a different app and Full Disk Access has to be granted again. Releases are therefore signed with **the same certificate every time**, stored as a CI secret.

| | A. Free: self-signed | B. Paid: Developer ID + notarization |
|---|---|---|
| Cost | $0 | $99/year Apple Developer Program |
| First launch of each download | One `xattr` command, or "Open Anyway" | Just opens |
| Full Disk Access survives updates | Expected (same certificate). Not yet verified. | Yes |
| Risk on a managed Mac | MDM or a security agent may block apps that aren't notarized | Lowest. An allowlist that only trusts certain developers could still block it. |

Option A comes first. If it's blocked, or the per-update step gets annoying, switch to B. Only the CI signing step changes. If both are blocked, the fallback is building on the Mac itself with Xcode, since a locally built app isn't quarantined.

Other constraints:
- **Full Disk Access may be locked by MDM.** The app still works with reduced coverage: it says which areas it couldn't read (Mail, Messages, Safari, other apps' containers, Time Machine) and doesn't guess. Without Full Disk Access, scanning Desktop, Documents, Downloads or other apps' containers triggers a series of macOS consent prompts, so those areas are skipped until access is granted.
- **No admin rights at runtime.** The app never runs as root. Actions that need admin (for example deleting local Time Machine snapshots) are shown as commands to paste into Terminal.
- **GUI apps don't get the shell's PATH.** Tools installed by Homebrew, Nix, OrbStack, volta, cargo and so on have to be located explicitly. `/usr/bin/git`, `python3`, `pip3` and `xcrun` are stubs that pop up an installer when the Command Line Tools are missing, so the app checks `xcode-select -p` before calling them.

## Architecture

One repository with three layers:

1. **`StorageCore`**, a library of pure logic. It holds the data model (items, owners, tiers), the parsers for each tool's output, the recommendation rules, the size math (combining overlapping numbers), scan comparison and the forecast, cleanup-plan building, and the run record with its receipt text. It has no macOS-only APIs, so it **builds and tests on Linux** against synthetic output fixtures, listed with their source format in `Tests/StorageCoreTests/Fixtures/README.md`.
2. **`StorageMac`**, a macOS-only library. It walks the filesystem with APFS-aware sizing, measures volumes, locates and runs tool commands (fixed argument lists, no shell, timeouts), runs cleanup steps, moves files to the Trash, reads free space, and holds the JSON history store.
3. **`MacStorage`**, the SwiftUI app. All three are targets of one SwiftPM package (`Package.swift`). There's no Xcode project. `scripts/bundle-app.sh` wraps the built executable into `MacStorage.app`.

Data stays local in `~/Library/Application Support/macstorage/`, as JSON written atomically:
- `latest-scan.json`: the last detailed scan.
- `history.json`: scan summaries and a compact copy of each cleanup run.
- `Runs/<id>.json`: each run in full, the authoritative record. A run is journaled here before each step, so a run interrupted by a quit or crash is recovered on the next launch.
- `Receipts/`: each run's plain-text receipt, written from the full record.

The app makes no network requests.

## How sizes are measured

Each item carries two numbers: **on disk** and **reclaimable** (an estimate of what removing it would give back), each exact, a bound (≥ or ≤) or not measured, plus a note when the two disagree.

**Filesystem walk**
- For a walked folder, on disk is the **allocated** size and reclaimable is the **private** size. Allocated counts every block the folder's files use, including blocks shared with APFS clones (worktrees, Xcode, `cp -c`). Private counts only blocks no clone shares (`ATTR_CMNEXT_PRIVATESIZE`, *verified in M0*), so deleting one of two clones isn't counted as freeing both. Logical size isn't used: sparse VM disks look huge by it.
- A hard-linked file counts once within each folder measured.
- A walk that runs out of time or meets unreadable files gives a lower bound (≥), not an exact size.
- The walk doesn't follow symlinks and doesn't leave the volume it starts on. Tool-owned areas such as `/nix/store` and VM disk images aren't walked file by file. Their tool provides the numbers.

**Volume level**
- Each volume is measured on its own. The macOS volumes (System, Preboot, VM, Update) and a separate `/nix` volume report their own used space, not the whole APFS container's. Scans saved by 0.1.0 read the container instead, so those sizes show as not measured.
- Free space is the ordinary available capacity on `/`. Purgeable is "available for important use" minus that.
- The disk bar shows space by owner kind, then "Not attributed yet" (Data volume used minus what owners account for), "Other volumes" and free space, so the gap is visible instead of hidden.
- Local snapshots as their own bucket (`tmutil listlocalsnapshots`, `diskutil apfs listSnapshots`) are **proposed, not built**. Space they hold doesn't appear in any folder, but it isn't yet known how much of it a non-admin app can see.

**What each tool reports.** The table lists expected sources. M0 checked a subset on one unmanaged Mac.

| Owner | What it counts | Source |
|---|---|---|
| Docker Desktop | VM disk size (`Docker.raw`, allocated) vs images, containers, volumes and build cache inside it | `docker system df -v` (desktop context) |
| OrbStack | Its data image vs what's inside | `docker system df` (orbstack context) |
| podman machine | Each machine's disk vs what's inside it, untagged images, images no container uses | `podman machine list/inspect`, `podman system df -v`, `podman images` |
| colima | Each profile's disk vs what's inside | `colima list`, docker context per profile |
| Nix scan (R4) | Dead paths and their NAR sizes, space used on a separate `/nix` volume, count of old system generations | `nix-store --store auto --gc --print-dead`, then `nix-store --store auto -q --size <paths>` in batches, volume usage and `/nix/var/nix/profiles/system-*-link` |
| Nix roots (R4, on request only) | Visible direct references grouped by store path | `nix-store --store auto --gc --print-roots` |
| Xcode | DerivedData per project (read from each folder's `info.plist`), Archives, iOS DeviceSupport per OS version, simulator devices and runtimes, unavailable simulators | file walk, `xcrun simctl list -j`, `xcrun simctl runtime list -j` |
| Homebrew | Download cache, old versions | `brew --cache`, `brew cleanup -n` (dry run) |
| Language caches | Go build/module cache, npm, pnpm store, yarn, bun, volta, pip, uv, cargo registry, rustup toolchains, Gradle, Maven, CocoaPods | Ask each tool for its cache dir (`go env`, `npm config get cache`, `uv cache dir`, …), then walk it |
| Git checkouts | Repos found automatically anywhere in the home folder (skipping `~/Library`), with extra folders configurable, grouped by origin plus root commit, so dozens of dated worktrees of one repo show up together. Per copy: size, build output (`node_modules`, `target`, `.build`, `dist`), last commit, and whether it has uncommitted or unpushed work | file walk + `git` |
| Personal | Downloads, Desktop, iOS backups, Mail, Messages attachments, Photos, Trash | file walk |
| System and apps | `~/Library/Caches`, logs, crash reports, app support, by app | file walk |

**Local Nix store (R4).** The app puts `--store auto` before every `nix-store` operation to use the local store directly or through its daemon. If an installation rejects the selector, the app never retries without it. **Scan coverage** identifies the local check that failed.

Each scan automatically lists dead paths and estimates their disk cost from NAR sizes. If a batch can't be sized, the sum is a lower bound. To estimate the rest of the store, the app needs all batches and the space used on a separate `/nix` volume.

**Container engines that aren't running.** The app doesn't start them on its own. It shows the VM disk's allocated size with "start the engine to see inside" and a button to do it. Several engines installed side by side is itself a finding: each has its own VM disk, probably holding copies of the same images.

**Space inside a VM may stay in its disk file.** Pruning inside the VM removes data inside the VM. Whether and when the disk file on the Mac gets smaller depends on the engine and its settings. The app reports these reductions as inside container VMs and doesn't promise that the disk file shrinks later. How to get the space back per engine (compact, trim or recreate the disk) is not yet verified.

## Recommendation tiers

| Tier | Meaning | Examples | Cleanup allowed? |
|---|---|---|---|
| **Safe** | Rebuilds itself automatically | Go build cache, npm/pip/uv caches, untagged container images, Nix dead paths, DerivedData, unavailable simulators, `brew cleanup` | Yes |
| **Probably safe** | Stale or rebuildable with effort | Tagged images not used for N days, old toolchains or simulator runtimes, DeviceSupport for iOS versions no longer used, `node_modules` in inactive checkouts, clean and fully pushed old worktrees, old Nix system generations (manual only) | Yes, unticked by default |
| **Review** | Holds unique data | Worktrees with uncommitted or unpushed work, Downloads, iOS backups, Archives, container volumes, Mail and Messages attachments | Only per item, with an extra confirmation, and only to the Trash |
| **Leave alone** | System-owned or in use | Sealed system volume, running containers, images used by containers, current Nix generation, booted simulators | No |

Every item shows the rule that matched, why, how it gets rebuilt if that's relevant, and the exact command or action. Rules are data (a table in `StorageCore`), so they can be unit-tested and tuned without UI changes. Thresholds such as "old" and "inactive" are settings.

## The interface

- **Overview:** the disk figures dated to their scan, the disk bar (by owner kind, not attributed yet, free) with purgeable space, the largest owners ranked with their on-disk and reclaimable numbers, the reclaimable estimate per tier with each destination kept apart, and a days-until-full forecast once there are four weeks of scans. "Since the last scan" is planned (R5).
- **By owner** (main view): a treemap of owners, then items, next to a sortable drill-down list (Table/OutlineGroup). Selecting something shows a detail pane with the sizes, confidence, explanation, recommendation, command, and a "Reveal in Finder" button.
- **By folder:** the same treemap and list over the real folder layout, for anything the owner view doesn't explain.
- **History:** a chart of space used per scan, for the whole disk or one owner, broken where an owner wasn't measured. A per-owner comparison between two picked scans, the forecast, and every cleanup with its receipt.
- **Cleanup:** the selection, then the preview, then the run log (see below).
- **Scan coverage:** what was scanned, what couldn't be read (permissions, engine not running), and how long each part took.

The squarified treemap uses SwiftUI buttons for owners and their items. Nix roots appear only in the item details.

**Inspect Nix roots (R4).** Choose **By owner → Nix store → Current system and what it uses → Show Nix roots**. A root tells Nix to keep a store path and its dependencies. Each request makes one read-only check with a 30-second timeout. Like the dead-path listing, it runs no garbage collection. The check has its own timestamp and leaves scan sizes and cleanup selections unchanged.

Filter by root or store path, then expand a result to select the full paths. Permissions can hide roots. The inspector distinguishes a partial list, a successful empty reply and a filter with no matches. None proves a path is unused. If the lookup fails, retry in the same pane. Roots can share dependencies, so the inspector offers no removal action or estimate of closure size, bytes held by a root or space you'd recover.

## Cleanup (milestone 5)

1. **Select** items from any view. "Leave alone" items can't be selected. Review items each need their own tick.
2. **Preview.** This step is required and can't be skipped. It lists every action:
   - what gets removed (each image, path, generation or simulator, not just a total)
   - how (the exact tool command with its full arguments, or "Move to Trash")
   - the expected reduction and its bound (exact, ≥, ≤, or "Mixed estimates" when bounds point both ways), per destination and never added across destinations
   - the tier, plus warnings ("Space inside a VM may stay in its disk file on your Mac", "Moved items still take space until they're deleted")
   - the targets come from the scan, for example Homebrew's dry run (`brew cleanup -n`) or Nix's dead-path list. An empty Nix list needs no cleanup.
   - in R4 the preview and every deletion batch use `nix-store --store auto --delete <paths>` with exactly the approved dead paths. This adds local store selection to the original M1 example. An older approval without the selector can't run. Scan again to review local paths. Past receipts stay unchanged.
   - actions the app can't bind to an approved list, irreversible deletes and anything needing admin aren't part of the plan. Their item shows a command to copy instead.
3. **Confirm.** The preview is the confirmation. Its footer stays in view while the list scrolls. **Run** starts the steps, and is only enabled once the checkbox for files the user picked is ticked, when there are any. Cancel runs nothing.
4. **Run.** Steps run one at a time with each step's status shown. A failed check can skip a whole step. For Trash moves, the app checks each approved item separately. It can move the verified items and lists any it couldn't verify as left alone in the results. The run is journaled before each step, and if that save fails no further step starts. **Stop after this step** lets the current step finish with its real outcome. A failed command or a partial failure stops the run. Leaving an unverified item alone doesn't stop it.
5. **Results.** Four separate observations, never added together and never used to explain one another. Free space comes first because only it can show whether free space on the Mac rose. Example:

   | Observation | Example | What it means and doesn't |
   |---|---|---|
   | Free space on your Mac | Rose by 3.0 GB (24.0 GB before · 27.0 GB after) | Read once just before the first step and once after the last, however the run ended. Other activity on the Mac changes it too, so the app says it can't tell how much came from the cleanup. |
   | Mac tool measurements | 5.0 GB reduction | Measured after each step, in the area that step cleaned. Some steps are measured across a wider scope, stated beside the step ("Measured across the whole /nix volume"). |
   | Moved to the Trash | 8.0 GB moved | Moved items still take space until they're deleted. |
   | Inside container VMs | 12.0 GB reduction | Measured inside the engine. The VM's disk file on the Mac may keep that space. |

   The app doesn't compare the 3.0 GB rise with the other three figures or compute a gap between them. The change is calculated from bytes before rounding. The two displayed readings are rounded separately, so subtracting them can give a different result. Each destination also shows what the preview predicted for the steps that ran. "No steps ran", "Nothing removed" for skipped steps, "Failed · effect unknown", "Not re-measured" and "0 bytes measured reduction" stay distinct. When only some steps have readings, the measured part is shown with the number of steps without one. A missing reading is "not measured", never zero, and a run whose app quit mid-step has no after reading. Skipped steps, left-alone targets, problems and estimate markers stay visible.

   **Later deletion from the Trash** is its own event with its own date and free-space pair, after a separate confirmation in which the user's own picked files are left out unless ticked. Continuing the example: "Deleted later from the Trash · 6.0 GB", that event's own before and after readings with the same caveat, and "2.0 GB remaining in this record". The remaining figure lists entries the record still holds, at their sizes when moved. Finder may have moved them, and sizes at deletion may differ. Entries the app couldn't verify or delete stay on record. The run's own four observations never change.
6. **Log.** One run record drives Results, History and the receipt, so they say the same thing. It holds every step's outcome, approved targets, the commands actually run, problems, Trash moves, free-space readings and later deletions. History keeps a compact copy, and the full record and receipt file keep every target. When only the compact copy survives, the receipt says "Partial receipt. The full list isn't available."

None of these figures is a promise that space will come back, or when. Free-space readings are recorded, not attributed.

The app never runs as root. It runs commands with fixed argument lists and no shell, checks the approved scope again before each step and sends picked files to the Trash. Only a separate confirmation allows permanent deletion of those files.

## History and insights

Scans run only when asked (Scan this Mac, Scan again). At launch the app opens the last saved scan. The last complete scan is kept in full in `latest-scan.json`. Every complete scan adds a summary to `history.json`: disk used and free, each owner's total, and owners explicitly marked unmeasured, which appear as gaps in charts. An absent owner still counts as zero in this version. A stopped scan isn't saved. Background scans come later.

Built so far:
- **What changed per owner** between any two saved scans, with a note when a recorded event in that interval explains it.
- **Charts** of space used per scan, for the whole disk or one owner.
- **Days until full**, from the trend over the last five scans, once they span four weeks and usage is growing.

**Caches that grew back (R2).** History checks the Go build cache, Go module cache, npm cache (only the `_cacache` subfolder), uv cache and pip cache separately. An owner's total can't tell which cache grew. Go's build cache could grow by exactly as much as its module cache shrank.

The scan checks these five caches and the pnpm store for shared folders. If two or more point to the same physical folder, even through different paths, the scan leaves all affected entries out of owner totals and cleanup. Nesting alone doesn't trigger this check. **Scan coverage → Shared cache folders** explains why the entries were skipped.

The last two attempts to clear a cache must both have succeeded and reduced its size on disk (allocated bytes). The reported path and the resolved path must each stay the same across readings. By owner and the cleanup preview show both paths when they differ. History compares the folder's size over two intervals.

1. From just after the first cleanup to just before the second.
2. From just after the second cleanup to the latest saved scan, which must have started after that cleanup finished.

In each interval the folder must grow by **at least 1 GB** (1,000,000,000 bytes) and regain **at least half** of what it lost in the preceding cleanup. History shows the dated readings and links to both receipts. Folder sizes alone can't tell how much free space the Mac gained.

A single interval stays in History under **Cache changes**. History also says when a newer scan is needed, the scan couldn't measure the cache or the folder changed. Missing or conflicting readings rule out advice. A missing size never counts as zero. Older records without folder sizes can't fill gaps, and a skipped, partial or failed attempt breaks the sequence.

When both intervals qualify, By owner and Cleanup suggest keeping the cache to avoid recompiling code or downloading packages again. The suggestion leaves tiers and checkboxes alone. Only you decide whether to untick the cache.

Insights still to try (keep the ones that prove useful):
- **What changed per item:** new, grown, shrunk and removed items (planned, R5).
- **Growth rate per owner** ("untagged container images: +18 GB/week"), with recurring offenders pointed out.
- **Build-up patterns:** for example "12 new dated worktrees of one repo this month", or "test-image builds leave about N untagged images a day", which suggests a regular prune or a change to how builds are run.
- **Did cleanup help:** each cleanup's measured reductions against how fast that space was used again. Long-term savings and attribution stay open.

## Milestones

**M0: Check what's possible on a real Mac.** One throwaway app, `MacStorageProbe` (in `spikes/m0-probe/`), built, signed with the self-signed certificate (option A) and released by CI. It changes nothing on disk except a temporary test folder that it removes again. It checks:
- **Install and signing:** does the downloaded app open after removing the quarantine mark, what signature and designated requirement it carries, and whether the quarantine mark is present.
- **Full Disk Access:** can it be granted under MDM, and does it survive installing the next release (two releases, `probe-v0.1.0` and `probe-v0.1.1`, signed with the same certificate).
- **APFS sizes:** logical vs allocated vs private size for a normal file, a clone, a modified clone, a sparse file and a hard link.
- **Tools and PATH:** the PATH a GUI app gets vs the login shell's, and where each supported tool lives.
- **Discovery:** read-only commands and size measurements for every owner in the table above. Container engines that aren't running are left alone.
- **Report:** everything ends up in one report that is anonymized in the app (see "Keeping it anonymous"), shown for review, and saved only when asked. Reviewed reports become test fixtures.

Result: an updated plan with the paths, commands and distribution option confirmed.

**What M0 showed** (an unmanaged Mac on macOS 26, Apple Silicon):
- **Install:** the self-signed release opens normally when downloaded with `curl` (no quarantine mark). A browser download gets "Apple could not verify…", as expected. Full Disk Access can be granted. Still open: whether it survives an update, and everything on a managed Mac.
- **APFS:** `ATTR_CMNEXT_PRIVATESIZE` works. A fresh clone has private size 0 on both copies; after 2 MiB of one copy changes, both report 2 MiB private. The clone refcount and clone ID are also available. Allocated size (`st_blocks`, `totalFileAllocatedSize`) counts clones in full, so a folder of clones can be roughly twice its real cost (one worktree group: 6.4 GB allocated, 3.9 GB private). Sparse files report correctly (1 GiB logical, 1 MiB allocated).
- **Volumes:** "available for important use" is 0 on the `/nix` volume, so the app uses plain available capacity there. The VM, Preboot and Recovery volumes and the Nix volume show up in `diskutil apfs list` with their consumed sizes, which is enough to explain "System Data" at the top level.
- **Docker:** the `default` and `desktop-linux` contexts can be the same engine, so engines are de-duplicated by engine ID. The VM disk is 64 GB logical but 50 GB allocated, against about 36 GB of content inside, and `system df` already reports what's reclaimable per type (build cache was the largest).
- **Nix:** finding dead paths took about 5 s and sizing them about 6 s, quick enough to run on every scan (the sizes are NAR sizes, an estimate of the disk cost). `darwin-rebuild --list-generations` needs root, so generations are read from `/nix/var/nix/profiles/system-*-link` instead.
- **PATH:** started from Terminal with `open`, the app inherited the shell's PATH. Started from Finder or the Dock it won't, so locating tools explicitly stays necessary.
- **Big owners outside the developer stack:** Downloads, messaging-app data in `~/Library/Group Containers`, AI model folders, IDE caches in `~/Library/Caches` and `~/Library/Application Support`. Owners therefore include **apps**, identified by bundle ID and shown with the app's real name and icon, not just tools.
- **Speed:** a full discovery took about 6.5 minutes (home folders 3 minutes, git checkouts close to 2). The real app needs results that appear as they come in, parallel measurement, and caching between scans.
- **Anonymizing:** the first report exposed a scrubber bug (home paths weren't anonymized when the account's full name contained the username). It's fixed, with regression tests, before any report becomes a fixture.

**M1: UI/UX design.** An interactive HTML mockup of every main view, filled with real (anonymized) numbers from M0, iterated until the layout and wording are right. No Swift until it's agreed.

**What M1 settled** (five review rounds by independent reviewers who drove an interactive mockup in a browser; the decisions below are binding for the implementation):
- **Exact consent.** Every step the app runs is bound to a list the user can inspect, filter, show in full and export. Where the tool takes a list, the app passes exactly the approved targets (`nix-store --delete <paths>`, `docker image rm <IDs>`). Where it can't, the app binds the scope another way and says how: clear-folder commands check the tool still resolves the reviewed folder; Docker's build cache uses `--filter until=<preview time>` plus a re-listing; Homebrew repeats its dry run. Steps that can't be bound (pnpm store prune) and irreversible deletes (Docker volumes, stopped containers) are handed to the user as a copyable command.
- **Personal files** are only ever picked one by one, need an explicit tick in the preview, only go to the Trash, and are left out of a later permanent "delete from Trash" unless the user includes them.
- **Three destinations, never added together:** freed on the Mac right away, freed after emptying the Trash, freed inside container VMs (Docker, OrbStack, colima, Podman).
- **One run record** drives the results, the receipt and History. It's written as soon as a run ends, leads each step with its outcome (DONE / SKIPPED / NOT RUN / FAILED), separates planned from executed actions, lists exact paths, and records a later Trash deletion as its own event. Stopping lets the current step finish with its real outcome.
- **Honest states:** "Unknown", "Not measured", "0 bytes" and "Cleaned today" are distinct; sizes measured before a cleanup are labelled as such; partial totals (no Full Disk Access, a stopped first scan) say so.

**Implementation choices that differ from the first draft:** history is stored as JSON in Application Support (a handful of scan summaries and runs doesn't need SQLite), and the app is built with SwiftPM plus the bundle script from M0 instead of XcodeGen. CI builds a universal app, runs it with `--snapshots <folder> --appearance <light|dark> --demo` to capture every screen in both appearances for QA, and signs it. From R1 the three destinations are named for what each step observably does (removed by Mac tools, moved to the Trash, removed inside container VMs), and free space on the Mac is recorded separately. A step's reduction doesn't by itself mean free space rose right away.

**M2: Scanner and folder view**
- SwiftPM package skeleton, the bundle script, CI (Linux: `StorageCore` tests; macOS runner: build plus all tests and the demo screenshot tour), and a tag-triggered release job that signs the app (notarization only with option B, not built), zips it with a checksum and publishes it to GitHub Releases as a prerelease.
- An About window that shows the version and build number, so it's clear which build is installed. The commit is stored in the bundle but not shown.
- Volume overview, APFS-aware walk, folder treemap and list, scan coverage report.

**M3: Owners and recommendations**
- One provider per tool from the table, matching rules, tiers, detail pane with commands to copy. Fixture-based tests for every parser and rule.

**M4: History**
- JSON store, per-owner comparison between scans, growth charts and the days-until-full forecast. The other insights above remain to try.

**M5: Cleanup**
- Selection, preview, confirm, run, verify and log, as described above, starting with the Safe tier and adding the others once that flow has proven itself.

**Releases after M5.** Each is usable without the later ones.

**R1. Cleanup receipts with free-space readings (proposed 0.2.0).** All 93 Linux tests and 203 macOS tests passed in CI, including checks for a later Trash deletion with its own readings. Reviewers inspected all 108 demo screenshots (27 states at two window sizes in light and dark mode). The checks caught a missing sheet and missing or unreadable PNGs. The universal app's signature was verified against the project's self-signed certificate and the zip checksum matched. R1 hasn't been notarized or released.

**R2. Caches that grew back (proposed 0.3.0).** App build 63 (CI run `50401689950` at `25ce0ae`) passed all 111 Linux and 247 macOS tests. `CacheChangeTests` covers the five eligible caches, both thresholds and gaps in readings. Mac tests use temporary folders and simulated tools. Reviewers inspected all 132 demo PNGs (33 states at two window sizes in light and dark mode) and verified the ZIP checksum. Both signatures in the universal app (arm64 and x86_64) matched the project's self-signed certificate. Gatekeeper rejected the unnotarized build as expected.

**R3. Export diagnostics (proposed 0.4.0).** App build 64 (CI run `50412703475` at `732a516`) passed all 134 Linux and 277 macOS tests, including checks for redactions, omissions and size limits in the [diagnostics report](#development-without-a-mac-at-hand). Reviewers verified all 148 original demo PNGs and the ZIP checksum. Both signatures in the universal app (arm64 and x86_64) matched the project's self-signed certificate. Gatekeeper rejected the unnotarized build as expected. The release job was skipped.

**R4. What keeps this Nix path live? (proposed 0.5.0, in progress).** The inspector shows direct references on request. Scans, lookups and approved deletions use the same local store selector. Old system generations still have a separate manual command that requires admin rights.

**Evidence sources.** The M0 report records observations on one unmanaged Mac. Demo screenshots show the interface with sample data. Installation, permissions and cleanup with real tools need separate checks.

**Unverified on a real Mac**
- Opening a browser download through Finder and "Open Anyway". M0 checked only that a `curl` download opens and that a browser download is refused.
- Installing and opening on a managed Mac, including whether its policy allows "Open Anyway".
- Whether Full Disk Access survives an update signed with the same certificate.
- Free-space readings: how much APFS accounting delays, VM trimming and other writers move them, and when Finder finishes a Trash deletion.
- Real cleanup effects for each tool, and how each engine's VM disk file responds to pruning.
- How cache readings change when a tool moves, recreates or only partly clears a folder, a build runs during cleanup or APFS clones share space. Growth can reflect useful work. Folder sizes alone can't tell which files came back.
- Diagnostics with different tool versions and large scans under memory pressure. Copying and saving a real report, the native save dialog and managed Mac restrictions still need testing, as do keyboard navigation, focus, VoiceOver and responsiveness.
- Local store selection and live Nix operations across single-user and daemon installations, older versions and Determinate Nix. Check profile layouts, output quoting, permissions, hidden roots and lookup times.

**Later**
- R5 proposes "Since the last scan" and changes to how History handles missing owners.
- Keep unfamiliar diagnostic output out of reports until we can describe which fields are safe to include.
- Background scans (login item or LaunchAgent), low-space notifications, menu-bar extra showing free space and the biggest recent growth.
- Local snapshot inventory (proposed above), once non-admin coverage is known.
- Deferred: VM disk file readings per engine, exclusive Nix closure sizes and container image graphs. Not planned: attributing a free-space change to individual steps or bytes.

## Development without a Mac at hand

- Most of the logic (parsers, rules, math, diffing, planning, anonymizing) is pure Swift, built and tested on Linux, using synthetic fixtures.
- macOS CI runners compile the full app and run all tests on code changes.
- To try a change on a Mac: push a `v*` tag (or `probe-v*` in M0), wait for the release job, download the zip from GitHub Releases, move the app to `/Applications`, remove the quarantine mark (option A only), and open it. No Xcode needed on the Mac. Builds from any branch are also downloadable from the CI run's artifacts, signed the same way.

**Review a scan report (R3).** After a scan finishes, open **Scan coverage → Export diagnostics…**. The **Diagnostics report** uses checks already captured for that scan. Opening it runs no commands and sends nothing.

1. Read the preview and check the replacement and omission counts. Enter any **Extra words to hide (comma-separated)** and review the updated text.
2. **Copy** puts the preview text on the clipboard. **Save report…** writes the same text to a UTF-8 file you choose. Both buttons are disabled while the preview updates or if it can't be generated.
3. Cancel the save to return to the preview without writing a file. If writing fails, you can choose another location. **Close** exits the review without copying or saving.

Diagnostics stay in memory for the current scan only. Starting another scan, replacing the scan results or quitting the app discards them. A stopped scan or a scan restored from disk has no report. Looking up Nix roots in R4 can't create one. Choose **Scan again** and let it finish. Diagnostics are optional and never go into History.

## Repository

- Public, so CI on macOS runners and CodeQL code scanning are free.
- A personal project, shared as is: issues, wiki, projects and discussions are turned off, and outside pull requests may never be looked at. CI on pull requests from first-time contributors needs approval, and signing secrets are never available to pull requests.

## Keeping it anonymous

Nothing in the repository, its CI logs or its releases should identify the person using it, their employer, their machine or their projects.

- Commits use the GitHub no-reply address of the repository owner, with UTC timestamps.
- The signing certificate has a generic name (`macstorage self-signed`).

The earlier M0 probe scrubbed names and paths from a broad discovery report. R3 builds a smaller report from selected fields as the app scans. Diagnostics never log or save raw tool output.

- **Check details.** The report shows app and macOS versions, Full Disk Access at scan time, scan status, fixed check names, argument counts, outcomes, timings, timeouts and truncation.
- **Examples.** Only recognized rows from successful, untruncated local Nix calls can appear. For dead paths the app replaces store hashes and package names consistently and keeps matching byte counts. Other tools contribute check details only.
- **Nix roots (R4).** Leaving the item clears the paths and filter. Neither goes into a saved scan, History, receipts or logs. A lookup can add anonymous examples only to the current scan's existing diagnostics session. The app substitutes synthetic links, transient IDs and store paths, preserving repeated references. It discards cancelled or late results and never includes the filter text.
- **Omissions.** The report excludes argument values, environment variables, error text, Git output, cache paths, owner names, coverage descriptions, cleanup targets and receipts. Login-shell discovery and cleanup, including its rechecks, run outside the recorder.
- **Limits.** Samples are capped at 64 KiB per call and the report at 2 MiB per session including check details. Unknown or excess rows are dropped whole. The summary counts omitted checks and omitted output rows for the checks shown.

**Review every excerpt before sharing.** Timings, counts, sizes and the shape of repeated entries can still identify a person, machine or project. Prefer synthetic [test fixtures](../Tests/StorageCoreTests/Fixtures/README.md). For a real example, keep only the smallest excerpt of the reviewed report that reproduces the problem. Check it again for identifying details and document the tool format without naming the source machine. Never commit raw output or a whole report.

## Open questions

- License. None is set yet, which means "all rights reserved". MIT would let others reuse it freely.
