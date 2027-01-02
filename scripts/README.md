# Gate and updater

Two scripts that every project shares, so that a project doesn't need its own:

- [`gate.sh`](./gate.sh) runs every lint and check that applies to the project.
- [`update.sh`](./update.sh) moves every version that the project pins to the newest one.

Both look at what is in the project, and do only what it needs: a project without Python files has no Python lint. The versions of the
linters are in [`lib/images.sh`](./lib/images.sh), next to the rules, so a project gets both by moving to a new tag of this repository.

`--help` explains the options of each script. `--list` shows what would run in the project, what wouldn't, and why.

## Add them to a project

1. Add this repository as a submodule named `code-quality-config`, on its newest tag.
2. Add the two wrappers, which give the CI, git hooks and people one place to call:

   ```bash
   #!/bin/bash
   # .github/scripts/lint_and_tests.sh: the gate. See code-quality-config/scripts/README.md.
   set -euo pipefail
   cd "$(dirname "${BASH_SOURCE[0]}")/../.."
   exec code-quality-config/scripts/gate.sh "${@}"
   ```

   `.github/scripts/update_dependency_versions.sh` is the same, with `update.sh`.

3. Run `.github/scripts/lint_and_tests.sh --list`, and then without `--list`.
4. If a step fails on old code that can't be fixed now, skip it in `gate.conf` with the reason (see below).

A workflow needs `submodules: true` in its checkout.

## Update every month

[`monthly_update.yml`](../.github/workflows/monthly_update.yml) is a workflow that every project calls. It runs the updater, then the gate, and
pushes only if both pass. The new versions never run beside a token that can write. The project's own workflow is just this:

```yaml
name: Monthly Dependency Update

on:
  schedule:
    - cron: "0 3 2 * *" # a day after this repository and ai-sandbox release their own updates
  workflow_dispatch:

permissions:
  contents: read

jobs:
  update:
    uses: zodac/code-quality-config/.github/workflows/monthly_update.yml@1.9.0
    secrets:
      APP_PRIVATE_KEY: ${{ secrets.APP_PRIVATE_KEY }}
```

The updater moves that version too, together with the submodule. `with:` changes what it does:

| Input                | What it does                                                                                               |
|----------------------|------------------------------------------------------------------------------------------------------------|
| `gate-arguments`     | Arguments of the gate. Default: `--all`                                                                    |
| `environment`        | Variables for the gate and `prove`: a line of `NAME=value` each                                            |
| `prove`              | More commands that must succeed, such as `ai-sandbox/sandbox.sh build`                                     |
| `protected`          | Files that the update may never change, as git pathspecs, one on each line. If one does, nothing is pushed |
| `private-submodules` | Private repositories that are submodules, as names separated by commas (see below)                         |
| `commit-subject`     | The first line of the commit's message. Default: `[CI] Updating dependency versions`                       |
| `timeout-minutes`    | For the update and the gate. Default: 45                                                                   |

A project with a private submodule names its repository in `private-submodules`, and the checkout then uses a token of the GitHub App that can
only read. The App must be installed on that repository, in the same organisation. The updater runs without that token, so hold the submodule in
`update.conf` as well, by its path: `HOLD[my-data]="private, and has no releases"`.

## Update the licence every year

Every project has a `LICENSE` with the line `Copyright (c) <first year>-<last year> zodac.net`.
[`yearly_license.yml`](../.github/workflows/yearly_license.yml) writes the new year in it, and in the same line anywhere else, such as the headers
of Java files. The first year in those is `initial-year` in the project's `pom.xml`, or else the one in `LICENSE`. The push starts no other
workflow, so it releases nothing. The project's own workflow:

```yaml
name: License Year Update

on:
  schedule:
    - cron: "30 0 1 1 *" # 1 January
  workflow_dispatch:

permissions:
  contents: write

jobs:
  update:
    uses: zodac/code-quality-config/.github/workflows/yearly_license.yml@1.10.0
```

A project whose build checks its headers can run that check before the push: `gate-arguments: java`, under `with:`.

## Release scripts

For the workflow that releases a project, from the project's root and with the full history (`fetch-depth: 0`, `submodules: true`):

- [`release/notes.sh`](./release/notes.sh) writes the release's text to the step's output `body`: `RELEASE_NOTES.md`, the Docker image (`--image`),
  and the commits since the previous release by category. Run it before the tag is made.
- [`release/bump.sh`](./release/bump.sh) `<released version>` commits the next patch version to `VERSION` and every `pom.xml`, and empties
  `RELEASE_NOTES.md`. It doesn't push.
- [`hooks/commit-msg.sh`](./hooks/commit-msg.sh) is a hook for git that requires the `[Category] text` that those notes are grouped by.

[`publish.yml`](../.github/workflows/publish.yml) of this repository uses the first two.

## Scripts for an Android app's workflows

In [`android/ci`](./android/ci), for a GitHub runner, from the project's root. Each explains itself at its top:

- `sdk_packages.sh` prints the SDK packages that `gradle/android-sdk.properties` asks for, so that no workflow pins them.
- `emulator.sh` starts and stops a headless emulator, of the version that the sandbox has (`EMULATOR_API` in its Dockerfile).
- `check_ndk.sh` checks that the NDK can process the app's native libraries, as Gradle only warns when it can't. Run it after the build in the
  workflow that updates the versions, and before a release.
- `watch_checks.sh` stops a long job once another job of the run has failed.
- `install_imagemagick.sh` installs the ImageMagick that the sandbox's `android` layer has.

## Change what they do

Everything about one project is in its `code-quality-config-overrides` directory. Copy what you need from
[`examples`](./examples/code-quality-config-overrides):

```text
code-quality-config-overrides/
├── README.md      why the project differs
├── gate.conf      settings of the gate
├── gate.d/        steps of the project's own
├── update.conf    settings of the updater
└── update.d/      updates of the project's own
```

Rules files that the project has of its own (Checkstyle suppressions, for example) belong there too.

### Settings of the gate

`gate.conf` is Bash. A name that isn't a step is an error, so a setting can't be left behind unnoticed.

| Setting                  | What it does                                                                                      |
|--------------------------|---------------------------------------------------------------------------------------------------|
| `SKIP[step]="why"`       | Doesn't run the step, and says so on every run. Naming the step still runs it                     |
| `EXCLUDE[step]="path/*"` | Leaves files out: git pathspecs separated by spaces. `EXCLUDE[all]` is for every step             |
| `RULES[step]="file"`     | Uses the project's rules instead of the shared ones                                               |
| `CHANGED_ONLY=true`      | Runs only the steps whose files changed since the last `X.Y.Z` tag. `--all` runs them all         |
| `MAVEN_GOALS=(goals)`    | What the `java` step runs. Default: `clean install -Dall`, as parent-pom lints in `install` too   |
| `GO_FLAGS="-tags=x"`     | More of Go's flags, for the Go steps                                                              |
| `PYTHON_PRODUCTION=(…)`  | Patterns of the Python files that are production code, although their directory says script       |
| `PYTHON_SCRIPTS=(…)`     | Patterns of the Python files that are scripts, although their directory doesn't say so            |

A change of the submodule, the overrides (but not their Markdown) or the wrapper runs every step, even with `CHANGED_ONLY`.

### Python: production code and scripts

The `python` step has two sets of rules. [`python/ruff.toml`](../python/ruff.toml) is for production code, and requires docstrings and types.
[`python/ruff-scripts.toml`](../python/ruff-scripts.toml) is the same, less what a script doesn't need.

A file is a script if it is in a directory `scripts`, `tests`, `.github` or `.claude`, at any depth. Everything else is production code. What the
project ships or runs for its users is production code, wherever it is: name it in `gate.conf` if its directory says otherwise. A pattern there is
one of Bash, for the whole path: `PYTHON_PRODUCTION=("docker/*")`. It wins over `PYTHON_SCRIPTS`. `RULES[python]` replaces only the rules for
production code.

If one finding is wrong, or the code is that way on purpose, write `# noqa: <rule>` on the line, with the reason in a comment.

### Settings of the updater

| Setting               | What it does                                                                                                               |
|-----------------------|----------------------------------------------------------------------------------------------------------------------------|
| `SKIP[update]="why"`  | Doesn't run the update, and says so                                                                                        |
| `HOLD[name]="why"`    | Leaves one version alone: an image, Action, Maven artifact or npm package, a submodule's path, `java`, `playwright`        |
| `IMAGE_FILES=(paths)` | More files that pin images, as `"image:version"` or `image: image:version`. Dockerfiles always count                       |
| `ACTIONS_APPLY=false` | Only reports new versions of GitHub Actions                                                                                |
| `NPM_PINS=true`       | Also moves the npm packages that `package.json` pins to one version, within their major                                    |
| `PROTECTED=(paths)`   | Files that are never updated, as git pathspecs. If one changes all the same, the run fails                                 |

A Maven artifact is held by its name or by the name of the property with its version, which then stays for everything that uses it. A version in a
`pom.xml` that isn't in a property is never updated, so the updater says which ones there are. Hold those that are meant to be that way.

An update never builds the project, and never takes a version back because something fails with it. The job fails instead, and nothing is pushed
until the project works with the new version, or holds the old one.

An Android project has more: `ANDROID_APP="app/android"` is the directory of the app, and `HOLD` also takes `compileSdk`, `ndk`, `gradle` and the
name of a plugin in `settings.gradle.kts`. A library that declares that it needs a newer compileSdk or Android Gradle plugin than there is waits
for it, and is reported. The update needs the project to be laid out as described in [`update.d/70-android.sh`](./update.d/70-android.sh), and in
the version catalog it follows these comments, on the line above a version:

| Comment                                                  | What it does                                                                       |
|----------------------------------------------------------|------------------------------------------------------------------------------------|
| `# @update hold`                                         | Leaves the version alone                                                           |
| `# @update follows <version>: <artifact> -> <artifact>`  | Uses the version of the second artifact that the first one depends on              |
| `# @update matches <version>: <artifact> -> <artifact>`  | Uses the newest version of the first that depends on the second as `<version>` has |

### Add a step or an update

Add a file to `gate.d` or `update.d`. It is a module, just like the shared ones in [`gate.d`](./gate.d) and [`update.d`](./update.d):

```bash
# shellcheck shell=bash
add_step sql "Checks the migrations" '*.sql'

step_sql() {
    run_image example/sql-linter:1.2.3 lint "${@}"
}
```

- `add_step <name> <title> [pathspec...]` adds a step that runs `step_<name>`, with the files that match as its arguments. Without
  pathspecs it always runs. In the function's name, `:` and `-` become `_`.
- `also_runs_for <name> <pathspec...>` names more files whose changes must run the step again, for `CHANGED_ONLY`.
- `add_update <name> <title> [pathspec...]` does the same for the updater, with `update_<name>`.
- `ignores_lines <name> <pattern...>` names lines (`grep -E`) whose change doesn't make the step run again: comments, for example.
- `runs_after <name> <step...>` makes a step wait for others, if those run too. If one of them fails, it doesn't run.
- `runs_alone <name>` runs a step when all others are done, with nothing beside it: for performance tests, for example.
- Any `docker run` options that a step needs for `run_image` go in a `local -a DOCKER_ARGS`.
- `project_image golang -trixie` is the version of Go in the project's Dockerfiles, with that suffix. `node` works too.
- `cache_dir <name>` is a directory that is kept between runs.
- The function runs from the root of the project, and stops at its first command that fails.
- When the gate is stopped, or fails with `--exit-on-failure`, everything that a step has started gets a TERM signal, and has the time to
  clean up.
- Steps run at the same time as each other, so they can't share a container's name or a build directory. Updates run one at a time, in
  the order of their file names.

| For steps                     | What it does                                                                                  |
|-------------------------------|-----------------------------------------------------------------------------------------------|
| `run_image <image> <args...>` | Runs a container in the project, which is read-only to it                                     |
| `rules_for <step> <file>`     | The project's rules file (`RULES`), or else the shared one                                    |
| `scan_image <image>`          | Scans an image that the step has built with Grype. `RULES[grype]` is what the project ignores |

| For updates                          | What it does                                                                   |
|--------------------------------------|--------------------------------------------------------------------------------|
| `report <name> <old> <new>`          | Prints the version, and adds it to the summary if it changed                   |
| `note <text>`                        | Records a new version that was found but not applied                           |
| `replace_text <old> <new> <file...>` | Replaces a text, but not where it is part of a longer version                  |
| `latest_release <owner/repo>`        | The tag of a GitHub repository's latest stable release                         |
| `image_tags <image>`                 | Every tag of a Docker image                                                    |
| `add_check <function>`               | A check of the result, which fails the whole run: for versions that must match |

### Replace a step or an update

A file with the same name as a shared module replaces it: `gate.d/python.sh` in the project is used instead of `scripts/gate.d/python.sh`.
Prefer a setting where one will do, as a replacement no longer gets the improvements made here.

## Change the scripts themselves

Every push to `master` that isn't only documentation is a release, which all projects then get. So the gate here also runs
[`tests/run_tests.sh`](./tests/run_tests.sh), and nothing is released if it fails. A check that would fail in projects that pass today needs
a `SKIP` in each of them, in the same change that moves them to the new tag.
