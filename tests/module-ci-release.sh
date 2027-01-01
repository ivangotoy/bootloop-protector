#!/usr/bin/env bash
# Offline runs of `.forgejo/module-ci.sh`: build, test, and release against tests/fake-forge.py.
#   bash tests/module-ci-release.sh      (tests/run.sh calls it; prints ok/FAIL lines)
# Needs bash, python3, git, curl, zip and unzip. Nothing leaves 127.0.0.1: origin is a local bare repo
# (git url.insteadOf), the build cases' upstreams are local too, the forge API is the fake
# server, and curl/git are wrappers that log their argv before running the real tools.
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d) || exit 1
SERVER_PID=""
trap '[ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$W"' EXIT

ok() { echo "ok   $1"; }
# a FAIL row shows the end of the output of the run it checks (OUTLOG, set by each runner), once per
# run: the scratch folder with that output is removed when the harness ends
OUTLOG="" SHOWN=""
bad() {
  echo "FAIL $1"
  [ -n "$OUTLOG" ] && [ -f "$OUTLOG" ] && [ "$OUTLOG" != "$SHOWN" ] || return 0
  SHOWN=$OUTLOG
  echo "     last lines of ${OUTLOG#"$W"/}:"
  tail -n 20 "$OUTLOG" | sed 's/^/     | /'
}
check() { local n=$1; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }
not() { ! "$@"; }

unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY no_proxy NO_PROXY
unset GIT_CONFIG_COUNT GIT_DIR GIT_WORK_TREE
REAL_GIT=$(command -v git)
REAL_CURL=$(command -v curl)
TOKEN="$(printf 'example-token-%s' 5f3a9c0d)"
REPOSITORY=example/bootloop-protector
RUN_NUMBER=7
# the tag module-ci.sh makes from the built version (same rules as there)
TAG="$(sed -n 's/^version=//p' "$REPO/module.prop" | head -n1 | tr -d '\r' | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
TAG="$(printf '%s' "$TAG" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME=bootloop-protector-$TAG.zip

# version-manager shims (asdf, pyenv) need the real HOME, which the scenarios replace
mkdir -p "$W/bin" "$W/py"
ln -s "$(python3 -I -c 'import sys; print(sys.executable)')" "$W/py/python3"
export PATH="$W/py:$PATH"
cat > "$W/bin/curl" <<EOF
#!/bin/sh
f=\$(mktemp "\$MCI_LOG/curl.XXXXXX") && printf '%s\n' "\$@" > "\$f"
for a in "\$@"; do case "\$a" in @*) stat -c %a "\${a#@}" >> "\$MCI_LOG/header-modes" ;; esac; done
[ -n "\${RELEASE_TOKEN+x}\${FORGEJO_TOKEN+x}\${GITHUB_TOKEN+x}" ] && echo curl >> "\$MCI_LOG/token-env"
exec "$REAL_CURL" "\$@"
EOF
cat > "$W/bin/git" <<EOF
#!/bin/sh
f=\$(mktemp "\$MCI_LOG/git.XXXXXX") && printf '%s\n' "\$@" > "\$f"
[ -n "\${RELEASE_TOKEN+x}\${FORGEJO_TOKEN+x}\${GITHUB_TOKEN+x}" ] && echo git >> "\$MCI_LOG/token-env"
i=0
while [ "\$i" -lt "\${GIT_CONFIG_COUNT:-0}" ]; do
  eval "k=\\\${GIT_CONFIG_KEY_\$i:-}"
  [ "\$k" = http.extraHeader ] && echo "\$1" >> "\$MCI_LOG/git-env-auth"
  i=\$((i + 1))
done
# MCI_RACE (a file holding a count): while the count is above 0, another commit lands on origin's main
# right before the push (the push then is no fast-forward), and the count goes down by one
if [ "\$1" = push ] && [ -n "\${MCI_RACE:-}" ] && [ "\$(cat "\$MCI_RACE")" -gt 0 ]; then
  echo \$((\$(cat "\$MCI_RACE") - 1)) > "\$MCI_RACE"
  sh "\$MCI_RACE.sh" || exit 1
fi
# MCI_PUSH_LOST (a file holding a count N): every push takes the count down by one; the push that
# takes it to 0 (the Nth) reaches origin and its reply is lost (it fails after the change)
if [ "\$1" = push ] && [ -n "\${MCI_PUSH_LOST:-}" ] && [ "\$(cat "\$MCI_PUSH_LOST")" -gt 0 ]; then
  echo \$((\$(cat "\$MCI_PUSH_LOST") - 1)) > "\$MCI_PUSH_LOST"
  [ "\$(cat "\$MCI_PUSH_LOST")" = 0 ] || exec "$REAL_GIT" "\$@"
  "$REAL_GIT" "\$@" || exit 1
  echo "example: the reply to the push was lost" >&2
  exit 1
fi
# MCI_FETCH_FAIL (a file holding a count N): every fetch takes the count down by one; the fetch that
# takes it to 0 (the Nth) fails without reaching origin
if [ "\$1" = fetch ] && [ -n "\${MCI_FETCH_FAIL:-}" ] && [ "\$(cat "\$MCI_FETCH_FAIL")" -gt 0 ]; then
  echo \$((\$(cat "\$MCI_FETCH_FAIL") - 1)) > "\$MCI_FETCH_FAIL"
  if [ "\$(cat "\$MCI_FETCH_FAIL")" = 0 ]; then echo "example: fetch failed" >&2; exit 1; fi
fi
exec "$REAL_GIT" "\$@"
EOF
chmod 755 "$W/bin/curl" "$W/bin/git"
# fault injection for the release run only (RUN_PATH): unzip that fails or alters one call
# (UNZIP_FAULT), sleep that returns at once (the harness itself keeps the real sleep)
mkdir -p "$W/unzip" "$W/nosleep"
cat > "$W/unzip/unzip" <<EOF
#!/bin/sh
case "\$UNZIP_FAULT \$1 \$2" in
  "test-zip -tq "*/"$ZIP_NAME") exit 1 ;;
  "test-back -tq "*/back.zip) exit 1 ;;
  "no-updatejson -p "*/"$ZIP_NAME") "$(command -v unzip)" "\$@" | grep -v '^updateJson='; exit 0 ;;
esac
exec "$(command -v unzip)" "\$@"
EOF
printf '#!/bin/sh\nexit 0\n' > "$W/nosleep/sleep"
chmod 755 "$W/unzip/unzip" "$W/nosleep/sleep"
# the build and the test step of a scenario: setpriv changes no user and runs no kill (`kill -9 -- -1`
# as the test user would end this session), chown does nothing
mkdir -p "$W/step"
cat > "$W/step/setpriv" <<'EOF'
#!/bin/sh
case " $* " in *" kill "*) exit 0 ;; esac
while [ $# -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done
exec "$@"
EOF
printf '#!/bin/sh\nexit 0\n' > "$W/step/chown"
chmod 755 "$W/step/setpriv" "$W/step/chown"
# exchange.py SRC zip|desc: what the build user can do to a build result in the checkout SRC after the
# build step: put other content in it, and the new sha256 in place of the old one in every file below SRC
cat > "$W/exchange.py" <<'EOF'
import hashlib, os, sys, zipfile
src, what = sys.argv[1:]
p = os.path.join(src, ".ci-out", {"zip": "module.zip", "desc": "desc"}[what])
old = open(p, "rb").read()
if what == "zip":
    z = zipfile.ZipFile(p); items = [(i, z.read(i)) for i in z.infolist()]; z.close()
    with zipfile.ZipFile(p + ".n", "w") as o:
        for i, d in items: o.writestr(i, d + b"\n# example exchanged\n" if i.filename == "service.sh" else d)
else:
    open(p + ".n", "w").write("example exchanged\n")
os.replace(p + ".n", p)
a, b = (hashlib.sha256(x).hexdigest().encode() for x in (old, open(p, "rb").read()))
for d, ds, fs in os.walk(src):
    if ".git" in ds: ds.remove(".git")
    for f in (os.path.join(d, n) for n in fs):
        if os.path.isfile(f) and not os.path.islink(f):
            t = open(f, "rb").read()
            if a in t: open(f, "wb").write(t.replace(a, b))
EOF
# a process of the build user that waits for the release step to read a build result (RUN_PATH): after
# the first read of .ci-out/module.zip or .ci-out/desc, by name (also from inside .ci-out) or as stdin, that
# file is exchanged; after a sha256sum -c inside .ci-out both are
mkdir -p "$W/race-read"
for t in cp sha256sum head cat; do
  cat > "$W/race-read/$t" <<EOF
#!/bin/sh
in=\$(readlink "/proc/\$\$/fd/0")
"$(command -v "$t")" "\$@"
rc=\$?
for a in "\$@" "\$in"; do
  case "\$a" in /*) ;; *) a=\$PWD/\$a ;; esac
  case "\$a" in
    */src/.ci-out/-c|*/src/.ci-out/--check) k="zip desc" ;;
    */src/.ci-out/module.zip) k=zip ;;
    */src/.ci-out/desc) k=desc ;;
    *) continue ;;
  esac
  src=\${a%/.ci-out/*}
  for k in \$k; do
    mkdir "\$src/../exchanged-\$k" 2>/dev/null && "$W/py/python3" -I "$W/exchange.py" "\$src" "\$k"
  done
done
exit \$rc
EOF
  chmod 755 "$W/race-read/$t"
done

# released JSON (in the seed): the forge's tag of the version JSON names, at HEAD, as the publish makes it.
# LAST_TAG=none: no such tag; =side: at a commit that is not in main; =annotated: with a tag object of its
# own. No tag without a usable name
released() {
  local v c=HEAD
  v=$(printf '%s' "$1" | json_get version) && "$REAL_GIT" check-ref-format "refs/tags/$v" || return 0
  case "${LAST_TAG:-}" in
    none) return 0 ;;
    side) c=$("$REAL_GIT" commit-tree -p HEAD -m "example side release" "HEAD^{tree}") || return 1 ;;
    annotated) "$REAL_GIT" tag -a -m "example release" "$v" && c=refs/tags/$v || return 1 ;;
  esac
  "$REAL_GIT" push -q "$S/origin.git" "$c:refs/tags/$v"
}
# step build|test SHA: that step of the workflow in $S, without a token, with the usual umask of root
step() {
  (cd "$S" && umask 022 && env -u WORK -u OUT -u BUILD_UID GIT_ALLOW_PROTOCOL=file PATH="$W/step:$PATH" TMPDIR="$S/tmp" \
    SERVER_URL=http://127.0.0.1:1 REPOSITORY="$REPOSITORY" BASE_SHA="$2" \
    timeout 60 bash "$REPO/.forgejo/module-ci.sh" "$1" src) > "$S/$1.out" 2>&1
}
# scenario NAME CONF_LINES VERSION FAIL - fork main (BASE, upstream's one commit merged in)
# from this tree, the real build step on a checkout of the dispatched commit, then the release
scenario() {
  S="$W/$1" OUTLOG="$W/$1/out"
  RC=99
  mkdir -p "$S/seed" "$S/tmp" "$S/log" "$S/home"
  : > "$S/calls"
  export HOME="$S/home" GIT_CONFIG_GLOBAL="$S/gitconfig" GIT_CONFIG_NOSYSTEM=1
  printf '[user]\n\tname = Example Dev\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
  (cd "$REPO" && tar -c --exclude=./.git --exclude=./.ci-out --exclude=./.ci-home .) | tar -x -C "$S/seed"
  [ -n "$2" ] && printf '%s\n' "$2" >> "$S/seed/.forgejo/module-ci.conf"
  [ -n "${CL_EXTRA:-}" ] && printf '%s\n' "$CL_EXTRA" >> "$S/seed/CHANGELOG.md"
  # BAD_BUILD=function: the module's build() runs it in the tree after the normal build
  [ -n "${BAD_BUILD:-}" ] && { echo 'eval "example_$(declare -f build)"'; declare -f "$BAD_BUILD"; echo "build() { example_build; $BAD_BUILD; }"; } >> "$S/seed/.forgejo/module-ci.conf"
  # SUITE=text: the tree's tests/run.sh, and the real test step runs between build and release
  [ -n "${SUITE:-}" ] && printf '%s\n' "$SUITE" > "$S/seed/tests/run.sh"
  # the fork's last published update.json: none unless LAST_JSON gives one
  rm -f "$S/seed/.forgejo/update.json"
  if [ -n "$3" ]; then
    awk -v v="$3" '/^version=/ { print "version=" v; next } { print }' "$S/seed/module.prop" > "$S/module.prop"
    cp "$S/module.prop" "$S/seed/module.prop"
  fi
  (
    set -e
    cd "$S/seed"
    "$REAL_GIT" init -q
    "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
    "$REAL_GIT" init -q --bare "$S/origin.git"
    if [ -n "${LAST_JSON:-}" ]; then
      released "$LAST_JSON"
      printf '%s\n' "$LAST_JSON" > .forgejo/update.json
      "$REAL_GIT" add .forgejo/update.json && "$REAL_GIT" commit -q -m "example update.json of the last release"
    fi
    "$REAL_GIT" checkout -q -b up
    echo "upstream change" >> CHANGELOG.md
    "$REAL_GIT" commit -q -am "example upstream change"
    "$REAL_GIT" checkout -q main
    "$REAL_GIT" merge -q --no-ff --no-edit -m "example merge of upstream" up
    echo "fork change" >> LICENSE
    "$REAL_GIT" commit -q -am "example fork change"
    "$REAL_GIT" push -q "$S/origin.git" main:refs/heads/main
    "$REAL_GIT" init -q --bare "$S/up.git"
    "$REAL_GIT" push -q "$S/up.git" up:refs/heads/main
  ) || { bad "$1: fixture repos"; return 1; }
  BASE=$("$REAL_GIT" -C "$S/seed" rev-parse main)
  # MAIN_MOVED_JSON: main moves on after the dispatch, with this update.json (another run's release, of
  # the dispatched commit, or with MAIN_FIX=1 of a newer one)
  if [ -n "${MAIN_MOVED_JSON:-}" ]; then
    (
      set -e
      cd "$S/seed"
      if [ -n "${MAIN_FIX:-}" ]; then
        echo "# example repair" >> service.sh
        "$REAL_GIT" commit -q -am "example repair"
      fi
      released "$MAIN_MOVED_JSON"
      printf '%s\n' "$MAIN_MOVED_JSON" > .forgejo/update.json
      "$REAL_GIT" add .forgejo/update.json && "$REAL_GIT" commit -q -m "example update.json of another run"
      "$REAL_GIT" push -q "$S/origin.git" main:refs/heads/main
    ) || { bad "$1: moved main"; return 1; }
    MOVED=$("$REAL_GIT" -C "$S/seed" rev-parse main)
  fi
  # MAIN_WENT_ON=1: main goes on after the dispatch by a commit no release holds, with a tag that is no release
  if [ -n "${MAIN_WENT_ON:-}" ]; then
    (
      set -e
      cd "$S/seed"
      echo "# example later" >> service.sh
      "$REAL_GIT" commit -q -am "example later change"
      "$REAL_GIT" push -q "$S/origin.git" main:refs/heads/main main:refs/tags/example-note
    ) || { bad "$1: main went on"; return 1; }
  fi
  # OFF_MAIN=1: dispatch a commit that is in the clone (branch side) but not on main
  RUN_BASE=$BASE
  if [ -n "${OFF_MAIN:-}" ]; then
    (
      set -e
      cd "$S/seed"
      "$REAL_GIT" checkout -q -b side up
      echo "side change" >> CHANGELOG.md
      "$REAL_GIT" commit -q -am "example side change"
      "$REAL_GIT" checkout -q main
      "$REAL_GIT" push -q "$S/origin.git" side:refs/heads/side
    ) || { bad "$1: side branch"; return 1; }
    RUN_BASE=$("$REAL_GIT" -C "$S/seed" rev-parse side)
  fi

  # the checkout and the build step as the workflow runs them (stubs: $W/step). The conf's upstream is
  # the local up.git. GIT_ALLOW_PROTOCOL=file here and in the release run: a URL no insteadOf maps
  # fails instead of reaching the network
  printf '[url "file://%s/up.git"]\n\tinsteadOf = https://github.com/nikakvo/bootloop-protector.git\n' "$S" >> "$GIT_CONFIG_GLOBAL"
  GIT_ALLOW_PROTOCOL=file "$REAL_GIT" clone -q --branch main "file://$S/origin.git" "$S/src" &&
    "$REAL_GIT" -C "$S/src" checkout -q --detach "$RUN_BASE" || { bad "$1: checkout"; return 1; }
  : > "$S/build.out"; : > "$S/test.out"; : > "$S/before"
  ls -A "$S" > "$S/before"
  step build "$RUN_BASE"; RC=$?
  # BUILD_TWICE=1: the build step once more in the same folder, with another zip (a newer file time)
  if [ "$RC" = 0 ] && [ -n "${BUILD_TWICE:-}" ]; then
    sha256sum < "$S/src/.ci-out/module.zip" > "$S/src/.git/example-first"
    touch -d '2001-01-01 00:00:00' "$S/src/service.sh"
    step build "$RUN_BASE"; RC=$?
    [ "$(sha256sum < "$S/src/.ci-out/module.zip")" != "$(cat "$S/src/.git/example-first")" ] || { bad "$1: second build"; return 1; }
  fi
  if [ "$RC" != 0 ]; then
    # STOP_OK=1: the build step may refuse what the build left; no release step runs then
    OUTLOG="$S/build.out"; cp "$S/build.out" "$S/out"
    [ -n "${STOP_OK:-}" ] || { bad "$1: build step"; RC=99; }
    return 0
  fi
  if [ -n "${SUITE:-}" ]; then step test "$RUN_BASE" || { OUTLOG="$S/test.out"; bad "$1: test step"; RC=99; return 1; }; fi
  cp "$S/src/.ci-out/module.zip" "$S/home/built.zip"
  # SUMS=function: changes what the build step left next to src (runs in $S, gets the new names)
  if [ -n "${SUMS:-}" ]; then
    (cd "$S" && { ls -A | grep -vxF -f before > log/new || :; } && "$SUMS") || { bad "$1: sums"; return 1; }
  fi
  # TAMPER=function: changes what the build left in .ci-out (runs in $S/src) before the release
  if [ -n "${TAMPER:-}" ]; then (cd "$S/src" && "$TAMPER") || { bad "$1: tamper"; return 1; }; fi
  # REJECT_PUSH=1: origin refuses every push from now on
  if [ -n "${REJECT_PUSH:-}" ]; then
    printf '#!/bin/sh\necho "example: pushes refused" >&2\nexit 1\n' > "$S/origin.git/hooks/pre-receive"
    chmod 755 "$S/origin.git/hooks/pre-receive"
  fi

  # RACE=N: before each of the first N pushes of the release, a commit of someone else lands on main
  if [ -n "${RACE:-}" ]; then
    echo "$RACE" > "$S/race"
    cat > "$S/race.sh" <<EOF
#!/bin/sh
set -e
unset GIT_DIR GIT_WORK_TREE GIT_CONFIG_COUNT
n=\$((\$(cat "$S/race.n" 2>/dev/null || echo 0) + 1)); echo "\$n" > "$S/race.n"
g() { "$REAL_GIT" --git-dir "$S/origin.git" "\$@"; }
blob=\$(echo "example foreign \$n" | g hash-object -w --stdin)
export GIT_INDEX_FILE="$S/race.idx"
g read-tree main
g update-index --add --cacheinfo "100644,\$blob,example-foreign.txt"
c=\$(g commit-tree -p main -m "example foreign commit \$n" "\$(g write-tree)")
g update-ref refs/heads/main "\$c"
EOF
  fi
  # PUSH_LOST=N: the Nth push of the release reaches origin, and its reply is lost
  [ -n "${PUSH_LOST:-}" ] && echo "$PUSH_LOST" > "$S/pushlost"
  # FETCH_FAIL=N: the Nth fetch of the release fails
  [ -n "${FETCH_FAIL:-}" ] && echo "$FETCH_FAIL" > "$S/fetchfail"

  rm -f "$S/port"
  FAKE_FORGE_FAIL="$4" python3 -I "$REPO/tests/fake-forge.py" "$S/port" "$S/requests" "$S/origin.git" "$REPOSITORY" &
  SERVER_PID=$!
  for _ in $(seq 100); do [ -f "$S/port" ] && break; sleep 0.1; done
  [ -f "$S/port" ] || { bad "$1: fake forge did not start"; return 1; }
  SERVER_URL="http://127.0.0.1:$(cat "$S/port")"
  printf '[url "file://%s/origin.git"]\n\tinsteadOf = %s/%s.git\n' "$S" "$SERVER_URL" "$REPOSITORY" >> "$GIT_CONFIG_GLOBAL"

  (cd "$S" && GIT_ALLOW_PROTOCOL=file PATH="${RUN_PATH:+$RUN_PATH:}$W/bin:$PATH" TMPDIR="$S/tmp" MCI_LOG="$S/log" SERVER_URL="$SERVER_URL" \
    REPOSITORY="$REPOSITORY" BASE_SHA="$RUN_BASE" FORGEJO_TOKEN="$(printf 'fixture-%s' forge)" GITHUB_TOKEN="$(printf 'fixture-%s' gh)" RELEASE_TOKEN="$TOKEN" RUN_NUMBER="$RUN_NUMBER" UNZIP_FAULT="${UNZIP_FAULT:-}" MCI_RACE="${RACE:+$S/race}" MCI_PUSH_LOST="${PUSH_LOST:+$S/pushlost}" MCI_FETCH_FAIL="${FETCH_FAIL:+$S/fetchfail}" \
    timeout 120 bash "$REPO/.forgejo/module-ci.sh" release src) > "$S/out" 2>&1
  RC=$?
  cp "$S/requests" "$S/requests.release" 2>/dev/null
  "$REAL_CURL" -fsS -o "$S/asset.zip" "$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME" 2>/dev/null || rm -f "$S/asset.zip"
  "$REAL_CURL" -fsS -o "$S/release.json" "$SERVER_URL/api/v1/repos/$REPOSITORY/releases/1" 2>/dev/null || rm -f "$S/release.json"
  kill "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  SERVER_PID=""
  # METHOD PATH auth|anon, one line per request
  python3 -I -c 'import json,sys
for l in open(sys.argv[1]):
    r = json.loads(l); print(r["method"], r["path"], "auth" if r["auth"] else "anon")' "$S/requests.release" > "$S/calls" 2>/dev/null
  return 0
}

# the release body the forge was given
rel_body() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["body"], end="")' "$S/release.json" 2>/dev/null; }
# the body's first four lines as module-ci.sh writes them for this scenario's asset
body_head() {
  printf 'Built by module-release #%s from %s (nikakvo/bootloop-protector@main %s).\nversionCode %s\nsha256 %s  %s\nupdateJson %s' \
    "$RUN_NUMBER" "$(printf %.12s "$BASE")" "$(printf %.12s "$("$REAL_GIT" -C "$S/src" rev-parse "$BASE^^2")")" "$VC" \
    "$(sha256sum "$S/asset.zip" | cut -d' ' -f1)" "$ZIP_NAME" "$SERVER_URL/$REPOSITORY/raw/branch/main/.forgejo/update.json"
}
zip_prop() { python3 -I -c 'import sys,zipfile; print(zipfile.ZipFile(sys.argv[1]).read("module.prop").decode(), end="")' "$1" 2>/dev/null; }
origin_show() { "$REAL_GIT" --git-dir "$S/origin.git" show "main:$1" 2>/dev/null; }
json_get() { python3 -I -c 'import json,sys; print(json.loads(sys.stdin.read())[sys.argv[1]])' "$1" 2>/dev/null; }
same_file() { cmp -s "$1" "$2" || { diff "$1" "$2" | sed "s/^/     /"; return 1; }; }
no_token_in_argv() { ! grep -rlF -e "$TOKEN" "$S/log" | grep -q .; }
tmp_empty() { [ -z "$(ls -A "$S/tmp")" ]; }
curl_timeouts() {
  local f n=0
  for f in "$S"/log/curl.*; do
    [ "$(grep -x -A1 -e --connect-timeout "$f" | sed -n 2p)" = 30 ] || return 1
    [ "$(grep -x -A1 -e --max-time "$f" | sed -n 2p)" = 600 ] || return 1
    n=$((n + 1))
  done
  [ "$n" -ge 10 ]
}
retry_reads_only() {
  local f m gets=0
  for f in "$S"/log/curl.*; do
    m=$(grep -x -A1 -e -X "$f" | sed -n 2p)
    case "$m" in
      GET) grep -qx -e --retry "$f" || return 1; gets=$((gets + 1)) ;;
      POST|PATCH|DELETE) ! grep -qx -e --retry "$f" || return 1 ;;
    esac
  done
  [ "$gets" -ge "${1:-1}" ]
}
not_published() { ! grep -q '^PATCH ' "$S/calls"; }
# token_private: the token is in no argv, not in the output and in no file left behind (the fake forge's
# own request log aside), and curl read it from a file of mode 600 every time
token_private() {
  no_token_in_argv && ! grep -qF -e "$TOKEN" "$S/out" &&
    ! grep -rlF -e "$TOKEN" "$S" --exclude=requests --exclude=requests.release | grep -q . &&
    { [ ! -e "$S/log/header-modes" ] || [ "$(sort -u "$S/log/header-modes")" = 600 ]; }
}
# the published zip against the one the build step left: same entries in the same order, same modes,
# types and contents, module.prop's content aside
zip_as_built() { python3 -I -c 'import sys, zipfile
a, b = (zipfile.ZipFile(x) for x in sys.argv[1:])
l = [[(i.filename, i.external_attr, i.compress_type, i.date_time, None if i.filename == "module.prop" else z.read(i)) for i in z.infolist()] for z in (a, b)]
sys.exit(not l[0] or l[0] != l[1])' "$S/asset.zip" "$S/home/built.zip"; }
# ... and against the commit: the files of the paths the conf packs, with the modes git has for them
zip_as_commit() {
  local paths
  paths=$(cd "$S/src" && pack_paths() { printf '%s\n' "$@"; } && . .forgejo/module-ci.conf && build) || return 1
  # shellcheck disable=SC2086
  "$REAL_GIT" -C "$S/src" ls-tree -r "$BASE" -- $paths | python3 -I -c 'import sys, zipfile
want = sorted((l.rstrip("\n").split("\t")[1], l[:6] == "100755") for l in sys.stdin if not l.rstrip("\n").endswith("/.gitkeep"))
got = sorted((i.filename, bool(i.external_attr >> 16 & 0o100)) for i in zipfile.ZipFile(sys.argv[1]).infolist() if not i.is_dir())
sys.exit(not want or want != got)' "$S/asset.zip"
}
died_re() { grep "^ERROR: " "$S/out" | grep -qiE -e "$1"; }
died() { grep "^ERROR: " "$S/out" | grep -qF -e "$1"; }
no_draft() { ! grep -q "^POST $A/releases auth$" "$S/calls"; }
draft_deleted() { grep -qx "DELETE $A/releases/1 auth" "$S/calls" && not_published; }
kept_published() { grep -qx "PATCH $A/releases/1 auth" "$S/calls" && ! grep -q '^DELETE ' "$S/calls"; }
nothing_started() { no_draft && not_published; }
update_committed() { [ "$("$REAL_GIT" --git-dir "$S/origin.git" log -1 --format=%s main 2>/dev/null)" = "update.json: $TAG (versionCode $VC)" ]; }
refused_early() { # NAME TEXT [died_re: TEXT is a pattern]
  check "$1: refused" bash -c '[ "$1" != 0 ]' _ "$RC"
  check "$1: says why" "${3:-died}" "$2"
  check "$1: no draft, nothing published" nothing_started
  check "$1: header file removed" tmp_empty
}

conf_offset() { local v; v=$(sed -n 's/^VERSION_CODE_OFFSET=//p' "$REPO/.forgejo/module-ci.conf" | head -n1); echo "${v:-0}"; }
BUILT_VC=$(sed -n 's/^versionCode=//p' "$REPO/module.prop" | head -n1)
VC=$((BUILT_VC + $(conf_offset)))
A=/api/v1/repos/$REPOSITORY

# ---------- normal release ----------

scenario release "" "" ""
check "release: exits 0" [ "$RC" = 0 ]
cat > "$S/want" <<EOF
GET $A/releases/tags/$TAG auth
GET $A/tags/$TAG auth
POST $A/releases auth
POST $A/releases/1/assets?name=$ZIP_NAME auth
GET $A/releases/1/assets/100 auth
GET /$REPOSITORY/releases/download/$TAG/$ZIP_NAME auth
PATCH $A/releases/1 auth
GET $A/tags/$TAG auth
GET /$REPOSITORY/releases/download/$TAG/$ZIP_NAME anon
GET /$REPOSITORY/raw/branch/main/.forgejo/update.json anon
EOF
check "release: forge calls in order (draft, upload, download-verify, publish, tag, anon download, update.json)" same_file "$S/want" "$S/calls"
check "release: update.json committed on the dispatched commit" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main^ 2>/dev/null)" = "$BASE" ]
check "release: update.json commit message" [ "$("$REAL_GIT" --git-dir "$S/origin.git" log -1 --format=%s main 2>/dev/null)" = "update.json: $TAG (versionCode $VC)" ]
check "release: update.json versionCode" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$VC" ]
check "release: update.json zipUrl" [ "$(origin_show .forgejo/update.json | json_get zipUrl)" = "$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME" ]
check "release: published asset carries version" bash -c '[ "$(sed -n "s/^version=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$TAG"
check "release: published asset carries versionCode" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$VC"
check "release: published asset carries the forge updateJson" bash -c '[ "$(sed -n "s/^updateJson=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$SERVER_URL/$REPOSITORY/raw/branch/main/.forgejo/update.json"
# the fork releases above the upstream build and its own earlier releases (VERSION_CODE_OFFSET=3)
check "release: zip versionCode is module.prop's + 3 ($((BUILT_VC + 3)))" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$((BUILT_VC + 3))"
check "release: update.json versionCode is module.prop's + 3 ($((BUILT_VC + 3)))" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$((BUILT_VC + 3))" ]
check "release: zip holds no tests/ and no .forgejo/" python3 -I -c 'import sys, zipfile
n = zipfile.ZipFile(sys.argv[1]).namelist()
sys.exit(not n or any(x.startswith(("tests/", ".forgejo/")) for x in n))' "$S/asset.zip"
check "release: root module.prop untouched without SYNC_ROOT_PROP" bash -c '[ "$1" = "$2" ]' _ "$(origin_show module.prop)" "$(cat "$REPO/module.prop")"

check "release: the body the forge got is its four lines, with the sha256 of the published asset" bash -c '[ -s "$3" ] && [ "$1" = "$2" ]' _ "$(rel_body)" "$(body_head)" "$S/asset.zip"
check "release: token in no curl or git argv" no_token_in_argv
check "release: RELEASE_TOKEN, FORGEJO_TOKEN and GITHUB_TOKEN are in the environment of no curl or git call" bash -c 'ls "$1"/curl.* "$1"/git.* >/dev/null 2>&1 && [ ! -e "$1/token-env" ]' _ "$S/log"
check "release: git clone and the update.json push get the token from the environment" bash -c 'grep -qx clone "$1" && [ "$(grep -cx push "$1")" = 1 ]' _ "$S/log/git-env-auth"
check "release: header file removed after success" tmp_empty
check "release: token in no output and no file left behind, its header file has mode 600" token_private
check "release: published zip has the entries, order, modes and contents of the built one (module.prop aside)" zip_as_built
check "release: published zip holds exactly the packed files of the commit, with their modes" zip_as_commit
check "release: module-ci.sh does not name this module" not grep -qi -e bootloop -e nikakvo "$REPO/.forgejo/module-ci.sh"
check "release: main has no update.json yet: no python3 traceback in the log" not grep -q "^Traceback " "$S/out"
check "release: every curl call has --connect-timeout 30 --max-time 600" curl_timeouts
check "release: --retry on GET API calls only, never POST/PATCH/DELETE" retry_reads_only

# ---------- failure after the draft exists ----------

scenario fail-upload "" "" upload
check "upload failure: exits non-zero" [ "$RC" != 0 ]
check "upload failure: the failed upload is not retried" [ "$(grep -c "^POST $A/releases/1/assets" "$S/calls")" = 1 ]
check "upload failure: no --retry on POST/DELETE" retry_reads_only 0
check "upload failure: draft deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "upload failure: nothing published" not_published
check "upload failure: token in no curl or git argv" no_token_in_argv
check "upload failure: header file removed" tmp_empty
check "upload failure: main not moved" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]

# ---------- failure of the publish call ----------

scenario fail-publish "" "" publish
check "publish failure: exits non-zero" [ "$RC" != 0 ]
check "publish failure: draft deleted" grep -qx "DELETE $A/releases/1 auth" "$S/calls"
check "publish failure: main not moved, no update.json commit" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]
check "publish failure: header file removed" tmp_empty

# ---------- publish applied by the forge, reply lost ----------

scenario fail-publish-lost "" "" publish-lost
check "publish reply lost: exits non-zero" [ "$RC" != 0 ]
check "publish reply lost: release state read before the cleanup" grep -qx "GET $A/releases/1 auth" "$S/calls"
check "publish reply lost: published release not deleted" not grep -q "^DELETE " "$S/calls"

# ---------- draft created by the forge, reply lost ----------

scenario fail-draft-lost "" "" draft-lost
check "draft reply lost: exits non-zero" [ "$RC" != 0 ]
check "draft reply lost: one draft request, nothing deleted or published" bash -c '[ "$(grep -c "^POST $1/releases auth$" "$2")" = 1 ] && ! grep -q "^DELETE \|^PATCH " "$2"' _ "$A" "$S/calls"
check "draft reply lost: tag logged for a check by hand" grep -qF "the draft request for $TAG failed or its reply was lost" "$S/out"
check "draft reply lost: no unbound variable" not grep -q "unbound variable" "$S/out"

# ---------- fork-owned module.prop kept at the released version ----------

scenario sync "SYNC_ROOT_PROP=module.prop" "" ""
check "SYNC_ROOT_PROP: exits 0" [ "$RC" = 0 ]
check "SYNC_ROOT_PROP: root module.prop version" bash -c '[ "$(sed -n "s/^version=//p" <<<"$1")" = "$2" ]' _ "$(origin_show module.prop)" "$TAG"
check "SYNC_ROOT_PROP: root module.prop versionCode" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(origin_show module.prop)" "$VC"
check "SYNC_ROOT_PROP: root module.prop updateJson" bash -c '[ "$(sed -n "s/^updateJson=//p" <<<"$1")" = "$2" ]' _ "$(origin_show module.prop)" "$SERVER_URL/$REPOSITORY/raw/branch/main/.forgejo/update.json"

scenario sync-odd-version "SYNC_ROOT_PROP=module.prop" "v1.3&x|y (z)" ""
check "SYNC_ROOT_PROP with & | spaces in the version: exits 0" [ "$RC" = 0 ]
check "SYNC_ROOT_PROP with & | spaces in the version: written as text" bash -c '[ "$(sed -n "s/^version=//p" <<<"$1")" = "$2" ]' _ "$(origin_show module.prop)" "v1.3&x|y (z)-ci$RUN_NUMBER"
check "SYNC_ROOT_PROP with & | spaces in the version: updateJson intact" bash -c '[ "$(sed -n "s/^updateJson=//p" <<<"$1")" = "$2" ]' _ "$(origin_show module.prop)" "$SERVER_URL/$REPOSITORY/raw/branch/main/.forgejo/update.json"

# ---------- dispatched commit not on main ----------

OFF_MAIN=1 scenario off-main "" "" ""
check "dispatch of a commit not on main: exits non-zero" [ "$RC" != 0 ]
check "dispatch of a commit not on main: stops before the draft" not grep -q "^POST $A/releases" "$S/calls"
check "dispatch of a commit not on main: says why" grep -q "not in main" "$S/out"

# ---------- stalled upstream fetch ----------
# The upstream is a 127.0.0.1 listener that accepts and never answers. module-ci.sh supplies
# the low-speed limit; this run shortens only the time (no limit set here or in git config),
# so the build step's fetch must fail on its own instead of hanging until the job timeout.

S="$W/stall" OUTLOG="$W/stall/out"
mkdir -p "$S/src" "$S/home" "$S/bin"
# build mode ends in `setpriv ... kill -9 -- -1` as the build user, which as the test user would end this
# session: like the build cases below, setpriv only records a kill, so nothing but the failing fetch
# has to stop this run before it
cat > "$S/bin/setpriv" <<EOF
#!/bin/sh
case " \$* " in *" kill "*) echo "kill-requested \$*" >> "$S/setpriv-kills"; exit 0 ;; esac
while [ \$# -gt 0 ]; do case "\$1" in --*) shift ;; *) break ;; esac; done
exec "\$@"
EOF
chmod 755 "$S/bin/setpriv"
export HOME="$S/home" GIT_CONFIG_GLOBAL="$S/gitconfig" GIT_CONFIG_NOSYSTEM=1
printf '[user]\n\tname = Example Dev\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
python3 -I -c 'import os, socket, sys
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(8)
open(sys.argv[1] + ".tmp", "w").write(str(s.getsockname()[1])); os.rename(sys.argv[1] + ".tmp", sys.argv[1])
held = []
while True: held.append(s.accept()[0])' "$S/port" &
SERVER_PID=$!
for _ in $(seq 100); do [ -f "$S/port" ] && break; sleep 0.1; done
(
  set -e
  cd "$S/src"
  "$REAL_GIT" init -q
  mkdir .forgejo
  printf 'UPSTREAM_URL=http://127.0.0.1:%s/upstream.git\nUPSTREAM_BRANCH=main\nbuild() { :; }\n' "$(cat "$S/port")" > .forgejo/module-ci.conf
  "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
) || bad "stall: fixture repo"
start=$SECONDS
(cd "$S" && env -u GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME=3 PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
  REPOSITORY=example/bootloop-protector BASE_SHA="$("$REAL_GIT" -C "$S/src" rev-parse HEAD)" \
  timeout 30 bash "$REPO/.forgejo/module-ci.sh" build "$S/src") > "$S/out" 2>&1
RC=$? took=$((SECONDS - start))
kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; SERVER_PID=""
check "stalled upstream fetch: build fails on its own, not by the 30 s timeout (rc $RC, ${took}s)" bash -c '[ "$1" != 0 ] && [ "$1" != 124 ] && [ "$2" -lt 20 ]' _ "$RC" "$took"
check "stalled upstream fetch: git reports the low-speed abort" grep -q "Operation too slow" "$S/out"

# ---------- build step: what the unprivileged build gets ----------
# module-ci.sh build past the fetch (no upstream). setpriv is a stub that records the environment
# and argv it starts with, and records a kill without running it (`kill -9 -- -1` as the test user
# would end this session); env logs its argv; chown does nothing (any test uid).
# The caller exports names the script uses itself (WORK, OUT, BUILD_UID), a variable that must not
# reach the build, a signing secret that must, and entries bash cannot un-export.

S="$W/build" OUTLOG="$W/build/out"
mkdir -p "$S/src" "$S/bin" "$S/home"
export HOME="$S/home" GIT_CONFIG_GLOBAL="$S/gitconfig" GIT_CONFIG_NOSYSTEM=1
printf '[user]\n\tname = Example Dev\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
cat > "$S/bin/setpriv" <<EOF
#!/bin/sh
case " \$* " in *" kill "*) echo "kill-requested \$*" >> "$S/setpriv-kills"; exit "\${KILL_RC:-0}" ;; esac
while [ \$# -gt 0 ]; do case "\$1" in --*) shift ;; *) break ;; esac; done
tr '\\0' '\\n' < /proc/\$\$/environ > "$S/build-env"
printf '%s\\n' "\$@" > "$S/setpriv-argv"
exec "\$@"
EOF
# python, not sh: a shell would add PWD and SHLVL to the environment it passes on
cat > "$S/bin/env" <<EOF
#!$W/py/python3 -I
import os, sys
open("$S/env-argv", "a").write("".join(a + "\n" for a in sys.argv[1:]))
os.execv("$(command -v env)", ["env"] + sys.argv[1:])
EOF
printf '#!/bin/sh\nexit 0\n' > "$S/bin/chown"
chmod 755 "$S/bin/setpriv" "$S/bin/env" "$S/bin/chown"
(
  set -e
  cd "$S/src"
  "$REAL_GIT" init -q
  mkdir .forgejo
  cp "$REPO/.forgejo/module-ci.sh" .forgejo/
  printf 'build() { export -p > "$OUT/build-user-env"; : > "$OUT/module.zip"; }\n' > .forgejo/module-ci.conf
  "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m "example base"
) || bad "build: fixture repo"
SECRET="$(printf 'example-sign-secret-%s' 7c1d)"
: > "$S/setpriv-kills"
(cd "$S" && env 'example.name=1' 'BASH_FUNC_example_fn%%=() {  :
}' SHELLOPTS=braceexpand:hashall:interactive-comments \
  WORK=/nonexistent/example-work OUT=/nonexistent/example-out BUILD_UID=1000 EXAMPLE_CALLER_VAR=1 \
  SIGN_KEY_PASSWORD="$SECRET" GIT_HTTP_LOW_SPEED_TIME=7 PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
  REPOSITORY=example/example_mod BASE_SHA="$("$REAL_GIT" -C "$S/src" rev-parse HEAD)" \
  timeout 60 bash "$REPO/.forgejo/module-ci.sh" build "$S/src") > "$S/out" 2>&1
RC=$?
want="ANDROID_HOME ANDROID_SDK_ROOT BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME GRADLE_USER_HOME HOME JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 LANG OUT PATH REPOSITORY SERVER_URL SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_KEY_PASSWORD SIGN_STORE_PASSWORD "
check "build step: exits 0 when the caller exports WORK, OUT and BUILD_UID" [ "$RC" = 0 ]
check "build step: zip left in the work tree's .ci-out" [ -f "$S/src/.ci-out/module.zip" ]
check "build step: the build user's processes are killed after the build" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
check "build step: build user gets exactly the listed variables" bash -c '[ "$(cut -d= -f1 "$1" 2>/dev/null | LC_ALL=C sort | tr "\n" " ")" = "$2" ]' _ "$S/build-env" "$want"
check "build step: signing secret reaches the build user" grep -qxF "SIGN_KEY_PASSWORD=$SECRET" "$S/build-env"
check "build step: signing secret in no env or setpriv argv" bash -c '[ -s "$1" ] && [ -s "$2" ] && ! grep -qF -e "$3" "$1" "$2"' _ "$S/env-argv" "$S/setpriv-argv" "$SECRET"
check "build step: build() keeps the caller's git low-speed time, gets the default limit" bash -c 'grep -qx "declare -x GIT_HTTP_LOW_SPEED_TIME=\"7\"" "$1" && grep -qx "declare -x GIT_HTTP_LOW_SPEED_LIMIT=\"1024\"" "$1"' _ "$S/src/.ci-out/build-user-env"

# Build step: $OUT belongs to the build user (upstream code). Root must follow no
# link it left there. build() plays the untrusted build; V is a folder outside the build.
# Optional: $3 = more conf lines, BUILD_PREP = function run in the work tree after its first commit.
build_case() {
  local d="$S/b-$1"; OUTLOG="$S/b-$1/log"
  rm -rf "$d"; mkdir -p "$d/work/.forgejo" "$d/v"
  cp "$REPO/.forgejo/module-ci.sh" "$d/work/.forgejo/"
  printf 'V=%s\nFC=%s\nbuild() { %s; }\n%s\n' "$d/v" "$d/fc" "$2" "${3:-}" > "$d/work/.forgejo/module-ci.conf"
  fc_fixture "$d"
  echo precious > "$d/v/file"
  echo "example secret line" > "$d/v/secret"
  ( cd "$d/work" && "$REAL_GIT" init -q && "$REAL_GIT" add -A && "$REAL_GIT" commit -q -m seed ) || bad "build: $1 fixture"
  if [ -n "${BUILD_PREP:-}" ]; then (cd "$d/work" && "$BUILD_PREP" "$d") || bad "build: $1 prep"; fi
  : > "$S/setpriv-kills"
  (cd "$d" && env -u WORK -u OUT -u BUILD_UID ${FC_ENV[@]+"${FC_ENV[@]}"} PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
    REPOSITORY=example/example_mod BASE_SHA="$("$REAL_GIT" -C "$d/work" rev-parse HEAD)" \
    timeout 60 bash "$d/work/.forgejo/module-ci.sh" build "$d/work") > "$d/log" 2>&1
  RC=$?; D=$d
}
# FC=1: the runner's file-command files, as the runner leaves them before a step (empty, mode 0666), in
# $d/fc and named in the environment like the runner names them (GITHUB_ENV and FORGEJO_ENV the same file);
# FC_PRE: a line the env file already holds
fc_fixture() {
  FC_ENV=()
  [ -n "${FC:-}" ] || return 0
  mkdir -p "$1/fc"; : > "$1/fc/envs.txt"; : > "$1/fc/pathcmd.txt"; : > "$1/fc/outputcmd.txt"
  [ -z "${FC_PRE:-}" ] || printf '%s\n' "$FC_PRE" > "$1/fc/envs.txt"
  chmod 666 "$1/fc/envs.txt" "$1/fc/pathcmd.txt" "$1/fc/outputcmd.txt"
  FC_ENV=("GITHUB_ENV=$1/fc/envs.txt" "FORGEJO_ENV=$1/fc/envs.txt" "GITHUB_PATH=$1/fc/pathcmd.txt" "FORGEJO_PATH=$1/fc/pathcmd.txt" "GITHUB_OUTPUT=$1/fc/outputcmd.txt")
}
fc_mode() { stat -c %a "$1/fc/envs.txt" "$1/fc/pathcmd.txt" "$1/fc/outputcmd.txt" 2>/dev/null | tr '\n' ' '; }
# a failed build: whatever the build user started is killed before the script stops
build_case failed 'echo "example build failure" >&2; return 1'
check "build step, failed build: exits non-zero with the build's error" sh -c '[ "$1" != 0 ] && grep -q "example build failure" "$2" && ! grep -q "unbound variable" "$2"' sh "$RC" "$D/log"
check "build step, failed build: the build user's processes are killed too" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
build_case plain 'printf x > "$OUT/module.zip"; echo "upstream 1.0" > "$OUT/upstream-desc"'
check "build step: desc taken from upstream-desc" sh -c '[ "$1" = 0 ] && [ "$(cat "$2" 2>/dev/null)" = "upstream 1.0" ]' sh "$RC" "$D/work/.ci-out/desc"
build_case desclink 'printf x > "$OUT/module.zip"; echo planted > "$OUT/upstream-desc"; ln -s "$V/file" "$OUT/desc"'
check "build step, desc planted as a link: file behind it untouched" [ "$(cat "$D/v/file")" = precious ]
check "build step, desc planted as a link: desc written as a file" sh -c '[ -f "$1" ] && [ ! -L "$1" ]' sh "$D/work/.ci-out/desc"
build_case uplink 'printf x > "$OUT/module.zip"; ln -s "$V/secret" "$OUT/upstream-desc"'
check "build step, upstream-desc planted as a link: refused" [ "$RC" != 0 ]
check "build step, upstream-desc planted as a link: file behind it not copied" sh -c '! grep -qs "secret line" "$1"' sh "$D/work/.ci-out/desc"
build_case uphard 'printf x > "$OUT/module.zip"; ln "$V/secret" "$OUT/upstream-desc"'
check "build step, upstream-desc planted as a hard link: refused" [ "$RC" != 0 ]
check "build step, upstream-desc planted as a hard link: file behind it not copied" sh -c '! grep -qs "secret line" "$1"' sh "$D/work/.ci-out/desc"
build_case outlink 'rm -rf "$OUT"; ln -s "$V" "$OUT"'
check "build step, .ci-out replaced by a link: refused" sh -c '[ "$1" != 0 ] && grep -q "ERROR: .*/.ci-out is not a directory" "$2"' sh "$RC" "$D/log"
check "build step, .ci-out replaced by a link: the build user's processes are killed" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
build_case nozip ':'
check "build step, no zip: refused" sh -c '[ "$1" != 0 ] && grep -q "ERROR: build left no .*/module.zip" "$2"' sh "$RC" "$D/log"
check "build step, no zip: the build user's processes are killed" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
KILL_RC=3 build_case killfail 'printf x > "$OUT/module.zip"'
check "build step, the build user's processes cannot be killed: refused, says so" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: cannot end the processes of the build user (exit 3)" "$2"' sh "$RC" "$D/log"
# by hand: the step called from another folder, and by a user who cannot write next to the tree
byhand() { # NAME CWD: the build step on b-NAME/work once more, from CWD
  (cd "$2" && env -u WORK -u OUT -u BUILD_UID PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
    REPOSITORY=example/example_mod BASE_SHA="$("$REAL_GIT" -C "$D/work" rev-parse HEAD)" \
    timeout 60 bash "$D/work/.forgejo/module-ci.sh" build "$D/work") > "$S/$1.log" 2>&1
  RC=$?; OUTLOG="$S/$1.log"
}
build_case byhand 'printf x > "$OUT/module.zip"'
mkdir -p "$S/elsewhere"
byhand byhand-cwd "$S/elsewhere"
check "build step by hand from another folder: exits 0, zip and desc left" sh -c '[ "$1" = 0 ] && [ -f "$2/module.zip" ] && [ -f "$2/desc" ]' sh "$RC" "$D/work/.ci-out"
# the folder as that user finds it: nothing next to the tree but what this harness put there
build_case byhand-ro 'printf x > "$OUT/module.zip"'
mkdir "$S/ro" && mv "$D/work" "$S/ro/work" && D="$S/ro" && chmod 555 "$D"
byhand byhand-ro "$D"
chmod 755 "$D"
check "build step by hand, the folder next to the tree not writable: exits 0, zip and desc left" sh -c '[ "$1" = 0 ] && [ -f "$2/module.zip" ] && [ -f "$2/desc" ]' sh "$RC" "$D/work/.ci-out"
# the runner's file-command files: the runner puts their lines into the environment and PATH of every
# later step (the release step holds the token), so the build user must leave them as they were
FC=1 build_case fc-clean 'printf x > "$OUT/module.zip"'
check "build step, runner file-command files: built, each left without group and other write" sh -c '[ "$1" = 0 ] && [ "$2" = "644 644 644 " ]' sh "$RC" "$(fc_mode "$D")"
check "build step, runner file-command files: the log names each one's mode before and after" sh -c 'grep -q "runner file GITHUB_ENV: mode 666 -> 644" "$1" && grep -q "runner file GITHUB_PATH: mode 666 -> 644" "$1" && grep -q "runner file GITHUB_OUTPUT: mode 666 -> 644" "$1" && ! grep -q "runner file FORGEJO_" "$1"' sh "$D/log"
FC=1 build_case fc-append 'printf x > "$OUT/module.zip"; echo "BASH_ENV=$V/file" >> "$FC/envs.txt"'
check "build step, the build adds a line to the runner's env file: refused, names the file" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: runner file .*/fc/envs.txt was changed while the build user ran" "$2"' sh "$RC" "$D/log"
check "build step, the build adds a line to the runner's env file: the build user's processes are killed first" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
FC=1 build_case fc-replace 'printf x > "$OUT/module.zip"; echo "$V" > "$FC/p.new"; mv "$FC/p.new" "$FC/pathcmd.txt"'
check "build step, the build puts another file in place of the runner's path file: refused" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: runner file .*/fc/pathcmd.txt was changed" "$2"' sh "$RC" "$D/log"
FC=1 FC_PRE=EXAMPLE=1 build_case fc-same-size 'printf x > "$OUT/module.zip"; printf "BASH_ENV=\n" > "$FC/envs.txt"'
check "build step, the build rewrites the runner's env file in place, same size: refused" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: runner file .*/fc/envs.txt was changed" "$2"' sh "$RC" "$D/log"
FC=1 build_case fc-link 'printf x > "$OUT/module.zip"; ln -sf "$V/file" "$FC/outputcmd.txt"'
check "build step, the build puts a link in place of the runner's output file: refused" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: runner file .*/fc/outputcmd.txt was changed" "$2"' sh "$RC" "$D/log"
# the runner's output file is already a link when the step starts: chmod would follow it, so the
# step stops before it changes the file behind the link and before the build user starts
prep_fc_link() { set -e; : > "$1/v/target"; chmod 666 "$1/v/target"; rm -f "$1/fc/outputcmd.txt"; ln -s "$1/v/target" "$1/fc/outputcmd.txt"; }
FC=1 BUILD_PREP=prep_fc_link build_case fc-prelink 'echo ran > "$V/ran"; printf x > "$OUT/module.zip"'
check "build step, the runner's output file is a link before the step: refused, names it" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: runner file GITHUB_OUTPUT (.*/fc/outputcmd.txt) is not a regular file" "$2"' sh "$RC" "$D/log"
check "build step, the runner's output file is a link before the step: the file behind it keeps mode 666" [ "$(stat -c %a "$D/v/target")" = 666 ]
check "build step, the runner's output file is a link before the step: the build user never starts" sh -c '[ ! -e "$1" ] && ! grep -q . "$2"' sh "$D/v/ran" "$S/setpriv-kills"
# upstream has a commit (that would merge cleanly) which main does not hold: the build merges
# nothing and stops; with that commit merged in main it builds the dispatched commit
prep_upstream() {
  set -e
  "$REAL_GIT" checkout -q -b up; echo upstream > example-up.txt; "$REAL_GIT" add example-up.txt
  "$REAL_GIT" commit -q -m "example upstream"; "$REAL_GIT" rev-parse HEAD > "$1/up.sha"
  "$REAL_GIT" init -q --bare "$1/up.git"; "$REAL_GIT" push -q "$1/up.git" up:refs/heads/main
  "$REAL_GIT" checkout -q main; echo fork > example-fork.txt; "$REAL_GIT" add example-fork.txt
  "$REAL_GIT" commit -q -m "example fork"
}
prep_ahead() { prep_upstream "$1" && "$REAL_GIT" rev-parse HEAD > "$1/base.sha"; }
prep_merged() {
  prep_upstream "$1" && "$REAL_GIT" merge -q --no-ff --no-edit -m "example merge of upstream" up &&
    "$REAL_GIT" rev-parse HEAD > "$1/base.sha"
}
BUILD_PREP=prep_ahead build_case ahead 'printf x > "$OUT/module.zip"' "UPSTREAM_URL=file://$S/b-ahead/up.git
UPSTREAM_BRANCH=main"
check "build step, upstream has new commits: refused, says to merge and review them in main first" sh -c '[ "$1" != 0 ] && grep -Eq "^ERROR: upstream has new commits: merge and review them in main first \(main [0-9a-f]{12}\)$" "$2"' sh "$RC" "$D/log"
check "build step, upstream has new commits: stops before the build" not grep -q . "$S/setpriv-kills"
check "build step, upstream has new commits: nothing merged, main stays at the dispatched commit" [ "$("$REAL_GIT" -C "$D/work" rev-parse main)" = "$(cat "$D/base.sha")" ]
BUILD_PREP=prep_merged build_case merged 'printf x > "$OUT/module.zip"' "UPSTREAM_URL=file://$S/b-merged/up.git
UPSTREAM_BRANCH=main"
check "build step, upstream merged in main: builds the dispatched commit" sh -c '[ "$1" = 0 ] && [ -f "$2/work/.ci-out/module.zip" ] && [ "$(git -C "$2/work" rev-parse HEAD)" = "$(cat "$2/base.sha")" ]' sh "$RC" "$D"
check "build step, upstream merged in main: desc names upstream and its commit" sh -c '[ "$(cat "$1/work/.ci-out/desc")" = "file://$1/up@main $(cut -c1-12 "$1/up.sha")" ]' sh "$D"
OUTLOG="$S/mode.log"
(cd "$S" && PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 REPOSITORY=example/example_mod BASE_SHA=0 \
  timeout 60 bash "$REPO/.forgejo/module-ci.sh" example-mode "$S") > "$S/mode.log" 2>&1
RC=$?
check "unknown mode: refused" sh -c '[ "$1" != 0 ] && grep -q "ERROR: unknown mode example-mode" "$2"' sh "$RC" "$S/mode.log"

# ---------- test step: the built tree's suite as the build user ----------
# The same setpriv, env and chown stubs. The tree's tests/run.sh is a fixture that records how it
# was started and exits with the given code; the caller exports a token that must not reach it.
test_case() {
  local d="$S/t-$1" fcw="${FCW:-}"; OUTLOG="$S/t-$1/log"
  rm -rf "$d"; mkdir -p "$d/work/tests"
  if [ "$2" != none ]; then
    printf '#!/bin/sh\n{ echo "pwd=$PWD"; echo "BP_TEST_SH=$BP_TEST_SH"; echo "TMPDIR=$TMPDIR"; echo "HOME=$HOME"; } > ran.log\n[ -d "$TMPDIR" ] && echo tmp-exists >> ran.log\n%s\nexit %s\n' "${fcw//@FC@/$d/fc}" "$2" > "$d/work/tests/run.sh"
  fi
  fc_fixture "$d"
  : > "$S/setpriv-kills"; rm -f "$S/build-env"
  (cd "$d" && env -u WORK -u OUT -u BUILD_UID ${FC_ENV[@]+"${FC_ENV[@]}"} PATH="$S/bin:$PATH" SERVER_URL=http://127.0.0.1:1 \
    REPOSITORY=example/example_mod BASE_SHA=0 RELEASE_TOKEN="$TOKEN" EXAMPLE_CALLER_VAR=1 \
    timeout 60 bash "$REPO/.forgejo/module-ci.sh" test "$d/work") > "$d/log" 2>&1
  RC=$?; D=$d
}
test_case pass 0
check "test step: exits 0 when the suite passes" [ "$RC" = 0 ]
check "test step: the suite ran in the built tree with bash for the module scripts" sh -c 'grep -qx "pwd=$2" "$1" && grep -qx "BP_TEST_SH=bash" "$1"' sh "$D/work/ran.log" "$D/work"
check "test step: the suite ran as the build user" bash -c '[ "$(head -n 2 "$1" | tr "\n" " ")" = "sh tests/run.sh " ]' _ "$S/setpriv-argv"
check "test step: the suite gets exactly HOME, TMPDIR, PATH, LANG and BP_TEST_SH" bash -c '[ "$(cut -d= -f1 "$1" 2>/dev/null | LC_ALL=C sort | tr "\n" " ")" = "BP_TEST_SH HOME LANG PATH TMPDIR " ]' _ "$S/build-env"
check "test step: the token does not reach the suite" not grep -qF -e "$TOKEN" "$S/build-env"
check "test step: TMPDIR outside the tree, existing during the run, removed after" bash -c 't=$(sed -n "s/^TMPDIR=//p" "$1"); [ -n "$t" ] && case "$t" in "$2"/*) false ;; esac && grep -qx tmp-exists "$1" && [ ! -e "$t" ]' _ "$D/work/ran.log" "$D/work"
check "test step: the build user's processes are killed after the suite" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
test_case fail 1
check "test step, failing suite: exits non-zero and says so" sh -c '[ "$1" != 0 ] && grep -q "ERROR: tests failed" "$2"' sh "$RC" "$D/log"
check "test step, failing suite: the build user's processes are killed too" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"
KILL_RC=3 test_case killfail 0
check "test step, the build user's processes cannot be killed: refused, says so" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: cannot end the processes of the build user (exit 3)" "$2"' sh "$RC" "$D/log"
test_case none none
check "test step, no tests/run.sh: refused" sh -c '[ "$1" != 0 ] && grep -q "ERROR: no tests/run.sh" "$2"' sh "$RC" "$D/log"
FC=1 test_case fc-pass 0
check "test step, runner file-command files: passes, each left without group and other write" sh -c '[ "$1" = 0 ] && [ "$2" = "644 644 644 " ]' sh "$RC" "$(fc_mode "$D")"
FC=1 FCW='echo PATH=/example >> @FC@/pathcmd.txt' test_case fc-write 0
check "test step, the suite adds a line to the runner's path file: refused, names the file" sh -c '[ "$1" != 0 ] && grep -q "^ERROR: runner file .*/fc/pathcmd.txt was changed while the build user ran" "$2"' sh "$RC" "$D/log"
check "test step, the suite adds a line to the runner's path file: the build user's processes are killed first" grep -q -e '^kill-requested .*--reuid=1000 .*kill -9 -- -1' "$S/setpriv-kills"

# ---------- versionCode above the last published release ----------
# update.json at the dispatched commit already holds what offset alone would give
LAST_JSON="{\"version\": \"v0-ci1\", \"versionCode\": $((BUILT_VC + 3))}"
scenario lastvc "" "" ""
LAST_JSON=""
check "last release: exits 0" [ "$RC" = 0 ]
check "last release: zip versionCode is the last published + 1 ($((BUILT_VC + 4)))" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$((BUILT_VC + 4))"
check "last release: update.json versionCode is the last published + 1" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$((BUILT_VC + 4))" ]
LAST_JSON='{"version": "v0-ci1", "versionCode": "x"}'
scenario lastbad "" "" ""
LAST_JSON=""
check "last release with a non-number versionCode: refused" [ "$RC" != 0 ]
check "last release with a non-number versionCode: nothing published" not_published

# a second run dispatched at the same commit after the first one released: main has moved on
# with the first run's update.json
MOVED_VC=$((BUILT_VC + 5))
MAIN_MOVED_JSON="{\"version\": \"v0-ci1\", \"versionCode\": $MOVED_VC}" scenario moved-nomerge "" "" ""
check "same commit released again, main moved: exits 0" [ "$RC" = 0 ]
check "same commit released again, main moved: nothing pushed but update.json" bash -c '[ "$(grep -cx push "$1")" = 1 ]' _ "$S/log/git-env-auth"
check "same commit released again, main moved: published at the dispatched commit" grep -qx "PATCH $A/releases/1 auth" "$S/calls"
check "same commit released again, main moved: update.json committed on the moved main" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main^ 2>/dev/null)" = "$MOVED" ]
check "same commit released again, main moved: zip versionCode above main's update.json ($((MOVED_VC + 1)))" bash -c '[ "$(sed -n "s/^versionCode=//p" <<<"$1")" = "$2" ]' _ "$(zip_prop "$S/asset.zip")" "$((MOVED_VC + 1))"
check "same commit released again, main moved: update.json versionCode above the earlier one" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$((MOVED_VC + 1))" ]

# a failed older run started again after a newer commit was released: main's update.json names a version
# whose tag is not in the dispatched commit, which would go out as an update to every phone
LAST_JSON='{"version": "v0-ci1", "versionCode": 1}' MAIN_FIX=1 MAIN_MOVED_JSON="{\"version\": \"v0-ci6\", \"versionCode\": $MOVED_VC}" scenario older-commit "" "" ""
refused_early "older commit after a newer release" "v0-ci6"
check "older commit after a newer release: update.json on main still names the newer release" [ "$(origin_show .forgejo/update.json | json_get version)" = v0-ci6 ]
check "older commit after a newer release: token in no argv, output or file left behind" token_private
# the same with an annotated tag: the sha of its tag object is no commit of main
LAST_TAG=annotated MAIN_FIX=1 MAIN_MOVED_JSON="{\"version\": \"v0-ci6\", \"versionCode\": $MOVED_VC}" scenario older-annotated "" "" ""
older_refused() { [ "$RC" != 0 ] && died v0-ci6 && nothing_started; }
check "older commit after a newer release with an annotated tag: refused, nothing published" older_refused
# the dispatched commit holds the last release: what main got since, released by nobody, stops nothing
LAST_JSON='{"version": "v0-ci1", "versionCode": 1}' MAIN_WENT_ON=1 scenario main-went-on "" "" ""
check "main went on by an unreleased commit after the dispatch: released" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(origin_show .forgejo/update.json | json_get version)" "$TAG"
# a last release no commit of main can contain stops nothing: its tag is unknown, or not in main; nor
# does an update.json without a version, or with one that is no tag name
LAST_TAG=none LAST_JSON='{"version": "v0-ci1", "versionCode": 1}' scenario last-notag "" "" ""
check "last release's tag unknown: released" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(origin_show .forgejo/update.json | json_get version)" "$TAG"
LAST_TAG=side LAST_JSON='{"version": "v0-ci1", "versionCode": 1}' scenario last-sidetag "" "" ""
check "last release's tag not in main: released" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(origin_show .forgejo/update.json | json_get version)" "$TAG"
LAST_JSON='{"version": "v1.3&x|y (z)-ci1", "versionCode": 1}' scenario last-oddname "" "" ""
check "last release's version is no tag name: released" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(origin_show .forgejo/update.json | json_get version)" "$TAG"
LAST_JSON='{"versionCode": 1}' scenario last-noversion "" "" ""
check "update.json without a version: released" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(origin_show .forgejo/update.json | json_get version)" "$TAG"

# the changelog section after the last release goes into the body after its four lines, as written: a
# `$(...)`, quotes, backslashes and a line shaped like the sha256 line stay text and come after the real one
CL_SEC=$(printf '%s\n' '' '### Fork fixes after v0-ci1' '' "* example \`\$(touch $W/notes-ran)\` \"quoted\" back\\slash & | 'single'" \
  "sha256 $(printf '0%.0s' $(seq 64))  example.zip" '' '---')
LAST_JSON='{"version": "v0-ci1", "versionCode": 1}' CL_EXTRA="$CL_SEC" scenario notes-body "" "" ""
check "release with a changelog section: exits 0" [ "$RC" = 0 ]
check "release with a changelog section: the four lines, a blank line, then the section as written" bash -c '[ "$1" = "$2" ]' _ "$(rel_body)" "$(body_head)$(printf '\n\n%s' "$(printf '%s\n' "$CL_SEC" | sed -n '/^### Fork fixes after v0-ci1$/,/^\* example/p')")
sha256 $(printf '0%.0s' $(seq 64))  example.zip"
check "release with a changelog section: the first sha256 line of the body is the published asset's" bash -c '[ "$(printf "%s\n" "$1" | sed -n "/^sha256 /{p;q}")" = "sha256 $(sha256sum "$2" | cut -d" " -f1)  $3" ]' _ "$(rel_body)" "$S/asset.zip" "$ZIP_NAME"
check "release with a changelog section: nothing in it ran" [ ! -e "$W/notes-ran" ]

# ---------- every other refusal of the release step ----------
# before the draft: build outputs that do not hold up, versionCode rules; each stops with its
# own message, makes no draft and leaves no header file

t_desc_link() { rm -f .ci-out/desc && ln -s module.zip .ci-out/desc; }
# the bad zips come from the module's own build() (BAD_BUILD), not from a change after the build step
t_zip_noprop() { python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z: z.writestr("LICENSE", "example\n")' .ci-out/module.zip; }
t_zip_badvc() { python3 -I -c 'import re, sys, zipfile
src = zipfile.ZipFile(sys.argv[1]); items = [(i.filename, src.read(i)) for i in src.infolist()]; src.close()
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n, d in items:
        z.writestr(n, re.sub(rb"(?m)^versionCode=.*$", b"versionCode=7x", d) if n == "module.prop" else d)' .ci-out/module.zip; }
TAMPER=t_desc_link scenario desc-link "" "" ""; refused_early "build desc planted as a link" "/.ci-out/desc is not a regular file"
t_zip_link() { mv .ci-out/module.zip .ci-out/example.zip && ln -s example.zip .ci-out/module.zip; }
t_zip_fifo() { rm .ci-out/module.zip && mkfifo .ci-out/module.zip; }
TAMPER=t_zip_link scenario zip-link "" "" ""; refused_early "zip replaced by a link to the same zip" "/.ci-out/module.zip is not a regular file"
TAMPER=t_zip_fifo scenario zip-fifo "" "" ""; refused_early "zip replaced by a named pipe" "/.ci-out/module.zip is not a regular file"
# the build itself leaves a link as its zip: the build step or the release step refuses it
t_build_link() { mv "$OUT/module.zip" "$WORK/example.zip"; ln -s "$WORK/example.zip" "$OUT/module.zip"; }
STOP_OK=1 BAD_BUILD=t_build_link scenario build-link "" "" ""; refused_early "zip left as a link by the build" "module.zip" died_re

# the release publishes what the build step left: the build user owns src and can exchange the zip or
# desc after the build step, and every copy of their sums below src with them
t_desc_swap() { python3 -I "$W/exchange.py" . desc; }
SUITE="python3 -I '$W/exchange.py' . zip" scenario suite-swap "" "" ""; refused_early "zip exchanged by the test suite" "module\.zip" died_re
check "zip exchanged by the test suite: token in no argv, output or file left behind" token_private
TAMPER=t_desc_swap scenario desc-swap "" "" ""; refused_early "desc exchanged after the build step" "desc" died_re
# what the build step left next to src is gone, or lacks the sum of one file
s_gone() { while IFS= read -r f; do [ -z "$f" ] || rm -rf "./$f"; done < log/new; }
s_without() {
  local h; h=$(sha256sum < "src/.ci-out/$1" | cut -d' ' -f1)
  while IFS= read -r f; do [ -z "$f" ] || find "./$f" -type f -exec sed -i "/$h/d" {} +; done < log/new
}
s_nozip() { s_without module.zip; }
s_nodesc() { s_without desc; }
SUMS=s_gone scenario sums-gone "" "" ""; refused_early "no sums from the build step" "sum|sha256" died_re
SUMS=s_nozip scenario sums-nozip "" "" ""; refused_early "no sum of the zip from the build step" "module\.zip" died_re
SUMS=s_nodesc scenario sums-nodesc "" "" ""; refused_early "no sum of desc from the build step" "desc" died_re
# exchanged while the release step reads them: it stops, or goes on with what the build step left
RUN_PATH=$W/race-read scenario swap-read "" "" ""
swap_harmless() {
  ls -d "$S"/exchanged-* >/dev/null 2>&1 || return 1
  nothing_started || { zip_as_built && [ "$(rel_body)" = "$(body_head)" ]; }
}
check "zip and desc exchanged once the release step has read them: nothing but the build step's is published" swap_harmless
# the steps in a row with nothing changed between them
s_open() { while IFS= read -r f; do [ -z "$f" ] || find "./$f" ! -type l -perm /022; done < log/new > log/open; }
SUMS=s_open SUITE='echo "ok   example"' scenario chain "" "" ""
check "build, test and release in a row: released as built" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ]' _ "$RC" "$(rel_body)" "$(body_head)"
check "build, test and release in a row: nothing the build step left next to src is writable by group or others" sh -c '[ -f "$1" ] && [ ! -s "$1" ]' sh "$S/log/open"
BUILD_TWICE=1 scenario build-twice "" "" ""
check "build step run twice in the same folder: released" [ "$RC" = 0 ]
check "build step run twice in the same folder: published zip is the second one" zip_as_built
scenario no-upstream 'UPSTREAM_URL=""' "" ""
check "module without an upstream (empty desc): released, the body says fork main" bash -c '[ "$1" = 0 ] && grep -qF " ($2)." <<<"$3"' _ "$RC" "fork main" "$(rel_body)"
scenario prebuilt 'prebuilt() { build; echo "example upstream 1.0" > "$OUT/upstream-desc"; }' "" ""
check "module with prebuilt(): released, the body names its source" bash -c '[ "$1" = 0 ] && grep -qF " ($2)." <<<"$3"' _ "$RC" "example upstream 1.0" "$(rel_body)"
# the build user plants a source sha and a merge bundle (what older builds left): the release
# reads no sha from the build and releases the dispatched commit
t_src_planted() {
  u=$("$REAL_GIT" rev-parse "$BASE^^2") &&
    printf '%s\n%s\n' "$u" "$u" > .ci-out/src && "$REAL_GIT" bundle create -q .ci-out/merge.bundle main
}
TAMPER=t_src_planted scenario src-planted "" "" ""
check "planted .ci-out/src and merge.bundle: released" [ "$RC" = 0 ]
check "planted .ci-out/src and merge.bundle: update.json committed on the dispatched commit" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main^ 2>/dev/null)" = "$BASE" ]
check "planted .ci-out/src and merge.bundle: changelog of the dispatched commit" [ "$(origin_show .forgejo/update.json | json_get changelog)" = "$SERVER_URL/$REPOSITORY/raw/commit/$BASE/CHANGELOG.md" ]
BAD_BUILD=t_zip_noprop scenario zip-noprop "" "" ""; refused_early "zip without module.prop" "zip has no module.prop at its root"
BAD_BUILD=t_zip_badvc scenario zip-badvc "" "" ""; refused_early "zip versionCode not a number" "built versionCode '7x' is not a number"
LAST_JSON='{"version": ' scenario lastjson "" "" ""; refused_early "update.json on main not JSON" ".forgejo/update.json on main is not valid JSON"
scenario floor "VERSION_CODE_FLOOR=100000" "" ""; refused_early "versionCode below the floor" "is below the floor 100000"
RUN_PATH=$W/unzip UNZIP_FAULT=test-zip scenario zip-test "" "" ""; refused_early "zip test fails" "zip test failed"
RUN_PATH=$W/unzip UNZIP_FAULT=no-updatejson scenario no-updatejson "" "" ""; refused_early "updateJson missing in the zip" "updateJson not set"
scenario release-exists "" "" release-exists; refused_early "release with the tag exists" "release $TAG exists"
# a <file>.sha256 entry that does not hold its file's hash (the python step stops, no ERROR: line)
t_sidecar() { python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "a") as z:
    z.writestr("example.bin", "example\n"); z.writestr("example.bin.sha256", "0" * 64 + "  example.bin\n")' .ci-out/module.zip; }
BAD_BUILD=t_sidecar scenario sidecar "" "" ""
check "sidecar with a wrong hash: refused" bash -c '[ "$1" != 0 ]' _ "$RC"
check "sidecar with a wrong hash: says why" grep -qF "sidecar example.bin.sha256 does not match example.bin" "$S/out"
check "sidecar with a wrong hash: no draft, nothing published" nothing_started
check "sidecar with a wrong hash: header file removed" tmp_empty
# no token: stops before any forge or git call
S="$W/no-token" OUTLOG="$W/no-token/out"
mkdir -p "$S/log" "$S/tmp"
(cd "$S" && PATH="$W/bin:$PATH" TMPDIR="$S/tmp" MCI_LOG="$S/log" SERVER_URL=http://127.0.0.1:1 REPOSITORY="$REPOSITORY" \
  BASE_SHA=0 RELEASE_TOKEN="" RUN_NUMBER="$RUN_NUMBER" bash "$REPO/.forgejo/module-ci.sh" release "$S") > "$S/out" 2>&1
RC=$?
check "release without a token: refused" bash -c '[ "$1" != 0 ] && grep -q "RELEASE_TOKEN" "$2"' _ "$RC" "$S/out"
check "release without a token: no curl or git call" [ -z "$(ls -A "$S/log")" ]
check "release without a token: no header file" tmp_empty
scenario tag-exists "" "" tag-exists; refused_early "tag exists" "tag $TAG exists"

# after the draft, before publish: the draft is deleted and main does not move
RUN_PATH=$W/unzip UNZIP_FAULT=test-back scenario back-test "" "" ""
check "downloaded asset fails the zip test: says why" died "downloaded asset fails zip test"
check "downloaded asset fails the zip test: draft deleted, nothing published" draft_deleted
check "downloaded asset fails the zip test: main not moved" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]
check "downloaded asset fails the zip test: header file removed" tmp_empty
scenario download-differs "" "" download-differs
check "downloaded asset differs: says why" died "downloaded asset sha256 differs"
check "downloaded asset differs: draft deleted, nothing published" draft_deleted
check "downloaded asset differs: main not moved" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]
check "downloaded asset differs: header file removed" tmp_empty

# after publish: the release stays (it is public), no update.json is committed
scenario tag-elsewhere "" "" tag-elsewhere
check "published tag at another commit: says why" died "published tag $TAG points at $(printf '0%.0s' $(seq 40)), expected $BASE"
check "published tag at another commit: release kept" kept_published
check "published tag at another commit: no update.json commit" not update_committed
check "published tag at another commit: header file removed" tmp_empty
scenario anon-differs "" "" anon-differs
check "anonymous download differs: says why" died "anonymous download of $SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME differs"
check "anonymous download differs: release kept" kept_published
check "anonymous download differs: no update.json commit" not update_committed
check "anonymous download differs: header file removed" tmp_empty
REJECT_PUSH=1 scenario push-refused "" "" ""
check "update.json push refused: says why" died "push of update.json failed"
check "update.json push refused: release kept" kept_published
check "update.json push refused: main not moved" [ "$("$REAL_GIT" --git-dir "$S/origin.git" rev-parse main 2>/dev/null)" = "$BASE" ]
check "update.json push refused: header file removed" tmp_empty
# a commit lands on main between the fetch of main and the push of update.json: the release fetches
# main again and commits update.json on top of it; when main keeps moving it stops after 5 tries
RACE=1 scenario race-once "" "" ""
check "main moved before the update.json push: exits 0" [ "$RC" = 0 ]
check "main moved before the update.json push: update.json names the release" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$VC" ]
check "main moved before the update.json push: committed on top of the other commit, which stays" bash -c '[ "$("$1" --git-dir "$2" log -1 --format=%s main^)" = "example foreign commit 1" ] && [ "$("$1" --git-dir "$2" show main:example-foreign.txt)" = "example foreign 1" ]' _ "$REAL_GIT" "$S/origin.git"
check "main moved before the update.json push: update.json commit message" update_committed
check "main moved before the update.json push: main fetched and pushed again (2 fetches, 2 pushes)" bash -c '[ "$(grep -cx fetch "$1")" = 2 ] && [ "$(grep -cx push "$1")" = 2 ]' _ "$S/log/git-env-auth"
check "main moved before the update.json push: logged" grep -qF "push of update.json refused (try 1 of 5)" "$S/out"
RACE=99 scenario race-always "" "" ""
check "main moves before every update.json push: refused after 5 tries, says why" died "push of update.json failed 5 times: $TAG is published"
check "main moves before every update.json push: 5 pushes" [ "$(grep -cx push "$S/log/git-env-auth")" = 5 ]
check "main moves before every update.json push: release kept" kept_published
check "main moves before every update.json push: main is the other commits' (no update.json commit)" bash -c '[ "$("$1" --git-dir "$2" log -1 --format=%s main)" = "example foreign commit 5" ]' _ "$REAL_GIT" "$S/origin.git"
check "main moves before every update.json push: header file removed" tmp_empty
# origin takes the update.json push but its reply is lost: the redo fetches main, which names the
# release already, and ends there instead of stopping on an empty commit
PUSH_LOST=1 scenario push-lost "" "" ""
check "update.json push applied, its reply lost: exits 0" [ "$RC" = 0 ]
check "update.json push applied, its reply lost: logged" grep -qF "main names $TAG already (an earlier push was applied, its reply lost)" "$S/out"
check "update.json push applied, its reply lost: one update.json commit, on the dispatched commit" bash -c '[ "$("$1" --git-dir "$2" rev-parse main^)" = "$3" ] && [ "$("$1" --git-dir "$2" log -1 --format=%s main)" = "$4" ]' _ "$REAL_GIT" "$S/origin.git" "$BASE" "update.json: $TAG (versionCode $VC)"
check "update.json push applied, its reply lost: update.json names the release" [ "$(origin_show .forgejo/update.json | json_get versionCode)" = "$VC" ]
check "update.json push applied, its reply lost: main fetched again, not pushed again (2 fetches, 1 push)" bash -c '[ "$(grep -cx fetch "$1")" = 2 ] && [ "$(grep -cx push "$1")" = 1 ]' _ "$S/log/git-env-auth"
check "update.json push applied, its reply lost: release kept, header file removed" bash -c 'grep -qx "PATCH $1/releases/1 auth" "$2" && ! grep -q "^DELETE " "$2" && [ -z "$(ls -A "$3")" ]' _ "$A" "$S/calls" "$S/tmp"
# the same on the last of the 5 tries (main moved before each of the first 4 pushes): main is fetched
# once more and names the release, instead of "does not name it"
RACE=4 PUSH_LOST=5 scenario push-lost-last "" "" ""
check "last update.json push applied, its reply lost: exits 0, not refused" bash -c '[ "$1" = 0 ] && ! grep -q "^ERROR: " "$2"' _ "$RC" "$S/out"
check "last update.json push applied, its reply lost: update.json names the release, on top of the 4th other commit" bash -c '[ "$("$1" --git-dir "$2" log -1 --format=%s main^)" = "example foreign commit 4" ] && [ "$("$1" --git-dir "$2" log -1 --format=%s main)" = "$3" ]' _ "$REAL_GIT" "$S/origin.git" "update.json: $TAG (versionCode $VC)"
check "last update.json push applied, its reply lost: 5 pushes, main fetched once more (6 fetches)" bash -c '[ "$(grep -cx push "$1")" = 5 ] && [ "$(grep -cx fetch "$1")" = 6 ]' _ "$S/log/git-env-auth"
# the fetch of main fails in the redo (after the first push was refused): the run stops with an error
# line that says the release is published
RACE=1 FETCH_FAIL=2 scenario fetch-fail "" "" ""
check "fetch of main fails in the update.json redo: says why, names the published release" died "fetch of main failed: $TAG is published, .forgejo/update.json on main may not name it"
check "fetch of main fails in the update.json redo: release kept, no update.json commit" bash -c 'grep -qx "PATCH $1/releases/1 auth" "$2" && ! grep -q "^DELETE " "$2" && [ "$("$3" --git-dir "$4" log -1 --format=%s main)" = "example foreign commit 1" ]' _ "$A" "$S/calls" "$REAL_GIT" "$S/origin.git"
RUN_PATH=$W/nosleep scenario stale-raw "" "" stale-raw
check "update URL keeps the old versionCode: says why" died "$SERVER_URL/$REPOSITORY/raw/branch/main/.forgejo/update.json answers versionCode '0', expected $VC"
check "update URL keeps the old versionCode: asked 5 times" [ "$(grep -c "^GET /$REPOSITORY/raw/branch/main/.forgejo/update.json anon$" "$S/calls")" = 5 ]
check "update URL keeps the old versionCode: release kept" kept_published
check "update URL keeps the old versionCode: update.json committed" update_committed
check "update URL keeps the old versionCode: header file removed" tmp_empty


# release env: an environment entry whose name is no shell identifier stays exported in bash and
# reaches every child; release mode must drop it. Real: the start block cut from module-ci.sh, then a
# child (env) that records its environment.
XW="$W/release-xenv"; rm -rf "$XW"; mkdir -p "$XW"
{ echo 'set -euo pipefail'; sed -n '/^# bash hands environment entries whose names are no shell identifier/,/^fi$/p' "$REPO/.forgejo/module-ci.sh"; echo 'env > "$XENV_OUT"'; } > "$XW/x.sh"
if (cd "$XW" && env 'X-TOKEN=fixture' 'A.B-TOKEN=fixture' XENV_OUT="$XW/env" bash "$XW/x.sh" release) > "$XW/err" 2>&1 && grep -q '^XENV_OUT=' "$XW/env" && ! grep -q -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env"; then
    ok "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do"
else
    bad "release env: an environment entry whose name is no shell identifier (X-TOKEN=..., A.B-TOKEN=...) reaches no child of release mode, the other variables do: $(grep -c -e '^X-TOKEN=' -e '^A\.B-TOKEN=' "$XW/env" 2>/dev/null) in the child, $(tail -n 1 "$XW/err")"
fi

# release step: the Release step's own curl of module-ci.sh runs without any secret of the step in
# its environment; module-ci.sh (bash) still gets them. Real: the step's run block, cut from the
# workflow; stubbed: curl and bash, which record the secret names in their environment.
SW="$W/release-step"; rm -rf "$SW"; mkdir -p "$SW/bin"
awk '/- name: Release/ { r = 1; next }
     r && !on && /^ *run: \|/ { match($0, /^ */); ind = RLENGTH + 2; on = 1; next }
     on && /^ *$/ { print ""; next }
     on { if (match($0, /^ */) && RLENGTH >= ind) { print substr($0, ind + 1); next } exit }' "$REPO/.forgejo/workflows/module-release.yml" > "$SW/step.sh"
for t in curl bash; do
    printf '#!/bin/sh\necho "%s=$(env | grep -oE "^(RELEASE_TOKEN|FORGEJO_TOKEN|GITHUB_TOKEN)=" | tr -d = | sort | tr "\\n" ,)" >> "%s"\n' "$t" "$SW/calls" > "$SW/bin/$t"
    chmod 755 "$SW/bin/$t"
done
: > "$SW/calls"
(cd "$SW" && env PATH="$SW/bin:$PATH" RELEASE_TOKEN="$(printf 'fixture-%s' release_token)" FORGEJO_TOKEN="$(printf 'fixture-%s' forgejo_token)" GITHUB_TOKEN="$(printf 'fixture-%s' github_token)" SERVER_URL=https://forge.invalid REPOSITORY=example/mod BASE_SHA=0 RUN_NUMBER=7 sh step.sh) > "$SW/err" 2>&1
SW_GOT="$(tr '\n' ' ' < "$SW/calls")"
OUTLOG="$SW/err"
check "release step: its curl of module-ci.sh runs without RELEASE_TOKEN, FORGEJO_TOKEN, GITHUB_TOKEN in its environment, module-ci.sh gets them" [ "$SW_GOT" = "curl= bash=FORGEJO_TOKEN,GITHUB_TOKEN,RELEASE_TOKEN, " ]
[ "$SW_GOT" = "curl= bash=FORGEJO_TOKEN,GITHUB_TOKEN,RELEASE_TOKEN, " ] || echo "     got: $SW_GOT $(tail -n 1 "$SW/err")"

# module-ci.sh prop_get under pipefail, cut from the script and run as it runs it: the first value of
# a key with many lines (module.prop in the zip is build-user data), not a SIGPIPE exit (status 141,
# no error line) from a reader that quits after line 1
PGD="$W/pipefail"; mkdir -p "$PGD"
{ printf 'id=x\nversion=v1-first\n'; awk 'BEGIN { for (i = 0; i < 40000; i++) print "version=v0-dup" }'; } > "$PGD/module.prop"
pg_out=$(bash -c 'set -euo pipefail; eval "$(sed -n "/^prop_get() /p" "$1")"; v="$(prop_get version "$2")"; echo "v=$v"' _ "$REPO/.forgejo/module-ci.sh" "$PGD/module.prop" 2>&1); pg_rc=$?
check "release: prop_get of a key on 40000 lines under pipefail: the first value, no SIGPIPE exit" [ "$pg_rc:$pg_out" = "0:v=v1-first" ]

# module-ci.sh notes() and the body lines after it, cut from the script and run in a release clone
# whose update.json names the last release 1.0-ci4: the changelog section headed "... after 1.0-ci4"
# as written (backticks, $, quotes, a versionCode line) after a blank line, not the older section or
# what follows "---"; with no such section the body stays as it was
NTD="$W/notes"
rm -rf "$NTD"; mkdir -p "$NTD"; git init -q "$NTD"
printf '%s\n' '{"version": "1.0-ci4", "versionCode": 5}' > "$NTD/u.json"
printf '%s\n' '# Changelog' '' '### Fork fixes after 1.0-ci3' '' '* an older fix' '' '### Fork fixes after 1.0-ci4' '' \
    '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999' '' '---' '' '## 0.9' '' '* upstream text' > "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_prog='/^notes() {/,/^\[ -z "$NOTES" \] || BODY=/p'
nt_run() { (cd "$NTD" && CHANGELOG_PATH=CL.md UPDATE_JSON_PATH=u.json SRC_SHA="$(git rev-parse HEAD)" BODY="$(printf 'Built by module-release #1.\nversionCode 6')" \
    bash -c 'set -euo pipefail; eval "$(sed -n "$2" "$1")"; printf "%s" "$BODY"' _ "$REPO/.forgejo/module-ci.sh" "$nt_prog" 2>&1); }
nt_got=$(nt_run)
nt_want=$(printf '%s\n' 'Built by module-release #1.' 'versionCode 6' '' '### Fork fixes after 1.0-ci4' '' '* a `ctl.sh` fix for $HOME "quoted"' 'versionCode 9999')
printf '%s\n' '{"version": "1.0-ci5", "versionCode": 6}' > "$NTD/u.json"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_none=$(nt_run)
nt_none_want=$(printf 'Built by module-release #1.\nversionCode 6')
check "release body: the changelog section after the last release, as written, after a blank line; not the older one or what follows ---" [ "$nt_got" = "$nt_want" ]
check "release body: no changelog section after the last release: the body as it was" [ "$nt_none" = "$nt_none_want" ]
# a section that would take over 60000 characters JSON-escaped (a non-ASCII character takes 6) is cut to at
# most that, at a whole character, and keeps its start
python3 -I -c 'import sys; open(sys.argv[1], "w", encoding="utf-8").write("# Changelog\n\n### Fork fixes after 1.0-ci5\n\n* " + "\u00e9" * 20000 + "\n")' "$NTD/CL.md"
(cd "$NTD" && git add -A && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -qm c)
nt_cut=$(nt_run)
check "release body: a changelog section over 60000 characters JSON-escaped is cut to at most that, at a whole character" python3 -I -c 'import json, sys
body = sys.argv[1]; head, sep, notes = body.partition("\n\n")
full = "### Fork fixes after 1.0-ci5\n\n* " + "\u00e9" * 20000
n = len(json.dumps(notes)) - 2
sys.exit(not (sep and 59994 < n <= 60000 and full.startswith(notes)))' "$nt_cut"

exit 0
