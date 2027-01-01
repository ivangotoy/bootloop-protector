#!/usr/bin/env bash
# KernelSU module release pipeline (this repository's own copy).
#
#   module-ci.sh build <workdir>    no forge token: check that upstream is merged, build the zip
#                                   (the build runs as an unprivileged user)
#   module-ci.sh test <workdir>     no forge token: the built tree's tests/run.sh as the
#                                   build user; a failing suite stops the release
#   module-ci.sh release <workdir>  forge token: version + updateJson into the zip,
#                                   draft -> upload -> download back and verify ->
#                                   publish -> commit update.json
# The release step runs this script and the config as fetched from the dispatched
# commit, never the copies in the build workspace; the test step runs a copy root took at checkout. A failure before publish
# deletes the draft once the forge confirms it is still one (a lost reply to the
# draft request is logged instead). The release builds the dispatched commit as it is: upstream
# commits that are not in it stop the build (merge and review them in main first), so no
# upstream code reaches a release unreviewed.
#
# Per-repo settings: .forgejo/module-ci.conf (sourced shell)
#   UPSTREAM_URL, UPSTREAM_BRANCH   upstream that must be merged into main before a release ("" = none)
#   ZIP_PREFIX                      release zip name prefix
#   VERSION_CODE_FLOOR              lowest versionCode allowed to release
#   VERSION_CODE_OFFSET             added to the built versionCode (default 0)
#   UPDATE_JSON_PATH                update.json path in main (default .forgejo/update.json)
#   SYNC_ROOT_PROP                  fork-owned module.prop in main kept at the released version
#   CHANGELOG_PATH                  changelog file in the tree ("" = none); its section headed
#                                   "... after <last released version>" goes into the release body
#   build()                         runs in the tree, leaves the module zip at "$OUT/module.zip"
#   prebuilt()                      instead of the upstream check + build: puts an upstream release zip at
#                                   "$OUT/module.zip" and a one-line source note in "$OUT/upstream-desc"
#   release_files()                 optional, release step: writes extra fork-only files for the
#                                   update.json commit (in-app update feeds) and lists them in
#                                   RELEASE_FILES; sees VERSION VC TAG ZIP_NAME ZIP_URL ZIP_SHA ZIP_SIZE
#                                   BUILT_VERSION SRC_SHA BODY CHANGELOG_URL UPDATE_URL
set -euo pipefail
# git has no timeout of its own: a fetch/clone/push whose server stops sending fails after
# 60 s below 1 KiB/s instead of holding the runner until the job timeout (values set by the
# caller are kept)
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1024}" GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

# bash hands environment entries whose names are no shell identifier (X-TOKEN=...) to every child
# and cannot unset them: release mode starts once more with those entries removed (names only, never
# values, in argv); MCI_ENV_CLEAN stops a second round
if [ "${1:-}" = release ] && [ -z "${MCI_ENV_CLEAN:-}" ]; then
    MCI_UNSET=()
    while IFS= read -r -d '' e; do
        [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || MCI_UNSET+=("--unset=${e%%=*}")
    done < "/proc/$$/environ"
    [ "${#MCI_UNSET[@]}" -eq 0 ] || exec env "${MCI_UNSET[@]}" MCI_ENV_CLEAN=1 "$BASH" "$0" "$@"
fi
MODE="${1:?mode}"; WORK="$(cd "${2:?workdir}" && pwd)"
: "${SERVER_URL:?}" "${REPOSITORY:?}" "${BASE_SHA:?}"
BUILD_UID=1000
OUT="$WORK/.ci-out"
# sha256 of the build results, from the build step for the release step: next to the work tree, where
# the build user cannot write
SUMS="$WORK.ci-sums"
export GIT_AUTHOR_NAME="Ivan Angelov" GIT_AUTHOR_EMAIL="ivangotoy@gmail.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
# first value of a key; the reader takes all its input (head -n1 would leave sed to die of SIGPIPE
# under pipefail on a key with many lines: status 141, no error line)
prop_get() { sed -n "s/^$1=//p" "$2" | sed -n 1p | tr -d '\r'; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
sedq() { printf '%s' "$1" | sed 's/[\\|&]/\\&/g'; }  # text for the replacement of a s|...|...| command
jget() { python3 -I -c 'import json,sys;d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d[int(k)] if k.isdigit() else d[k]
print(d)' "$1"; }
pack_paths() { (cd "$WORK" && zip -qr9 -X "$OUT/module.zip" "$@" -x '*/.gitkeep'); }
# The runner's file commands ($GITHUB_ENV, $GITHUB_PATH, ...) are files at fixed paths that the
# runner creates mode 0666 before every step and whose lines it then puts into the environment and
# PATH of every later step, the release step with the token among them. The build user must not
# write them: fc_lock takes group and other write off before it starts, fc_check (after its
# processes are killed) fails the step unless each is still the same regular file with the same
# content, so no later step runs. Nothing to do outside the runner (no such variable).
FC_FILES=() FC_IDS=()
fc_id() {
    local t
    t="$(stat -c '%d:%i %F %a %s' -- "$1" 2>/dev/null)" || { echo missing; return 0; }
    case "$t" in *" regular "*) printf '%s %s\n' "$t" "$(sha256sum < "$1" | cut -d' ' -f1)" ;; *) echo "$t" ;; esac
}
fc_lock() {
    local v f s seen
    for v in GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT GITHUB_STATE GITHUB_STEP_SUMMARY \
        FORGEJO_ENV FORGEJO_PATH FORGEJO_OUTPUT FORGEJO_STATE FORGEJO_STEP_SUMMARY; do
        f="${!v:-}"; [ -n "$f" ] || continue
        seen=0; for s in ${FC_FILES[@]+"${FC_FILES[@]}"}; do [ "$s" != "$f" ] || seen=1; done
        [ "$seen" = 0 ] || continue
        [ -f "$f" ] && [ ! -L "$f" ] || die "runner file $v ($f) is not a regular file"
        s="$(stat -c %a -- "$f")"
        chmod go-w -- "$f"
        log "runner file $v: mode $s -> $(stat -c %a -- "$f")"
        FC_FILES+=("$f"); FC_IDS+=("$(fc_id "$f")")
    done
}
fc_check() {
    local i
    for i in ${FC_FILES[@]+"${!FC_FILES[@]}"}; do
        [ "$(fc_id "${FC_FILES[$i]}")" = "${FC_IDS[$i]}" ] \
            || die "runner file ${FC_FILES[$i]} was changed while the build user ran: stopping before any later step"
    done
}
load_conf() {
    UPSTREAM_URL="" UPSTREAM_BRANCH="" ZIP_PREFIX="${REPOSITORY#*/}" VERSION_CODE_FLOOR=0 VERSION_CODE_OFFSET=0
    UPDATE_JSON_PATH=".forgejo/update.json" SYNC_ROOT_PROP="" CHANGELOG_PATH=""
    . "$1"
}

if [ "$MODE" = build-user ]; then
    # unprivileged part of the build step
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    if declare -F prebuilt >/dev/null; then prebuilt; else build; fi
    exit 0
fi

if [ "$MODE" = build ]; then
    cd "$WORK"; load_conf .forgejo/module-ci.conf
    rm -rf "$OUT"; mkdir -p "$OUT"
    git checkout -q -B main "$BASE_SHA"
    printf '.ci-out/\n.ci-home/\n' >> .git/info/exclude
    DESC=""
    if ! declare -F prebuilt >/dev/null && [ -n "$UPSTREAM_URL" ]; then
        # nothing is merged here: upstream code is released only after it was merged (and
        # reviewed) in main
        log "checking $UPSTREAM_URL $UPSTREAM_BRANCH"
        git fetch -q "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
        UP_SHA="$(git rev-parse FETCH_HEAD)"
        git merge-base --is-ancestor "$UP_SHA" HEAD \
            || die "upstream has new commits: merge and review them in main first ($UPSTREAM_BRANCH ${UP_SHA:0:12})"
        UP_NAME="${UPSTREAM_URL#https://github.com/}"; UP_NAME="${UP_NAME%.git}"
        DESC="$UP_NAME@$UPSTREAM_BRANCH ${UP_SHA:0:12}"
    fi
    mkdir -p "$WORK/.ci-home"
    chown -R "$BUILD_UID:$BUILD_UID" "$WORK" "$OUT"
    fc_lock
    log "building $BASE_SHA as uid $BUILD_UID"
    # The build user gets exactly the variables below. The signing secrets go by environment only,
    # never as argv (an `env -i NAME=value` argv is readable in /proc by other local users): take
    # the export off every other variable (not unset: the caller may export a name this script uses,
    # such as WORK, OUT or BUILD_UID), export these with the builtin, and let env(1) drop by name
    # whatever bash cannot un-export (names that are not identifiers, exported functions).
    (   keep=" PATH JAVA_HOME JAVA_HOME_21 JAVA_HOME_26 SIGN_KEYSTORE_B64 SIGN_KEY_ALIAS SIGN_STORE_PASSWORD SIGN_KEY_PASSWORD SERVER_URL REPOSITORY BASE_SHA GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME "
        drop=()
        for v in $(compgen -e); do
            case "$keep" in *" $v "*) ;; *) export -n "$v" 2>/dev/null || drop+=(-u "$v") ;; esac
        done
        while IFS= read -r -d '' e; do
            [[ "${e%%=*}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || drop+=(-u "${e%%=*}")
        done < "/proc/$BASHPID/environ"
        export PATH GIT_HTTP_LOW_SPEED_LIMIT GIT_HTTP_LOW_SPEED_TIME HOME="$WORK/.ci-home" LANG=C.UTF-8 GRADLE_USER_HOME=/ci/gradle \
            JAVA_HOME="${JAVA_HOME:-}" JAVA_HOME_21="${JAVA_HOME_21:-}" JAVA_HOME_26="${JAVA_HOME_26:-}" \
            ANDROID_HOME=/opt/android-sdk ANDROID_SDK_ROOT=/opt/android-sdk \
            SIGN_KEYSTORE_B64="${SIGN_KEYSTORE_B64:-}" SIGN_KEY_ALIAS="${SIGN_KEY_ALIAS:-}" \
            SIGN_STORE_PASSWORD="${SIGN_STORE_PASSWORD:-}" SIGN_KEY_PASSWORD="${SIGN_KEY_PASSWORD:-}" \
            SERVER_URL="$SERVER_URL" REPOSITORY="$REPOSITORY" BASE_SHA="$BASE_SHA" OUT="$OUT"
        exec env ${drop[@]+"${drop[@]}"} setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups \
            bash "$WORK/.forgejo/module-ci.sh" build-user "$WORK"
    ) || build_rc=$?
    # nothing the build user started outlives the build, whether it failed or not
    # With the "--": the kill of procps-ng 4.0.4 (Ubuntu) refuses "-9 -1". A failure stops the step below
    kill_rc=0
    setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?
    fc_check
    [ "${build_rc:-0}" = 0 ] || die "build failed"
    [ "$kill_rc" = 0 ] || die "cannot end the processes of the build user (exit $kill_rc): the next step would run beside them"
    # $OUT belongs to the build user: root follows no link in it (a planted link would make
    # root read or overwrite any file) and reads only a file with a single name
    [ -d "$OUT" ] && [ ! -L "$OUT" ] || die "$OUT is not a directory"
    [ -f "$OUT/module.zip" ] && [ ! -L "$OUT/module.zip" ] || die "build left no regular file $OUT/module.zip"
    if [ -e "$OUT/upstream-desc" ] || [ -L "$OUT/upstream-desc" ]; then
        [ -f "$OUT/upstream-desc" ] && [ ! -L "$OUT/upstream-desc" ] && [ "$(stat -c %h "$OUT/upstream-desc")" = 1 ] \
            || die "$OUT/upstream-desc is not a regular file"
        DESC="$(head -n1 "$OUT/upstream-desc")"
    fi
    rm -f "$OUT/desc"
    printf '%s\n' "$DESC" > "$OUT/desc"
    # by hand the folder may not be writable: the build is good all the same, a release then stops
    (umask 077; cd "$OUT" && sha256sum module.zip desc > "$SUMS") || log "cannot write $SUMS: no release from this build"
    log "build done"
    exit 0
fi

if [ "$MODE" = test ]; then
    # the tree the build step checked out and built, run by the build user with a fresh HOME and
    # TMPDIR outside the tree (the suite copies the tree); bash runs the module scripts, as the
    # image's sh may be dash, which cannot. The suite needs no network: forge and git remotes
    # are local fakes
    [ -f "$WORK/tests/run.sh" ] || die "no tests/run.sh in $WORK"
    TEST_TMP="$(mktemp -d)"
    chown "$BUILD_UID:$BUILD_UID" "$TEST_TMP"
    fc_lock
    log "testing $WORK as uid $BUILD_UID"
    ( cd "$WORK" && exec env -i PATH="$PATH" HOME="$TEST_TMP" TMPDIR="$TEST_TMP" LANG=C.UTF-8 BP_TEST_SH=bash \
        setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups sh tests/run.sh ) || test_rc=$?
    kill_rc=0
    setpriv --reuid="$BUILD_UID" --regid="$BUILD_UID" --clear-groups kill -9 -- -1 || kill_rc=$?
    rm -rf "$TEST_TMP"
    fc_check
    [ "${test_rc:-0}" = 0 ] || die "tests failed"
    [ "$kill_rc" = 0 ] || die "cannot end the processes of the build user (exit $kill_rc): the next step would run beside them"
    log "tests passed"
    exit 0
fi

[ "$MODE" = release ] || die "unknown mode $MODE"
: "${RELEASE_TOKEN:?}" "${RUN_NUMBER:?}"
# the token stays a shell variable: no child process (curl, git, python3, unzip) gets it in its
# environment
# nor does the forge's automatic token (FORGEJO_TOKEN, GITHUB_TOKEN, in every step's environment),
# which is not used here at all: every *TOKEN* variable loses its export
for v in $(compgen -e); do case "$v" in *TOKEN*) export -n "$v" ;; esac; done
API="$SERVER_URL/api/v1/repos/$REPOSITORY"
# The token never goes into argv: curl reads the header from a 0600 file that is removed
# on exit, git gets it through GIT_CONFIG_* environment variables
AUTH_DIR="$(mktemp -d)"
trap 'rm -rf "$AUTH_DIR"' EXIT
AUTH_H="$AUTH_DIR/header"
(umask 077; printf 'Authorization: token %s\n' "$RELEASE_TOKEN" > "$AUTH_H")
auth() { printf 'Authorization: token %s' "$RELEASE_TOKEN"; }
# Only reads are retried: a retried POST/PATCH/DELETE can repeat a change the forge made
api() {
    local m="$1" p="$2" r=""; shift 2
    case "$m" in GET|HEAD) r="--retry 3" ;; esac
    curl -sS --connect-timeout 30 --max-time 600 --fail-with-body $r -X "$m" -H "@$AUTH_H" "$@" "$API$p"
}
http_code() { curl -sS --connect-timeout 30 --max-time 600 -o /dev/null -w '%{http_code}' -H "@$AUTH_H" "$API$1"; }
git_auth() {
    (n="${GIT_CONFIG_COUNT:-0}"
     export GIT_CONFIG_COUNT=$((n + 1)) "GIT_CONFIG_KEY_$n=http.extraHeader" "GIT_CONFIG_VALUE_$n=$(auth)"
     git "$@")
}

REL="$(pwd)/rel"
rm -rf "$REL"; mkdir -p "$REL"
git_auth clone -q --branch main "$SERVER_URL/$REPOSITORY.git" "$REL/repo"
cd "$REL/repo"
git cat-file -e "$BASE_SHA^{commit}" && git merge-base --is-ancestor "$BASE_SHA" HEAD || die "base $BASE_SHA not in main"
git show "$BASE_SHA:.forgejo/module-ci.conf" > "$REL/module-ci.conf"
load_conf "$REL/module-ci.conf"

# build results are data owned by the build user: regular files only, checked before use.
# The release is of the dispatched commit itself (the build merges nothing): no sha is read
# from the build
regular() { [ -f "$1" ] && [ ! -L "$1" ] || die "$1 is not a regular file"; }
regular "$OUT/desc"; regular "$OUT/module.zip"
# the test step ran as their owner since: go on with copies, and only as the build step left them
for f in module.zip desc; do
    cp "$OUT/$f" "$REL/$f"
    grep -qxF "$(sha "$REL/$f")  $f" "$SUMS" || die "$OUT/$f does not have the sha256 the build step wrote to $SUMS"
done
SRC_SHA="$BASE_SHA"
# sed reads to the end: a reader that exits after the first line (head -n1) can kill the writer with
# SIGPIPE, and pipefail would stop the release on it
DESC="$(head -c 200 "$REL/desc" | sed -n 1p | tr -cd '[:print:]')"

# version and updateJson inside the zip
unzip -p "$REL/module.zip" module.prop > "$REL/built.prop" || die "zip has no module.prop at its root"
BUILT_VERSION="$(prop_get version "$REL/built.prop")"
BUILT_VC="$(prop_get versionCode "$REL/built.prop")"
case "$BUILT_VC" in ''|*[!0-9]*) die "built versionCode '$BUILT_VC' is not a number" ;; esac
VERSION="$(printf '%s' "$BUILT_VERSION" | sed -E 's/-(fork|ci)[0-9]+$//')-ci$RUN_NUMBER"
VC=$((BUILT_VC + VERSION_CODE_OFFSET))
# never at or below the fork's last published release (update.json on main as cloned above,
# which holds the dispatched commit: a run dispatched at the same commit may have released
# since), so a new release is offered as an update without raising the offset by hand
LAST_VC=0
if git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null; then
    LAST_VC="$(git show "HEAD:$UPDATE_JSON_PATH" | python3 -I -c 'import json, sys
v = json.load(sys.stdin).get("versionCode")
print(v if type(v) is int and v >= 0 else "")')" || die "$UPDATE_JSON_PATH on main is not valid JSON"
    case "$LAST_VC" in ''|*[!0-9]*) die "versionCode in $UPDATE_JSON_PATH on main is not a number" ;; esac
    # an older run started again must not go out as an update to a newer release: the dispatched commit
    # holds the last release's. A tag that is unknown or not in main (first merge-base fails) stops nothing
    LAST_VERSION="$(git show "HEAD:$UPDATE_JSON_PATH" | python3 -I -c 'import json, sys
v = json.load(sys.stdin).get("version")
print(v if isinstance(v, str) else "")')"
    if git merge-base --is-ancestor "refs/tags/$LAST_VERSION" HEAD 2>/dev/null; then
        git merge-base --is-ancestor "refs/tags/$LAST_VERSION" "$SRC_SHA" \
            || die "$SRC_SHA does not contain the last release $LAST_VERSION: it would go out as an update to it"
    fi
fi
[ "$VC" -gt "$LAST_VC" ] || VC=$((LAST_VC + 1))
[ "$VC" -ge "$VERSION_CODE_FLOOR" ] || die "versionCode $VC is below the floor $VERSION_CODE_FLOOR"
TAG="$(printf '%s' "$VERSION" | sed -E 's/[^A-Za-z0-9._-]+/-/g; s/-+/-/g; s/^-//; s/-$//')"
case "$TAG" in v*) ;; *) TAG="v$TAG" ;; esac
ZIP_NAME="$ZIP_PREFIX-$TAG.zip"
UPDATE_URL="$SERVER_URL/$REPOSITORY/raw/branch/main/$UPDATE_JSON_PATH"
ZIP_URL="$SERVER_URL/$REPOSITORY/releases/download/$TAG/$ZIP_NAME"
CHANGELOG_URL=""
if [ -n "$CHANGELOG_PATH" ] && git cat-file -e "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null; then
    CHANGELOG_URL="$SERVER_URL/$REPOSITORY/raw/commit/$SRC_SHA/$CHANGELOG_PATH"
fi
log "version $VERSION versionCode $VC tag $TAG"

python3 -I - "$REL/module.zip" "$REL/$ZIP_NAME" "$VERSION" "$VC" "$UPDATE_URL" <<'PY'
import hashlib, sys, zipfile
src, dst, version, vc, url = sys.argv[1:]
zin = zipfile.ZipFile(src)
lines, seen = [], set()
for line in zin.read("module.prop").decode().splitlines():
    k = line.split("=", 1)[0]
    if k in ("version", "versionCode", "updateJson"):
        if k in seen:
            continue
        seen.add(k)
        line = f"{k}=" + {"version": version, "versionCode": vc, "updateJson": url}[k]
    lines.append(line)
for k, v in (("version", version), ("versionCode", vc), ("updateJson", url)):
    if k not in seen:
        lines.append(f"{k}={v}")
prop = ("\n".join(lines) + "\n").encode()
# install-time checks that pin module.prop (module.prop.sha256, verify scripts listing
# its sha256) are updated by replacing the old hash wherever an entry holds it
old_h = hashlib.sha256(zin.read("module.prop")).hexdigest().encode()
new_h = hashlib.sha256(prop).hexdigest().encode()
with zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = zin.read(info)
        if info.filename == "module.prop":
            data = prop
        elif old_h in data:
            data = data.replace(old_h, new_h)
            print(f"==> module.prop hash updated in {info.filename}", file=sys.stderr)
        zi = zipfile.ZipInfo(info.filename, info.date_time)
        zi.compress_type, zi.external_attr, zi.create_system = info.compress_type, info.external_attr, info.create_system
        zout.writestr(zi, data, compresslevel=9 if info.compress_type == zipfile.ZIP_DEFLATED else None)
# every <file>.sha256 entry must hold the hash of <file>
z = zipfile.ZipFile(dst)
names = set(z.namelist())
for n in names:
    if n != "module.prop" and old_h != new_h and old_h in z.read(n):
        sys.exit(f"{n} still holds the old module.prop hash")
for n in names:
    if n.endswith(".sha256") and n[:-7] in names:
        want = z.read(n).decode().split()[0].strip()
        got = hashlib.sha256(z.read(n[:-7])).hexdigest()
        if want != got:
            sys.exit(f"sidecar {n} does not match {n[:-7]}")
PY
ZIP="$REL/$ZIP_NAME"
unzip -tq "$ZIP" >/dev/null || die "zip test failed"
[ "$(unzip -p "$ZIP" module.prop | prop_get updateJson /dev/stdin)" = "$UPDATE_URL" ] || die "updateJson not set"
ZIP_SHA="$(sha "$ZIP")"
log "zip $ZIP_NAME sha256 $ZIP_SHA"

RELEASE_ID="" PUBLISHED=0 DRAFT_REQUESTED=0
cleanup() {
    rc=$?
    if [ "$rc" -ne 0 ] && [ -z "$RELEASE_ID" ] && [ "$DRAFT_REQUESTED" = 1 ]; then
        # a rejected request, or one the forge applied with its reply lost: no id to delete by
        log "failure: the draft request for $TAG failed or its reply was lost; the forge may hold that draft: check it by hand"
    fi
    if [ "$rc" -ne 0 ] && [ -n "$RELEASE_ID" ] && [ "$PUBLISHED" != 1 ]; then
        # a publish PATCH whose reply was lost may still have been applied: delete only a confirmed draft
        draft="$(api GET "/releases/$RELEASE_ID" | jget draft || true)"
        if [ "$draft" = True ]; then
            log "failure before publish: deleting draft release $RELEASE_ID"
            api DELETE "/releases/$RELEASE_ID" >/dev/null || true
        else
            log "failure: release $RELEASE_ID not deleted (draft state '${draft:-unreadable}'): check it by hand"
        fi
    fi
    rm -rf "$AUTH_DIR"
    exit "$rc"
}
trap cleanup EXIT

# draft release, upload, download back, verify
[ "$(http_code "/releases/tags/$TAG")" = 404 ] || die "release $TAG exists (or the check failed)"
[ "$(http_code "/tags/$TAG")" = 404 ] || die "tag $TAG exists (or the check failed)"
BODY="$(printf 'Built by module-release #%s from %s (%s).\nversionCode %s\nsha256 %s  %s\nupdateJson %s' \
    "$RUN_NUMBER" "${SRC_SHA:0:12}" "${DESC:-fork main}" "$VC" "$ZIP_SHA" "$ZIP_NAME" "$UPDATE_URL")"
# notes - the section of CHANGELOG_PATH at SRC_SHA headed "... after <V>", V the version
# main's UPDATE_JSON_PATH names (the last release), up to the next heading or "---", cut
# (at a whole character) where it would take more than 60000 characters JSON-escaped:
# the body goes to python3 and, escaped in the request, to curl as one argument each, and
# Linux refuses one over 128 KiB (a non-ASCII character is 6 escaped, 3 UTF-8 bytes);
# nothing when there is no such section or it cannot be read
notes() {
    local prev
    [ -n "$CHANGELOG_PATH" ] || return 0
    # no update.json on main yet (the first release): no last release, and python3 gets no empty input
    git cat-file -e "HEAD:$UPDATE_JSON_PATH" 2>/dev/null || return 0
    prev="$(git show "HEAD:$UPDATE_JSON_PATH" 2>/dev/null | python3 -I -c 'import json,sys
d=json.load(sys.stdin); v=d.get("version") if isinstance(d,dict) else None
print(v if isinstance(v,str) else "")')" || return 0
    [ -n "$prev" ] || return 0
    git show "$SRC_SHA:$CHANGELOG_PATH" 2>/dev/null | python3 -I -c 'import json,re,sys
want=re.compile(r"#{2,6} .* after "+re.escape(sys.argv[1])+r"[ \t]*")
out=None
for line in sys.stdin.read().splitlines():
    if out is None:
        if want.fullmatch(line): out=[line]
    elif re.match(r"#{1,6} |---[ \t]*$", line): break
    else: out.append(line)
if out:
    s="\n".join(out).strip(); n=0
    for i,c in enumerate(s):
        n+=len(json.dumps(c))-2
        if n>60000: s=s[:i]; break
    print(s)' "$prev"
}
# this release's changelog section after a blank line (the release body's versionCode line is the
# one above it; the last versionCode is read from UPDATE_JSON_PATH, not from release bodies)
NOTES="$(notes)" || NOTES=""
[ -z "$NOTES" ] || BODY="$BODY"$'\n\n'"$NOTES"
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"tag_name":sys.argv[1],"target_commitish":"main","name":sys.argv[2],"body":sys.argv[3],"draft":True}))' "$TAG" "$ZIP_PREFIX $VERSION" "$BODY")"
DRAFT_REQUESTED=1
RELEASE_ID="$(api POST /releases -H 'Content-Type: application/json' -d "$REQ" | jget id)"
log "draft release $RELEASE_ID, uploading $ZIP_NAME"
ASSET_ID="$(api POST "/releases/$RELEASE_ID/assets?name=$ZIP_NAME" -F "attachment=@$ZIP" | jget id)"
ASSET_URL="$(api GET "/releases/$RELEASE_ID/assets/$ASSET_ID" | jget browser_download_url)"
log "downloading back $ASSET_URL"
curl -sSL --connect-timeout 30 --max-time 600 --fail-with-body -H "@$AUTH_H" -o "$REL/back.zip" "$ASSET_URL"
[ "$(sha "$REL/back.zip")" = "$ZIP_SHA" ] || die "downloaded asset sha256 differs"
unzip -tq "$REL/back.zip" >/dev/null || die "downloaded asset fails zip test"

# publish at the built commit
REQ="$(python3 -I -c 'import json,sys;print(json.dumps({"draft":False,"target_commitish":sys.argv[1]}))' "$SRC_SHA")"
api PATCH "/releases/$RELEASE_ID" -H 'Content-Type: application/json' -d "$REQ" >/dev/null
PUBLISHED=1
TAG_SHA="$(api GET "/tags/$TAG" | jget commit.sha)"
[ "$TAG_SHA" = "$SRC_SHA" ] || die "published tag $TAG points at $TAG_SHA, expected $SRC_SHA"
for i in 1 2 3 4 5; do curl -fsSL --connect-timeout 30 --max-time 600 -o "$REL/anon.zip" "$ZIP_URL" && break; sleep 5; done
[ "$(sha "$REL/anon.zip")" = "$ZIP_SHA" ] || die "anonymous download of $ZIP_URL differs"
log "published $TAG"

# update.json (and the fork-owned module.prop) in main. A commit that lands on main between the
# fetch and the push makes the push fail (not a fast-forward) after the release is public: fetch
# main again and redo the commit on top of it, a bounded number of times. A push whose reply was
# lost may have been applied: main fetched again then names the release already (also after the
# last push, which gets one more fetch for that)
UPDATE_TRIES=5
pushed=0
for try in $(seq 1 $((UPDATE_TRIES + 1))); do
    git_auth fetch -q origin main || die "fetch of main failed: $TAG is published, $UPDATE_JSON_PATH on main may not name it"
    git checkout -q -B main FETCH_HEAD
    mkdir -p "$(dirname "$UPDATE_JSON_PATH")"
    python3 -I - "$UPDATE_JSON_PATH" "$VERSION" "$VC" "$ZIP_URL" "$CHANGELOG_URL" <<'PY'
import json, sys
path, version, vc, zip_url, changelog = sys.argv[1:]
with open(path, "w") as f:
    f.write(json.dumps({"version": version, "versionCode": int(vc), "zipUrl": zip_url, "changelog": changelog}, indent=2) + "\n")
PY
    git add -- "$UPDATE_JSON_PATH"
    if declare -F release_files >/dev/null; then
        RELEASE_FILES="" ZIP_SIZE="$(stat -c %s "$ZIP")"
        release_files
        for f in $RELEASE_FILES; do git add -- "$f"; done
    fi
    if [ -n "$SYNC_ROOT_PROP" ]; then
        sed -i -E "s|^version=.*|version=$(sedq "$VERSION")|; s|^versionCode=.*|versionCode=$VC|; s|^updateJson=.*|updateJson=$(sedq "$UPDATE_URL")|" "$SYNC_ROOT_PROP"
        git add -- "$SYNC_ROOT_PROP"
    fi
    # nothing to commit: update.json on main is right
    if git diff --cached --quiet; then
        log "main names $TAG already (an earlier push was applied, its reply lost)"
        pushed=1; break
    fi
    [ "$try" -le "$UPDATE_TRIES" ] || break
    git commit -q -m "update.json: $VERSION (versionCode $VC)"
    if git_auth push -q origin HEAD:refs/heads/main; then pushed=1; break; fi
    log "push of update.json refused (try $try of $UPDATE_TRIES): main may have moved, fetching it again"
done
[ "$pushed" = 1 ] || die "push of update.json failed $UPDATE_TRIES times: $TAG is published, $UPDATE_JSON_PATH on main does not name it"
got=""
for i in 1 2 3 4 5; do
    got="$(curl -fsS --connect-timeout 30 --max-time 600 "$UPDATE_URL" | jget versionCode || true)"
    [ "$got" = "$VC" ] && break; sleep 5
done
[ "$got" = "$VC" ] || die "$UPDATE_URL answers versionCode '$got', expected $VC"
log "done: $UPDATE_URL -> $TAG"
