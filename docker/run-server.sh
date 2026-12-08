#!/bin/bash

# pipefail matters here. The node's output is piped through tee below, and without it the
# script would exit with tee's status instead of the node's. The container command's exit code
# is what `restart: on-failure` acts on, so masking it would stop the container being restarted
# after a crash, and would stop the node being able to restart itself by exiting non-zero.
set -o pipefail

# Navigate to the application directory
cd /app/

LOG_DIR="l1x_data/l1x"
LOG_FILE="$LOG_DIR/node.log"
LOG_MAX_BYTES=$((50 * 1024 * 1024))

# Create the data directory structure for L1X if it doesn't exist
if [ ! -d "$LOG_DIR" ]; then
    mkdir -p "$LOG_DIR"
    # Initialize the server, specifying the working directory
    ./l1x-core init -w "$LOG_DIR"
    # Pause for 30 seconds (likely for initialization tasks to complete)
    sleep 10

    # headers-only sync seeds itself from the boot node, no snapshot needed
fi

# Keep one previous log and start a new one once the current log passes the limit. Rotating on
# start rather than on a timer is enough: the file only grows while the node runs, and the node
# is restarted often enough that it never gets far past the limit. Two files, so the disk cost
# is bounded at roughly 100 MB however long the node runs.
if [ -f "$LOG_FILE" ]; then
    SIZE=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
    if [ "$SIZE" -gt "$LOG_MAX_BYTES" ]; then
        mv -f "$LOG_FILE" "$LOG_FILE.1"
    fi
fi

# Check if the data directory exists
if [ -d "$LOG_DIR" ]; then
    # Announce server startup
    echo "Starting server"

    # Logged to a file as well as to the container's output. docker logs is lost whenever the
    # container is recreated, and it is not readable from inside the container, so a node cannot
    # send its own recent history on request and an operator cannot read it after a restart.
    # This file lives under the bind-mounted chain_data directory, so it survives both and is
    # visible on the host.
    RUST_LOG=info ./l1x-core start -w "$LOG_DIR" -t fvn 2>&1 | tee -a "$LOG_FILE"
else
    echo "Error: Unable to create data directory structure."
fi
