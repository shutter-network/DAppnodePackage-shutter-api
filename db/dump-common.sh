#!/bin/bash

# Paths and checks for the dump volume, shared by the scripts of this image. Sourced, not run.
#
# backup/ is what DAppNode backs up and restores. state/ is private to the package's services: it is never backed up
# or restored. run/ holds the server's second socket, which other services reach through this volume.
#
# Only the db service changes owners here, at its start and before it reads or records anything. The other services
# wait for the server's socket in run/, which opens after that.

DUMP_ROOT=/var/lib/postgresql/dump
BACKUP_DIR="$DUMP_ROOT/backup"
STATE_DIR="$DUMP_ROOT/state"
DUMP_FILE="$BACKUP_DIR/keyper.dump"
OWN_DUMPS="$STATE_DIR/own-dumps"
VOLUME_SENTINEL="$STATE_DIR/volume-sentinel"
VOLUME_RECORD="$STATE_DIR/volume-record"

# A restore copies its files in as root, so the server's user could not read them otherwise. Only entries that do not
# belong to that user yet are changed: a chown sets a file's ctime even when the owner stays the same, and the ctime
# is what tells this install's own dump from a restored copy of it (dump_is_own).
prepare_dump_volume() {

    mkdir -p "$BACKUP_DIR" "$STATE_DIR" "$DUMP_ROOT/run"
    find "$DUMP_ROOT" \( ! -user postgres -o ! -group postgres \) -exec chown -h postgres:postgres {} +
    chmod 700 "$STATE_DIR"
}

# The dump file's inode number and ctime. Writing a file sets its ctime to the time of the write, and no program can
# set it back. A restore writes the file anew, so its ctime differs from the one recorded for the dump it copies,
# even when the content, the inode number and the mtime are the same.
dump_stat() {

    stat -c '%i|%z' "$DUMP_FILE" 2>/dev/null
}

# "sha256|inode|ctime" of the dump file, or nothing if there is none or it changed while it was read.
dump_record() {

    local before sum
    before=$(dump_stat) || return 1
    sum=$(sha256sum "$DUMP_FILE" 2>/dev/null | cut -d' ' -f1)
    if [ -z "$sum" ] || [ "$(dump_stat)" != "$before" ]; then
        return 1
    fi
    echo "$sum|$before"
}

# The volume's files were copied one by one since db last recorded them, as when Docker's data is moved to another
# disk: such a copy writes every file anew, state/ included, so the sentinel's inode number and ctime no longer match
# its record. A DAppNode restore writes only backup/ and leaves the sentinel as it is. The sentinel is an empty file
# that nothing writes after it is made; its record is a separate file, because writing a file sets its own ctime.
volume_copied() {

    [ -f "$VOLUME_RECORD" ] || return 1
    [ "$(stat -c '%i|%z' "$VOLUME_SENTINEL" 2>/dev/null)" != "$(cat "$VOLUME_RECORD")" ]
}

# Records the sentinel as it is now, and makes it first if there is none.
record_volume() {

    [ -f "$VOLUME_SENTINEL" ] || : > "$VOLUME_SENTINEL" || return 1
    stat -c '%i|%z' "$VOLUME_SENTINEL" > "$VOLUME_RECORD.tmp" && mv "$VOLUME_RECORD.tmp" "$VOLUME_RECORD"
}

# The dump in backup/ is one this install wrote or already loaded, so it holds nothing to load. state/own-dumps has
# the record of that dump. A line "pending|sha256|inode" names a dump that is being renamed into backup/: the rename
# keeps the inode and may change the ctime, so until the full record is written only the content and inode match.
# After a copy of the whole volume every inode and ctime is new and only the content can still be compared, so a
# dump with the content of the recorded one counts as own.
dump_is_own() {

    local record
    record=$(dump_record) || return 1
    [ -f "$OWN_DUMPS" ] || return 1
    if volume_copied; then
        grep -q -e "^${record%%|*}|" -e "^pending|${record%%|*}|" "$OWN_DUMPS"
        return
    fi
    grep -Fxq "$record" "$OWN_DUMPS" && return 0
    grep -Fxq "pending|${record%|*}" "$OWN_DUMPS"
}

# Records the dump now in backup/ as this install's own, in place of every earlier record. The record is on disk when
# this returns: after a crash, a lost record would make the dump look restored, and db would load it again.
record_own_dump() {

    local record
    record=$(dump_record) || return 1
    printf '%s\n' "$record" > "$OWN_DUMPS.tmp" && sync "$OWN_DUMPS.tmp" && mv "$OWN_DUMPS.tmp" "$OWN_DUMPS" \
        && sync "$STATE_DIR"
}
