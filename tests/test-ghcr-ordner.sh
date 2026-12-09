#!/usr/bin/env bash
# Test der GHCR-Anmeldung in eigenem Ordner (deploy-hetzner.yml, Schritte "GHCR-Ordnername", "GHCR-Anmeldung in eigenem Ordner",
# "GHCR-Anmeldung aufräumen (Server)" und "(Runner)"). Die Skripte werden aus der YAML gezogen und lokal gegen ein
# temporäres Verzeichnis ausgeführt, mit Attrappen für ssh und flock (läuft auf macOS und Linux). Es gibt keinen echten
# ssh-, docker- oder flock-Aufruf, keine Geheimnisse, der Grundpfad /run/ghcr-deploy ist per tests/extract-step.rb umgebogen.
#
# Prüft: Ordnername, Anmeldeschritt (Token nur in stdin, fester Hostschlüssel, Eingaben geprüft), Aufräumskript (fremder Ordner
# bleibt, eigener geht, Sperrdatei wird nie angelegt, gemeinsamer Endzeitpunkt, ungültige Namen löschen nichts), statische
# Eigenschaften (Token in keinem envs, if: always(), Fristen). Danach Mutantenprobe: jeder Mutant des Aufräum- und
# Anmeldeskripts muss die Prüfungen rot machen.
#
# Aufruf: tests/test-ghcr-ordner.sh [workflow.yml]   (Standard: .github/workflows/deploy-hetzner.yml)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF="${1:-$HERE/../.github/workflows/deploy-hetzner.yml}"
EXTRACT="$HERE/extract-step.rb"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ghcr-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FEHLT $1"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (erwartet '$2', erhalten '$3')"; fi; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
cnt() { local n; n=$(grep -c "$@" 2>/dev/null); echo "${n:-0}"; } # Trefferzahl, 0 auch bei fehlender Datei
zeilen() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

BIN="$WORK/bin"; mkdir -p "$BIN"
REAL_DATE="$(command -v date)"
# flock-Attrappe: protokolliert den Aufruf und legt die Sperrdatei an, wenn sie fehlt (wie das echte flock(1) mit O_CREAT);
# FAKE_FLOCK_SLEEP verzögert, FAKE_FLOCK_RC ist der Rückgabewert (1 = Frist abgelaufen).
# `flock -n` (ohne Warten) liefert FAKE_FLOCK_N_RC.
cat > "$BIN/flock" <<'FAKE'
#!/bin/bash
echo "flock $*" >> "$FLOCK_LOG"
f="${*: -2:1}"
[ -e "$f" ] || : >> "$f"
if [ "$1" = "-n" ]; then exit "${FAKE_FLOCK_N_RC:-0}"; fi
[ -n "${FAKE_FLOCK_SLEEP:-}" ] && sleep "$FAKE_FLOCK_SLEEP"
exit "${FAKE_FLOCK_RC:-0}"
FAKE
# date-Attrappe: mit FAKE_DATE_SEQ="t1 t2 ..." liefert `date +%s` der Reihe nach diese Zeiten (der letzte Wert wiederholt sich),
# sonst das echte date (REAL_DATE).
cat > "$BIN/date" <<'FAKE'
#!/bin/bash
if [ -n "${FAKE_DATE_SEQ:-}" ] && [ "${1:-}" = "+%s" ]; then
  n=$(cat "$FLOCK_LOG.date" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FLOCK_LOG.date"
  read -r -a zeiten <<< "$FAKE_DATE_SEQ"
  [ "$n" -gt "${#zeiten[@]}" ] && n=${#zeiten[@]}
  echo "${zeiten[$((n - 1))]}"; exit 0
fi
exec "$REAL_DATE" "$@"
FAKE
# ssh-Attrappe: protokolliert Argumente, Umgebung und stdin
cat > "$BIN/ssh" <<'FAKE'
#!/bin/bash
{ printf 'ARGS:'; printf ' [%s]' "$@"; echo; } >> "$SSH_LOG"
cat > "$SSH_LOG.stdin"
env > "$SSH_LOG.env"
for a in "$@"; do case "$a" in UserKnownHostsFile=*) cp "${a#UserKnownHostsFile=}" "$SSH_LOG.known_hosts" ;; esac; done
[ -n "${FAKE_SSH_ERR:-}" ] && printf '%s\n' "$FAKE_SSH_ERR" >&2
exit "${FAKE_SSH_RC:-0}"
FAKE
chmod +x "$BIN"/*

# ── 1. Ordnername (detect-changes) ───────────────────────────────────────────
echo "== Ordnername: Repo klein, Sonderzeichen zu -, höchstens 40 Zeichen, run_id und Zufall"
"$EXTRACT" "$WF" detect-changes "GHCR-Ordnername" > "$WORK/name.sh" || fail "Namensschritt nicht extrahierbar"
name_for() { # repo -> Name (Ausgabe des Schritts)
  : > "$WORK/gh-output"
  GITHUB_REPOSITORY="$1" GITHUB_RUN_ID=987654321 GITHUB_OUTPUT="$WORK/gh-output" bash -eo pipefail "$WORK/name.sh" > /dev/null 2>&1
  sed -n 's/^name=//p' "$WORK/gh-output"
}
N1=$(name_for 'NickHeymann/Kathrin_Coaching.Tall')
case "$N1" in kathrin-coaching-tall-987654321-*) ok "Kathrin_Coaching.Tall wird kathrin-coaching-tall-<run_id>-<zufall>" ;; *) fail "Name falsch: '$N1'" ;; esac
LANG60=$(printf 'a%.0s' $(seq 1 60))
N2=$(name_for "NickHeymann/$LANG60")
[[ "$N2" =~ ^a{40}-987654321-[0-9a-f]{12}$ ]] && ok "langer Repo-Name auf 40 Zeichen gekürzt" || fail "langer Name falsch: '$N2'"
N3=$(name_for 'NickHeymann/-abc')
[[ "$N3" =~ ^abc-987654321-[0-9a-f]{12}$ ]] && ok "führender Bindestrich entfernt" || fail "Name mit führendem Bindestrich: '$N3'"
N4=$(name_for 'NickHeymann/...')
[[ "$N4" =~ ^repo-987654321-[0-9a-f]{12}$ ]] && ok "leerer Rest wird repo" || fail "Name ohne Zeichen: '$N4'"
N5=$(name_for 'NickHeymann/Kathrin_Coaching.Tall')
[ "$N1" != "$N5" ] && ok "zwei Aufrufe ergeben verschiedene Namen (Zufall)" || fail "gleicher Name bei zwei Aufrufen"
for n in "$N1" "$N2" "$N3" "$N4"; do
  [[ "$n-a1" =~ ^[a-z0-9][a-z0-9-]{0,39}-[0-9]+-[0-9a-f]{12}-a[0-9]+$ ]] || fail "Name mit Versuch passt nicht zum Muster der Schritte: '$n-a1'"
done
ok "Namen mit -a<Versuch> passen zum Muster der Anmelde-, Deploy- und Aufräumschritte"

# ── 2. Anmeldeschritt ────────────────────────────────────────────────────────
echo "== Anmeldeschritt: Token nur in stdin, fester Hostschlüssel, Eingaben geprüft"
export GHCR_BASIS_TEST="$WORK/ghcr"
LOGIN_DC="$GHCR_BASIS_TEST/test-1-abcdef012345-a1"
TOKEN='ghs_TESTTOKEN0123456789'
"$EXTRACT" "$WF" full-deploy "GHCR-Anmeldung in eigenem Ordner" > "$WORK/login.sh" || fail "Anmeldeschritt nicht extrahierbar"

run_login() { # Namen=Wert... -> Exit-Code; Ausgabe in $WORK/login.out
  rm -rf "$WORK/rt" "$WORK/ssh.log" "$WORK/ssh.log.stdin" "$WORK/ssh.log.env" "$WORK/ssh.log.known_hosts"; mkdir -p "$WORK/rt"
  env PATH="$BIN:$PATH" SSH_LOG="$WORK/ssh.log" RUNNER_TEMP="$WORK/rt" GHCR_TOKEN="$TOKEN" GHCR_USER=nick-test GHCR_KEY='KEYINHALT' \
    GHCR_HOST=46.224.6.69 GHCR_DC="$LOGIN_DC" "$@" bash -eo pipefail "${LOGIN_SH:-$WORK/login.sh}" > "$WORK/login.out" 2>&1
}
login_suite() {
  run_login; RC=$?
  expect "Gutfall: Exit 0" "0" "$RC"
  expect "ssh genau einmal aufgerufen" "1" "$(cnt '^ARGS:' "$WORK/ssh.log")"
  expect "Token steht nur in stdin" "$TOKEN" "$(cat "$WORK/ssh.log.stdin" 2>/dev/null)"
  expect "Token nicht in den Argumenten" "0" "$(cnt "$TOKEN" "$WORK/ssh.log")"
  expect "Token nicht in der Umgebung des ssh-Kindes" "0" "$(cnt "$TOKEN" "$WORK/ssh.log.env")"
  expect "Token nicht im Log des Schritts" "0" "$(cnt "$TOKEN" "$WORK/login.out")"
  grep -q '\[StrictHostKeyChecking=yes\]' "$WORK/ssh.log" 2>/dev/null && ok "StrictHostKeyChecking=yes" || fail "StrictHostKeyChecking=yes fehlt"
  grep -q '\[BatchMode=yes\]' "$WORK/ssh.log" 2>/dev/null && ok "BatchMode=yes" || fail "BatchMode=yes fehlt"
  grep -q '\[root@46.224.6.69\]' "$WORK/ssh.log" 2>/dev/null && ok "Ziel root@46.224.6.69" || fail "Ziel falsch"
  expect "known_hosts: feste ed25519-Zeile" "46.224.6.69 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEt5Qg1i5qCqksiLDntz6G50op//3Q2VlEFkg0tP5Cwv" "$(cat "$WORK/ssh.log.known_hosts" 2>/dev/null)"
  grep -q "mkdir -m 700 '$LOGIN_DC'; DOCKER_CONFIG='$LOGIN_DC' docker login ghcr.io -u 'nick-test' --password-stdin" "$WORK/ssh.log" 2>/dev/null \
    && ok "Befehl am Server: eigener Ordner (700), DOCKER_CONFIG, --password-stdin" || fail "Befehl am Server falsch"
  expect "Ordner des Schritts 700" "700" "$(mode_of "$WORK/rt/ghcr-login" 2>/dev/null)"
  expect "Schlüsseldatei 600" "600" "$(mode_of "$WORK/rt/ghcr-login/schluessel" 2>/dev/null)"
  run_login GHCR_USER='dependabot[bot]'; RC=$?
  expect "Benutzer dependabot[bot] zulässig" "0" "$RC"
  for bad in 'a b' 'x;y' '-x' "a'b" ''; do
    run_login GHCR_USER="$bad"; RC=$?
    [ "$RC" -ne 0 ] && [ ! -e "$WORK/ssh.log" ] && ok "Benutzer '$bad': rot, kein ssh" || fail "Benutzer '$bad' nicht abgewiesen"
  done
  for bad in "$WORK/fremd/test-1-abcdef012345-a1" "$GHCR_BASIS_TEST/" "$GHCR_BASIS_TEST/Test-1-abcdef012345-a1" "$GHCR_BASIS_TEST/test-1-abcdef012345-a1'; touch x; '" ''; do
    run_login GHCR_DC="$bad"; RC=$?
    [ "$RC" -ne 0 ] && [ ! -e "$WORK/ssh.log" ] && ok "Ordner '$bad': rot, kein ssh" || fail "Ordner '$bad' nicht abgewiesen"
  done
  run_login GHCR_TOKEN=''; RC=$?
  [ "$RC" -ne 0 ] && [ ! -e "$WORK/ssh.log" ] && ok "leeres Token: rot, kein ssh" || fail "leeres Token nicht abgewiesen"
  grep -q '^ARGS: \[-F\] \[/dev/null\]' "$WORK/ssh.log" 2>/dev/null || { run_login; grep -q '^ARGS: \[-F\] \[/dev/null\]' "$WORK/ssh.log" 2>/dev/null; } && ok "ssh -F /dev/null" || fail "ssh ohne -F /dev/null"
  run_login; expect "Schlüsselvariable nicht in der Umgebung des ssh-Kindes" "0" "$(cnt 'GHCR_KEY=' "$WORK/ssh.log.env")"
  run_login FAKE_SSH_RC=255 FAKE_SSH_ERR='Host key verification failed.'; RC=$?
  [ "$RC" -ne 0 ] && grep -q 'Hostschlüssel des Servers stimmt nicht' "$WORK/login.out" && ok "Hostschlüssel falsch: rot mit eigener Meldung" || fail "Hostschlüssel-Fehler ohne eigene Meldung"
  run_login FAKE_SSH_RC=255 FAKE_SSH_ERR='root@46.224.6.69: Permission denied (publickey).'; RC=$?
  [ "$RC" -ne 0 ] && grep -q 'lehnt den Schlüssel' "$WORK/login.out" && ok "Login abgelehnt: rot mit eigener Meldung" || fail "Login-Fehler ohne eigene Meldung"
  run_login FAKE_SSH_RC=255 FAKE_SSH_ERR='ssh: connect to host 46.224.6.69 port 22: Connection timed out'; RC=$?
  [ "$RC" -ne 0 ] && grep -q 'Keine Verbindung zu 46.224.6.69' "$WORK/login.out" && ok "Verbindung fehlt: rot mit eigener Meldung" || fail "Verbindungsfehler ohne eigene Meldung"
  run_login FAKE_SSH_RC=1 FAKE_SSH_ERR="mkdir: cannot create directory '/run/ghcr-deploy/x': Permission denied"; RC=$?
  [ "$RC" -ne 0 ] && grep -q 'Befehl am Server scheiterte (Exit 1)' "$WORK/login.out" && ! grep -q 'lehnt den Schlüssel' "$WORK/login.out" && ok "mkdir Permission denied (Exit 1): Befehl am Server, nicht Schlüssel" || fail "Permission denied am Server falsch eingeordnet"
  run_login FAKE_SSH_RC=1 FAKE_SSH_ERR='Error response from daemon: denied'; RC=$?
  [ "$RC" -ne 0 ] && grep -q 'Befehl am Server scheiterte (Exit 1)' "$WORK/login.out" && ok "docker login scheitert: rot mit eigener Meldung" || fail "Server-Befehlsfehler ohne eigene Meldung"
}
login_suite

# ── 3. Aufräumskript ─────────────────────────────────────────────────────────
echo "== Aufräumschritt (Server): eigener Ordner weg, fremde bleiben, Sperrdatei nie angelegt, gemeinsamer Endzeitpunkt"
CLEAN_BASIS="$WORK/clean-basis"
OWN_NAME="own-100-abcdef012345-a1"
FOREIGN_NAMES=("fremd-200-0123456789ab-a1" "own-100-abcdef012345-a2" "own-101-abcdef012345-a1")

build_clean() { # basis dc deploy-path extra-paths -> $WORK/clean.sh (mit Mutant, falls MUT_SED gesetzt)
  GHCR_BASIS_TEST="$1" GHCR_DC_VALUE="$2" INPUT_DEPLOY_PATH="$3" INPUT_EXTRA_DEPLOY_PATHS="$4" \
    "$EXTRACT" "$WF" full-deploy "GHCR-Anmeldung aufräumen (Server)" --key script > "$WORK/clean.sh" || fail "Aufräumschritt nicht extrahierbar"
  if [ -n "${MUT_SED:-}" ]; then
    sed -e "$MUT_SED" "$WORK/clean.sh" > "$WORK/clean-mut.sh" && mv "$WORK/clean-mut.sh" "$WORK/clean.sh"
  fi
}
run_clean() { # Namen=Wert...
  : > "$WORK/flock.log"; rm -f "$WORK/flock.log.date"
  env PATH="$BIN:$PATH" FLOCK_LOG="$WORK/flock.log" REAL_DATE="$REAL_DATE" "$@" bash "$WORK/clean.sh" > "$WORK/clean.out" 2>&1
}
fresh_world() { # Grundpfad mit eigenem und fremden Ordnern (je mit Datei), App-Ordner ohne Sperrdateien
  rm -rf "$WORK/clean-basis" "$WORK/app1" "$WORK/app2" "$WORK/app3" "$WORK/fremd" "$WORK/ziel" "$WORK/real-basis"
  mkdir -p -m 700 "$CLEAN_BASIS" "$WORK/app1" "$WORK/app2" "$WORK/app3"
  for n in "$OWN_NAME" "${FOREIGN_NAMES[@]}"; do mkdir -m 700 "$CLEAN_BASIS/$n"; echo '{}' > "$CLEAN_BASIS/$n/config.json"; done
}
lock_rest() { # n-te Zeile des flock-Protokolls -> Frist in Sekunden
  sed -n "${1}p" "$WORK/flock.log" | sed -n 's/^flock -w \([0-9]*\) .*/\1/p'
}

cleanup_suite() {
  # a) Normalfall ohne Sperrdatei
  fresh_world; build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" ""
  run_clean; RC=$?
  expect "ohne Sperrdatei: Exit 0" "0" "$RC"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "eigener Ordner gelöscht" || fail "eigener Ordner noch da"
  for n in "${FOREIGN_NAMES[@]}"; do
    [ -f "$CLEAN_BASIS/$n/config.json" ] && ok "fremder Ordner $n bleibt" || fail "fremder Ordner $n wurde gelöscht"
  done
  expect "keine Sperrdatei angelegt" "0" "$(find "$WORK/app1" -name '.deploy.lock' | wc -l | tr -d ' ')"
  expect "flock nicht aufgerufen" "0" "$(zeilen "$WORK/flock.log")"

  # b) Sperrdatei vorhanden: ein flock mit Frist bis W
  fresh_world; : > "$WORK/app1/.deploy.lock"; build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" ""
  run_clean; RC=$?
  expect "mit Sperre: Exit 0" "0" "$RC"
  expect "flock genau einmal auf <pfad>/.deploy.lock" "1" "$(cnt "^flock -w [0-9]* $WORK/app1/.deploy.lock true$" "$WORK/flock.log")"
  R=$(lock_rest 1); [ -n "$R" ] && [ "$R" -ge 1 ] && [ "$R" -le 900 ] && ok "Frist höchstens W=900 s ($R)" || fail "Frist außerhalb 1..900: '$R'"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "eigener Ordner gelöscht (mit Sperre)" || fail "eigener Ordner noch da (mit Sperre)"
  [ -f "$CLEAN_BASIS/${FOREIGN_NAMES[0]}/config.json" ] && ok "fremder Ordner bleibt (mit Sperre)" || fail "fremder Ordner gelöscht (mit Sperre)"

  # c) zwei Pfade: gemeinsamer Endzeitpunkt (die zweite Frist ist kleiner als die erste)
  fresh_world; : > "$WORK/app1/.deploy.lock"; : > "$WORK/app2/.deploy.lock"
  build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" "$WORK/app2"
  run_clean FAKE_FLOCK_SLEEP=2; RC=$?
  expect "zwei Pfade: Exit 0" "0" "$RC"
  expect "zwei Pfade: zwei flock-Aufrufe" "2" "$(zeilen "$WORK/flock.log")"
  R1=$(lock_rest 1); R2=$(lock_rest 2)
  [ -n "$R1" ] && [ -n "$R2" ] && [ "$R2" -lt "$R1" ] && ok "gemeinsamer Endzeitpunkt: Frist $R2 < $R1" || fail "Fristen nicht gemeinsam ('$R1' dann '$R2')"
  grep -q "^flock -w [0-9]* $WORK/app2/.deploy.lock true$" "$WORK/flock.log" && ok "Extra-Pfad wird erwartet" || fail "Extra-Pfad ohne flock"

  # d) belegte Sperre nach Fristablauf: rot, aber gelöscht
  fresh_world; : > "$WORK/app1/.deploy.lock"; build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" ""
  run_clean FAKE_FLOCK_RC=1; RC=$?
  [ "$RC" -ne 0 ] && ok "Sperre belegt: Schritt rot" || fail "Sperre belegt: Schritt nicht rot"
  grep -q 'noch belegt' "$WORK/clean.out" && ok "Meldung nennt die belegte Sperre" || fail "keine Meldung zur belegten Sperre"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "Ordner nach Fristablauf trotzdem gelöscht" || fail "Ordner nach Fristablauf nicht gelöscht"
  [ -f "$CLEAN_BASIS/${FOREIGN_NAMES[0]}/config.json" ] && ok "fremder Ordner bleibt (Fristablauf)" || fail "fremder Ordner gelöscht (Fristablauf)"

  # e) Ordner existiert nicht: kein Warten, nichts anlegen
  fresh_world; : > "$WORK/app1/.deploy.lock"; rm -rf "$CLEAN_BASIS/$OWN_NAME"; build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" ""
  run_clean; RC=$?
  expect "ohne Ordner: Exit 0" "0" "$RC"
  expect "ohne Ordner: kein flock" "0" "$(zeilen "$WORK/flock.log")"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "ohne Ordner: nichts angelegt" || fail "ohne Ordner: Ordner angelegt"

  # f) ungültige Namen löschen nichts (10 Ordner bleiben: 4 eigene und fremde gültige, 5 ähnliche, 1 unter fremd)
  for bad in "$CLEAN_BASIS" "$CLEAN_BASIS/x" "$CLEAN_BASIS/Zz-100-abcdef012345-a1" "$CLEAN_BASIS/own-100-abcdef012345-a1x" "$CLEAN_BASIS/own-1x0-abcdef012345-a1" \
             "$CLEAN_BASIS/$OWN_NAME/innen" "$WORK/fremd/$OWN_NAME" ""; do
    fresh_world; mkdir -p "$WORK/fremd/$OWN_NAME" "$CLEAN_BASIS/x" "$CLEAN_BASIS/Zz-100-abcdef012345-a1" "$CLEAN_BASIS/own-100-abcdef012345-a1x" \
      "$CLEAN_BASIS/own-1x0-abcdef012345-a1" "$CLEAN_BASIS/$OWN_NAME/innen"
    : > "$WORK/app1/.deploy.lock"; build_clean "$CLEAN_BASIS" "$bad" "$WORK/app1" ""
    run_clean; RC=$?
    expect "Name '${bad#"$WORK"/}': Exit 0" "0" "$RC"
    expect "Name '${bad#"$WORK"/}': nichts gelöscht" "10" "$(find "$CLEAN_BASIS" "$WORK/fremd" -mindepth 1 -type d | wc -l | tr -d ' ')"
    expect "Name '${bad#"$WORK"/}': kein flock" "0" "$(zeilen "$WORK/flock.log")"
  done

  # g) Grundpfad ist ein Symlink: rot, nichts gelöscht
  fresh_world; mv "$CLEAN_BASIS" "$WORK/real-basis"; ln -s "$WORK/real-basis" "$CLEAN_BASIS"
  build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" ""
  run_clean; RC=$?
  [ "$RC" -ne 0 ] && ok "Grundpfad-Symlink: rot" || fail "Grundpfad-Symlink: nicht rot"
  [ -d "$WORK/real-basis/$OWN_NAME" ] && ok "Grundpfad-Symlink: nichts gelöscht" || fail "Grundpfad-Symlink: Ordner gelöscht"
  rm -f "$CLEAN_BASIS"

  # h) eigener Ordner ist ein Symlink: nur der Link geht, das Ziel bleibt
  fresh_world; rm -rf "$CLEAN_BASIS/$OWN_NAME"; mkdir -p "$WORK/ziel"; echo wichtig > "$WORK/ziel/datei"; ln -s "$WORK/ziel" "$CLEAN_BASIS/$OWN_NAME"
  build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" ""
  run_clean; RC=$?
  expect "Symlink als Ordner: Exit 0" "0" "$RC"
  [ ! -L "$CLEAN_BASIS/$OWN_NAME" ] && ok "Symlink entfernt" || fail "Symlink noch da"
  expect "Ziel des Symlinks bleibt" "wichtig" "$(cat "$WORK/ziel/datei" 2>/dev/null)"

  # i) leere Pfade: kein Warten, Löschen trotzdem
  fresh_world; build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "" ""
  run_clean; RC=$?
  expect "leerer deploy-path: Exit 0" "0" "$RC"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "leerer deploy-path: Ordner gelöscht" || fail "leerer deploy-path: Ordner noch da"

  # j) Frist beim zweiten Pfad verbraucht (Zeiten 1000, 1001, 2000): der zweite Pfad wird ohne Warten geprüft, belegt = rot, Ordner weg
  fresh_world; : > "$WORK/app1/.deploy.lock"; : > "$WORK/app2/.deploy.lock"
  build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" "$WORK/app2"
  run_clean FAKE_DATE_SEQ="1000 1001 2000" FAKE_FLOCK_N_RC=1; RC=$?
  [ "$RC" -ne 0 ] && ok "Frist verbraucht, Sperre belegt: Schritt rot" || fail "Frist verbraucht, Sperre belegt: Schritt nicht rot"
  expect "Frist verbraucht: erster Pfad mit Wartefrist 899" "1" "$(cnt "^flock -w 899 $WORK/app1/.deploy.lock true$" "$WORK/flock.log")"
  expect "Frist verbraucht: zweiter Pfad ohne Warten (flock -n)" "1" "$(cnt "^flock -n $WORK/app2/.deploy.lock true$" "$WORK/flock.log")"
  grep -q 'Frist von 900 s verbraucht' "$WORK/clean.out" && ok "Meldung nennt die verbrauchte Frist" || fail "keine Meldung zur verbrauchten Frist"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "Frist verbraucht: Ordner trotzdem gelöscht" || fail "Frist verbraucht: Ordner noch da"
  fresh_world; : > "$WORK/app1/.deploy.lock"; : > "$WORK/app2/.deploy.lock"
  build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/app1" "$WORK/app2"
  run_clean FAKE_DATE_SEQ="1000 1001 2000" FAKE_FLOCK_N_RC=0; RC=$?
  expect "Frist verbraucht, Sperre frei: Exit 0" "0" "$RC"
  expect "Frist verbraucht, Sperre frei: zweiter Pfad geprüft" "1" "$(cnt "^flock -n $WORK/app2/.deploy.lock true$" "$WORK/flock.log")"

  # k) xargs-Fehler (Pfad mit einfachem Anführungszeichen): wie im Deploy-Skript (das dann nicht sperrt und abbricht) wird nicht gewartet,
  #    der Ordner geht trotzdem, der Schritt bleibt grün
  fresh_world; mkdir -p "$WORK/it's"; : > "$WORK/it's/.deploy.lock"
  build_clean "$CLEAN_BASIS" "$CLEAN_BASIS/$OWN_NAME" "$WORK/it's" ""
  run_clean; RC=$?
  expect "xargs-Fehler: Exit 0" "0" "$RC"
  expect "xargs-Fehler: kein flock" "0" "$(zeilen "$WORK/flock.log")"
  [ ! -e "$CLEAN_BASIS/$OWN_NAME" ] && ok "xargs-Fehler: Ordner gelöscht" || fail "xargs-Fehler: Ordner noch da"
  [ -f "$CLEAN_BASIS/${FOREIGN_NAMES[0]}/config.json" ] && ok "xargs-Fehler: fremder Ordner bleibt" || fail "xargs-Fehler: fremder Ordner gelöscht"
}
MUT_SED=""
cleanup_suite

# ── 4. Statische Eigenschaften ───────────────────────────────────────────────
echo "== Statisch: Token in keinem envs, Reihenfolge, if: always(), Fristen, Grundpfad genau einmal"
static_suite() { # Workflow-Datei -> Zeilen "ok ..." / "FEHLT ..." in $WORK/static.out
ruby -ryaml - "$1" > "$WORK/static.out" <<'RUBY'
wf = YAML.load_file(ARGV[0])
res = []
chk = ->(name, cond) { res << "#{cond ? 'ok   ' : 'FEHLT'} #{name}" }
steps = wf['jobs']['full-deploy']['steps']
names = steps.map { |s| s['name'].to_s }
li = names.index('GHCR-Anmeldung in eigenem Ordner')
de = names.index('Deploy to Hetzner')
cs = names.index('GHCR-Anmeldung aufräumen (Server)')
cr = names.index('GHCR-Anmeldung aufräumen (Runner)')
chk.('Reihenfolge Anmeldung, Deploy, Aufräumen (Server), Aufräumen (Runner)', [li, de, cs, cr].all? && li < de && de < cs && cs < cr)
all_steps = wf['jobs'].values.flat_map { |j| j['steps'] || [] }
chk.('kein Token- oder Passwortname in einem envs (GHCR_TOKEN, GITHUB_TOKEN, DOCKER_PASSWORD)',
     all_steps.none? { |s| s.dig('with', 'envs').to_s =~ /GHCR_TOKEN|GITHUB_TOKEN|DOCKER_PASSWORD/ })
chk.('secrets.GHCR_TOKEN wird nirgends mehr gelesen', File.read(ARGV[0]).scan(/secrets\.GHCR_TOKEN/).empty?)
dep = steps[de]
chk.('Deploy-Schritt: IN_GHCR_DC in env und envs', dep['env'].key?('IN_GHCR_DC') && dep.dig('with', 'envs').split(',').include?('IN_GHCR_DC'))
chk.('Deploy-Skript ohne docker login und ohne GHCR_TOKEN', dep.dig('with', 'script') !~ /docker login|GHCR_TOKEN/)
chk.('Deploy-Skript exportiert DOCKER_CONFIG', dep.dig('with', 'script').include?('export DOCKER_CONFIG="$GHCR_DC"'))
chk.('Deploy-Skript: export vor dem ersten Docker-Aufruf', dep.dig('with', 'script').index('export DOCKER_CONFIG') < dep.dig('with', 'script').index('docker compose'))
lg = steps[li]
chk.('Anmeldeschritt: timeout-minutes 5', lg['timeout-minutes'] == 5)
chk.('Anmeldeschritt: Token nur im Step-env, Wert aus secrets.GITHUB_TOKEN', lg.dig('env', 'GHCR_TOKEN') == '${{ secrets.GITHUB_TOKEN }}')
chk.('Anmeldeschritt: Skript ohne Ausdruck', lg['run'] !~ /\$\{\{/)
cl = steps[cs]
chk.('Aufräumen (Server): if always()', cl['if'] == 'always()')
chk.('Aufräumen (Server): command_timeout 17m', cl.dig('with', 'command_timeout') == '17m')
chk.('Aufräumen (Server): envs nur Pfade', cl.dig('with', 'envs') == 'IN_GHCR_DC,IN_DEPLOY_PATH,IN_EXTRA_DEPLOY_PATHS')
chk.('Aufräumen (Server): W=900', cl.dig('with', 'script') =~ /^\s*W=900$/ ? true : false)
chk.('Aufräumen (Server): Skript ohne Ausdruck', cl.dig('with', 'script') !~ /\$\{\{/)
chk.('Aufräumen (Runner): if always()', steps[cr]['if'] == 'always()')
{ 'Anmeldung' => lg['run'], 'Deploy' => dep.dig('with', 'script'), 'Aufräumen' => cl.dig('with', 'script') }.each do |n, t|
  chk.("Grundpfad genau einmal als Zeile GHCR_BASIS=/run/ghcr-deploy (#{n})", t.scan(/^\s*GHCR_BASIS=\/run\/ghcr-deploy$/).size == 1 && t.scan('/run/ghcr-deploy').size == 1)
end
det = wf['jobs']['detect-changes']
chk.('detect-changes: Ausgabe ghcr', det['outputs']['ghcr'].to_s.include?('steps.ghcr.outputs.name'))
chk.('full-deploy: GHCR_DC aus Ausgabe ghcr und Versuch', wf['jobs']['full-deploy']['env']['GHCR_DC'] == '/run/ghcr-deploy/${{ needs.detect-changes.outputs.ghcr }}-a${{ github.run_attempt }}')
puts res
RUBY
while IFS= read -r line; do
  case "$line" in ok*) PASS=$((PASS + 1)); echo "  $line" ;; *) FAIL=$((FAIL + 1)); echo "  $line" ;; esac
done < "$WORK/static.out"
[ -s "$WORK/static.out" ] || fail "statische Prüfung lieferte nichts"
}
static_suite "$WF"

# ── 5. Mutantenprobe ─────────────────────────────────────────────────────────
echo "== Mutantenprobe: jeder Mutant muss die Prüfungen rot machen"
mutant() { # name sed-ausdruck suite
  local name="$1" sedx="$2" suite="$3" p0=$PASS f0=$FAIL
  if [ "$suite" = login ]; then
    sed -e "$sedx" "$WORK/login.sh" > "$WORK/login-mut.sh"
    if cmp -s "$WORK/login.sh" "$WORK/login-mut.sh"; then PASS=$p0; FAIL=$f0; fail "Mutant $name ändert das Skript nicht"; return; fi
    LOGIN_SH="$WORK/login-mut.sh" login_suite > /dev/null
  else
    MUT_SED="$sedx" cleanup_suite > /dev/null
  fi
  local rot=$((FAIL - f0))
  PASS=$p0; FAIL=$f0
  if [ "$rot" -gt 0 ]; then ok "Mutant $name: $rot Prüfungen rot"; else fail "Mutant $name bleibt grün"; fi
}
mutant 'fremde Ordner mitlöschen (rm im ganzen Grundpfad)' 's#rm -rf -- "\$GHCR_DC"#rm -rf -- "$GHCR_BASIS"/*#' cleanup
mutant 'Namensmuster entfernt' '/=~/d' cleanup
mutant 'Sperrdatei immer anlegen (flock ohne -e-Prüfung)' 's#if \[ -e "\$LOCK" \]; then#if true; then#' cleanup
mutant 'frische Frist W je Pfad statt gemeinsamem Endzeitpunkt' 's#flock -w "\$rest"#flock -w "$W"#' cleanup
mutant 'belegte Sperre macht den Schritt nicht rot' '/noch belegt/s#ROT=1#ROT=0#' cleanup
mutant 'Warten auch ohne Ordner' '/kein Anmeldeordner vorhanden/d' cleanup
mutant 'Grundpfad-Symlink nicht geprüft' '/-L "\$GHCR_BASIS" \]; then echo/d' cleanup
mutant 'Frist verbraucht: Prüfung der übrigen Pfade entfernt (alter Stand: break)' 's#if \[ -e "\$LOCK" \] \&\& ! flock -n "\$LOCK" true; then#if false; then#' cleanup
mutant 'Frist verbraucht: belegte Sperre macht den Schritt nicht rot' '/Frist von/s#ROT=1#ROT=0#' cleanup
mutant 'xargs entfernt (Pfade roh statt zerlegt)' 's#| xargs -n1)#| cat)#' cleanup
mutant 'Token in der Befehlszeile (-p statt --password-stdin)' 's#--password-stdin#-p $GHCR_TOKEN#' login
mutant 'StrictHostKeyChecking=no' 's#StrictHostKeyChecking=yes#StrictHostKeyChecking=no#' login
mutant 'Token in der Umgebung des ssh-Kindes (env -u entfernt)' 's#env -u GHCR_TOKEN -u GHCR_KEY ssh#ssh#' login
mutant 'ssh ohne -F /dev/null' 's#ssh -F /dev/null -i#ssh -i#' login
mutant 'Schlüsselvariable bleibt im ssh-Kind (env -u GHCR_KEY entfernt)' 's# -u GHCR_KEY##' login
mutant 'ssh-Fehler ohne Einordnung (Hostschlüssel)' '/Hostschlüssel des Servers stimmt/s#fehler .*#:#' login
mutant 'ssh-Fehler ohne Einordnung (Verbindung)' '/Keine Verbindung zu/s#fehler .*#:#' login
mutant 'Permission denied ohne Exit-255-Bindung' 's#elif \[ "\$rc" -eq 255 \] \&\& grep -q .Permission denied.#elif grep -q "Permission denied"#' login
mutant 'ssh-Fehler ohne Einordnung (Schlüssel abgelehnt)' '/lehnt den Schlüssel SSH_PRIVATE_KEY ab/s#fehler .*#:#' login
mutant 'ssh-Fehler ohne Einordnung (Befehl am Server)' '/Der Befehl am Server scheiterte/s#fehler .*#:#' login
mutant 'Benutzername nicht geprüft' '/GHCR_USER" =~/d' login
mutant 'Ordnername nicht geprüft' '/GHCR_DC#/d' login
# Mutant am Workflow selbst: GHCR_TOKEN wieder in envs des Deploy-Schritts (die statische Prüfung muss rot werden)
sed -e 's#envs: EXPECTED_BASE,#envs: GHCR_TOKEN,EXPECTED_BASE,#' "$WF" > "$WORK/wf-mut.yml"
if cmp -s "$WF" "$WORK/wf-mut.yml"; then
  fail "Mutant GHCR_TOKEN in envs ändert den Workflow nicht"
else
  p0=$PASS; f0=$FAIL; static_suite "$WORK/wf-mut.yml" > /dev/null; rot=$((FAIL - f0)); PASS=$p0; FAIL=$f0
  if [ "$rot" -gt 0 ]; then ok "Mutant GHCR_TOKEN wieder in envs: $rot Prüfungen rot"; else fail "Mutant GHCR_TOKEN in envs bleibt grün"; fi
fi

echo "== Ergebnis: $PASS ok, $FAIL fehlend"
[ "$FAIL" -eq 0 ]
