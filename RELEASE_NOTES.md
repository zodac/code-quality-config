**To do when you update:** only for an Android app. Nothing else needs a change.

- Remove `ANDROID_BUILD` and `NDK_PROOF_TASKS` from `update.conf`, and `UPDATE_SKIP_BUILD` from the environment. They do nothing any more.
- Run `code-quality-config/scripts/android/ci/check_ndk.sh` after the build in the workflow that updates the versions, and before a release.

What changes:

- **The Android updater applies every new version, and leaves it to CI to find out whether the project works with it**, like all the other
  updaters. It used to build the app and take back a version that broke it, and the job still passed, so nobody was told. Now the job fails.
- **A version that can't be used yet is held by you**: with `HOLD[name]="why"` for `compileSdk`, `ndk`, `gradle`, `java` and the plugins in
  `settings.gradle.kts`, or with `# @update hold` in the version catalog.
- **A library that needs a newer compileSdk or Android Gradle plugin than there is** is now in the list of versions that were not applied.
