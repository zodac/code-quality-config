The updater now leaves the Maven artifacts alone that `update.conf` holds. Until now it only did so for the parent of `pom.xml`. `HOLD` takes the
name of the artifact, or of the property with its version.

It also names the Maven versions that it can't update, as they aren't in a property, and reports those that it updates in a module's `pom.xml`.
