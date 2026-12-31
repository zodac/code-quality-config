# shellcheck shell=bash
# markdownlint, on every Markdown file. RELEASE_NOTES.md isn't a document but a fragment of a release's text, and often empty.

add_step markdown "markdownlint on the Markdown files" '*.md' ':(exclude)*RELEASE_NOTES.md'

step_markdown() {
    local rules
    rules="$(rules_for markdown markdown/.markdownlint.json)"
    run_image markdownlint --config "${rules}" "${@}"
}
