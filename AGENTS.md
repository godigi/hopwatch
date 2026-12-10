# Agent Guidelines & Workflow Rules

## Batched Development & Release Workflow
Every change that lands on `main` represents a released version that users can download. The repository is structured so that version bumping, CHANGELOG updates, release tagging, and distribution are automated, batched, and predictable.

### 1. Local Iteration & Unreleased Changes
- **Never bump the version on individual edits, bug fixes, or small tweaks.**
- Keep developing and testing locally on the current baseline without changing version numbers.
- As work is completed, document changes cleanly under `## [Unreleased]` in `CHANGELOG.md` using human-readable bullet points (e.g. under `### Fixed`, `### Added`, or `### Changed`).
- To test changes locally, build and install using `make install-gui` (which bundles, signs with a stable identity, and installs to `/Applications/Hopwatch.app`), and relaunch it (`open /Applications/Hopwatch.app`).

### 1a. Release Notes & `CHANGELOG.md` Style
`CHANGELOG.md` feeds both the GitHub Release page and the in-app **What’s New** window directly — write for end users, not git diffs:
- **Short, plain-English titles (3–7 words):** e.g., `**macOS DNS Lookup Detection & One-Click Fix**`. Never append lists of source filenames, Swift/Python classes, or internal rule IDs in parentheses.
- **Concise descriptions (1–2 sentences per item):** Focus on what changed for the user and why it matters. Put implementation details, function names, shell commands, and internal refactors in commit messages rather than `CHANGELOG.md`.
- **Group related polish & bug fixes:** Aim for 3–8 scannable items per release rather than sprawling audit buckets or per-file sub-bullets. Only mention a CLI flag or command when a user would actually run it (e.g., `hopwatch --repair=restart-lookups`).
- **Keep `[Unreleased]` curated:** When adding new work to an existing theme under `## [Unreleased]`, fold it into the existing user-facing bullet instead of appending a new technical sub-bullet.

### 2. Batched Milestone Releases
- Releases batch multiple improvements and fixes together into cohesive, organized releases (e.g. 3–6 clear bullet points per release), rather than micro-bumping for single commits.
- Version bumps and public releases occur **only** when a milestone or cohesive batch of work is completed **and the user explicitly asks or confirms cutting a release**.
- Bump levels follow Semantic Versioning based on what's in the batch:
  - `fix:` / bug fixes and polish (patch bump, e.g. 1.20.1 → 1.20.2).
  - `feat:` / substantial new capabilities (minor bump, e.g. 1.20.1 → 1.21.0).
  - Breaking changes (`BREAKING CHANGE:` or `feat!:`) (major bump, e.g. 1.20.1 → 2.0.0).

### 3. Automated Version Bump & Release (PR → `main`)
- `main` is protected by a GitHub ruleset (`main: reviewed PRs only`) requiring pull requests and passing checks (`bats`, `shellcheck`, `gui`). Direct pushes to `main` are blocked.
- When the user confirms shipping a batch of changes:
  1. Run local verification (`make ship-all` or `make lint && make test`, plus `make install-gui` to test the rebuilt app locally).
  2. Open a pull request against `main` with clear `## [Unreleased]` notes in `CHANGELOG.md` — **do not enable `--auto` merge yet**.
  3. Complete the **PR Review & CodeRabbit Triage Gate** (Section 3a below) before enabling auto-merge.
  4. Once the PR is merged into `main`, `.github/workflows/auto-version.yml` automatically runs `python3 -I scripts/bump.py --ci` using `RELEASE_DEPLOY_KEY`:
     - Inspects unreleased commits to determine the SemVer bump level (patch, minor, or major); skips cutting a release if all commits since the last tag are strictly internal (`chore:`, `docs:`, `ci:`, `test:`, `style:`, `build:`) unless a commit carries a breaking-change marker.
     - Updates version numbers in `bin/hopwatch`, `Casks/hopwatch.rb`, `CITATION.cff`, `gui/Sources/HopwatchGUI/VerifyMode.swift`, and `examples/sample-output.json`.
     - Rolls `CHANGELOG.md`'s `[Unreleased]` section into the new version header with today's date and links.
     - Pushes the `chore(release): bump version to X.Y.Z` commit and annotated git tag `vX.Y.Z`, then dispatches `.github/workflows/release.yml` to build, sign, notarize, checksum (`SHA256SUMS.txt`), and publish the GitHub Release.

### 3a. PR Review & CodeRabbit Triage Gate (Required Before Merge)
CodeRabbit runs automatically on every PR and posts findings as `COMMENTED` reviews (which do not block `--auto` merge on their own). Before merging or enabling `--auto` merge on any PR:
1. **Wait for all checks & CodeRabbit to succeed on the current HEAD commit:** Check `gh pr view <N> --json headRefOid,statusCheckRollup` (or wait reactively with `gh event listen`) until `bats`, `shellcheck`, `gui`, and `CodeRabbit` all complete with `conclusion == "SUCCESS"` on the current HEAD (if CodeRabbit skipped or failed, re-request review before proceeding).
2. **Fetch and read all review comments & review bodies:** Run both `gh api repos/godigi/hopwatch/pulls/<N>/comments --paginate` (inline diff comments) and `gh api repos/godigi/hopwatch/pulls/<N>/reviews --paginate` (review-level summaries/findings), and inspect every finding.
3. **Triage honestly:**
   - **Fix immediately:** All **Major**, **Critical**, **Security**, crash/race, CI failure, and concrete functional-correctness findings, adding regression tests where appropriate.
   - **Optionally skip (with a brief note to the user):** Purely subjective style nits or heavy-lift refactors outside the PR's scope.
4. **Re-verify, push & re-check:** If you pushed follow-up fixes, run `make lint && make test-fast` (or `make test` for broad changes), push the commit, and repeat Steps 1–3 for the new commit so CodeRabbit reviews the fixes before merging. Once the latest commit has no remaining actionable findings, enable `gh pr merge <N> --auto --merge --delete-branch`.

### 4. Local Hooks (Unprotected Forks Only)
- `.githooks/pre-push` is kept as an opt-in local safeguard (`git config core.hooksPath .githooks` + `HOPWATCH_LOCAL_BUMP=1`) for unprotected forks/mirrors. On `godigi/hopwatch`, `auto-version.yml` owns version bumps upon PR merge.

### 5. Local Work vs. Remote Release Gate
- Development and testing are performed locally first on a feature branch. Changes are kept local until verified.
- **Never merge to `main` or cut a new release without explicit confirmation from the user.**
