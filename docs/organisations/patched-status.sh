#!/bin/sh
# Licensed under GPL-3.0-only. See LICENSE.
# Reads the status report Patched writes when the StatusReport setting is on, and prints one value from it.
# Use it as a Jamf Pro extension attribute or an Intune custom attribute: one copy for each value you want.

# What to print:
#   summary      one line of text
#   outstanding  how many apps have an update that isn't installed (a whole number)
#   security     how many of those are known security fixes (a whole number)
#   oldest-days  days since Patched first saw the longest outstanding one (a whole number)
#   last-check   when Patched last checked, in UTC, as YYYY-MM-DD hh:mm:ss (a date)
FIELD=summary

# jamf or intune
MDM=jamf

FIELD=${PATCHED_FIELD:-$FIELD}
MDM=${PATCHED_MDM:-$MDM}

# The newest report from anyone who uses this Mac. Links and anything that isn't an ordinary, small file are skipped.
newest=
newest_time=0
for file in "${PATCHED_USERS_FOLDER:-/Users}"/*/"Library/Application Support/Patched/status-report.json"; do
    # Anyone can write to the Shared folder, so nothing there is a person's report.
    case $file in */Shared/Library/*) continue ;; esac
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    [ "$(/usr/bin/stat -f %z "$file")" -le 4194304 ] || continue
    time=$(/usr/bin/stat -f %m "$file")
    if [ "$time" -gt "$newest_time" ]; then newest=$file; newest_time=$time; fi
done

# The file belongs to the person using the Mac, so only a plain number or a date is ever passed on from it.
value() { [ -n "$newest" ] && /usr/bin/plutil -extract "$1" raw -o - "$newest" 2>/dev/null; }
number() { value "$1" | /usr/bin/grep -Ex '[0-9]{1,6}'; }
moment() { value "$1" | /usr/bin/grep -Ex '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'; }

last_check=$(moment lastCheckAt | /usr/bin/sed 's/T/ /; s/Z//')
outstanding=$(number counts.outstanding)
security=$(number counts.security)

case $FIELD in
    outstanding) result=$outstanding ;;
    security) result=$security ;;
    last-check) result=$last_check ;;
    oldest-days)
        oldest=$(moment oldestOutstandingSince)
        if [ -n "$oldest" ]; then
            result=$((($(/bin/date +%s) - $(/bin/date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$oldest" +%s)) / 86400))
        elif [ -n "$outstanding" ]; then
            result=0
        else
            result=
        fi ;;
    *)
        if [ -n "$outstanding" ] && [ -n "$last_check" ]; then
            result="$outstanding outstanding, $security security, $(number counts.held) held, last checked $last_check UTC"
        else
            result="No report"
        fi ;;
esac

if [ "$MDM" = jamf ]; then echo "<result>$result</result>"; else echo "$result"; fi
