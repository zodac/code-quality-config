# To do

- **A type checker for production Python.** Ruff requires that types are written, but nothing checks that they are right. Add one (mypy or Pyright, say)
  to the `python` step, for production code only, and enable it in the projects that have any: tracker-profiles (`python/`), ai-sandbox (`host/`,
  `image/final/`) and homelab (the Python files in `docker/`).
