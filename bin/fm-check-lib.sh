# shellcheck shell=bash
# Shared naming for the check contract's per-check state.
# Usage: . bin/fm-check-lib.sh
#
# bin/fm-watch.sh's header owns the check contract itself (rule 3: a check MAY declare its
# own "# fm-check-interval: <seconds>" minimum). The watcher gates each check on a per-check
# last-run stamp under state/, so the stamp survives a watcher restart - and the writer of a
# check must be able to remove that stamp when it removes the check, or a stale stamp
# outlives its session and delays a re-armed check's first run by a whole interval.
#
# Both sides therefore derive the path from HERE rather than each spelling the rule out:
# hand-building it in two files let them disagree the moment a name mapped differently (a
# project name containing a dot maps every dot, so bin/fm-observe.sh removed a path the
# watcher never wrote).
#
# The mapping must also be INJECTIVE, or two live checks share one stamp and each starves the
# other for a whole interval whenever the sweep runs the first. A bare "every dot becomes an
# underscore" is not: a project name may carry both (bin/fm-observe.sh's valid_project_name),
# so observing "my.app" and "my_app" collided on one stamp. Escaping the underscore first
# (`_` -> `__`, then `.` -> `_d`) makes every `_` in the output the start of an escape, so the
# name decodes unambiguously and no two check names can ever map to the same stamp.

# fm_check_stamp <state-dir> <check-script path or bare name>
fm_check_stamp() {
  printf '%s/.last-check-%s\n' "$1" "$(basename "$2" | sed 's/_/__/g; s/\./_d/g')"
}
