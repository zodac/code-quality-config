**New: two sets of rules for Python.** Production code keeps the strict rules. Scripts, which are the files in a directory `scripts`, `tests`, `.github`
or `.claude`, get `python/ruff-scripts.toml`, without the need for types and docstrings. Nothing to do, unless a directory's name is misleading:
`PYTHON_PRODUCTION` and `PYTHON_SCRIPTS` in `gate.conf` correct that.

The strict rules no longer ask for a copyright notice in every file, nor for a `Returns` section in a docstring of one line.
