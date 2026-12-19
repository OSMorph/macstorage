# Test fixtures

Every file here is synthetic: written by hand in the output format of the named command, with
placeholder names and made-up identifiers and sizes. None comes from a real machine, person,
employer or project. Keep it that way: a new fixture is either synthetic in the same way or a
minimal excerpt reviewed after the app's own anonymizer, never a whole report.

| File | Format of | Notes |
|---|---|---|
| `brew-cleanup-n.txt` | `brew cleanup -n` | `USER` stands for the account name; package and sizes are examples. |
| `buildx-du-verbose.txt` | `docker buildx du --verbose` | Record IDs are made-up strings; one reclaimable record and one cache mount in use. |
| `docker-system-df.jsonl` | `docker system df --format '{{json .}}'` | One JSON object per line with Docker's rounded sizes. |
| `nix-roots.txt` | `nix-store --store auto --gc --print-roots` | Handwritten pairs based on the Nix 2.35.0 [print branch](https://github.com/NixOS/nix/blob/2.35.0/src/nix/nix-store/nix-store.cc#L638-L659) and [temporary root syntax](https://github.com/NixOS/nix/blob/2.35.0/src/libstore/gc.cc#L196). Includes plain and quoted examples, a censored label and an invalid nested target. |

Tests that need no file (cleanup run records, free-space readings, receipts) build their
synthetic inputs inline in the test code.

A synthetic fixture shows the parser handles the format as written here. It can't show
that a real tool's output on a real Mac matches it.
