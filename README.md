<img src="assets/icon.svg" width="64" height="64" alt="">

# macstorage

A macOS app that shows where disk space goes on a developer Mac in more detail than System Settings. It breaks "System Data" and "Developer" down into what actually owns the space: container VM disks, the Nix store, Xcode and simulators, package-manager caches, piles of git worktrees. For each item it estimates how much could be removed and explains the risks.

- Native SwiftUI, no network access, no AI. Recommendations come from built-in rules.
- Uses each tool's own accounting (`docker system df`, `nix-store`, `xcrun simctl`, …) instead of naive `du`, and is APFS-aware (clones, sparse disk images, purgeable space).
- Cleanup always shows exactly what it will delete before it deletes anything.

The design is in [docs/PLAN.md](docs/PLAN.md).

## Install

1. Download `MacStorage-<version>.zip` from the latest release on the [Releases](../../releases) page.
2. In Finder, double-click the zip to unpack it, then drag `MacStorage.app` into Applications.
3. Open the app. It's self-signed and hasn't been notarized by Apple. If macOS blocks it and you trust this copy, go to System Settings → Privacy & Security and look for **Open Anyway** next to MacStorage. Confirm to open it. A managed Mac may disallow this.
4. Follow the welcome screen and scan. Full Disk Access is optional. The app shows which areas it couldn't read.

The Finder opening steps still need testing on a real Mac. The release notes also include a Terminal download using `curl`, which worked on one unmanaged Mac.

To update, repeat steps 1 to 3, replacing the old app. Check Full Disk Access again after the update. Whether it carries over is still unverified.

Review the preview before starting cleanup. Personal files go to the Trash only if you pick and confirm them. Permanent deletion requires a separate confirmation with picked files off by default. History keeps a receipt for each cleanup.

To try it without touching anything, launch it with sample data: `open /Applications/MacStorage.app --args --demo`.

### Try a local preview

On macOS 15 or later with Swift 6 or newer, open the source folder in Finder and double-click `scripts/install-local.command`. It builds and signs the app locally, then opens `~/Applications/MacStorage Preview.app`. The preview always uses sample data, even when reopened from Finder. It leaves the regular app and its history alone.

The installer checks whether your selected developer tools can build SwiftUI views. If the default macOS SDK fails that check, the installer tries the other SDKs bundled with those tools, newest first. It reports which SDK it uses and leaves your system settings alone. Running the tests may require full Xcode because some Command Line Tools releases omit XCTest.

To update, quit the preview and double-click the script again. Each build can take a few minutes. A failed build keeps the previous preview. For a source copy without `.git`, you can put the commit ID in a `REVISION` file next to `Package.swift`.

## Status

Version 0.1.2 scans on request, recommends what to remove, runs cleanup after a preview and keeps a history with charts and a forecast.

Four unreleased changes passed CI on Linux and macOS. R1 shows the Mac's free space before and after cleanup separately from what each step removed. R2 flags caches that grew back after two cleanups. You decide whether to untick them.

In R3, **Scan coverage → Export diagnostics…** lets you review a report from this session's scan before you copy or save it. Nothing is sent automatically. Check it before sharing, since timings and counts can still identify you.

In R4, scans list and size dead paths in the local Nix store. To see which roots directly reference a path, choose **By owner → Nix store → Current system and what it uses → Show Nix roots**. Roots can share dependencies, so removing one reference may free no space.

R5 is in progress and unreleased. **Overview → Since the last scan** shows what grew or shrank between the last two saved scans. Choose **Compare scans** to see the readings in History or pick other dates. An item missing from one scan may still be on disk. Older scans lack item details, so you may need two new scans.

Checks on managed Macs and whether Full Disk Access survives an update are still open. See [the plan](docs/PLAN.md) for evidence and remaining checks. The earlier `spikes/m0-probe/` app has separate `probe-v*` releases.

## A personal project

This is shared as is. Issues and discussions are turned off, and pull requests may never get looked at. Fork it if it's useful to you.
