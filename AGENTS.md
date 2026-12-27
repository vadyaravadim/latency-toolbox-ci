# latency-toolbox-ci

Maintainer notes for coding agents and the maintainer. Contributors start with
[CONTRIBUTING.md](https://github.com/vadyaravadim/.github/blob/main/CONTRIBUTING.md).

The shared CI and release pipeline of the six RigPolice Latency Toolbox scripts (cpu-parking-disabler,
msi-mode-utility, remove-hidden-devices, gamedvr-fso-disabler, timer-resolution-utility,
interrupt-affinity-utility). Each calls `.github/workflows/pipeline.yml` from two thin workflows: `ci.yml`
(push and pull request, `contents: read`) and `release.yml` (dispatch; `contents`, `id-token` and
`attestations` write; passes `NUGET_API_KEY`). Both are pinned to the same full SHA of a tagged commit here,
with the version as a comment. This repo runs its own pipeline too (`ci.yml` calls `./.github/workflows/pipeline.yml`).

**Nothing - tag, release, Gallery version, attestation - is written before every gate passed on the same
commit.** The `release` job `needs:` `psanalyzer`, `ascii` and `pester` and runs only on `workflow_dispatch`.
"Check the Gallery key is passed" stays the FIRST release step, before attest: `NUGET_API_KEY` has to be
`required: false` because `ci.yml` calls the same file without it, so this step is what makes a missing
mapping fail before anything is written.

**The `release` job declares no `permissions`: it takes the caller's grant.** A job that asks for more than
the caller grants fails the run at startup, and the docs do not exempt a job skipped by `if`.

**The `release` job runs in the calling repository's `release` environment, which only `main` may use.** Each
script repo keeps `NUGET_API_KEY` there and no repository secret of that name; `release.yml` still passes it
by name. A dispatch from any other branch fails at the environment before the first step, so "Release only
from main" is the backstop for a repo whose environment is missing (a run creates a missing environment
without rules). Create the environment in every new caller with the custom branch policy `main`. The policy
binds administrators too: "Allow administrators to bypass configured protection rules" only lets an admin start
a job that waits for a reviewer or a wait timer, and these environments have neither, so the box stays at its
default. Untick it if a reviewer or a timer is ever added.

**The Pester job skips at step level when the repo has no `*.Tests.ps1`, never at job level.** A skipped job
would skip the release too (`needs:`). Pester itself exits 1 on zero test files.

**Inside `pipeline.yml` the `github` context, `GITHUB_REPOSITORY`, `GITHUB_SHA` and `actions/checkout`'s
defaults are the caller's.** Files of this repo come only from the second checkout at
`job.workflow_repository` / `job.workflow_sha` into the `CENTRAL_DIR` path. A `./` path would resolve against
the caller's workspace.

**The script is `<repo name>.ps1`, taken from `github.event.repository.name`.** The only input is
`version`, passed by the caller's `release.yml` dispatch; `ci.yml` calls without it. A missing or non-`X.Y.Z`
value fails the release before anything is written.

**`PSScriptAnalyzerSettings.psd1` is the family file.** Each script repo keeps a byte-identical copy and the
lint job compares it with this repo's at the pinned commit, so a change here ships with a copy into all six.
Lint also fails unless every call of this repo in the caller's workflows pins the commit the run uses, so
`ci.yml` and `release.yml` are bumped together; Dependabot proposes it monthly.

**The Pester preview leg (`7.7.0-rc.1`) is `continue-on-error`: red without blocking.** Nothing bumps that
pin - move it by hand, with its `sha256` (the zip's digest on its release page): to the final release when
it ships, and once `windows-latest` itself ships that version, on to the next preview, or drop the leg if
there is none.

**PSScriptAnalyzer and Pester come from their PowerShell Gallery packages, checked against a pinned SHA512
and imported by path - never `Install-Module`.** One script does it: the `run:` of "Get PSScriptAnalyzer" is
the YAML anchor `get_gallery_module` and "Get Pester" is its alias, so the anchored step must stay above the
alias. Each Get step holds `MODULE_VERSION` and `MODULE_SHA512`: bump both, the hash copied verbatim from the
Gallery's `PackageHash` (`https://www.powershellgallery.com/api/v2/Packages(Id='<name>',Version='X.Y.Z')`).
A version the Gallery does not have is answered with its newest package, not a 404, so only the hash check
keeps a mistyped version from loading other bytes. Importing by path is what puts the pinned version ahead of
Pester 3.4.0 (built into 5.1) and the runner image's own copies; `Install-Module Pester` cost the 5.1 leg a
median 106 s per run. The download retries 3 times, 20 s apart, and `-Verbose` logs each retry: during a burst
of reruns on 2026-11-10 the Gallery's Azure Front Door answered `The request is blocked.` to 3 of ~24
downloads while runners in the same minute got through. Whether a retry outlasts such a block is not proven
yet - the first retry line in a log will tell. The release job's "Get PowerShellGet" is a third alias: the
publish step imports that PowerShellGet (2.2.5, the version PowerShell 7.6 bundles) by path, and "Load the
pinned PowerShellGet" imports it once before anything is written, so a dispatch on `main` proves it;
PackageManagement still comes from the image's PowerShell.

**The ruleset "main" of this repo and of each script repo requires `ci / psanalyzer`, `ci / ascii`,
`ci / pester (5.1)` and `ci / pester (runner)` from GitHub Actions before `main` moves, and the
`pull_request` rule requires every change to land through a pull request.** A commit made on `main` itself
is rejected, and so is any direct push, a local merge included: merge the pull request on GitHub
(`gh pr merge`); the branch must be up to date with `main` (strict checks). A commit made on `main` locally
goes to a branch first (`git push origin main:<branch>`), then through a pull request. A name is the
caller's job `ci` plus a job here, the Pester one from its `name:` and the leg's `ps`. Renaming one of them
makes every merge to `main` fail until the ruleset lists the new name: swap it in this repo's ruleset right
before the rename pull request merges, and in each script repo's right before its pin-bump pull request
merges. A new blocking job or leg gates nothing until it is added to all seven
rulesets. The preview leg stays out: it is red without blocking, and its name moves with its pin.

**Release a version here only after `ci` is green on that commit AND a script repo branch pinned to it has
passed `ci` and a branch dispatch of its `release.yml` failed at the `release` environment ("is not allowed to
deploy to release") with every gate job green.** Merge this repo's change pull request on GitHub with a
merge commit (`gh pr merge --merge`), so the probed commit stays on `main`, then tag that commit:
`gh release create vX.Y.Z --target <sha> --title vX.Y.Z --generate-notes`.
After each pin bump a dispatch on `main` with an already-released version must stop at "Check the version is
not released yet"; a dispatch with a new higher version is a real release.

**Release notes are generated by GitHub from merged pull requests.** The release job calls the
`generate-notes` API, with the previous version tag found via `git describe` matching `v[0-9]*` so
`bench-data-*` tags are skipped, and the release fails when the generated body holds no `/pull/<n>` link.
Changes therefore land through pull requests with user-facing English titles. Tags are immutable (tag ruleset plus immutable releases): a mistake is fixed by the next
version, never a retag.

**Never rename or delete this repository.** GitHub does not redirect a renamed reusable workflow, so every
caller breaks.
