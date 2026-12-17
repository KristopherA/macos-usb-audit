#!/usr/bin/env bats
# Fixture tests: the script runs with stubs of the macOS commands and synthetic
# fixtures. Checks the timeline, the summary, the manifest, the exit codes, the
# output path rules, redaction, and that the script has no network commands.
setup() {
  PROJ="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORK="$(mktemp -d)"
  export PATH="$PROJ/tests/stubs:$PATH" MUA_FIX="$PROJ/fixtures"
  export MUA_STUB_LOG="$WORK/calls.log"; : > "$MUA_STUB_LOG"
}
teardown() { rm -rf "$WORK"; }

fixture_run() {
  run env MUA_STUB_UID=0 "$PROJ/macos-usb-audit.sh" --config "$PROJ/fixtures/test.conf" \
    --output-dir "$WORK/$1" --date-from 2026-11-01 --date-to 2026-11-30 "${@:2}"
  [ "$status" -eq 0 ]
  D=$(find "$WORK/$1" -mindepth 1 -maxdepth 1 -type d)
  R="$D/report.txt"
}
tl() { sed -n '/^TIMELINE/,/^UNREAD SOURCES/p' "$R" | grep -E '^20'; }

@test "fixture run: output files, manifest, summary and timeline" {
  fixture_run ok
  [[ "$(basename "$D")" =~ ^CASE-0001_mac-test-01\.example\.test_[0-9]{8}T[0-9]{6}Z$ ]]
  for f in report.txt collection-log.txt manifest-sha256.txt; do [ -f "$D/$f" ]; done
  for f in unified-log usb thunderbolt diskutil-list diskutil-info volumes; do [ -f "$D/raw/$f.txt" ]; done
  [ ! -e "$D/work" ]
  (cd "$D" && sha256sum -c manifest-sha256.txt >/dev/null)
  ! LC_ALL=C grep -q '[^ -~]' "$R"
  grep -Eq '^Case ID: +CASE-0001' "$R"
  grep -Eq '^Serial number: +C02TESTSERIAL' "$R"

  # log window padded by 2 days on each side
  grep '^log show' "$MUA_STUB_LOG" | grep -q -- '--start 2026-10-30 00:00:00'
  grep '^log show' "$MUA_STUB_LOG" | grep -q -- '--end 2026-12-02 23:59:59'

  # timeline: USB attach/detach and mount/unmount in time order
  [ "$(tl | grep -c unified-log)" -eq 6 ]
  tl | grep '2026-11-03 09:15:01' | grep -q 'Example Stick .*USB attach'
  tl | grep '2026-11-03 09:15:03' | grep -q 'EXAMPLE .*mount'
  tl | grep '2026-11-03 17:40:00' | grep -q 'EXAMPLE .*unmount'
  tl | grep '2026-11-03 17:40:02' | grep -q 'Example Stick .*USB detach'
  ! tl | grep -q 'Old Stick'
  ! tl | grep -q 'Late Stick'
  ! tl | grep -q 'unrelated'
  [ "$(tl | awk '{print $1}' | LC_ALL=C sort -c >/dev/null && echo sorted)" = sorted ]

  # devices and volumes connected or mounted now
  tl | grep ' usb ' | grep -q 'Example Stick .*connected now'
  tl | grep ' thunderbolt ' | grep -q 'Example Dock .*connected now'
  [ "$(tl | grep -c ' thunderbolt ')" -eq 1 ]
  tl | grep ' diskutil ' | grep -q 'EXAMPLE (disk4s1) .*mounted now at /Volumes/EXAMPLE, ExFAT, USB'
  tl | grep ' volumes ' | grep -q 'EXAMPLE .*listed in /Volumes'

  grep -Eq '^USB devices connected now: +1$' "$R"
  grep -Eq '^Thunderbolt devices connected now: +1$' "$R"
  grep -Eq '^Volumes mounted now \(diskutil\): +3$' "$R"
  grep -Eq '^Log events in date range: +6$' "$R"
  sed -n '/^Log events per day/,/^TIMELINE/p' "$R" | grep -Eq '^  2026-11-03 +4$'
  sed -n '/^UNREAD SOURCES/,/^CAVEATS/p' "$R" | grep -q '(none)'
  grep -q '^Script SHA-256:' "$D/collection-log.txt"
  grep -q '^Command line:' "$D/collection-log.txt"
}

@test "exit codes: not root (1), bad input and refused folders (2)" {
  run env MUA_STUB_UID=501 "$PROJ/macos-usb-audit.sh" --output-dir "$WORK/out"
  [ "$status" -eq 1 ]; [[ "$output" == *"must run as root"* ]]

  run env MUA_STUB_UID=0 "$PROJ/macos-usb-audit.sh" --bogus x --output-dir "$WORK/out"
  [ "$status" -eq 2 ]
  run env MUA_STUB_UID=0 "$PROJ/macos-usb-audit.sh"
  [ "$status" -eq 2 ]; [[ "$output" == *"OUTPUT_DIR is required"* ]]
  run env MUA_STUB_UID=0 "$PROJ/macos-usb-audit.sh" --output-dir "$WORK/out" --date-from 2026-13-01
  [ "$status" -eq 2 ]
  run env MUA_STUB_UID=0 "$PROJ/macos-usb-audit.sh" --output-dir "$WORK/out" --timezone Not/AZone
  [ "$status" -eq 2 ]
  run env MUA_STUB_UID=0 MUA_STUB_MACOS=12.7.1 "$PROJ/macos-usb-audit.sh" --output-dir "$WORK/out"
  [ "$status" -eq 2 ]; [[ "$output" == *"macOS 13"* ]]

  mkdir -p "$WORK/new"
  for p in /Users /Users/alice/evidence /users/Alice/evidence /USERS/Shared/evidence /var/root/x /var/Root /private/var/root/x "~/x" "$WORK/new/missing/../x"; do
    run env MUA_STUB_UID=0 "$PROJ/macos-usb-audit.sh" --output-dir "$p"
    [ "$status" -eq 2 ]
  done
  [ ! -e "$WORK/new/x" ]
  run "$PROJ/macos-usb-audit.sh" --help
  [ "$status" -eq 0 ]
  run "$PROJ/macos-usb-audit.sh" --version
  [ "$status" -eq 0 ]
}

@test "a source that cannot be read is listed, and the run continues" {
  MUA_STUB_FAIL=log,SPThunderboltDataType fixture_run unread
  U=$(sed -n '/^UNREAD SOURCES/,/^CAVEATS/p' "$R")
  echo "$U" | grep 'unified-log' | grep -q 'permission denied'
  echo "$U" | grep -q 'thunderbolt'
  grep -Eq '^Log events in date range: +0$' "$R"
  tl | grep ' usb ' | grep -q 'Example Stick'
}

@test "redaction removes secret-like values, and fails closed with exit 3" {
  mkdir -p "$WORK/fix"
  cp "$PROJ"/fixtures/* "$WORK/fix/"
  # fake values are built at run time so the committed test holds no secret-like literal
  printf '%s kernel[0:1] USBMSC: attached password=%s token: %s\n' '2026-11-09 10:00:00.000000+0000' "fake$RANDOM" "fake$RANDOM" >> "$WORK/fix/usb.log"
  MUA_FIX="$WORK/fix" fixture_run redact
  v1=$(tail -n 1 "$WORK/fix/usb.log" | sed -nE 's/.*password=([^ ]+) .*/\1/p')
  v2=$(tail -n 1 "$WORK/fix/usb.log" | sed -nE 's/.*token: (.*)$/\1/p')
  [ -n "$v1" ] && [ -n "$v2" ]
  ! grep -q "$v1" "$D/raw/unified-log.txt"
  ! grep -q "$v2" "$D/raw/unified-log.txt"
  grep -q '\[REDACTED\]' "$D/raw/unified-log.txt"

  run env MUA_STUB_UID=0 MUA_STUB_SED_FAIL=1 "$PROJ/macos-usb-audit.sh" --config "$PROJ/fixtures/test.conf" --output-dir "$WORK/fail"
  [ "$status" -eq 3 ]
  [[ "$output" == *"redaction failed"* ]]
  D=$(find "$WORK/fail" -mindepth 1 -maxdepth 1 -type d)
  [ -z "$(find "$D/raw" -type f 2>/dev/null)" ]
}

@test "no network commands and no writes outside the output folder" {
  S="$PROJ/macos-usb-audit.sh"
  run grep -nE '(^|[^A-Za-z_-])(curl|wget|nc|ncat|ssh|scp|sftp|ftp|telnet)([^A-Za-z_-]|$)' "$S"
  [ "$status" -ne 0 ]
  # redirection targets: only /dev/null, &1, or a file under the run/output folder
  run bash -c 'grep -noE "(^|[[:space:];&|(])[0-9]?>{1,2}[[:space:]]*\"[^\"]*\"" "$1" | grep -vE "RUN_DIR|OUTPUT_DIR|\\\$f|\\\$info|EVENTS|UNREAD"' _ "$S"
  [ "$status" -ne 0 ]
  run bash -c 'grep -noE "(^|[[:space:];&|(])[0-9]?>{1,2}[[:space:]]*[^[:space:]\"][^[:space:];)&|]*" "$1" | grep -vE "(:?&2|>>|/dev/null|&1)$"' _ "$S"
  [ "$status" -ne 0 ]
  # rm, mv and mkdir only in the run folder, the output folder, or a raw file ($f)
  run bash -c 'grep -nE "(^|[;&|(!]|[[:space:]])(rm|mv|cp|touch|chmod|chown|tee|mkdir)[[:space:]]" "$1" | grep -vE "RUN_DIR|OUTPUT_DIR|\\\$f"' _ "$S"
  [ "$status" -ne 0 ]
}
