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

- **Mac app:** `make test`
- **iPhone and iPad app:** `make mobile-test`
- **Shared code:** `make shared-check`
- **Windows app:** the tests run on every pull request that touches it

The Mac and mobile tests don't run on GitHub, so say in the pull request which ones you ran.
