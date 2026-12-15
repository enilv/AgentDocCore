# Contributing

Thanks for your interest in AgentDocCore.

## What helps most

- **Search-quality cases**: a question, the document passage that should have
  been found, and what was returned instead. Synthetic documents only —
  never attach personal documents.
- **Bug reports** with the platform, OS version, and a minimal reproduction.
- **Ranking or rewrite improvements** that come with before/after numbers
  from the regression harness (`SearchRegressionService`).

## Ground rules

- The core stays on-device: no network calls, accounts, or analytics in this
  package.
- No personal data in code, tests, or fixtures. Use synthetic documents.
- Keep the pipeline stages behind their current boundaries; see
  `docs/ARCHITECTURE.md` before large changes.

## Secret and personal-data gate

This package is open source, so the gate is not optional:

- Activate the hook once per clone:
  `git config core.hooksPath .githooks`
  and `chmod +x scripts/scan-secrets.sh .githooks/pre-commit`
- Every commit must pass `scripts/scan-secrets.sh` (the pre-commit hook
  runs it on staged files and on the whole tree). CI runs the same scan.
- The scan rejects emails, absolute home paths, ad identifiers,
  API-key-shaped values, private-key headers, team/bundle IDs, and
  signing or credential files (certificates, provisioning profiles,
  `.env*`, storekit, entitlements). Synthetic fixtures only.
- Documentation that must describe a pattern marks the line with
  `scan-allow: <reason>`. Never allowlist a real value.
- Before publishing, the full git history is scanned as well
  for sensitive data. A secret that reached history is treated as
  compromised even if a later commit removes it.

## Development

Development requires Xcode 26 or later (iOS/macOS 26, Swift 6.2 tools);
earlier toolchains cannot read the package manifest.

```
swift build
swift test
sh scripts/build-examples.sh
```

The last command checks the README usage block and links the example
for macOS and iOS Simulator. It needs a full Xcode installation.
For changes to retrieval or evidence selection, run
`swift test --filter SearchQualityTests/testSyntheticBaseline`. Add new
synthetic questions with their expected pages, required facts and
refusals before adjusting rules. Compare the populated index with the
forced fallback and report initial scores separately from regression runs.

## Pull requests

Keep changes focused, describe the behavior change, and include test or probe
results. By contributing, you agree that your contribution is licensed under
the MIT License.
