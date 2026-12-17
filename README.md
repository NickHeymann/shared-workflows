# shared-workflows

Reusable GitHub Actions workflows for all NickHeymann projects.
**All CI/CD runs on a self-hosted Hetzner runner — no GitHub Actions minutes, no paid plan.**

## Why self-hosted

GitHub-hosted Actions minutes are billing-capped. Instead, every repo's build/test/deploy
runs on a self-hosted runner on the Hetzner server (`46.224.6.69`), one lean Docker
runner container per repo (~50 MB idle). This costs nothing per run.

`deploy-hetzner.yml` **defaults `runner: self-hosted`** — a repo using this workflow
needs no `runner:` input to get self-hosted CI.

---

## Onboarding a NEW project (do this once per repo)

1. **Provision a runner for the repo** (from your Mac, `gh` logged in):
   ```bash
   ~/.claude/scripts/ci/provision-runner.sh <repo-name>
   ```
   This registers a self-healing runner container (`gha-runner-<repo>`) on Hetzner.
   It uses a PAT (`gh auth token`) so it re-registers automatically after reboots —
   no expiring registration token to babysit.

2. **Set the two repo secrets** (the deploy job needs them):
   ```bash
   GHCR=$(~/.claude/scripts/credential-helper.sh github-ghcr)
   echo "$GHCR" | gh secret set GHCR_TOKEN --repo NickHeymann/<repo>
   # SSH_PRIVATE_KEY: the deploy key for root@46.224.6.69 (copy from a working repo if new)
   ```
   `GHCR_TOKEN` lets the server pull the freshly-built image from ghcr.io.
   **Expired `GHCR_TOKEN` is the #1 cause of `denied: denied` at the deploy step.**

3. **Reference the shared deploy workflow** in `.github/workflows/deploy.yml`:
   ```yaml
   jobs:
     deploy:
       uses: NickHeymann/shared-workflows/.github/workflows/deploy-hetzner.yml@main
       permissions: { contents: read, packages: write }
       with:
         image-name: nickheymann/<repo>
         deploy-path: /opt/apps/<repo>-production
         # runner: self-hosted is the DEFAULT — no need to set it.
       secrets: inherit
   ```

4. **If the repo has a `tests:` job**, use the containerized self-hosted pattern
   (template: `~/.claude/scripts/ci/TEMPLATE-test-job-self-hosted.yml`, or run
   `~/.claude/scripts/ci/migrate-deploy-yml.py .github/workflows/deploy.yml`).
   The lean runner host has no PHP/Node, so tests run in a `php:8.4-cli` container.

5. **If the repo has a `security-scan.yml`**, use the self-hosted version
   (`~/.claude/scripts/ci/TEMPLATE-security-scan-self-hosted.yml`) — it runs
   trivy/gitleaks/npm-audit as direct CLI calls (the GitHub-Marketplace security
   actions break on self-hosted due to artifact-upload path assumptions).

That's it. Push to `main` → build+test+deploy on Hetzner, zero Actions minutes.

---

## Key facts / gotchas (hard-won)

- **Runner = PAT-based, self-healing.** `provision-runner.sh` writes `ACCESS_TOKEN`
  (a PAT) into `/opt/apps/gha-runner-<repo>/.env`; the myoung34/github-runner image
  mints a fresh registration token on every start. A registration-token-based runner
  (the old way) dies after ~1h on restart with a 404 — don't use it.
- **`NickHeymann` is a User account, not an Org** → GitHub has no shared/org runners
  here. Hence one runner container per repo (cheap, ~50 MB idle each).
- **Containerized test job** uses a manual git checkout (not `actions/checkout`) because
  JS actions need node20 from the runner externals, unreachable inside a `container:` job
  under Docker-out-of-Docker. The checkout wipes the reused workdir (non-ephemeral runner)
  and passes the token via `http.extraheader`, never in the remote URL.
- **`memory_limit`** is set via an ini file in the test container (Pest runs each test in
  a subprocess; a per-process `-d memory_limit` does NOT propagate).
- **`--ignore-platform-reqs`** on `composer install` in CI: the lean container omits
  redis/pgsql/imagick etc. that locked deps declare; tests run on sqlite.
- **Server resources:** Ollama holds ~8 GB RAM and CPU spikes during inference, so CI
  builds are slow and should run roughly one at a time. Builds still complete (buildkit
  is disk-backed); they're just not fast.
- **Runner ops on the server:**
  ```bash
  docker ps --filter name=gha-runner            # list runners
  docker logs gha-runner-<repo> --tail 20       # runner log
  cd /opt/apps/gha-runner-<repo> && docker compose up -d   # restart
  ```

## Deploy startet Zustandsdienste nicht neu (`stateful-services`)

Bisher lief im Deploy `docker compose up -d --force-recreate` ohne Dienstliste und
erzeugte bei jedem Deploy auch Redis und Datenbanken neu. Folge: kurzzeitig
„Connection refused“, Queue-Worker und Scheduler verloren Läufe (EQUON, 16.11. bis 19.11.).

Neue optionale Eingabe `stateful-services` (Ausschlussliste, Dienstnamen aus der
`compose.yml`, durch Leerzeichen, Komma oder Zeilenumbruch getrennt). Standard:
`redis valkey keydb memcached postgres postgresql pgsql db database mysql mariadb mongo mongodb rabbitmq minio`.

Ablauf je Deploy-Pfad (auch `extra-deploy-paths`):

1. `docker compose up -d <Zustandsdienste>`: Compose erzeugt einen Dienst nur neu, wenn
   sich Image oder Konfiguration geändert haben, fehlende Dienste werden gestartet.
   Ein geändertes Redis- oder Postgres-Image wird also trotzdem übernommen.
2. `docker compose up -d --force-recreate --no-deps <übrige Dienste>`: Anwendungsdienste
   (app, queue, scheduler, ...) wie bisher zwangsweise neu.

`stateful-services: ''` stellt das alte Verhalten wieder her. Heißt der Redis- oder
Datenbankdienst eines Repos anders als in der Liste, den Namen in `stateful-services`
ergänzen (die Eingabe ersetzt den Standard, also die Standardliste mitgeben).
Verfügbar ab der Version, die diese Änderung trägt (siehe Tag-Liste im PR); ältere Tags
behalten das alte Verhalten.

## Quick-Deploy: Basis-Vermerk und Guards

Der Quick-Deploy (Views, Sprachdateien, CSS/JS, Bilder ohne Image-Build) ist nur aktiv,
wenn das Repo `app-container` setzt.

**Quick-Liste statt Full-Liste (fail closed).** `detect-changes` führt eine ausdrückliche Liste der
Pfade, die der Quick-Deploy wirklich ausrollt. Quick ist ein Deploy nur, wenn jede geänderte Datei
darauf steht, jede andere Datei (auch neue, unbekannte Pfade) führt zum Full-Deploy, und der Lauf
nennt im Log die auslösende Datei (`Full build required due to: <datei> (<grund>)`):
- `resources/views/**` (rsync, `docker cp`), `lang/**` (nur wenn `lang/` im Stand existiert)
- `resources/css/**`, `resources/js/**` (Eingaben des Vite-Builds) und `public/build/**`, jeweils nur
  mit gesetztem `public-volume-path` (nur dann kopiert der Quick-Deploy `public/build` ans Ziel)
- `public/images/**` nur mit `public-volume-path`
- Nur Neuanlagen und Änderungen: der Quick-Deploy kopiert additiv (`docker cp`, `cp -r`), gelöschte
  oder umbenannte Dateien blieben am Ziel liegen und führen deshalb immer zum Full-Deploy
- Alles andere ist Full: `Dockerfile`, `docker/`, `docker-entrypoint.sh`, Compose-Dateien, `scripts/`,
  `resources/` außer views, css und js, `public/` außer build und images, Wurzeldateien, `nginx.conf`
  (wird auch vom Full-Deploy nicht ausgerollt, die Warnung bleibt). Folge: eine reine Doku-Änderung
  (README) löst einen Full-Deploy aus.
- Das Diff läuft mit `--no-renames` (Umbenennung zählt als Löschung plus Neuanlage, der alte Pfad wird
  mitgeprüft). Eine leere Liste (Wiederholung desselben Commits) bleibt Quick.

**Basis statt Vorgänger-Commit.** Früher verglich `detect-changes` nur `HEAD~1` mit `HEAD`.
Brach `concurrency: cancel-in-progress` (oder ein Handabbruch, ein Fehlschlag) den Lauf
für Commit A ab und der Folge-Commit B enthielt nur Views oder `nginx.conf`, übertrug der
Quick-Deploy von B nur B's Diff: die PHP-Änderungen von A kamen nie an, obwohl `main` grün
meldete (nickheymann-tall, 76681c7 und e0988ad, 21.11.2026).

Jetzt gilt ein Basis-Vermerk am Ziel (`<deploy-path>/.quick-deploy-basis`, nur bei gesetztem
`app-container`):

- Er wird **vor der ersten Änderung am Ziel gelöscht** (Full-Deploy vor `docker compose pull`,
  Quick-Deploy vor dem ersten `docker cp`). Bricht ein Lauf ab oder scheitert, bleibt kein
  veralteter Vermerk gültig.
- Er wird **erst nach vollständigem Erfolg neu geschrieben** (atomar über `.tmp` + `mv`):
  Full-Deploy nach compose up, post-deploy-commands und Extra-Pfaden, mit der Revision aus dem
  Label `org.opencontainers.image.revision` des laufenden App-Containers (der Build setzt es auf
  `github.sha`), also gebunden an das wirklich gestartete Image und nicht an einen Lauf, dessen
  `:latest` überschrieben wurde. Quick-Deploy nach Kopieren und gelungenem OPcache-Reset
  (scheitert der Reset, bleibt der Vermerk weg).
- Der Quick-Deploy beansprucht den Vermerk per atomarem Umbenennen und vergleicht ihn mit der
  Basis, auf der `detect-changes` entschieden hat. Hat ein anderer Deploy den Stand am Ziel
  inzwischen geändert (Vermerk weg oder anders), bricht er rot ab, ohne etwas auszurollen. Er
  überschreibt nie einen Vermerk, den ein anderer Deploy inzwischen gesetzt hat. Der Full-Deploy
  löscht zusätzlich die Vermerke seiner Extra-Pfade.
- Der gesamte schreibende Teil von Quick- und Full-Deploy läuft unter einer Sperre je Pfad
  (`flock` auf `<pfad>/.deploy.lock`, util-linux ist am Server vorhanden). Der Full-Deploy sperrt
  Hauptpfad und Extra-Pfade, sortiert (kein Verklemmen bei vertauschten Pfaden). Die Sperre hält
  ein eigener Hilfsprozess, der endet, sobald das Deploy-Skript endet: Hintergrundprozesse aus
  `pre-/post-deploy-commands` erben sie nicht. Ein zweiter Lauf wartet mit Frist (Quick 120 s,
  Full 300 s je Pfad) und scheitert danach laut, er läuft nie parallel. Ein nach einem
  GitHub-Abbruch weiterlaufendes Deploy-Skript hält die Sperre bis zu seinem Ende.
  Temporäre Vermerk-Dateien sind laufbezogen (`.tmp.<PID>`).
- Staging am Server je Lauf: `/tmp/quick-deploy-<run_id>-<run_attempt>-<Zufall>-a<aktueller Versuch>` (Name aus `detect-changes`, je Aufruf eindeutig, auch bei
  Matrix-Aufrufen und Teil-Reruns) statt eines festen Pfads, damit gleichzeitige Quick-Deploys nichts vertauschen. Ein Schritt
  `Remove staging dir on server` (`if: always()`) räumt es auch bei Fehler oder Abbruch auf.
- Schutz gegen alte Wiederholungen: Ist der zu deployende Commit ein Vorfahr des Vermerks
  (`git merge-base --is-ancestor`), bricht `detect-changes` mit klarer Meldung ab (gilt damit für
  Quick und Full, nur wenn ein Vermerk existiert). Gleicher Commit (Rerun desselben Stands) läuft
  normal. Lässt sich die Historie nicht vollständig laden, bricht der Lauf ab. Der Full-Deploy prüft unter der
  Server-Sperre erneut, dass der Vermerk noch der geprüfte ist (sonst Abbruch, Lauf wiederholen). Für einen bewussten Rückschritt: Revert-Commit pushen oder den Vermerk am Ziel löschen.
- `docker compose pull` wird bei dem Fehler `NotFound: content digest` (und `lease does not exist`) des
  containerd-Image-Speichers höchstens dreimal im Abstand von 15 Sekunden wiederholt, mit lauter
  Warnung je Versuch und Fehlermeldung nach dem dritten. Ursache ist ein gleichzeitiger
  `docker image prune` auf dem gemeinsamen Server, der die Lease eines laufenden Pulls löscht
  (moby/moby#53321). Als Sicherheitsnetz gilt dasselbe für `failed commit on ref` und
  `failed to extract layer`, jeweils nur zusammen mit `no such file or directory` (so zeigte sich
  die Lease-Löschung am 11.11. und 24.11.). Jeder andere Pull-Fehler schlägt sofort fehl.
- **Hostweite Docker-Sperre** (eigentliche Ursache dieser Fehler): Der Full-Deploy hält
  `/var/lock/docker-image.lock` **geteilt** (`flock -s`, Frist 300 s) von vor dem Einspielen der
  Konfigurationsdateien und `docker compose pull` bis nach `compose up`, Post-Deploy-Befehlen und
  Extra-Pfaden. Das Server-Skript `daily-disk-cleanup.sh` (Cron alle 15 Minuten) und jedes andere
  Aufräumen (`docker image prune`, `builder prune`) hält sie **exklusiv**. So läuft kein Prune mitten
  in einem Pull. Ist die Sperre nach 300 s nicht frei, bricht der Deploy laut ab, bevor etwas
  ausgerollt oder verändert ist. Das Aufräumen am Ende des Deploys gibt die geteilte Sperre frei,
  nimmt sie exklusiv (60 s) und wird bei Frist mit Warnung übersprungen. Die Sperrdatei gehört dem
  Prune-Skript: der Deploy legt sie nie an. Fehlt sie, meldet er das laut und läuft ohne hostweite
  Sperre (dann schützt nur die Wiederholung); ist sie nicht lesbar, bricht er laut ab. Für `flock -s`
  genügt Leserecht (am Server root, 644). Der Quick-Deploy ist unverändert und hält die Sperre nicht
  (offener Folgeschritt: sein Pull der Basis-Images im `docker run`).
- `nginx.conf` wird von keinem der beiden Deploys ausgerollt (am Server von Hand gepflegt). Ändert
  sich die Datei, meldet der Lauf das als Warnung und in der Zusammenfassung, statt sie still als
  ausgerollt zu führen.
- `detect-changes` liest den Vermerk per ssh und diffet `Basis..HEAD`. Der Full-Deploy läuft (fail
  closed), wenn der Vermerk fehlt, kein 40-stelliger SHA ist, nicht lesbar ist oder der
  Basis-Commit nicht abrufbar ist. Folge: der erste Deploy nach der Umstellung auf eine Version
  mit Basis-Vermerk ist immer ein Full-Deploy (Vermerk fehlt noch), ebenso der Deploy nach jedem
  abgebrochenen oder fehlgeschlagenen Lauf.

Eine Wiederholung eines alten Laufs setzt den Vermerk auf dessen Commit zurück (der Stand am
Ziel ist dann tatsächlich der alte); der nächste Push holt die Differenz nach.

**`public/images/` ist optional.** Wie `lang/` wird das Verzeichnis nur hochgeladen und
kopiert, wenn es im Repo existiert (master-admin hat keins im Git; ohne Guard brach der
rsync-Schritt ab).

Test (Trockenlauf des Shell-Teils gegen ein Attrappen-Repo, loest keinen Deploy aus):
`tests/test-quick-deploy.sh` (Voraussetzung: bash, git, ruby). Mit einer älteren Fassung der
Workflow-Datei als Argument muss er rot werden.

**Ausdrucksgrenze (GitHub, 21000 Zeichen).** Ein `run:`- oder `script:`-Block mit `${{` zählt für
GitHub als ein Ausdruck; über 21000 Zeichen (nach dem Ausrücken) lehnt GitHub die ganze Datei ab
(Lauf ohne Jobs, "workflow file issue"), actionlint meldet das nicht. Darum steht im
ssh-Skript des Full-Deploys kein `${{`: die Werte kommen als `IN_*` über `env:` des Schritts und
`envs:` der ssh-Action (drone-ssh setzt sie als `export NAME='Wert'`, Einfachklammern maskiert,
Zeilenumbrüche und Leerzeichen bleiben erhalten). `pre-deploy-commands` und `post-deploy-commands`
laufen per `eval` im selben Skript. Neue Werte also immer so übergeben, nie als `${{ }}` ins Skript.
Test: `tests/test-expression-length.sh` (rot ab 21000, Warnung ab 18000; Rotprobe mit der Fassung
von v1.8.1 muss rot werden).

## nginx-Konfiguration ausrollen (`nginx-config.yml`)

Eigener wiederverwendbarer Workflow, unabhängig von der Version von `deploy-hetzner.yml`
(Opt-in: Repos ohne Aufruf ändern sich nicht). Für Seiten, deren nginx-Datei am Server als
Einzeldatei in den Container eingehängt ist (`/opt/apps/<app>/nginx.conf`) und bisher von Hand
gepflegt wurde. Als zweiter Job nach dem Deploy aufrufen:

```yaml
  nginx-config:
    needs: deploy
    uses: NickHeymann/shared-workflows/.github/workflows/nginx-config.yml@v2.2.0
    with:
      nginx-config: nginx.conf
      nginx-server-path: /opt/apps/<app>/nginx.conf
      nginx-container: <app>-nginx
    secrets: inherit
```

Ablauf am Server: sha256 der Repo-Datei gegen die Serverdatei. Gleich: nichts tun. Verschieden:
Sicherung `<datei>.bak-<UTC-Zeitstempel>`, neue Fassung in dieselbe Inode schreiben (`cat neu > datei`,
kein `mv`, sonst sähe der Bind-Mount sie nicht), Kontrolle, dass der Container die neue Fassung liest,
`nginx -t`, dann `nginx -s reload` (kein Neustart). Ab v2.2.0 gilt der Reload erst als gelungen, wenn der
Master mit gleicher PID läuft, alle Worker neu sind (bis 20 s) und das Container-Protokoll seit dem Reload kein
`[emerg]`, `[alert]` oder `[crit]` zeigt. Scheitert ein Schritt nach dem Schreiben, wird die
Sicherung zurückgeschrieben, die alte Fassung neu geladen (mit demselben Nachweis wie der Vorwärtsweg, noch unter der
Sperre) und der Lauf wird rot; das gilt auch bei Abbruch durch TERM, HUP oder INT. Der Lauf nimmt dieselbe
Sperre wie `deploy-hetzner.yml` (`flock` auf `<deploy-path>/.deploy.lock`, 300 s Frist); optionaler Input
`deploy-path`, ohne Angabe der Ordner von `nginx-server-path`. Nie geschrieben wird bei leerer Datei, Pfad außerhalb
`/opt/apps/` oder Geheimnis-Muster in der Datei. Die gemeinsame Sperre gilt nur, wenn der Deploy sie selbst nimmt:
`deploy-hetzner.yml` sperrt nur bei gesetztem `app-container` oder `server-config-files` (und ab v1.7.x; `@v1`
enthält keine Sperre). Sonst schützt sie nicht vor einem gleichzeitig laufenden Deploy. Alte Sicherungen räumt der Workflow nicht auf.
Vorbedingung beim Aufnehmen: die Repo-Datei ist Byte für Byte die Serverdatei, sonst rollt der erste
Lauf eine abweichende Serverfassung zurück. Test: `tests/test-nginx-config.sh`.
Der ältere Weg `server-config-files` mit `nginx-config-container` in `deploy-hetzner.yml` (ab v1.8.0)
tauscht die Datei mit neuer Inode aus und braucht einen Neustart des Containers; die beiden Wege nicht
für dieselbe Datei mischen.

Ab v2.2.1 leert `nginx-config.yml` am Ende (bei jedem Ausgang) das Arbeitsverzeichnis des Runners. Grund: Der Runner ist
nicht flüchtig, und der Sparse-Checkout dieses Workflows (nur die nginx-Datei) blieb als `core.sparsecheckout=true`
zurück. Der nächste `actions/checkout@v4` stellte die übrigen Dateien dann nicht wieder her, der Docker-Build des
folgenden Deploys scheiterte mit „failed to read dockerfile“. Das fiel nur auf, wenn kein anderer Job desselben Repos
vorher das Verzeichnis neu anlegte (Testjob mit manuellem Checkout); mit dem Umzug der Tests auf den PC-Runner (T10)
wurde es sichtbar. Scheitert das Leeren, wird der Lauf rot (nach dem Einspielen, laut). Ein bereits verseuchter Runner heilt sich nicht selbst, weil `nginx-config` am Deploy hängt: einmal das Verzeichnis leeren (im Repo ein Job vor dem Deploy). Beleg und Test: `tests/test-sparse-checkout-rest.sh`. Repos mit `nginx-config` auf einem älteren Tag
bekommen den Fehler erst, wenn ihre Tests nicht mehr auf dem Hetzner-Runner laufen: vorher auf v2.2.1 heben.

## Optionale Eingabe `environment`

Neue optionale Eingabe `environment` (Typ string, Standard `''`) in `nginx-config.yml`. Sie setzt
`environment: ${{ inputs.environment }}` an dem Job `nginx-config`. Mit dem Namen eines GitHub-Environments
des aufrufenden Repos bekommen diese Jobs dessen Environment-Secrets und Schutzregeln.

- Der Name allein genügt nicht: Der Aufrufer muss `secrets: inherit` setzen. Die Vorlage deklariert keine
  Secrets unter `on.workflow_call.secrets`, eine ausdrückliche Übergabe von `SSH_PRIVATE_KEY` lehnt GitHub deshalb ab.
  Ohne Weitergabe bleibt der Wert leer. Ein Environment-Secret hat Vorrang vor dem gleichnamigen Repo-Secret.
- Ein Aufrufer ohne die Eingabe bleibt unverändert: der Standard ist leer. Probe P4 (kathrin-coaching-tall, Lauf
  50135566594, 17.12.2026): leerer und fehlender Wert banden in einem Probe-Job gleicher Form kein Environment und
  erzeugten kein Deployment. Geprüft wurde der Probe-Job, nicht die Jobs dieser Vorlage selbst.
- Das Environment gilt nur an den Jobs im wiederverwendeten Workflow, nicht am aufrufenden Job.
- Die GitHub-Dokumentation beschreibt den leeren Wert bei `jobs.<job_id>.environment` nicht ausdrücklich.
- Achtung: Ein falsch geschriebener Name legt im aufrufenden Repo still ein ungeschütztes Environment an.
  Das Environment vorher anlegen.

Aufrufbeispiel:

```yaml
jobs:
  deploy:
    uses: NickHeymann/shared-workflows/.github/workflows/nginx-config.yml@<tag>
    with:
      environment: <name>
      # weitere Eingaben wie bisher
    secrets: inherit
```

## Tooling (on the Mac, ~/.claude/scripts/ci/)

| Script | Purpose |
|---|---|
| `provision-runner.sh <repo>` | Register/repair a self-healing runner for a repo |
| `migrate-deploy-yml.py <file>` | Convert a deploy.yml's test job → self-hosted + set runner |
| `migrate-repo-workflows.sh <repo>` | Migrate deploy + security-scan + dependabot for a repo |
| `TEMPLATE-test-job-self-hosted.yml` | Canonical containerized test job |
| `TEMPLATE-security-scan-self-hosted.yml` | Self-hosted security scan (direct tool calls) |
