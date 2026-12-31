Everything that the projects still had copies of is now shared from here. Nothing changes for a project until it uses it; the
[guide](https://github.com/zodac/code-quality-config/blob/master/scripts/README.md) explains each one:

- **The monthly update is one workflow**, `monthly_update.yml`, that a project calls in a few lines.
- **Release scripts**: `release/notes.sh` writes a release's text, and `release/bump.sh` moves the version on.
- **A commit message hook**, `hooks/commit-msg.sh`.
- **Scripts for the workflows of Android apps**, in `android/ci`.
- **A project's own Docker image needs no `HOLD` any more**: the updater leaves it alone.
