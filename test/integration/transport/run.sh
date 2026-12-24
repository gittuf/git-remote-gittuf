#!/usr/bin/env bash
# End-to-end integration tests for the gittuf transport (curl + SSH).
set -euo pipefail

REPO_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WORKDIR="$(mktemp -d)"
BIN_DIR="$WORKDIR/bin"
FAILURES=0

mkdir -p "$BIN_DIR"

# Isolate git config from the developer's environment so a global
# user.signingkey / commit.gpgsign can't interfere with the test repos.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_SYSTEM=/dev/null
export PATH="$BIN_DIR:$PATH"

cleanup() {
  if [[ -n "${HTTP_PID:-}" ]]; then
    kill "$HTTP_PID" 2>/dev/null || true
    wait "$HTTP_PID" 2>/dev/null || true
  fi

  if [[ -n "${SSHD_PID:-}" ]]; then
    kill "$SSHD_PID" 2>/dev/null || true
  fi

  if [[ "${KEEP_WORKDIR:-0}" == "1" ]]; then
    echo "Test workspace preserved: $WORKDIR"
  else
    rm -rf -- "${WORKDIR:?}"
  fi
}
trap cleanup EXIT

cd "$REPO_ROOT_DIR"

GITTUF_VERSION="$(go list -m -f '{{.Version}}' github.com/gittuf/gittuf)"
GOBIN="$BIN_DIR" go install "github.com/gittuf/gittuf@$GITTUF_VERSION"
go build -o "$BIN_DIR/git-remote-gittuf" .

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES+1)); }

assert_refs_match() {
  local label="$1"
  local source="$2"
  local destination="$3"

  local ref
  for ref in \
    refs/heads/main \
    refs/gittuf/policy \
    refs/gittuf/policy-staging \
    refs/gittuf/reference-state-log; do

    if ! git -C "$source" show-ref --verify --quiet "$ref"; then
      fail "$label: expected reference missing: $ref"
      return
    fi
  done

  if ! git -C "$source" for-each-ref \
    --format='%(objectname) %(refname)' \
    refs/heads/main refs/gittuf/ > "$WORKDIR/expected.refs"; then
    fail "$label: unable to inspect source refs"
    return
  fi

  if ! git -C "$destination" for-each-ref \
    --format='%(objectname) %(refname)' \
    refs/heads/main refs/gittuf/ > "$WORKDIR/actual.refs"; then
    fail "$label: unable to inspect destination refs"
    return
  fi

  if [[ ! -s "$WORKDIR/expected.refs" ]]; then
    fail "$label: expected refs are empty"
    return
  fi

  if diff -u "$WORKDIR/expected.refs" "$WORKDIR/actual.refs"; then
    pass "$label"
  else
    fail "$label"
  fi
}

assert_ref_matches() {
  local label="$1"
  local source="$2"
  local destination="$3"
  local ref="$4"
  local expected
  local actual

  if ! expected="$(git -C "$source" show-ref --verify --hash "$ref")"; then
    fail "$label: source reference missing: $ref"
    return
  fi

  if ! actual="$(git -C "$destination" show-ref --verify --hash "$ref" 2>/dev/null)"; then
    fail "$label: destination reference missing: $ref"
    return
  fi

  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label: expected $expected, got $actual"
  fi
}

run_git() {
  local label="$1"
  local logfile="$2"

  shift 2

  local status
  LAST_GIT_STATUS=0

  if GITTUF_LOG_FILE="${logfile}.transport" \
    timeout 60 git "$@" > "$logfile" 2>&1; then
    pass "$label"
  else
    status=$?
    LAST_GIT_STATUS=$status
    fail "$label (exit status: $status)"
    cat "$logfile"
  fi
}

init_local_repo() {
  local dir="$1"

  git init --initial-branch=main "$dir" >/dev/null
  pushd "$dir" >/dev/null

  git config user.name "Integration Test"
  git config user.email "test@example.com"
  git config commit.gpgsign false
  git config tag.gpgsign false
  git config gpg.format ssh
  git commit --allow-empty -m "initial commit" >/dev/null

  git config user.signingkey "$WORKDIR/root"
  gittuf trust init -k "$WORKDIR/root" --create-rsl-entry >/dev/null
  gittuf trust add-policy-key -k "$WORKDIR/root" --policy-key "$WORKDIR/targets.pub" --create-rsl-entry >/dev/null

  git config user.signingkey "$WORKDIR/targets"
  gittuf policy init -k "$WORKDIR/targets" --create-rsl-entry >/dev/null
  gittuf policy apply -k "$WORKDIR/targets" --local-only --create-rsl-entry >/dev/null

  popd >/dev/null
}

# Generate gittuf signing keys.
ssh-keygen -t ed25519 -f "$WORKDIR/root" -N "" -q
ssh-keygen -t ed25519 -f "$WORKDIR/targets" -N "" -q

# Build the HTTP backend.
HTTPBACKEND_BIN="$BIN_DIR/httpbackend"
go build -o "$HTTPBACKEND_BIN" ./test/integration/transport/httpbackend

# HTTP (curl handler) scenarios
HTTP_REMOTE_ROOT="$WORKDIR/http-remote"
mkdir -p "$HTTP_REMOTE_ROOT"

git init --bare --initial-branch=main "$HTTP_REMOTE_ROOT/repo.git" >/dev/null
git -C "$HTTP_REMOTE_ROOT/repo.git" config http.receivepack true

HTTP_URL="http://127.0.0.1:8090/repo.git"

"$HTTPBACKEND_BIN" "$HTTP_REMOTE_ROOT" "127.0.0.1:8090" \
  > "$WORKDIR/http-server.log" 2>&1 &

HTTP_PID=$!
HTTP_READY=false

for ((i=0; i<20; i++)); do
  if ! kill -0 "$HTTP_PID" 2>/dev/null; then
    break
  fi

  if timeout 2 git ls-remote "$HTTP_URL" >/dev/null 2>&1; then
    HTTP_READY=true
    break
  fi

  sleep 0.5
done

if [[ "$HTTP_READY" != true ]]; then
  echo "HTTP server failed to start" >&2
  cat "$WORKDIR/http-server.log"
  exit 1
fi

HTTP_LOCAL="$WORKDIR/http-local"
init_local_repo "$HTTP_LOCAL"

git -C "$HTTP_LOCAL" remote add origin "gittuf::$HTTP_URL"

# HTTP initial push.
run_git \
  "[http] initial push exit status" \
  "$WORKDIR/http-push.log" \
  -C "$HTTP_LOCAL" push origin main \
  "refs/gittuf/*:refs/gittuf/*"

assert_refs_match \
  "[http] initial push ref synchronization" \
  "$HTTP_LOCAL" \
  "$HTTP_REMOTE_ROOT/repo.git"

# HTTP no-op push.
run_git \
  "[http] no-op push exit status" \
  "$WORKDIR/http-no-op.log" \
  -C "$HTTP_LOCAL" push origin main \
  "refs/gittuf/*:refs/gittuf/*"

assert_refs_match \
  "[http] refs remain synchronized after no-op push" \
  "$HTTP_LOCAL" \
  "$HTTP_REMOTE_ROOT/repo.git"

# HTTP clone.
HTTP_CLONE="$WORKDIR/http-clone"

run_git \
  "[http] clone exit status" \
  "$WORKDIR/http-clone.log" \
  clone "gittuf::$HTTP_URL" "$HTTP_CLONE"

assert_refs_match \
  "[http] clone ref synchronization" \
  "$HTTP_REMOTE_ROOT/repo.git" \
  "$HTTP_CLONE"

# HTTP fetch recovery.
if git -C "$HTTP_CLONE" rev-parse \
  --verify refs/heads/main >/dev/null 2>&1; then

  git -C "$HTTP_CLONE" update-ref \
    -d refs/gittuf/policy

  run_git \
    "[http] fetch missing policy exit status" \
    "$WORKDIR/http-fetch.log" \
    -C "$HTTP_CLONE" fetch origin

  assert_refs_match \
    "[http] fetch restores missing metadata" \
    "$HTTP_REMOTE_ROOT/repo.git" \
    "$HTTP_CLONE"
else
  fail "[http] fetch recovery: clone fixture unavailable"
fi

# HTTP standalone RSL push to an empty remote.
HTTP_RSL_REMOTE="$HTTP_REMOTE_ROOT/rsl-only.git"
git init --bare --initial-branch=main "$HTTP_RSL_REMOTE" >/dev/null
git -C "$HTTP_RSL_REMOTE" config http.receivepack true

HTTP_RSL_LOCAL="$WORKDIR/http-rsl-local"
init_local_repo "$HTTP_RSL_LOCAL"

git -C "$HTTP_RSL_LOCAL" remote add origin \
  "gittuf::http://127.0.0.1:8090/rsl-only.git"

run_git \
  "[http] standalone RSL push exit status" \
  "$WORKDIR/http-rsl.log" \
  -C "$HTTP_RSL_LOCAL" push origin \
  "refs/gittuf/reference-state-log:refs/gittuf/reference-state-log"

assert_ref_matches \
  "[http] standalone RSL synchronization" \
  "$HTTP_RSL_LOCAL" \
  "$HTTP_RSL_REMOTE" \
  refs/gittuf/reference-state-log

# Stop the HTTP server.
kill "$HTTP_PID" 2>/dev/null || true
wait "$HTTP_PID" 2>/dev/null || true
HTTP_PID=""

# Optionally stop after HTTP testing.
if [[ "${1:-}" == "--http-only" ]]; then
  if [[ "$FAILURES" -gt 0 ]]; then
    echo "$FAILURES HTTP assertion(s) failed"
    exit 1
  fi

  echo "All HTTP assertions passed"
  exit 0
fi

# SSH scenarios
SSHD_DIR="$WORKDIR/sshd"
SSH_REMOTE_ROOT="$WORKDIR/ssh-remote"

mkdir -p "$SSH_REMOTE_ROOT"
git init --bare --initial-branch=main "$SSH_REMOTE_ROOT/repo.git" >/dev/null

SSH_PORT="$(bash "$REPO_ROOT_DIR/test/integration/transport/setup-sshd.sh" "$SSHD_DIR" | tail -1)"
SSHD_PID="$(cat "$SSHD_DIR/sshd.pid")"

export GIT_SSH_COMMAND="ssh -p ${SSH_PORT} -i ${SSHD_DIR}/client_key -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o SendEnv=GIT_PROTOCOL"

SSH_LOCAL="$WORKDIR/ssh-local"
init_local_repo "$SSH_LOCAL"

SSH_URL="gittuf::ssh://127.0.0.1:${SSH_REMOTE_ROOT}/repo.git"

git -C "$SSH_LOCAL" remote add origin "$SSH_URL"

# SSH initial push.
run_git \
  "[ssh] initial push exit status" \
  "$WORKDIR/ssh-push.log" \
  -C "$SSH_LOCAL" push origin main \
  "refs/gittuf/*:refs/gittuf/*"

assert_refs_match \
  "[ssh] initial push ref synchronization" \
  "$SSH_LOCAL" \
  "$SSH_REMOTE_ROOT/repo.git"

# Prepare an independent remote fixture for subsequent tests.
SSH_SEEDED_REMOTE="$SSH_REMOTE_ROOT/seeded.git"
git init --bare --initial-branch=main "$SSH_SEEDED_REMOTE" >/dev/null

git -C "$SSH_LOCAL" push "$SSH_SEEDED_REMOTE" \
  main "refs/gittuf/*:refs/gittuf/*"

SSH_URL="gittuf::ssh://127.0.0.1:${SSH_SEEDED_REMOTE}"
git -C "$SSH_LOCAL" remote set-url origin "$SSH_URL"

# SSH no-op push.
run_git \
  "[ssh] no-op push exit status" \
  "$WORKDIR/ssh-no-op.log" \
  -C "$SSH_LOCAL" push origin main \
  "refs/gittuf/*:refs/gittuf/*"

assert_refs_match \
  "[ssh] refs remain synchronized after no-op push" \
  "$SSH_LOCAL" \
  "$SSH_SEEDED_REMOTE"

# Plain Git SSH control experiment.
run_git \
  "[ssh] plain Git control clone" \
  "$WORKDIR/ssh-control-clone.log" \
  clone "ssh://127.0.0.1:${SSH_PORT}${SSH_SEEDED_REMOTE}" \
  "$WORKDIR/ssh-control-clone"

# gittuf SSH clone.
SSH_CLONE="$WORKDIR/ssh-clone"

run_git \
  "[ssh] clone exit status" \
  "$WORKDIR/ssh-clone.log" \
  clone "$SSH_URL" "$SSH_CLONE"

if [[ "$LAST_GIT_STATUS" -eq 0 ]]; then
  assert_refs_match \
    "[ssh] clone ref synchronization" \
    "$SSH_SEEDED_REMOTE" \
    "$SSH_CLONE"
else
  echo "SKIP: [ssh] clone ref synchronization: clone failed"
fi

# SSH standalone RSL push to an empty remote.
SSH_RSL_REMOTE="$SSH_REMOTE_ROOT/rsl-only.git"
git init --bare --initial-branch=main "$SSH_RSL_REMOTE" >/dev/null

SSH_RSL_LOCAL="$WORKDIR/ssh-rsl-local"
init_local_repo "$SSH_RSL_LOCAL"

git -C "$SSH_RSL_LOCAL" remote add origin \
  "gittuf::ssh://127.0.0.1:${SSH_RSL_REMOTE}"

run_git \
  "[ssh] standalone RSL push exit status" \
  "$WORKDIR/ssh-rsl.log" \
  -C "$SSH_RSL_LOCAL" push origin \
  "refs/gittuf/reference-state-log:refs/gittuf/reference-state-log"

assert_ref_matches \
  "[ssh] standalone RSL synchronization" \
  "$SSH_RSL_LOCAL" \
  "$SSH_RSL_REMOTE" \
  refs/gittuf/reference-state-log

# Stop the SSH server.
kill "$SSHD_PID" 2>/dev/null || true
SSHD_PID=""

# Report final results.
if [[ "$FAILURES" -gt 0 ]]; then
  echo "$FAILURES assertion(s) failed"
  exit 1
fi

echo "All scenarios passed"