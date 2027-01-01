#!/bin/sh
# Writes src/testdata/queries.txt: what PostgreSQL 17 answers to each statement of
# src/testdata/queries.sql, run in order. Usage: tools/generate_query_results.sh [psql options]
#
# `@ ` and the statement are followed by the rows and the command tag, or by `! SQLSTATE message`
# with the detail after ` | `. Tables with the same names are dropped first.
set -eu
cd "$(dirname "$0")/.."
psql="${PSQL:-psql} -X -At -P null=null -v VERBOSITY=verbose"

tables=$(sed -n 's/^create table \(if not exists \)\{0,1\}\([a-z]*\) .*/\2/p' src/testdata/queries.sql | sort -u | paste -sd, -)
$psql "$@" -q -c "set client_min_messages = error; drop table if exists $tables"

while IFS= read -r statement; do
    printf "\\\\echo '@ %s'\n" "$(printf '%s' "$statement" | sed "s/'/''/g; s/\\\\/\\\\\\\\/g")"
    printf '%s;\n' "$statement"
done < src/testdata/queries.sql | $psql "$@" 2>&1 | awk '
    function finish() { if (error != "") print error; error = "" }
    /^ERROR: / { state = substr($2, 1, 5); sub(/^ERROR:  [0-9A-Z]+: /, ""); error = "! " state " " $0; next }
    /^NOTICE: / { sub(/^NOTICE:  [0-9A-Z]+: /, ""); print "NOTICE: " $0; next }
    /^DETAIL: / { error = error " | " substr($0, 10); next }
    /^(LOCATION: |HINT: |[A-Z]+ NAME: |LINE 1: | +\^$)/ { next }
    { finish(); print }
    END { finish() }
' > src/testdata/queries.txt
