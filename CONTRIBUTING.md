# Contributing to Tuff

These rules apply to you and to any coding agent you use.

1. Fork the repo, or make a branch if you have access. Start from the latest `main`.
2. Fix or add one thing per pull request. For anything big, open an issue first so we can agree on it.
3. Check that it works (see below).
4. Open a pull request into `main`. Say what the problem was, what you changed and how you checked it. Add before and after screenshots if it changes how something looks.

Your pull request is reviewed, then squashed into one commit. Merging doesn't publish anything. Releases and the website go out separately.

## Leave these alone

- Leave out version numbers and release notes. Those are set on `main` at release time.
- Never push to `live`. That branch is the public site, and only the maintainer updates it.
- Don't mix in unrelated cleanup or reformatting.

## Check your change

- **Mac app:** `make build` locally; the unit tests (`make test`) run automatically in CI on every push and pull request that touches `desktop/` or `shared/`
- **iPhone and iPad app:** `make mobile-build` locally; the unit tests (`TuffTests`) run automatically in CI on every push and pull request that touches `mobile/` or `shared/`
- **Shared code:** `make shared-check` (also runs in CI)
- **Windows app:** the tests run in CI on every push and pull request that touches `windows/`, `core/`, or `shared/`
