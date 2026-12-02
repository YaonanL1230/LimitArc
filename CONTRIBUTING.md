# Contributing to LimitArc

Start a short branch from `main` such as `fix/quota-refresh` or `feat/menu-shortcut`. Describe how to reproduce the bug or verify the feature in your pull request. Use a commit subject such as `fix(quota): keep the last reading on timeout`.

Run `bash tests/run_all.sh` on macOS before submitting. GitHub CI runs the headless tests and builds the app. The local suite also exercises the menu UI. Use synthetic account data in tests, logs, and screenshots.

For a release, update `VERSION` and increment `BUILD_NUMBER` in [src/app_version.py](src/app_version.py). Use a patch version for fixes, a minor version for compatible features, and a major version for breaking changes. After the checks pass, commit the version update separately, create an annotated `vX.Y.Z` tag on that commit, and publish its GitHub Release.
