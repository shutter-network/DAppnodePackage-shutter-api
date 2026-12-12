#!/bin/bash

# Writes a dump of the keyper database every DB_DUMP_INTERVAL seconds into the folder that DAppNode backs up.
# pg_dump reads one snapshot of the database, so the dump is consistent while the keyper writes. A new dump replaces
# the previous one in a single rename, so a backup always copies a whole dump.

# shellcheck source=dump-common.sh
source /usr/local/bin/dump-common.sh
TMP_FILE="$STATE_DIR/keyper.dump.tmp"

# The db service prepares the volume before its server opens the socket this service waits for. This service changes
# no owner itself: a chown sets a file's ctime, and one that landed after db recorded a restored dump would make that
# dump look restored again, so db would load it once more at its next start.
if [ "$(id -u)" = "0" ]; then
    exec gosu postgres "$0" "$@"
fi

INTERVAL="${DB_DUMP_INTERVAL:-3600}"
if ! [[ "$INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
    echo "[WARN | db-dump] DB_DUMP_INTERVAL '${INTERVAL}' is not a number of seconds. Using 3600."
    INTERVAL=3600
fi

# A shell running as PID 1 ignores SIGTERM unless it is trapped.
trap 'exit 0' TERM INT

# A dump this service did not write and the db service has not loaded, or a data directory, came from a restore:
# the db service loads it at its next start, so it must not be replaced.
restore_pending() {

    [ -s "$BACKUP_DIR/PG_VERSION" ] && return 0
    [ -f "$DUMP_FILE" ] || return 1
    ! dump_is_own
}

write_dump() {

    local before=$1 sum
    if ! pg_dump -h "$DUMP_ROOT/run" -U postgres -d keyper -Fc -f "$TMP_FILE"; then
        echo "[ERROR | db-dump] pg_dump failed. The previous dump is kept."
        rm -f "$TMP_FILE"
        return 1
    fi
    sync "$TMP_FILE"
    sum=$(sha256sum "$TMP_FILE" | cut -d' ' -f1)

    # A restore may have copied a dump in while pg_dump ran: it writes the file anew, which changes its ctime.
    if [ "$(dump_stat)" != "$before" ]; then
        echo "[INFO | db-dump] The dump changed while a new one was written, probably by a restore. It is not replaced."
        rm -f "$TMP_FILE"
        return 1
    fi

    # The new dump counts as this service's own from before the rename, so the db service never takes it for a
    # restored dump, even if this service stops between the rename and the record.
    { cat "$OWN_DUMPS" 2>/dev/null; echo "pending|$sum|$(stat -c %i "$TMP_FILE")"; } > "$OWN_DUMPS.tmp" \
        && mv "$OWN_DUMPS.tmp" "$OWN_DUMPS"
    mv "$TMP_FILE" "$DUMP_FILE"
    record_own_dump
    echo "[INFO | db-dump] Database dump written ($(stat -c %s "$DUMP_FILE") bytes). Next one in ${INTERVAL} seconds."
}

while true; do
    until pg_isready -q -h "$DUMP_ROOT/run" -U postgres -d keyper; do
        sleep 5 & wait $!
    done

    if restore_pending; then
        echo "[INFO | db-dump] A restored database in ${BACKUP_DIR} waits to be loaded by the db service at its next start. It is not replaced."
    else
        write_dump "$(dump_stat)"
    fi

    sleep "$INTERVAL" & wait $!
done
