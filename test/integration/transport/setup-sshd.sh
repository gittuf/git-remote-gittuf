#!/usr/bin/env bash
# Sets up a throwaway sshd instance for transport integration tests.
# Prints the port the SSH server is listening on.
set -euo pipefail

SSHD_DIR="$1"   # working directory for keys/config/pidfile

mkdir -p "$SSHD_DIR"

# host key
ssh-keygen -t ed25519 -f "$SSHD_DIR/host_key" -N "" -q

# client key + authorize it
ssh-keygen -t ed25519 -f "$SSHD_DIR/client_key" -N "" -q
cat "$SSHD_DIR/client_key.pub" > "$SSHD_DIR/authorized_keys"
chmod 600 "$SSHD_DIR/authorized_keys"

PORT=2222

cat > "$SSHD_DIR/sshd_config" << CONF
Port ${PORT}
ListenAddress 127.0.0.1
HostKey ${SSHD_DIR}/host_key
AuthorizedKeysFile ${SSHD_DIR}/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
StrictModes no
UsePAM no
PidFile ${SSHD_DIR}/sshd.pid
AcceptEnv GIT_PROTOCOL
LogLevel VERBOSE
Subsystem sftp internal-sftp
CONF

/usr/sbin/sshd -f "$SSHD_DIR/sshd_config" -D -e > "$SSHD_DIR/sshd.log" 2>&1 < /dev/null &
SSHD_PID=$!
disown
echo "$SSHD_PID" > "$SSHD_DIR/sshd.pid"

# Wait until sshd accepts connections (up to 10 seconds).
READY=false
for ((i=0; i<20; i++)); do
  if ! kill -0 "$SSHD_PID" 2>/dev/null; then
    echo "sshd exited early" >&2
    cat "$SSHD_DIR/sshd.log" >&2
    exit 1
  fi

  if ssh-keyscan -p "$PORT" 127.0.0.1 >/dev/null 2>&1; then
    READY=true
    break
  fi

  sleep 0.5
done

if [[ "$READY" != true ]]; then
  echo "sshd did not become ready in time" >&2
  cat "$SSHD_DIR/sshd.log" >&2
  exit 1
fi

echo "$PORT"
