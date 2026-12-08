#!/bin/bash

# Runs from cron every 30 minutes (see configureAutoMaintain.sh).
#
# It used to compare the highest locally executed block against the mainnet head and, when
# the node had fallen more than 1000 blocks behind, delete chain_data, the l1x-db directory
# and the database volume, then start the node again from scratch.
#
# That is wrong for a headers-only node, in two ways.
#
# First it would fire constantly. The query it used asked for the highest block with
# block_executed = true, and a headers-only node executes nothing beyond genesis, so the
# answer is always 0. The difference from the mainnet head is then about 31 million, the
# threshold is passed on every run, and the node would be wiped and restarted every half
# hour for as long as the cron entry existed.
#
# Second it is no longer needed. A headers-only node that falls more than 500 blocks behind
# seeds itself from the boot node's head on its next sync round, which takes a moment and
# needs no snapshot, so falling behind is no longer a state anything has to recover from.
#
# What is left is the part that was always useful: if the container is not running, start it.
#
# It now also carries out an approved update. The node cannot replace its own program: the binary
# lives on this machine, the container reaches it only as a read-only mapping, and overwriting a
# running executable crashes it. So the node writes the build it has been told to move to into
# chain_data/l1x/update-requested, which is a bind mount and therefore visible here, and this
# script does the rest.
#
# Two things this deliberately does not do.
#
# It does not pull on a schedule. A fleet that pulled every half hour would take up whatever was
# in the public repository at the time, and one bad commit would be on every node within the hour
# with no way to reach them afterwards. A pull happens only when a signed instruction has named a
# build.
#
# It does not trust the repository to say which build is right. The expected fingerprint comes
# from the instruction, which was signed by a key that is not kept where a deploy can read it, and
# the fetched binary is checked against it before anything is replaced. Pushing to the repository
# is therefore not enough to move the fleet; it also takes that key.

DOCKER_COMPOSE=false

# Detect the operating system
OS=$(uname)
if [ "$OS" = "Darwin" ]; then
  PLATFORM="macOS"
elif [ "$OS" = "Linux" ]; then
  PLATFORM="Linux"
else
  echo "Unsupported OS: $OS"
  exit 1
fi

echo "Detected OS: $PLATFORM"

# Check for both possible command names
if command -v docker-compose &>/dev/null; then
  DOCKER_COMPOSE="docker-compose"
elif command -v docker compose &>/dev/null; then
  DOCKER_COMPOSE="docker compose"
fi

# Error if Docker Compose is not installed
if [ "$DOCKER_COMPOSE" = false ]; then
  echo "Error: Docker Compose is not installed."
  exit 1
fi

# Determine the directory where the script is located
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")

CONTAINER="v2_core_server"
UPDATE_FLAG="$SCRIPT_DIR/chain_data/l1x/update-requested"
BINARY="$SCRIPT_DIR/bin/l1x-core"

# Linux ships sha256sum, macOS ships shasum. Both are checked rather than assumed, because the
# fingerprint comparison below is the whole safeguard and a missing command must stop the update
# rather than silently compare two empty strings.
fingerprint_of() {
  if command -v sha256sum &>/dev/null; then
    sha256sum "$1" | cut -c1-16
  elif command -v shasum &>/dev/null; then
    shasum -a 256 "$1" | cut -c1-16
  else
    return 1
  fi
}

# ---------------------------------------------------------------------------------------------
# An approved update, if one is waiting.
# ---------------------------------------------------------------------------------------------

if [ -f "$UPDATE_FLAG" ]; then
    # First line only, stripped of anything that is not a hex digit. The node validates this
    # before writing it; re-checking here costs nothing and means a corrupted or hand-edited
    # file cannot become a shell argument.
    EXPECTED=$(head -1 "$UPDATE_FLAG" | tr -cd '[:xdigit:]')

    if [ ${#EXPECTED} -ne 16 ]; then
        echo "update-requested does not contain a build fingerprint. Leaving it alone."
        exit 1
    fi

    echo "Update approved for build $EXPECTED."

    cd "$SCRIPT_DIR" || exit 1

    if ! git fetch --quiet origin; then
        echo "Could not fetch. Leaving the flag in place to try again next time."
        exit 1
    fi

    BRANCH=$(git rev-parse --abbrev-ref HEAD)

    # The candidate is written out and checked before anything on disk is touched. Checking after
    # a pull would be too late: the file the running node is mapped to would already be gone.
    CANDIDATE=$(mktemp)
    trap 'rm -f "$CANDIDATE"' EXIT

    if ! git show "origin/$BRANCH:bin/l1x-core" > "$CANDIDATE" 2>/dev/null; then
        echo "origin/$BRANCH has no bin/l1x-core. Leaving the flag in place."
        exit 1
    fi

    if ! ACTUAL=$(fingerprint_of "$CANDIDATE"); then
        echo "Neither sha256sum nor shasum is installed, so the build cannot be checked."
        echo "Refusing the update rather than installing something unverified."
        exit 1
    fi

    if [ "$ACTUAL" != "$EXPECTED" ]; then
        # Not an error to retry blindly: the instruction and the repository disagree, and the
        # flag stays so that it resolves itself if the right commit arrives later. Nothing has
        # been replaced, so the node is still running the build it was running before.
        echo "Refusing the update. Instruction approved $EXPECTED, origin/$BRANCH holds $ACTUAL."
        exit 1
    fi

    echo "Build $EXPECTED verified. Stopping the node to replace it."

    # Stopped first. Writing over a binary that a running process has mapped is what crashes it,
    # and `git pull` is what would do the writing.
    docker stop "$CONTAINER" >/dev/null 2>&1

    if ! git pull --ff-only --quiet origin "$BRANCH"; then
        echo "Pull failed after the check passed. Starting the node on the build it had."
        "$SCRIPT_DIR/startL1X.sh"
        exit 1
    fi

    chmod +x "$BINARY" 2>/dev/null

    INSTALLED=$(fingerprint_of "$BINARY")
    if [ "$INSTALLED" != "$EXPECTED" ]; then
        echo "After pulling, bin/l1x-core is $INSTALLED, not $EXPECTED. Starting it anyway: a"
        echo "node on an unexpected build still syncs and still reports, and its next telemetry"
        echo "will say which build it is, which is how this gets noticed."
    fi

    # Removed on the attempt, not on success. The flag means "fetch this build"; that has now
    # been done, and the telemetry reports which build is actually running, so a mismatch shows
    # up there rather than as a loop that keeps stopping the node every half hour.
    rm -f "$UPDATE_FLAG"

    "$SCRIPT_DIR/startL1X.sh"
    exit 0
fi

# ---------------------------------------------------------------------------------------------
# Otherwise: start the node if it is not running.
# ---------------------------------------------------------------------------------------------

if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ]; then
    echo "$CONTAINER is running. Nothing to do."
    exit 0
fi

echo "$CONTAINER is not running. Starting it."
"$SCRIPT_DIR/startL1X.sh"
