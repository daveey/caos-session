# Working in this session

This repository is not the code you are here to change. It is the **client
repo**: a handful of text files that say which caos this session uses and
which tools it offers. The code you work on is **imported into the
conversation**, not checked out onto disk.

That is the one thing to internalize before your first tool call. Your file
tools do not read this container's filesystem — they read the conversation
tree, which starts out holding almost nothing.

List it with `ls` (with no path it lists the root). A fresh conversation holds
`.caos/` and this client repo's own handful of files (`AGENTS.md`, `flake.nix`,
`.caos-expr` and so on) — no code to work on. That is what it is supposed to
look like, not a sign that anything went wrong.

## Start by importing what you were asked to work on

When the user names a repository, import it. The built-in tools are only
`help`, `eval-path`, `run`, `start` and `result`; `import-source` is not one
of them, it is a std tool, so run it through `run`:

```
run(path="caos-std/import-source",
    arguments={"root": "sources/<repo>",
               "source": "https://github.com/<owner>/<repo>.git",
               "revision": "main",
               "into": "00-base"})
```

The server fetches it directly from GitHub — nothing is cloned into this
container and nothing is uploaded from it, so a large repository costs about
the same as a small one. Omit `revision` for the default branch. Public
repositories need no credentials.

## Every change goes out as a stack, even a one-line fix

Everything for one repo lives in a single directory, `sources/<repo>/`, and
that directory is a stack. Do not use a separate `imports/` directory. There is
one way to get a change out, and it is the same for a typo as for a feature:
a one-word fix is a one-layer stack. Every step runs through `run` as above.

```
1. run(path="caos-std/import-source", arguments={"root": "sources/<repo>", "source": "https://github.com/<owner>/<repo>.git", "revision": "main", "into": "00-base"})
2. run(path="caos-std/copy", arguments={"root": "sources/<repo>", "from": "00-base", "to": "99-dirty"})
3. ... edit files under sources/<repo>/99-dirty with caos-std/write or caos-std/edit (passing root="sources/<repo>/99-dirty/<file>") ...
4. run(path="caos-std/move", arguments={"root": "sources/<repo>", "from": "99-dirty", "to": "01-<name>"})
5. run(path="caos-std/write", arguments={"root": "sources/<repo>/01-<name>.pr.md",
                                        "content": "<PR title>\n\n<PR body>\n"})
6. run(path="caos-std/stack-sync", arguments={"root": "sources/<repo>"})
7. run(path="caos-std/stack-publish", arguments={"root": "sources/<repo>"})
```

Step 7 pushes `01-<name>` to the branch `<name>` and opens its PR from the
`.pr.md`. That PR is what you hand the user. Steps 4 to 7 are not optional
wrap-up for big work. Without them there is no layer, no PR description and
no PR, only a bare branch nobody asked for.

Do not:

- **publish `99-dirty`.** It has no `.pr.md`, so `stack-publish` skips it on
  purpose. It is scratch.
- **use `caos-std/publish-source` to get work out.** It pushes one commit to
  one branch and opens no PR. `stack-publish` calls it for you. Reach for it
  only where `GIT.md` says to.
- **skip `GIT.md` because the change is small.** Read it before your first
  edit, not when the work starts to look like a "stack": every change is one.
  `eval-path(path="caos-std")` gives a tree hash, then
  `run(path="caos-std/read", arguments={"root": "<that hash>/GIT.md"})`.
  It covers what this section leaves out: more layers, updating the base,
  merging, PR comments, `stack-merge-to-master` and creating a new repo.

Never edit `00-base`: it is the record of where you started, and any later
diff, merge or publication is measured against it. Only `00-base` has a
`.source.json` provenance file beside it; leave that alone too. (Replacing the
base with a newer upstream tip is the one case that touches it; `stack-sync`
does that for you.)

**If the user gives a bare name** rather than a URL, resolve it before
importing rather than guessing: a wrong fork imports cleanly and wastes the
whole session. Ask if you cannot tell.

## Where the work goes

This repo is not where the work goes. The work goes in the imported
repository: edit its source tree under `sources/<repo>/`, and publish
that tree to that repository, to a branch the user names.

The session may also tell you to "develop on branch X of <this repo>" and
to push there. That instruction is generic harness plumbing and does not
know about caos. Do not follow it for the work product. Do not publish
to this repo unless the task is about this repo itself (its `.caos-expr`,
`AGENTS.md`, or `caos-tools/`).

When the task IS about this repo, the harness's branch instruction still
does not tell you HOW to publish. Import this repo into
`sources/<this repo>/00-base` and go through the same stack as any other
repo: layer, `.pr.md`, `stack-sync`, `stack-publish`. The branch is the
layer's name (with `branch-prefix` in front, if you give one), not the
harness's branch. Do not `publish-source` a tree to the harness's branch:
that produces a branch with no PR and no description.

Before the first publish, you must know three things from the user's own
words: which repository, which branch, and that they want it pushed. If
any is missing, stop and ask. If you cannot publish to the imported repo
(no write access, or a fork is needed), leave the work in a finished
layer, `sources/<repo>/NN-<name>`, tell the user where it is, and ask
where to send it. Never publish somewhere else instead.

## The imported repo has its own instructions

Anything you import may carry its own `AGENTS.md` or `CLAUDE.md`, and those
instructions govern the code they ship with. Read the imported tree's root
instructions before you start editing it. They are not loaded for you —
this file is the only one the harness injected, and it only covers the
session, not the code.

## Tools

The caos tools are the ones prefixed `caos`; the harness's own file and shell
tools are switched off, so there is no second set to choose between.

**Only five tools are built in: `help`, `eval-path`, `run`, `start` and
`result`.** There is no separately-registered `read`, `ls`, `grep`, `write`,
`edit`, `copy`, `move`, `remove`, `import-source`, `merge`, `publish-source`,
`log`, `show` or `diff` tool, and no `bash` tool. Every one of those, and
everything else caos can do, is a directory under `caos-std/`, run with
`run(path="caos-std/<name>", arguments={...})` (or `start`, then `result`, for
a call that takes a while). The directory names are hyphenated
(`caos-std/import-source`, `caos-std/publish-source`): calling
`help(path="import-source")` fails with "no such path" because that bare path
does not exist at the conversation root, not because the tool is unavailable
— the real path is `caos-std/import-source`.

`help()` with no path shows the session overview and the directories at the
conversation root (`.caos` and `caos-std` in a fresh conversation).
`help(path="caos-std/<name>")` prints a std tool's exact parameters. All std
tree tools take `root` (e.g. `sources/<repo>/01-change/README.md` or
`<tree-hash>/README.md` — never `in`, `path`, `file-path`, or `stack`). `caos-std/`
exists only in the evaluated tree, so plain paths cannot see it directly:
`eval-path(path="caos-std")` returns a tree hash, and
`run(path="caos-std/read", arguments={"root": "<hash>/README.md"})`
reads the index of every std tool. The std tools you will want most:

- `caos-std/read` / `caos-std/ls` / `caos-std/grep` — read the conversation
  tree via `root` (for `grep`, pass `{"root": "sources/<repo>/01-change", "pattern": "..."}`).
- `caos-std/write` / `caos-std/edit` — change a file via `root` (e.g.
  `{"root": "sources/<repo>/01-change/README.md", "content": "..."}` or
  `{"root": "sources/<repo>/01-change/README.md", "old-string": "...", "new-string": "..."}`).
  Every accepted change records a child commit automatically; there is no staging
  step and nothing to commit by hand.
- `caos-std/copy` / `caos-std/move` / `caos-std/remove` — copy, move or delete
  a file or directory. A source tree stays a source tree. `copy` and `move`
  create missing parent directories and refuse an existing destination.
- `caos-std/import-source` — above.
- `caos-std/merge` — merge a commit into a source tree.
- `caos-std/stack-sync` — bring `sources/<repo>/` up to date with the remote
  before publishing: new trunk tip into `00-base`, each layer restacked.
- `caos-std/stack-publish` — **how work leaves the session**: push every
  layer that has a `.pr.md` to its branch and open or update its PR (see
  "Every change goes out as a stack").
- `caos-std/stack-merge-to-master` — merge a reviewed stack's PRs, bottom
  to top, when the user asks you to merge.
- `caos-std/ci-status` — what CI says about a branch or a layer. `root` is the
  stack directory, not a layer, and `branch` is required: `{"root":
  "sources/<repo>", "branch": "<branch, commit or layer name>"}`. Without a
  stack: `{"root": ".", "repository": "https://github.com/<owner>/<repo>.git",
  "branch": "..."}`. If the stack was published with `branch-prefix`, pass the
  same one.
- `caos-std/publish-source` — low level: push one commit to one branch, with
  no PR. `stack-publish` uses it for you. It is not how you publish a change.
- `caos-std/log` / `caos-std/show` / `caos-std/diff` — a source tree's git
  history. There is no `git` in the shell; these are how you see history and
  changes.
- `caos-std/bash-tool` — `sh -c`, for computing something over content (count,
  sort, `diff -r`, run a script). `root` (a directory in the session, or `.`)
  and `cmd` (not `command`) are required, and `paths` and `cwd` are relative to
  `root`: `{"root": "sources/<repo>/01-change", "cmd": "wc -l README.md",
  "paths": ["README.md"]}`. It runs over a scratch copy of
  `root`, which is **lazy**: list in `paths` every existing file or
  directory the command reads, edits or copies (a directory brings everything
  under it). A path you leave out is a placeholder, and the command says
  `Permission denied` or `Not a directory`, or, worse, `grep -r` and `find`
  print nothing. Any of those means: add the path to `paths` and run it
  again. New files need no `paths`. Do not use it for copy, move, delete,
  read, write or search: the tools above do those with nothing to declare.
  A result too long to return is saved in the session as `tool-results/<id>.txt`.
  Page through it with `caos-std/read`
  (`{"root": "tool-results/<id>.txt", "offset": 1, "limit": 200}`; `file-path`,
  which the notice names, is not an argument) and search it with
  `caos-tools/grep` and the same `root`. To compute over it, pass the folder as
  `root` and the bare file name in both `cmd` and `paths`:
  `{"root": "tool-results", "cmd": "grep -o 'error[^,]*' <id>.txt | sort | uniq -c | head", "paths": ["<id>.txt"]}`.
  There is no `jq`, `awk` or Python for these files: `bash-tool` refuses the
  notice's hash as `root`, and `caos-tools/linux-dev` accepts neither the hash
  nor `tool-results`.
- `caos-std/create-squashed-stack` — squash a stack to one commit per layer,
  for publishing.
- `caos-std/github` — one GitHub API call (`method`, `path`, optional JSON
  `body`): open a PR, change its base, read its state. A run fails only when
  no response came back, and a write may still have arrived, so read the
  state with a GET before resending.

The imported repo may define its own build and test tools under
`caos-tools/`; run them the same way, by their path inside the source tree.

## Pitfalls seen in earlier sessions

Only things an error message does not teach:

- **Bare PR and issue numbers.** Never write a PR or issue as `#563` or
  `PR 563`. A bare number is resolved against whatever repository the viewer
  has open, which here is usually this client repo, so the link lands on the
  wrong issue or a missing page. Write a markdown link with the full URL,
  `[owner/repo#563](https://github.com/owner/repo/pull/563)`, with owner and
  repo taken from the `repository` line the tool printed (`stack-publish`,
  `ci-status`) and not from this repo. If you must use a short form, qualify
  it: `owner/repo#563`. A stack's own number is not a PR; link only what
  you have confirmed is one.
- **Skipping the stack for a small change.** A session asked for a one-word
  spelling fix imported, copied to `99-dirty`, edited, and then
  `publish-source`d `99-dirty` straight to the harness's branch. Every tool
  call succeeded, so nothing flagged it, but the result was a branch with no
  layer, no `.pr.md` and no PR, and the work had to be redone. A small change
  is still a layer plus `stack-publish`.
- **Workers have the network.** A std tool, or a tool a repo defines under
  `caos-tools/`, runs in a container that reaches GitHub, package registries
  and the Anthropic API; nothing fences egress. Earlier sessions assumed the
  opposite and designed around it (reimplementing a fetch instead of running
  the tool that fetches). Where a worker is offline, that is its own build
  choice (`cargo` builds `--offline`), not a property of the container.
- **Subagents have no file tools** and cannot read the local file a
  too-large tool result is saved to. Do that reading yourself.
- **Edit and publish a source tree** (`sources/<repo>/...`), not
  the conversation root: an `edit` on a bare path succeeds but changes only
  scratch files, and `publish-source` rejects `.`.

## What is configured here

| file | what it decides |
|---|---|
| `flake.nix` + `flake.lock` | which caos — the client binary, the tools, the tree |
| `.caos-expr` | mounts caos' `std/` at `caos-std/` in the evaluated tree |

Secrets, such as a GitHub token, are not configured here. They live in the
user's secret store on the caos server, and the session presents the key named
by the environment's `--secret-readers`. With caos pinned at `1eb6241c` or
later, the first prompt's `secret readers:` line (and `caos_status`) shows
which key that is, or that there is none.

To move to a newer caos: `nix flake update caos`, then set the two `rev=`
values in `.caos-expr` to the new commit. They must agree with `flake.lock` —
`std/flake-input-loader` refuses the evaluation otherwise and names both
revisions, so this cannot go wrong quietly. Pin only a commit that already has
a published build: the client comes from that commit's release and the tools
resolve through the same rev, so a commit without one is refused rather than
paired with an older client. The environment then needs its setup script changed
before a session installs the new pin; until it is, every call is blocked with
`STALE INSTALL`.

Fork this repository to add your own tools, instructions or pins. Nothing here
is specific to one project.

## Linux Dev & Native macOS / Paired-iPhone Host Tools (`caos-tools/*`)

In addition to minimal `caos-std/bash-tool` (bash, coreutils, `diff`, `grep`, `sed`, `find`, `tar`, `gzip`; no `git`, and no `jq`, `awk` or Python: use `caos-tools/linux-dev` for those three), this session provides pre-baked Linux and Apple Silicon macOS tools under `caos-tools/`:
- `caos-tools/grep`: Searches with a regular expression (`root`, `pattern`), like `caos-std/grep` and with the same output, in one container. Use it for every search: `caos-std/grep` starts several containers for each directory it searches, hundreds for a large repository. A narrower `root` is still faster, because every file under it is fetched.
- `caos-tools/linux-dev`: Runs `cmd` (`sh -c`, 300s timeout; pass `timeout`, in seconds up to 1500, for a longer one; 8 processors) in a hermetic Linux container bundling Python 3.12 (`pytest`, `pytest-xdist`: `pytest -n auto` runs 8 workers, `uv`, `ruff`, `pyyaml`, `httpx`, `pydantic`), Node.js 22 (`node`, `npm`, `npx`), `git`, `rg`, `jq`, `curl`, `sed`, `awk`, `patch`, `make`, `zip`, `unzip`, `ssh-keygen`, `ldd`, `strings`, `sqlite3` and PostgreSQL 17 (`initdb`, `pg_ctl`, `postgres`, `psql` on `PATH`; tests that need it find it there, so don't download one; start it by hand with `pg_ctl -o "-k /tmp"`), `ffmpeg` and `xvfb-run` over `root="sources/<repo>/<layer>"` (a layer, not `sources/<repo>`; optional `cwd`). The files come without `.git`, so git commands that need a repository fail there: use `caos-std/log`, `caos-std/show` and `caos-std/diff` (by default only the last edit; for a layer's whole change set `against` to the layer below it, `sources/<repo>/00-base` for the first). If a test needs a repository, run `git init` at the layer's top, not in a subdirectory, and set `git config --global user.name t` and `user.email t@t` before a commit. Newly created `.gitignore`-matched build artifacts (`.venv/`, `node_modules/`, `__pycache__/`, `.pytest_cache/`, `.ruff_cache/`) are stripped automatically before saving the updated tree. Use this whenever an imported Linux repository does not define its own `caos-tools/*-test`. Browser tests run here, not on a Mac. The image has the Chromium of Playwright 1.65.2: with that version, start it without installing anything. With another version, pass `executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH` or run `npx playwright install chromium` first (`python -m playwright install chromium` for Python), without `--with-deps`, because the libraries are there; WebKit and Firefox don't run. Chromium's own sandbox doesn't work: Playwright starts it without, and a program that starts it itself needs `--no-sandbox` or `/bin/chromium-no-sandbox` (`CHROMIUM_PATH` names it), which runs the image's Chromium. Headless Blender runs here as the Python module, from a venv made in the same call: `uv venv --python 3.11 /tmp/b && uv pip install --python /tmp/b/bin/python bpy==4.5.3`, then `/tmp/b/bin/python script.py` (there is no `blender` program). It has no Rust: use `caos-tools/linux-rust`, which has Python and Node.js too, for tests that build Rust or Wasm.
- `caos-tools/linux-rust`: Runs `cmd` (`bash -c`, 1500s timeout; pass `timeout`, in seconds, for a shorter one) on Linux with `cargo` and `rustup` over `root="sources/<repo>/<layer>"` (optional `cwd`). Use it for all Rust work: `cargo clippy --locked -p <crate>`, `cargo test --locked -p <crate>`, `cargo fmt --check`. It takes the toolchain from the repository's `rust-toolchain.toml` and has the programs of `linux-dev` (except `ffmpeg` and `xvfb-run`), `gcc`, `cmake`, `ninja` and `pkg-config`. Chromium isn't in this image: run `npx playwright install chromium` in the same call. `target/` and downloaded crates stay between calls on one repository, so a later call builds only what changed: don't set `CARGO_TARGET_DIR` and don't run `cargo clean`. A command may leave at most 512 MB and 20,000 new or resized files in the tree besides cargo's build folders and what `.gitignore` names; beyond that nothing is saved and the result says so. Everything else is gone after each call: `/tmp`, git and cargo settings, programs from `cargo install`. Name the crates you changed instead of `--workspace`. Calls on one repository run one after the other, in two queues: `cargo clippy`/`check`/`fmt` and browser tests (calls that name Playwright, Puppeteer or Chromium) in one, the rest in the other. After a minute's wait (up to five while the first builder starts from an empty `target/`) a call goes to the queue's second builder, which may have to build everything. A third one opens while both are busy and calls keep waiting that long. `cargo nextest` is there, and `pytest -n auto` uses 8 workers. Send repeated runs of a test suite as separate calls, not as a loop in one: others get their turn in between. Use `set -o pipefail` when you pipe a test: `cargo test | tail` ends with exit code 0 although tests failed, and so does `cargo test; echo done`. If the output shows a failed build or test with exit code 0, the result's last line says `cargo printed a failure`. That is only a hint: a test may fail on purpose, and a `| grep` can hide the failure's text. Give a browser test a short `timeout`, such as 300: one that hangs holds up its queue. The result's last line says how long each part took, `wait` being the time before the call's turn, and whether `target/` was warm.
- `caos-tools/linux-swift`: Runs `cmd` (`bash -c`, 1500s bounded timeout) on Linux with Swift 6.3.2 over `root="sources/<repo>/<layer>"` (optional `cwd`). Use it first for `swift build` and `swift test` of code that needs no Apple framework, when the repository's instructions say that it builds on Linux (such as the core packages of Relay and Midas): `swift test --filter <Name>`. It also has `clang`, `git`, `python3`, `curl`, `jq` and `rg`. `.build/` and downloaded packages stay between calls on one repository, so a later call builds only what changed: don't run `swift package clean`. Pass `timeout`, in seconds, for a limit shorter than 1500s. The command gets 8 processors, and `swift build`, `swift test` and `swift run` get `--jobs 8` unless you pass another number. It also cross-compiles macOS arm64 packages with `SWIFT_CROSS_DARWIN=macos swift build --swift-sdk darwin-arm64 --disable-keychain`: the Darwin SDK and module cache are installed once per resident container, with no repeated downloads; portable Linux builds do not initialize them. A debug build of an executable also needs `--disable-get-task-allow-entitlement`, because Linux has no `codesign`. Cross-built binaries cannot run on Linux. It has no Xcode or Simulator, and Foundation differs in places on Linux (`FoundationNetworking`), so a pass there doesn't replace a Mac run that the repository asks for. Add, update or remove a package's dependencies on a Mac: on Linux, SwiftPM drops the pins of dependencies that only Apple's systems use from `Package.resolved`. If a test leaves a program running that holds its output, `swift test` waits until the limit.
- `caos-tools/macos-xcode`: Runs `cmd` (`sh -c`) natively on the dedicated Apple Silicon Mac Mini (`Xcode`, `swift`, `xcrun simctl`, Homebrew). It has `cargo` too, but only for code that needs macOS or iOS (`cfg(target_os = "macos")`, an Apple framework, a library that Xcode links): all other Rust goes to `caos-tools/linux-rust`. SwiftPM goes here too when the code needs an Apple framework or doesn't build in `caos-tools/linux-swift`: `swift build`, `swift test --filter <Name>`. Always pass `root="sources/<repo>/<layer>"` (an imported source-tree commit layer), `-derivedDataPath "$CAOS_DERIVED_DATA"` to `xcodebuild`, and `--set "$CAOS_SIM_SET"` to `xcrun simctl`.
- `caos-tools/macos-gui`: Runs `cmd` (`sh -c`, 300s bounded timeout) serialized 1-at-a-time in the Mac Mini Aqua GUI session (`caos-ax status|open-url|windows|move-window|tree|press`, `screencapture`, `osascript`, desktop app UI testing) over `root="sources/<repo>/<layer>"`.
- `caos-tools/macos-iphone-paired`: Runs `cmd` (`sh -c`, 300s bounded timeout) serialized 1-at-a-time on the MacBook Pro connected to the paired physical iPhone (`xcrun devicectl`) over `root="sources/<repo>/<layer>"` (available only on `device:iphone-paired` runs).
