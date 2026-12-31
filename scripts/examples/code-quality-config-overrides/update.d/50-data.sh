# shellcheck shell=bash
# An example of an update of the project's own. The number decides when it runs: after the images (20), before the actions (90).

add_update data "The list of countries"

update_data() {
    local old new
    old="$(jq -r .version data/countries.json)"
    curl_get https://example.com/countries.json > data/countries.json
    new="$(jq -r .version data/countries.json)"
    # Prints the change, and adds it to the summary of the commit
    report "countries" "${old}" "${new}"
}
