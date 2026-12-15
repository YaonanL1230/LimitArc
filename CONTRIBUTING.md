# Contributing to LimitArc

Start a short branch from `main` such as `fix/quota-refresh` or `feat/menu-shortcut`. Describe how to reproduce the bug or verify the feature in your pull request. Use a commit subject such as `fix(quota): keep the last reading on timeout`.

Run `bash tests/run_all.sh` on macOS before submitting. GitHub CI runs the headless tests and builds the app. The local suite also exercises the menu UI. Use synthetic account data in tests, logs, and screenshots.

## Documentation and releases

Keep the [English README](README.md) and [Chinese README](README_ZH.md) aligned on setup, defaults, permissions and common questions. Put detailed behavior, recovery steps and protocol changes in the [reference](docs/REFERENCE.md). Check menu names against the actual Simplified Chinese interface.

Draft [release notes](docs/RELEASE_NOTES.md) in both languages against the previous tag. Lead with the user-visible changes, then cover upgrade steps and compatibility limits. Keep the draft label until the version is confirmed.

For a release, update `VERSION` and increment `BUILD_NUMBER` in [src/app_version.py](src/app_version.py). Use a patch version for fixes, a minor version for compatible features, and a major version for breaking changes. After the checks pass, commit the version update separately, create an annotated `vX.Y.Z` tag on that commit, and publish the matching notes with its GitHub Release.

## Commit and tag privacy

Copy your GitHub-provided noreply address from **Settings → Emails** and set this repository's `user.email` to that address with `git config --local user.email "<your GitHub noreply address>"`. For merges performed on GitHub, enable **Keep my email addresses private** before merging. **Block command line pushes that expose my email** adds a check for command-line pushes.

Before pushing, fetch `origin` and run `git log --format='%h %an <%ae> | %cn <%ce>' origin/main..HEAD` locally. Check the author and committer of every outgoing commit. Where branch rules permit, a local fast-forward merge followed by a normal push preserves those reviewed identities. For a GitHub merge, fetch the resulting commits and check both fields again before tagging the release. Check the annotated tag with `git for-each-ref --format='%(taggername) %(taggeremail)' refs/tags/vX.Y.Z` before pushing it.
