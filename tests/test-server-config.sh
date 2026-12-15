#!/usr/bin/env bash
# Trockenlauf von server-config-files (Full-Deploy-Skript aus deploy-hetzner.yml) gegen ein
# temporäres Verzeichnis mit Attrappen für docker, flock, sha256sum und chmod/chown --reference
# (läuft auf macOS und Linux). Es wird kein Deploy ausgelöst.
#
# Aufruf: tests/test-server-config.sh [workflow.yml]   (Standard: .github/workflows/deploy-hetzner.yml)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF="${1:-$HERE/../.github/workflows/deploy-hetzner.yml}"
EXTRACT="$HERE/extract-step.rb"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sc-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# GHCR-Anmeldeordner dieses Laufs (das Deploy-Skript verlangt ihn, Schritt "GHCR-Anmeldung in eigenem Ordner"); der Grundpfad
# ist für den Test umgebogen (tests/extract-step.rb), geschrieben wird nie nach /run.
export GHCR_BASIS_TEST="$WORK/ghcr"
export GHCR_DC_TEST="$GHCR_BASIS_TEST/test-1-abcdef012345-a1"
mkdir -p -m 700 "$GHCR_DC_TEST"
printf '{}\n' > "$GHCR_DC_TEST/config.json"

PASS=0
FAIL=0
ok()   { PASS=$((PASS + 1)); echo "  ok    $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FEHLT $1"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else fail "$1 (erwartet '$2', erhalten '$3')"; fi; }

BIN="$WORK/bin"; mkdir -p "$BIN"
if ! command -v sha256sum >/dev/null 2>&1; then
  printf '#!/bin/bash\nexec shasum -a 256 "$@"\n' > "$BIN/sha256sum"
fi
cat > "$BIN/chmod" <<'FAKE'
#!/bin/bash
if [[ "$1" == --reference=* ]]; then ref="${1#--reference=}"; m=$(stat -c %a "$ref" 2>/dev/null || stat -f %Lp "$ref"); exec "$REAL_CHMOD" "$m" "$2"; fi
exec "$REAL_CHMOD" "$@"
FAKE
cat > "$BIN/chown" <<'FAKE'
#!/bin/bash
if [[ "$1" == --reference=* ]]; then exit 0; fi
exec "$REAL_CHOWN" "$@"
FAKE
cat > "$BIN/flock" <<'FAKE'
#!/bin/bash
# Attrappe: ohne echte Sperre (die Sperre prüft test-quick-deploy.sh), führt den Befehl aus
[ "$1" = "-w" ] && shift 2
case "$1" in *.deploy.lock) echo "flock $1" >> "${FAKE_LOG:-/dev/null}" ;; esac
shift
exec "$@"
FAKE
cat > "$BIN/timeout" <<'FAKE'
#!/bin/bash
# wie timeout [-k N] DAUER BEFEHL ...: Optionen und Dauer überspringen
if [ "$1" = "-k" ]; then shift 2; fi
shift; exec "$@"
FAKE
cat > "$BIN/docker" <<'FAKE'
#!/bin/bash
echo "docker $*" >> "$FAKE_LOG"
echo "DC=${DOCKER_CONFIG-} :: $*" >> "$FAKE_LOG.dc"
case "$1 $2" in
  "compose config")
    [ "${FAKE_FAIL:-}" = "config" ] && exit 1
    # ohne --services: normalisierte Compose-Datei aus .fake-compose im aktuellen Ordner (Frühprüfung der Images)
    case "$*" in *--services*) printf 'app\nnginx\n' ;; *) if [ -f "$PWD/.fake-compose" ]; then cat "$PWD/.fake-compose"; elif [ -n "${FAKE_COMPOSE_FROM_FILE:-}" ]; then cat "$PWD/docker-compose.yml"; fi ;; esac
    exit 0 ;;
  "manifest inspect")
    # FAKE_MANIFEST_MISSING: durch Leerzeichen getrennte Images, die nicht lesbar sind
    case " ${FAKE_MANIFEST_MISSING:-} " in *" $3 "*) echo "denied: permission_denied: read_package" >&2; exit 1 ;; esac
    case " ${FAKE_MANIFEST_TIMEOUT:-} " in *" $3 "*) exit 124 ;; esac
    case " ${FAKE_MANIFEST_NOTFOUND:-} " in *" $3 "*) echo "no such manifest: $3" >&2; exit 1 ;; esac
    case " ${FAKE_MANIFEST_NETFAIL:-} " in *" $3 "*) echo "dial tcp: lookup ghcr.io: no such host" >&2; exit 1 ;; esac
    exit 0 ;;
  "compose pull") [ "${FAKE_FAIL:-}" = "pull" ] && exit 1; exit 0 ;;
  "compose up")
    [ "${FAKE_FAIL:-}" = "up" ] && exit 1
    [ -n "${FAKE_UP_CLOBBER:-}" ] && echo "von compose verändert" > "$FAKE_UP_CLOBBER"
    exit 0 ;;
esac
if [ "$1" = "inspect" ]; then
  case "$*" in *State.Running*) [ "${FAKE_NGINX_DOWN:-}" = "1" ] && echo false || echo true ;; *) printf '%s\n' "${FAKE_LABEL-}" ;; esac
  exit 0
fi
if [ "$1" = "cp" ] && [ "${FAKE_CP_FAIL:-}" = "1" ]; then echo "simuliert: read-only" >&2; exit 1; fi
if [ "$1" = "exec" ]; then
  case "$*" in
    *"nginx -t"*) [ "${FAKE_NGINX_T_FAIL:-}" = "1" ] && { echo "nginx: [emerg] simuliert" >&2; exit 1; }; exit 0 ;;
    *sha256sum*) echo "${FAKE_NGINX_HASH:-0}  /etc/nginx/nginx.conf"; exit 0 ;;
  esac
fi
exit 0
FAKE
REAL_CHMOD="$(command -v chmod)"; REAL_CHOWN="$(command -v chown)"
chmod +x "$BIN"/*
export REAL_CHMOD REAL_CHOWN

hash_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

setup() { # -> $SRV (deploy-path), $STG (Staging am Ziel), alte Dateien am Ziel, neue im Staging
  SRV="$WORK/srv"; STG="$WORK/stage"
  rm -rf "$SRV" "$STG"; mkdir -p "$SRV" "$STG"
  printf 'compose alt\n' > "$SRV/docker-compose.yml"; chmod 600 "$SRV/docker-compose.yml"
  printf 'nginx alt\n' > "$SRV/nginx.conf"
  printf 'compose neu\n' > "$STG/docker-compose.yml"
  printf 'nginx neu\n' > "$STG/nginx.conf"
  HC=$(hash_of "$STG/docker-compose.yml"); HN=$(hash_of "$STG/nginx.conf")
  : > "$WORK/fake.log"
}
run_full() { # extra-env... (Namen=Wert) -> Exit-Code des Deploy-Skripts; Ausgabe in $WORK/full.out
  INPUT_DEPLOY_PATH="$SRV" INPUT_APP_CONTAINER="${APP_CONTAINER-app}" INPUT_STATEFUL_SERVICES="" GITHUB_SHA_VALUE="" \
    INPUT_PRE_DEPLOY_COMMANDS="${PRE_HOOK-}" INPUT_POST_DEPLOY_COMMANDS="${POST_HOOK-}" INPUT_EXTRA_DEPLOY_PATHS="${EXTRA-}" \
    INPUT_NGINX_CONFIG_CONTAINER="${NGINX_CONTAINER-nickheymann-nginx}" INPUT_NGINX_CONFIG_FILE="${NGINX_FILE-nginx.conf}" \
    NEEDS_CONFIG_HASHES="docker-compose.yml=$HC,nginx.conf=$HN" CFG_STAGE_VALUE="$STG" \
    "$EXTRACT" "$WF" full-deploy "Deploy to Hetzner" --key script > "$WORK/full.sh"
  env "$@" PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" EXPECTED_BASE="" bash "$WORK/full.sh" > "$WORK/full.out" 2>&1
}
content() { cat "$SRV/docker-compose.yml" "$SRV/nginx.conf" | tr '\n' '|'; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

echo "== Erfolg: einspielen, sichern, Modus erhalten, verifizieren"
setup
run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Exit 0" "0" "$RC"
expect "Dateien am Ziel sind die neuen" "compose neu|nginx neu|" "$(content)"
expect "Modus der bisherigen Datei erhalten" "600" "$(mode_of "$SRV/docker-compose.yml")"
expect "Sicherung der alten Compose-Datei mit Zeitstempel" "compose alt" "$(cat "$SRV"/docker-compose.yml.bak-*-deploy)"
expect "compose up lief nach dem Einspielen" "1" "$(grep -c '^docker compose up' "$WORK/fake.log" | head -1 | awk '{print ($1>0)}')"
grep -q 'alle Dateien am Ziel entsprechen dem Commit' "$WORK/full.out" && ok "Verifikation meldet Übereinstimmung" || fail "keine Verifikationsmeldung"
grep -Eq 'nginx -t -c /etc/nginx/\.deploy-test-[0-9a-f]{12}-[0-9]+\.conf' "$WORK/fake.log" && ok "nginx -t vor dem Einspielen, Testdatei unter /etc/nginx" || fail "kein nginx -t mit Testdatei unter /etc/nginx"
grep -q '/tmp/nginx-deploy-test' "$WORK/fake.log" && fail "Testdatei liegt noch unter /tmp (relative includes würden scheitern)" || ok "keine Testdatei unter /tmp"
expect "Testdatei im Container nach Erfolg entfernt" "1" "$(grep -Ec '^docker exec nickheymann-nginx rm -f /etc/nginx/\.deploy-test-' "$WORK/fake.log")"

echo "== Unveränderte Dateien: keine Sicherung, kein nginx -t"
setup; cp "$STG/docker-compose.yml" "$SRV/docker-compose.yml"; cp "$STG/nginx.conf" "$SRV/nginx.conf"
run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Exit 0" "0" "$RC"
expect "keine Sicherung angelegt" "0" "$(find "$SRV" -name '*.bak-*' | wc -l | tr -d ' ')"
grep -q '\.deploy-test-' "$WORK/fake.log" && fail "nginx -t trotz unveränderter Datei" || ok "kein nginx -t bei unveränderter Datei"

echo "== nginx -t schlägt fehl: nichts verändert, kein compose pull"
setup
run_full FAKE_NGINX_T_FAIL=1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien unverändert" "compose alt|nginx alt|" "$(content)"
expect "kein compose pull" "0" "$(grep -c '^docker compose pull' "$WORK/fake.log")"
expect "Testdatei im Container nach Fehler entfernt" "1" "$(grep -Ec '^docker exec nickheymann-nginx rm -f /etc/nginx/\.deploy-test-' "$WORK/fake.log")"

echo "== docker cp nach /etc/nginx scheitert (zum Beispiel read-only): nichts verändert"
setup
run_full FAKE_CP_FAIL=1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien unverändert" "compose alt|nginx alt|" "$(content)"
expect "kein compose pull" "0" "$(grep -c '^docker compose pull' "$WORK/fake.log")"
grep -q 'konnte nicht nach /etc/nginx im nginx-Container kopiert werden' "$WORK/full.out" && ok "klare Fehlermeldung" || fail "keine Fehlermeldung zu docker cp"
expect "kein nginx -t ohne Testdatei" "0" "$(grep -c 'nginx -t -c' "$WORK/fake.log")"

echo "== nginx-Container läuft nicht: nichts verändert"
setup
run_full FAKE_NGINX_DOWN=1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien unverändert" "compose alt|nginx alt|" "$(content)"

echo "== Fehler nach dem Einspielen, vor compose up: Rückrollen"
for step in pull config; do
  setup
  run_full FAKE_FAIL="$step"; RC=$?
  [ "$RC" -ne 0 ] && ok "$step scheitert: Lauf rot" || fail "$step scheitert: Lauf nicht rot"
  expect "$step scheitert: Dateien zurückgerollt" "compose alt|nginx alt|" "$(content)"
  expect "$step scheitert: Modus zurückgerollt" "600" "$(mode_of "$SRV/docker-compose.yml")"
done

echo "== Fehler von compose up: neue Dateien bleiben (Container laufen mit ihnen), Lauf rot"
setup
run_full FAKE_FAIL=up; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Dateien bleiben die neuen" "compose neu|nginx neu|" "$(content)"

echo "== Abweichung nach compose up: Lauf rot"
setup
run_full FAKE_UP_CLOBBER="$SRV/docker-compose.yml" FAKE_NGINX_HASH="$HN"; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot (Abweichung nicht erkannt)"
grep -q 'weicht nach dem Deploy vom Commit ab' "$WORK/full.out" && ok "Meldung nennt die Abweichung" || fail "keine Meldung"
echo "== Container hat die alte nginx.conf geladen: Lauf rot"
setup
run_full FAKE_NGINX_HASH=deadbeef; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot (veralteter Container nicht erkannt)"
grep -q 'nicht die ausgelieferte' "$WORK/full.out" && ok "Meldung nennt den Container" || fail "keine Meldung"

echo "== Symlink im Zielpfad: nichts außerhalb des deploy-path"
setup
mkdir -p "$WORK/draussen"; printf 'fremd\n' > "$WORK/draussen/nginx.conf"
rm -f "$SRV/nginx.conf"; ln -s "$WORK/draussen" "$SRV/conf"
mkdir -p "$STG/conf"; printf 'nginx neu\n' > "$STG/conf/nginx.conf"
HN=$(hash_of "$STG/conf/nginx.conf")
INPUT_DEPLOY_PATH="$SRV" INPUT_APP_CONTAINER=app INPUT_STATEFUL_SERVICES="" INPUT_NGINX_CONFIG_CONTAINER="" INPUT_NGINX_CONFIG_FILE="" \
  NEEDS_CONFIG_HASHES="conf/nginx.conf=$HN" CFG_STAGE_VALUE="$STG" "$EXTRACT" "$WF" full-deploy "Deploy to Hetzner" --key script > "$WORK/full.sh"
env PATH="$BIN:$PATH" FAKE_LOG="$WORK/fake.log" EXPECTED_BASE="" bash "$WORK/full.sh" > "$WORK/full.out" 2>&1; RC=$?
[ "$RC" -ne 0 ] && ok "Lauf rot" || fail "Lauf nicht rot"
expect "Datei außerhalb unverändert" "fremd" "$(cat "$WORK/draussen/nginx.conf")"
expect "keine Sicherung außerhalb" "0" "$(find "$WORK/draussen" -name '*.bak-*' | wc -l | tr -d ' ')"
expect "kein compose pull" "0" "$(grep -c '^docker compose pull' "$WORK/fake.log")"

echo "== Deploy-Sperre mit server-config-files: genau eine Sperre je Pfad, mit und ohne app-container"
# Zweimal dieselbe Datei im selben Skript zu sperren würde sich selbst blockieren (flock je geöffneter Datei).
for AC in app ""; do
  setup
  APP_CONTAINER="$AC" run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
  expect "app-container='$AC': Exit 0" "0" "$RC"
  expect "app-container='$AC': Sperre auf dem Deploy-Pfad genau einmal" "1" "$(grep -c "^flock $(cd "$SRV" && pwd -P)/.deploy.lock$" "$WORK/fake.log")"
  expect "app-container='$AC': Dateien eingespielt" "compose neu|nginx neu|" "$(content)"
done

echo "== GHCR-Anmeldeordner: jeder Docker-Aufruf des Deploys nutzt den Ordner dieses Laufs"
setup; : > "$WORK/fake.log.dc"
run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Exit 0" "0" "$RC"
[ -s "$WORK/fake.log.dc" ] && ok "Docker wurde aufgerufen" || fail "kein Docker-Aufruf protokolliert"
expect "alle Docker-Aufrufe mit DOCKER_CONFIG=Ordner dieses Laufs" "0" "$(grep -vc "^DC=$GHCR_DC_TEST :: " "$WORK/fake.log.dc")"
expect "kein docker login im Deploy-Skript" "0" "$(grep -c '^docker login' "$WORK/fake.log")"

echo "== GHCR-Anmeldeordner: docker in pre- und post-Hooks (eval, mit \$ und Anführungszeichen) nutzt denselben Ordner"
setup; : > "$WORK/fake.log.dc"
PRE_HOOK='docker run --rm hookimg sh -c '\''echo "pre $HOME"'\''' POST_HOOK='X=1; docker compose exec -T app sh -c "echo post $X"' \
  run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Hooks: Exit 0" "0" "$RC"
expect "pre-Hook: docker run mit DOCKER_CONFIG des Laufs" "1" "$(grep -c "^DC=$GHCR_DC_TEST :: run --rm hookimg" "$WORK/fake.log.dc")"
expect "post-Hook: docker compose exec mit DOCKER_CONFIG des Laufs" "1" "$(grep -c "^DC=$GHCR_DC_TEST :: compose exec -T app" "$WORK/fake.log.dc")"
expect "Hooks: alle Docker-Aufrufe mit dem Ordner dieses Laufs" "0" "$(grep -vc "^DC=$GHCR_DC_TEST :: " "$WORK/fake.log.dc")"

image_suite() {
echo "== Frühprüfung der Images: alle ghcr.io-Images aller Pfade lesbar, build:-Dienste und Docker-Hub-Images ausgenommen"
setup_images() { # Hauptpfad mit vier Diensten, Extra-Pfad mit einem ghcr.io-Image
  setup; EXTRA_DIR="$WORK/extra"; rm -rf "$EXTRA_DIR"; mkdir -p "$EXTRA_DIR"
  cat > "$SRV/.fake-compose" <<'YAML'
name: haupt
services:
  app:
    image: ghcr.io/nickheymann/haupt:latest
  datenbank:
    image: postgres:16
  gebaut:
    build:
      context: .
    image: ghcr.io/nickheymann/gebaut:latest
  zitiert:
    image: "ghcr.io/nickheymann/zitiert:1"
volumes:
  daten: {}
YAML
  cat > "$EXTRA_DIR/.fake-compose" <<'YAML'
services:
  staging:
    image: ghcr.io/nickheymann/extra:latest
YAML
  : > "$WORK/fake.log.dc"
}
setup_images
EXTRA="$EXTRA_DIR" run_full FAKE_NGINX_HASH="$HN" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "alle lesbar: Exit 0" "0" "$RC"; [ "$RC" -eq 0 ] || tail -15 "$WORK/full.out"
for img in haupt zitiert extra; do
  expect "manifest inspect für ghcr.io/nickheymann/$img" "1" "$(grep -c "^docker manifest inspect ghcr.io/nickheymann/$img" "$WORK/fake.log")"
done
expect "kein manifest inspect für build:-Dienst und Docker-Hub-Image" "0" "$(grep -c '^docker manifest inspect .*\(gebaut\|postgres\)' "$WORK/fake.log")"
expect "manifest inspect je Image genau einmal" "3" "$(grep -c '^docker manifest inspect' "$WORK/fake.log")"
first_change=$(grep -n '^docker compose \(pull\|up\)' "$WORK/fake.log" | head -1 | cut -d: -f1)
last_inspect=$(grep -n '^docker manifest inspect' "$WORK/fake.log" | tail -1 | cut -d: -f1)
[ -n "$first_change" ] && [ -n "$last_inspect" ] && [ "$last_inspect" -lt "$first_change" ] && ok "alle Prüfungen vor dem ersten pull und up" || fail "Prüfungen nicht vor pull und up ($last_inspect, $first_change)"

for fall in "extra:ghcr.io/nickheymann/extra:latest" "haupt:ghcr.io/nickheymann/haupt:latest" "zitiert:ghcr.io/nickheymann/zitiert:1"; do
  setup_images
  MISS="${fall#*:}"
  EXTRA="$EXTRA_DIR" run_full FAKE_NGINX_HASH="$HN" FAKE_MANIFEST_MISSING="$MISS"; RC=$?
  [ "$RC" -ne 0 ] && ok "${fall%%:*} nicht lesbar: Lauf rot" || fail "${fall%%:*} nicht lesbar: Lauf nicht rot"
  grep -q "$MISS" "$WORK/full.out" && grep -q 'Manage Actions access' "$WORK/full.out" && grep -q 'Nichts ausgerollt' "$WORK/full.out" \
    && ok "${fall%%:*}: Meldung nennt Image und Manage Actions access" || fail "${fall%%:*}: Meldung unvollständig"
  expect "${fall%%:*}: kein pull, kein up" "0" "$(grep -c '^docker compose \(pull\|up\)' "$WORK/fake.log")"
  expect "${fall%%:*}: Dateien unverändert" "compose alt|nginx alt|" "$(content)"
done

setup_images; rm -f "$SRV/.fake-compose"
EXTRA="$EXTRA_DIR" run_full FAKE_NGINX_HASH="$HN" FAKE_MANIFEST_MISSING="ghcr.io/nickheymann/extra:latest"; RC=$?
[ "$RC" -ne 0 ] && ok "Hauptpfad ohne ghcr-Image, Extra-Pfad nicht lesbar: Lauf rot" || fail "Extra-Pfad-Fehler bleibt unbemerkt"
setup_images; FAKE_FAIL=config EXTRA="$EXTRA_DIR" run_full FAKE_NGINX_HASH="$HN" FAKE_FAIL=config; RC=$?
[ "$RC" -ne 0 ] && grep -q 'docker compose config scheitert' "$WORK/full.out" && ok "compose config scheitert: Abbruch mit Meldung" || fail "compose-config-Fehler ohne Meldung"


echo "== Frühprüfung sieht die Compose-Datei aus dem Commit (nach dem Einspielen der server-config-files)"
neu_yaml() { printf 'services:\n  app:\n    image: %s\n' "$1"; }
setup_cfg() { # $1 altes Image, $2 neues Image (Datei im Commit)
  setup; rm -f "$SRV/.fake-compose"
  neu_yaml "$1" > "$SRV/docker-compose.yml"; chmod 600 "$SRV/docker-compose.yml"
  neu_yaml "$2" > "$STG/docker-compose.yml"
  HC=$(hash_of "$STG/docker-compose.yml")
  ALT_INHALT=$(cat "$SRV/docker-compose.yml"; cat "$SRV/nginx.conf"); ALT_INHALT=$(printf '%s\n' "$ALT_INHALT" | tr '\n' '|')
}
setup_cfg ghcr.io/nickheymann/alt:1 ghcr.io/nickheymann/neu:1
run_full FAKE_COMPOSE_FROM_FILE=1 FAKE_NGINX_HASH="$HN" FAKE_MANIFEST_MISSING="ghcr.io/nickheymann/neu:1"; RC=$?
[ "$RC" -ne 0 ] && grep -q 'ghcr.io/nickheymann/neu:1' "$WORK/full.out" && grep -q 'Manage Actions access' "$WORK/full.out" \
  && ok "neues Image nur im Commit unlesbar: Abbruch mit Meldung" || fail "neues Image im Commit bleibt unbemerkt"
expect "neues Image im Commit: kein pull, kein up" "0" "$(grep -c '^docker compose \(pull\|up\)' "$WORK/fake.log")"
expect "neues Image im Commit: Konfiguration zurückgespielt" "$ALT_INHALT" "$(content)"

setup_cfg ghcr.io/nickheymann/alt:1 ghcr.io/nickheymann/neu:1
run_full FAKE_COMPOSE_FROM_FILE=1 FAKE_NGINX_HASH="$HN" FAKE_MANIFEST_MISSING="ghcr.io/nickheymann/alt:1" FAKE_LABEL=1111111111111111111111111111111111111111; RC=$?
expect "Image im Commit entfernt, das alte war unlesbar: Deploy läuft" "0" "$RC"
[ "$RC" -eq 0 ] || tail -5 "$WORK/full.out"
expect "altes Image wurde nicht geprüft, neues schon" "1" "$(grep -c '^docker manifest inspect ghcr.io/nickheymann/neu:1' "$WORK/fake.log")"
expect "altes Image nicht geprüft" "0" "$(grep -c '^docker manifest inspect ghcr.io/nickheymann/alt:1' "$WORK/fake.log")"

echo "== Fehlerarten von manifest inspect werden unterschieden"
for fall in "FAKE_MANIFEST_TIMEOUT:Zeitüberschreitung:Manage Actions access" "FAKE_MANIFEST_NOTFOUND:nicht gefunden:Manage Actions access" "FAKE_MANIFEST_NETFAIL:nicht prüfen:Manage Actions access"; do
  var="${fall%%:*}"; rest="${fall#*:}"; want="${rest%%:*}"; notwant="${rest#*:}"
  setup_images
  EXTRA="$EXTRA_DIR" run_full FAKE_NGINX_HASH="$HN" "$var=ghcr.io/nickheymann/extra:latest"; RC=$?
  [ "$RC" -ne 0 ] && grep -q "$want" "$WORK/full.out" && ! grep -q "$notwant" "$WORK/full.out" \
    && ok "$var: Meldung '$want', ohne Paketrechte-Hinweis" || fail "$var: falsche Meldung"
  expect "$var: kein pull, kein up" "0" "$(grep -c '^docker compose \(pull\|up\)' "$WORK/fake.log")"
done
}
image_suite

echo "== GHCR-Anmeldeordner fehlt, ist Symlink oder leer: Abbruch vor jeder Änderung, kein Docker-Aufruf"
for fall in fehlt symlink leer config-symlink; do
  setup; : > "$WORK/fake.log.dc"
  SAVE="$WORK/ghcr-weg"; rm -rf "$SAVE"; mv "$GHCR_DC_TEST" "$SAVE"
  case "$fall" in
    fehlt) ;;
    symlink) ln -s "$SAVE" "$GHCR_DC_TEST" ;;
    leer) mkdir -m 700 "$GHCR_DC_TEST"; : > "$GHCR_DC_TEST/config.json" ;;
    config-symlink) mkdir -m 700 "$GHCR_DC_TEST"; ln -s "$SAVE/config.json" "$GHCR_DC_TEST/config.json" ;;
  esac
  run_full FAKE_NGINX_HASH="$HN"; RC=$?
  [ "$RC" -ne 0 ] && ok "$fall: Lauf rot" || fail "$fall: Lauf nicht rot"
  grep -q 'Nichts ausgerollt' "$WORK/full.out" && ok "$fall: Meldung nennt: nichts ausgerollt" || fail "$fall: keine Meldung"
  expect "$fall: kein Docker-Aufruf" "0" "$(wc -l < "$WORK/fake.log.dc" | tr -d ' ')"
  expect "$fall: Dateien unverändert" "compose alt|nginx alt|" "$(content)"
  rm -rf "$GHCR_DC_TEST"; mv "$SAVE" "$GHCR_DC_TEST"
done

echo "== Ordnername ungültig oder außerhalb des Grundpfads: Abbruch vor jeder Änderung"
for name in "$WORK/fremd/x-1-abcdef012345-a1" "$GHCR_BASIS_TEST/Test-1-abcdef012345-a1" "$GHCR_BASIS_TEST/test-1x-abcdef012345-a1" "$GHCR_BASIS_TEST/" ""; do
  setup; : > "$WORK/fake.log.dc"
  GHCR_DC_VALUE="$name" run_full FAKE_NGINX_HASH="$HN"; RC=$?
  [ "$RC" -ne 0 ] && ok "Name '$name': Lauf rot" || fail "Name '$name': Lauf nicht rot"
  expect "Name '$name': kein Docker-Aufruf" "0" "$(wc -l < "$WORK/fake.log.dc" | tr -d ' ')"
done

echo "== Mutantenprobe Frühprüfung"
mut_image() { # name sed-ausdruck
  local p0=$PASS f0=$FAIL wf0="$WF"
  sed -e "$2" "$WF" > "$WORK/wf-mut.yml"
  if cmp -s "$WF" "$WORK/wf-mut.yml"; then PASS=$p0; FAIL=$f0; fail "Mutant $1 ändert den Workflow nicht"; return; fi
  WF="$WORK/wf-mut.yml"; image_suite > /dev/null 2>&1; WF="$wf0"
  local rot=$((FAIL - f0)); PASS=$p0; FAIL=$f0
  if [ "$rot" -gt 0 ]; then ok "Mutant $1: $rot Prüfungen rot"; else fail "Mutant $1 bleibt grün"; fi
}
mut_image 'nur Hauptpfad geprüft' '/all="\$all"\$/d'
mut_image 'Prüfung wieder vor den server-config-files' '/^ *early_image_check || exit 1$/d; s#^\( *\)IFS=.,. read -r -a CONFIG_ENTRIES#\1early_image_check || exit 1; IFS="," read -r -a CONFIG_ENTRIES#'
mut_image 'alle Fehler als Paketrechte gemeldet' 's#if \[ "\$rc" -eq 124 \] || \[ "\$rc" -eq 137 \]; then#if false; then#; s#elif printf .%s. "\$err" | grep -qiE .denied[^;]*; then#elif true; then#'
mut_image 'Frühprüfung entfernt' 's#^\( *\)early_image_check || exit 1#\1:#'
mut_image 'build:-Dienste mitgeprüft' 's#!build && ##'
mut_image 'Docker-Hub-Images mitgeprüft' 's# && img ~ /^ghcr\\.io\\//##'
echo "== Ergebnis: $PASS ok, $FAIL fehlend"
[ "$FAIL" -eq 0 ]
