#!/bin/sh
# Writes src/testdata/statements.txt: the columns that PostgreSQL 17 gives for each statement of
# src/testdata/statements.sql, or its error. Usage: tools/generate_statement_results.sh [psql options]
#
# A line with the statement is followed by `= name type, ...`, or by `! SQLSTATE position message`
# with the detail and hint after ` | `. Statements don't run, other than CREATE and DROP, which are
# rolled back.
set -eu
cd "$(dirname "$0")/.."
psql="${PSQL:-psql} -X -At -q -v VERBOSITY=verbose"

{
    echo "drop table if exists t;"
    echo "create table t(a int, b text, c numeric(5,2), d float8, e bool, v varchar(5));"
    while IFS= read -r statement; do
        echo "\\echo '@$(echo "$statement" | sed "s/'/''/g")'"
        case $statement in
            create* | drop*) printf 'begin;\n%s;\nrollback;\n' "$statement" ;;
            *) echo "$statement \\gdesc" ;;
        esac
    done < src/testdata/statements.sql
    echo "\\echo @"
    echo "drop table t;"
} | $psql "$@" 2>&1 | awk '
    function finish() { if (statement != "") print statement "\n" (error != "" ? "! " error : "= " columns) }
    /^@/ { finish(); statement = substr($0, 2); columns = ""; error = ""; next }
    /^ERROR: / { state = substr($2, 1, 5); message = $0; sub(/^ERROR:  [0-9A-Z]+: /, "", message); error = state " 0 " message; next }
    /^LINE 1: \.\.\./ { print "the position was cut: " statement > "/dev/stderr"; exit 1 }
    /^ +\^$/ { sub(/ 0 /, " " (length($0) - offset) " ", error); next }
    /^LINE 1: / { offset = 8; next }
    /^DETAIL: / { error = error " | " substr($0, 10); next }
    /^HINT: / { error = error " | " substr($0, 8); next }
    /^(LOCATION|NOTICE|The command|SCHEMA|TABLE)/ { next }
    { sub(/\|/, " "); columns = columns (columns == "" ? "" : ", ") $0 }
' > src/testdata/statements.txt
