# Executor-Vertrag: Bestandsaufnahme

Karte: k33, Schritt 1 (read-only). Gegenstand ist `bin/simpici-executor` (387 Zeilen
Bash) so, wie er implementiert ist, nicht so, wie er dokumentiert ist. Zweck: Grundlage
für die Entscheidung, ob der Executor als Bun-Programm hinter einem getty-bun-Starter
neu geschrieben wird, und für die Black-Box-Tests aus Schritt 2.

## Methode und Stand

- Quelle gelesen: `bin/simpici-executor`, `action/action.yml`, `action/run.sh`,
  `lib/SimpiCI/Runner.pm`, `lib/SimpiCI/Worker.pm`, `lib/SimpiCI/Role/Secrets.pm`,
  `lib/SimpiCI/Dispatcher.pm` (reservierte Namen), `docs/executor.md`, die Tests
  `t/30`–`t/35`, `t/62`, `t/70`–`t/85` und `t/action-runner.sh`.
- Zeilennummern beziehen sich auf den Stand von `5a1b7f3`.
- Grundlinie: `prove -lr t/` grün (49 Dateien, 2584 Tests), `bash t/action-runner.sh`
  grün. Host: GNU Bash 5.2.37, GNU coreutils 9.7.
- Verhalten, das kein Test zeigt, wurde mit einem Stub-`docker` gegen den echten
  Executor im Scratch-Verzeichnis nachgeprüft; solche Stellen sind mit
  „(nachgeprüft)“ markiert. Nur aus dem Code gelesene Aussagen tragen
  „(aus dem Code)“, wo es darauf ankommt.

Legende der Abdeckung:

| Kürzel | Bedeutung |
| --- | --- |
| **T** | ein Test in `prove -lr t/` behauptet es (Test genannt) |
| **S** | nur `t/action-runner.sh` behauptet es (läuft nur im CI-Job `.cicd/perl+5.40+test.unit.sh`, vgl. k31) |
| **Q** | nur ein Quelltext-Scan behauptet es (`t/62-grant-validation.t` liest den Executor als Text) |
| **—** | nichts behauptet es |

„Teilweise“ heißt: ein Test berührt den Punkt, legt aber nicht alles fest, was ein
Port reproduzieren müsste.

---

## 1. Aufruf und Laufzeitumgebung

### V1 Aufruf, Shell, Argumente

- **Was.** Programm ohne Argumentparser; Argumente werden ignoriert (`action/run.sh`
  reicht `"$@"` durch, der Executor liest sie nie). Konfiguration nur über die
  Umgebung. Shebang `#!/usr/bin/env bash`, `set -euo pipefail`. Benötigt Bash ≥ 4.3
  (`wait -n`, negative Array-Indizes `${parts[-1]}`/`unset 'parts[-1]'`, `${user,,}`),
  außerdem `mktemp`, `cp`, `sort`, `cut`, `uniq`, `tee`, `tail`, `date`, `cat` und die
  `docker`-CLI im `PATH`.
- **Wo.** `bin/simpici-executor:1-2`; `action/run.sh:3` (`exec "$(cd "$(dirname
  "$0")/.." && pwd)/bin/simpici-executor" "$@"`); `action/action.yml:8-9` (`shell:
  bash`). Runner: `Runner.pm:54-62` sucht `bin/simpici-executor` relativ zum
  Arbeitsverzeichnis (muss `-x` sein), sonst `simpici-executor` im `PATH`;
  `Runner.pm:288` startet ihn per `exec` ohne Argumente, `Runner.pm:276` mit dem
  Checkout als Arbeitsverzeichnis, `Runner.pm:277` mit `%ENV` des Supervisors plus den
  Variablen aus V5, `Runner.pm:283-284` mit stdout und stderr angehängt an das Log des
  Laufs; stdin wird vom Supervisor geerbt. Worker: `bin/simpici-worker:21,29`
  (`--executor`), `Worker.pm:394` reicht `runner_script` weiter.
- **Abdeckung.** T: `t/80-executor.t` (über `action/run.sh` und direkt), `t/76-worker-stop.t`
  (echter Executor unter Worker und Runner). Die Runner-Tests `t/30`–`t/35` und die
  Worker-Tests `t/70`–`t/78` außer `t/76` benutzen Stub-Executoren.
- **Plattform.** macOS liefert Bash 3.2: der Executor läuft dort heute nicht. Windows
  nur unter Git Bash (Composite Action mit `shell: bash`). Der Runner selbst ist
  POSIX-only (`fork`, `setpgid`, `kill -PGID`), unabhängig vom Executor.

### V2 umask 077 und Dateirechte

- **Was.** `umask 077` vor allem anderen: das Temp-Verzeichnis, `outputs/`,
  `artifacts/`, die Job-Verzeichnisse, das Staging und `event.json` entstehen mit
  `0700` bzw. `0600`. Folge (implizit): ein Job-Container, der nicht als root (bzw.
  nicht als die UID des Executors, etwa unter rootless Podman) läuft, kann weder
  `/output`, `/artifacts`, `/cicd` noch `/run/simpici/event.json` lesen oder
  beschreiben. Dateien, die ein root-Container schreibt, gehören auf dem Host root.
- **Wo.** `bin/simpici-executor:3`, wiederholt in `:183`.
- **Abdeckung.** — (nachgeprüft: Temp-Verzeichnis und Staging `700`, `event.json` `600`).
- **Plattform.** Windows kennt keine umask; Rechte sind ACLs. Docker Desktop
  (macOS/Windows) bildet Besitz und Rechte von Bind-Mounts eigenständig ab.

### V3 Temporäres Arbeitsverzeichnis und sein Layout

- **Was.** `mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/simpici.XXXXXXXX"`. Der
  Elternordner muss existieren. Der Executor löscht das Verzeichnis nie. Layout:

  | Pfad unter `simpici.XXXXXXXX/` | Inhalt |
  | --- | --- |
  | `event.json` | Ereignisdatei (V7) |
  | `cicd/` | Staging des effektiven `.cicd` (V9) |
  | `provider.<n>/`, `provider.<n>.cid` | Ausgabe und cidfile des n-ten Providers (ab 0) |
  | `plan` | Plan (V14) |
  | `outputs/<phase>/<job>/` | `/output` des Jobs |
  | `artifacts/<phase>/<job>/` | `/artifacts` des Jobs, später `/inputs/<phase>/<job>` |
  | `<phase>.<job>.cid` | cidfile des Job-Containers |
  | `log.<phase>.<job>` | rohe, ungefilterte Ausgabe des Jobs (stdout+stderr) |
  | `rc.<phase>.<job>`, `dur.<phase>.<job>` | Exit-Code und Dauer in Sekunden |
  | `summary_rows`, `summary_fails` | Bausteine der Step-Summary (V26) |

  Implizit für den Worker: alles, was der Executor schreibt, liegt unter
  `RUNNER_TEMP`. Der Worker setzt `RUNNER_TEMP=<root>/tmp/<run>` und löscht das
  Verzeichnis nach dem Lauf, weil die Logs dort Secret-Werte enthalten können.
- **Wo.** `bin/simpici-executor:7-9, 191, 207, 210, 232, 245-246, 299, 302, 307-308,
  317`. Worker: `Worker.pm:383-386` (setzt `RUNNER_TEMP`), `Worker.pm:184`
  (`run_directories` → `tmp` wird geräumt).
- **Abdeckung.** Teilweise: `t/84`, `t/85` durchsuchen das Temp-Verzeichnis nach
  Dateien; `t/81` nutzt die Host-Pfade der Artefakte über den Mount. Dass nichts
  außerhalb von `RUNNER_TEMP` landet: —. `t/75` und `t/77` bilden das Layout
  (`tmp/<run>/simpici.XXXXXXXX/log.publish.job`) mit einem Stub-Executor nach, prüfen
  also den Worker, nicht den Executor.
- **Plattform.** `mktemp`-Vorlage, `/tmp`-Default; unter Windows `%TEMP%` mit
  Laufwerksbuchstaben, der als Mount-Quelle übersetzt werden muss (V20).

### V4 Ermittlung des Workspace

- **Was.** `workspace = CICD_WORKSPACE || GITHUB_WORKSPACE || FORGEJO_WORKSPACE || $PWD`
  (jeweils „gesetzt und nicht leer“). Nicht geprüft: weder dass der Pfad absolut ist
  noch dass er existiert. Ein relativer Pfad wird von `docker -v` als Name eines
  Volumes gelesen und scheitert erst beim Containerstart; ein fehlender Pfad wird von
  einem rootful Docker-Daemon beim `-v` angelegt (aus dem Code / Docker-Verhalten).
  Ist `.cicd` im Workspace kein Verzeichnis, gibt es nur Provider-Jobs.
- **Wo.** `bin/simpici-executor:6, 193`. Runner setzt `CICD_WORKSPACE` und
  `GITHUB_WORKSPACE` auf den Checkout (`Runner.pm:182, 185`) und das
  Arbeitsverzeichnis (`Runner.pm:194, 276`).
- **Abdeckung.** — (alle Tests setzen `CICD_WORKSPACE`; `t/action-runner.sh` setzt
  `CICD_WORKSPACE` und `GITHUB_WORKSPACE` gleich, um eine äußere `CICD_WORKSPACE` zu
  überdecken; Rangfolge und `$PWD`-Rückfall prüft niemand).
- **Plattform.** Git Bash liefert `/c/...`, Docker unter Windows erwartet `C:\...`;
  die Schreibweise der Variablen (`CICD_WORKSPACE`) ist unter Windows
  case-insensitiv, in Bun über `process.env` aber case-sensitiv auszulesen.

---

## 2. Kontext und Ereignis

### V5 Kontextvariablen, Rangfolge und Defaults

- **Was.** Exportiert und später an Jobs weitergegeben (V21):

  | Variable | Herkunft (erste nicht-leere) | Default |
  | --- | --- | --- |
  | `CICD_RUN_NUMBER` | `CICD_RUN_NUMBER`, `GITHUB_RUN_NUMBER`, `FORGEJO_RUN_NUMBER` | `0` |
  | `CICD_SOURCE` | `CICD_SOURCE`, sonst `forgejo-actions` wenn `FORGEJO_ACTIONS` oder `FORGEJO_SERVER_URL` nicht leer | `github-actions` |
  | `CICD_EVENT` | `CICD_EVENT`, `GITHUB_EVENT_NAME`, `FORGEJO_EVENT_NAME` | `push` |
  | `CICD_REPOSITORY` | `CICD_REPOSITORY`, `GITHUB_REPOSITORY`, `FORGEJO_REPOSITORY` | `unknown` |
  | `CICD_CLONE_URL` | `CICD_CLONE_URL`, sonst `${GITHUB_SERVER_URL:-${FORGEJO_SERVER_URL:-}}/${CICD_REPOSITORY}.git` | `/unknown.git` (siehe D5) |
  | `CICD_REF` | `CICD_REF`, `GITHUB_REF`, `FORGEJO_REF` | leer |
  | `CICD_COMMIT` | `CICD_COMMIT`, `GITHUB_SHA`, `FORGEJO_SHA` | leer |
  | `CICD_BRANCH` | immer neu: Rest von `CICD_REF` hinter `refs/heads/` | leer |
  | `CICD_TAG` | immer neu: Rest von `CICD_REF` hinter `refs/tags/` | leer |

  `CICD_BRANCH`/`CICD_TAG` aus der Umgebung werden überschrieben. Die vom Runner
  gesetzten `CICD_EVENT_FILE` (Host-Pfad `runs/<run>/event.json`, mit `payload`) und
  `CICD_ROOT` (`<checkout>/.cicd`) liest der Executor nicht (D13). Werte werden nicht
  validiert (außer V7 und V8).
- **Wo.** `bin/simpici-executor:93-99, 131-135`. Runner: `Runner.pm:174-187`.
- **Abdeckung.** Teilweise: `t/85` (`GITHUB_REF` wird zum Feld `ref`), `t/84`
  (`FORGEJO_SERVER_URL`/`FORGEJO_REPOSITORY` und `GITHUB_SERVER_URL`/`GITHUB_REPOSITORY`
  ergeben die Clone-URL). Run-Nummer, Quelle samt Forgejo-Erkennung, Event-Default,
  Branch/Tag-Ableitung: —.
- **Plattform.** Reine String-Logik; unter Windows sind Umgebungsnamen
  case-insensitiv (`Cicd_Ref` und `CICD_REF` sind dieselbe Variable).

### V6 Clone-URL ohne Zugangsdaten

- **Was.** Der Benutzerteil zwischen `://` und dem letzten `@` vor dem ersten `/` wird
  entfernt, außer bei `ssh://`/`file://` (genau diese Schreibweise, klein) mit einem
  Benutzernamen ohne `:` und ohne `%3a` (case-insensitiv). Ohne Schema wird
  `user:pass@host:path` zu `host:path`. Dann eine Zeile auf stderr, die nichts von der
  URL nennt: `SimpiCI: CICD_CLONE_URL carried credentials; its user part is not passed
  on to the jobs`. Der Executor benutzt die URL sonst für nichts. Zwilling in Perl:
  `SimpiCI::Event->clone_url_without_credentials`.
- **Wo.** `bin/simpici-executor:100-130`.
- **Abdeckung.** T: `t/84-executor-clone-url.t` (13 akzeptierte und 18 zu bereinigende
  URLs, Gleichheit mit dem Perl-Zwilling, Token in keiner Ausgabe, Datei oder
  Container-Argument, Default aus Server-URL und Repository).
- **Plattform.** Bash-ERE über `regcomp` der libc und `${user,,}` sind
  locale-abhängig (`[A-Za-z]` kann in UTF-8-Locales mehr treffen, vgl. D3). JS-Regex
  ist backtracking-basiert, für diese Muster aber gleichwertig (greedy `[^/]*` vor `@`).

### V7 Die Ereignisdatei `event.json`

- **Was.** Vor jedem Container vollständig geschrieben, sonst gar nicht. Genau dieses
  Format (Felder in dieser Reihenfolge, zwei Leerzeichen Einzug, abschließender
  Zeilenumbruch):

  ```text
  {
    "source": "…",
    "event": "…",
    "repository": "…",
    "clone_url": "…",
    "ref": "…",
    "commit": "…"
  }
  ```

  Escaping nur von `\` und `"`. Ein Wert mit Steuerzeichen (unter `LC_ALL=C`
  `[[:cntrl:]]`, also Bytes `0x01`–`0x1f` und `0x7f`; NUL kann in Bash nicht vorkommen)
  beendet den Executor mit **65** und genau einer Zeile `SimpiCI: event field <feld>
  must not contain a line end or another control character`, ohne den Wert. Bytes ab
  `0x80` werden roh geschrieben; ungültiges UTF-8 ergäbe eine Datei, die kein gültiges
  JSON ist (aus dem Code). Keine `payload`. Host-Pfad `<tmp>/event.json` (`0600`),
  read-only gemountet nach `/run/simpici/event.json` für Provider und Jobs und dort als
  erstes Argument übergeben (V10, V19).
- **Wo.** `bin/simpici-executor:157-185`.
- **Abdeckung.** T: `t/85-executor-event-file.t` (sechs Werte, `"`/`\`/UTF-8, LF, CR,
  Tab je Feld → 65, kein Container, keine kaputte Datei, Meldung nennt Feld und nicht
  den Wert; gleiches für `GITHUB_REF`), `t/84` (Clone-URL in der Datei). Exaktes
  Layout und Feldreihenfolge: — (die Tests dekodieren JSON).
- **Plattform.** Byte- vs. String-Semantik: Bun liest `process.env` als UTF-16-Strings;
  ungültige Bytes aus der Umgebung würden beim Port anders behandelt.

### V8 Instanz und Container-Labels

- **Was.** Ist `SIMPICI_INSTANCE` nicht leer, muss es `^[0-9a-f]{32}$` sein (sonst
  `SimpiCI: invalid SIMPICI_INSTANCE`, Exit **64**) und `CICD_RUN_NUMBER` `^[0-9]+$`
  (sonst `SimpiCI: SIMPICI_INSTANCE needs a decimal CICD_RUN_NUMBER`, **64**). Dann
  trägt jeder Provider- und Job-Container `--label simpici.instance=<instance>` und
  `--label simpici.run=<instance>.<run>`. Ohne Instanz keine Labels. Die Prüfung liegt
  nach `mktemp` und der Clone-URL-Meldung, vor `event.json`.
- **Wo.** `bin/simpici-executor:137-155, 211, 302`. Runner: `Runner.pm:186`
  (`SIMPICI_INSTANCE`), `Runner.pm:190-192` (Datei `containers/<run>` mit dem
  Run-Label), `Runner.pm:430-436` (`container_label`), `Runner.pm:481-494` (sucht per
  `docker ps -aq --no-trunc --filter label=…`, Label-Regex mit `[1-9][0-9]*`).
- **Abdeckung.** T: `t/82-executor-labels.t` (Labels an Provider und Jobs, keine ohne
  Instanz, fünf ungültige Instanzen und eine ungültige Run-Nummer → 64 vor jedem
  Container); `t/76-worker-stop.t` (Ende-zu-Ende: Labels, Aufräumen per Label);
  `t/33-runner-containers.t` (Runner-Seite mit Stub).
- **Plattform.** Keine.

---

## 3. Jobermittlung und Plan

### V9 Staging des effektiven `.cicd`

- **Was.** `cp -rp "$workspace/.cicd/." "$staging/"`: der ganze Baum mit
  Unterverzeichnissen und Punktdateien, Modi und Zeitstempel erhalten, Symlinks als
  Symlinks (GNU `cp -r` folgt ihnen nicht). Der Checkout bleibt unberührt; das Staging
  wird `/cicd:ro` und ist `CICD_ROOT`.
- **Wo.** `bin/simpici-executor:187-195`.
- **Abdeckung.** Teilweise: `t/80` liest über den `/cicd:ro`-Mount den Inhalt des
  Skripts, das gewonnen hat.
- **Plattform.** Ausführbarkeitsbits (`cp -p`) gibt es auf NTFS nicht; ein Checkout
  unter Windows liefert sie nur aus dem Git-Index. Symlinks unter Windows. CRLF in
  `.sh`-Dateien bei `core.autocrlf`.

### V10 Provider

- **Was.** `SIMPICI_PROVIDERS` wird mit `read -r -a` an Leerraum getrennt – **nur die
  erste Zeile** (D6). Je Provider, in Listenreihenfolge, Index ab 0:
  - stderr `SimpiCI: provider <image>`;
  - `docker run --rm --cidfile <tmp>/provider.<n>.cid [Labels] --workdir /workspace
    -v <ws>:/workspace:ro -v <tmp>/event.json:/run/simpici/event.json:ro
    -v <tmp>/provider.<n>:/cicd-out -e CICD_PROVIDER_OUT=/cicd-out
    -e CICD_WORKSPACE=/workspace -e CICD_EVENT_FILE=/run/simpici/event.json
    -e CICD_SOURCE=… -e CICD_EVENT=… -e CICD_REPOSITORY=… -e CICD_REF=…
    -e CICD_BRANCH=… -e CICD_TAG=… -e CICD_COMMIT=… <image> /run/simpici/event.json`
    – ohne Run-Nummer, Clone-URL, Registry-Variablen, Secrets und Docker-Socket; das
    Argument ersetzt das `CMD` des Images;
  - Zusammenführung mit `cp -rpn` (kein Überschreiben): Repository vor erstem Provider
    vor zweitem.
  
  Ein Providerfehler beendet den Executor über `set -e` **mit dem Exit-Code des
  Providers** bzw. von `docker run` (D1). Der Image-String wird nicht geprüft; einer,
  der mit `-` beginnt, würde Option von `docker run` (D17). Provider laufen auch im
  Plan-only-Modus.
- **Wo.** `bin/simpici-executor:197-223`.
- **Abdeckung.** T: `t/80` (Provider fügt Jobs hinzu, Repository gewinnt die
  Namenskollision; unsicherer Name aus einem Provider → Exit ≠ 0), `t/82` (Labels am
  Provider). S: `t/action-runner.sh` (Plan mit Provider). —: Reihenfolge mehrerer
  Provider, `:ro` des Workspace im Provider, Provider-Umgebung und -Argument,
  Fehler-Exit, Zeilen-Abschnitt der Liste.
- **Plattform.** `cp -n` ist uneinheitlich: GNU coreutils hat die Semantik um 9.2
  geändert und `-n` zugunsten von `--update=none` abgewertet; auf 9.7 endet es bei
  Kollision mit 0 (nachgeprüft), andere Versionen und BSD-`cp` sind nicht geprüft.
  Unter `set -e` beendete ein Exit ≠ 0 dort den Executor.

### V11 Job-Ermittlung

- **Was.** Glob `"$staging/"*.sh` mit `nullglob`: nur oberste Ebene, keine
  Punktdateien. Ein **Verzeichnis** namens `linux+build.sh` gilt als Job (D9). Keine
  Jobs → stderr `SimpiCI: no .cicd/*.sh jobs from the checkout or any provider`, Exit
  **127**.
- **Wo.** `bin/simpici-executor:225-231`.
- **Abdeckung.** — (127 nachgeprüft).
- **Plattform.** Glob-Sortierung der Shell ist irrelevant, weil der Plan sortiert wird
  (V14).

### V12 Dateinamen-Grammatik

- **Was.** Je Datei, in dieser Reihenfolge, jeweils Exit **64**:
  1. kein Symlink, Name passt auf `^[a-zA-Z0-9_][a-zA-Z0-9_.+-]*\.sh$`, enthält kein
     `..` – sonst `SimpiCI: unsafe script name: <name>`;
  2. Stamm (ohne `.sh`) enthält `+` – sonst `SimpiCI: invalid top-level script name:
     <name>`; jede `.sh`-Datei der obersten Ebene muss also ein Job sein;
  3. `phase_job` = Teil hinter dem **letzten** `+`, `phase` = dessen Teil vor dem
     **ersten** `.`; unbekannte Phase → `SimpiCI: unknown phase in <name>`;
  4. Image-Ausdruck = Stamm vor `+<phase_job>`; Job = Teil von `phase_job` hinter dem
     ersten `.` (darf weitere `.` enthalten: `linux+test.a.b.sh` → Job `a.b`), ohne `.`
     ist der Job der Image-Ausdruck (`perl+5.40+test.sh` → Job `perl+5.40`).
  
  Die Prüfung läuft unter der Locale des Aufrufers: in `en_US.UTF-8` und
  `de_DE.UTF-8` wird `linux+test.ä.sh` angenommen, in `C` und `C.UTF-8` abgelehnt
  (nachgeprüft, D3).
- **Wo.** `bin/simpici-executor:67-91`.
- **Abdeckung.** Teilweise T: `t/80` (`linux+test...escape.sh` → Exit ≠ 0, nicht
  genau 64; derselbe Fall aus einem Provider), `t/81` (Jobnamen `linux` und `skip`
  über `CICD_JOB`). S: `.api` und Default-Jobname. —: Symlink, fehlendes `+`,
  unbekannte Phase, genaue 64, Meldungstexte.
- **Plattform.** Locale-abhängige Bereiche in Bash-ERE; ein Port muss sich auf ASCII
  festlegen (und das ist eine Verhaltensänderung für UTF-8-Locales).

### V13 Image-Auflösung

- **Was.** Exakte Aliase: `linux` → `docker.io/library/debian:latest`, `perl`/`node`/
  `python` → `docker.io/library/<name>:latest`. Sonst Aufteilung an `+` (`IFS=+ read
  -a`, ein leeres Endfeld fällt weg): weniger als zwei Teile → `SimpiCI: image needs an
  alias or explicit tag: <ausdruck>`, **64**. Letzter Teil = Tag, Rest mit `/`
  verbunden. Enthält der erste Teil `.` oder `:` oder ist er `localhost`, ist er die
  Registry (`<repo>:<tag>`); ein einzelner Teil → `docker.io/library/<repo>:<tag>`;
  sonst `docker.io/<repo>:<tag>`. Der `:`-Zweig ist unerreichbar, weil die Grammatik
  kein `:` zulässt (D10). Keine Prüfung auf leere Teile, Großbuchstaben oder
  Tag-Syntax (D8). Ergebnis ist `CICD_IMAGE_REF` und das Image des Containers.
- **Wo.** `bin/simpici-executor:40-65`.
- **Abdeckung.** S: `t/action-runner.sh` (`linux`, `application+dingens+13` →
  `docker.io/application/dingens:13`, `ghcr.io+application+dingens+13` →
  `ghcr.io/application/dingens:13`, `perl+5.36` → `docker.io/library/perl:5.36`). T:
  keiner – die `prove`-Tests benutzen nur `linux` und behaupten den aufgelösten Wert
  nicht. —: Aliase `perl`/`node`/`python`, `localhost`, Fehler 64.
- **Plattform.** Keine.

### V14 Plan, Reihenfolge, Duplikate

- **Was.** Plan-Zeilen `rank<TAB>phase<TAB>image<TAB>job<TAB>basename` mit Rang 10–60,
  sortiert per `sort -o` **unter der Locale des Aufrufers**. Die Reihenfolge innerhalb
  einer Phase (Image, dann Job, dann Dateiname) ist die Startreihenfolge unter der
  Nebenläufigkeitsgrenze. In `C` und `en_US.UTF-8` unterscheidet sie sich (nachgeprüft:
  `-d`, `B`, `_c`, `a`, `a.b` gegenüber `a.b`, `a`, `B`, `_c`, `-d`; D4). Duplikate von
  (Phase, Job) über `cut -f2,4 | sort | uniq -d` → stderr `SimpiCI: duplicate
  phase/job names:` plus je Duplikat `phase<TAB>job`, Exit **64** (nachgeprüft).
- **Wo.** `bin/simpici-executor:232-240`.
- **Abdeckung.** S: Format und Reihenfolge (nur Fälle, die in jeder Locale gleich
  sortieren). Duplikate: —.
- **Plattform.** `sort`-Kollation (Locale, `LC_ALL`), unter Windows ohne `sort` aus
  coreutils ohnehin anders.

### V15 Plan-only-Modus

- **Was.** Genau `SIMPICI_PLAN_ONLY=true` → Plan auf **stdout**, Exit 0, kein
  Job-Container. Davor laufen alles bis einschließlich Provider, Instanzprüfung und
  `event.json`.
- **Wo.** `bin/simpici-executor:241`.
- **Abdeckung.** S: `t/action-runner.sh` (zwei Pläne exakt verglichen). T: —.
- **Plattform.** Keine.

---

## 4. Phasen und Ausführung

### V16 Phasenreihenfolge und Phasengrenze

- **Was.** Feste Reihenfolge `prepare build test package publish deploy`; Phasen ohne
  Jobs werden übersprungen. Alle Jobs einer Phase werden gestartet (unter V17), dann
  wartet `wait` auf **alle**, auch wenn einer schon fehlschlug (kein Fail-fast). Danach
  Auswertung (V18); ein fehlgeschlagener Job → Summary schreiben (V26), stderr
  `SimpiCI: phase <phase> failed; later phases will not start`, Exit **1**.
- **Wo.** `bin/simpici-executor:5, 341-385`.
- **Abdeckung.** T: `t/80` (Reihenfolge `prepare test publish deploy`; Fehler in `test`
  verhindert `publish`/`deploy`; Exit nur `isnt 0`). —: Geschwister eines
  fehlgeschlagenen Jobs laufen zu Ende und werden abgewartet; genaue 1.
- **Plattform.** Keine.

### V17 Nebenläufigkeit

- **Was.** `SIMPICI_CONCURRENCY`, gültig nur `^[1-9][0-9]*$`, sonst still 2. Jobs
  werden als Hintergrund-Subshells gestartet; ab der Grenze wartet `wait -n` auf
  irgendeinen. Hintergrundlisten einer nicht-interaktiven Shell haben stdin
  `/dev/null` und ignorieren `INT`.
- **Wo.** `bin/simpici-executor:320-324, 349-356`.
- **Abdeckung.** Teilweise T: `t/83` (zwei Jobs gleichzeitig bei Grenze 2). —: die
  Grenze hält (ein dritter wartet), Default 2, Rückfall bei `0` oder Unsinn.
- **Plattform.** `wait -n` ab Bash 4.3.

### V18 Ergebnis eines Jobs

- **Was.** `rc` ist der Status der Pipeline `docker run … 2>&1 | tee log | while read
  … printf` unter `pipefail`, also der letzte Status ≠ 0 der drei. `0` → `ok`, `78` →
  `skipped`, sonst `failed (exit <rc>)`, Phase fehlgeschlagen. Fehlt `rc.<phase>.<job>`,
  gilt 1. Docker-eigene Fehler (125 Daemon/Image, 126, 127) und ein Fehler von `tee`
  zählen als Jobfehler. Sind alle Jobs übersprungen, endet der Executor mit **0**; er
  endet **nie mit 78** aus Jobs. Der Runner bildet 78 auf `skipped` ab
  (`Runner.pm:199-204`) – erreichbar nur über D1.
- **Wo.** `bin/simpici-executor:301-309, 358-378`.
- **Abdeckung.** T: `t/81` (Skip → Executor 0, leeres Artefaktverzeichnis), `t/80`
  (Fehler). Runner-Abbildung: T `t/33` mit Stub.
- **Plattform.** `pipefail`-Semantik muss im Port nachgebaut werden.

### V19 Aufruf des Job-Containers

- **Was.** `docker run --rm --cidfile <tmp>/<phase>.<job>.cid [Labels] --workdir
  /workspace <Mounts V20> <Umgebung V21/V22/V23> <image> /cicd/<basename>
  /run/simpici/event.json`. Nicht gesetzt: `-i`, `-t`, `--init`, `--user`, `--pull`,
  `--network`, `--name`, `--entrypoint`; ein `ENTRYPOINT` des Images bleibt wirksam,
  das Skript braucht Ausführungsbit und Interpreter im Image. Die `docker`-CLI läuft
  mit dem Default `--sig-proxy=true`: ein Signal an den CLI-Prozess (etwa das `TERM`
  des Runners an die Prozessgruppe) wird an den Container weitergereicht.
- **Wo.** `bin/simpici-executor:302-304`.
- **Abdeckung.** Teilweise T: `t/80` (Argument `/cicd/<name>`), `t/83` (`--cidfile`).
  —: `--workdir`, Ereignispfad als Argument, Abwesenheit weiterer Optionen.
- **Plattform.** `docker`-CLI-Semantik (Podman verhält sich bei `--cidfile`, Labels und
  Signal-Proxy gleich, ist aber nicht getestet).

### V20 Mounts

- **Was.**

  | Host | Container | Modus | Wer |
  | --- | --- | --- | --- |
  | Workspace | `/workspace` | `ro` | Provider, Jobs |
  | `<tmp>/cicd` | `/cicd` | `ro` | Jobs |
  | `<tmp>/event.json` | `/run/simpici/event.json` | `ro` | Provider, Jobs |
  | `<tmp>/provider.<n>` | `/cicd-out` | rw | Provider |
  | `<tmp>/outputs/<phase>/<job>` | `/output` | rw | der Job allein |
  | `<tmp>/artifacts/<phase>/<job>` | `/artifacts` | rw | der Job allein |
  | `<tmp>/artifacts/<frühere Phase>` | `/inputs/<frühere Phase>` | `ro` | Jobs späterer Phasen, nur wenn das Verzeichnis existiert (also die Phase Jobs hatte) |
  | Docker-Socket | `/var/run/docker.sock` | rw | nur `build` und `publish`, siehe V23 |

  Die eigene Phase wird nie unter `/inputs` gemountet. Alles als `-v quelle:ziel[:ro]`,
  ohne SELinux-Option `:z`. Implizit: der Daemon muss die Host-Pfade des Executors
  sehen (lokaler Daemon; nicht bei `DOCKER_HOST=ssh://…`, nicht bei Forgejo `runs-on:
  docker` ohne gemeinsamen Pfad, bei Docker Desktop nur in freigegebenen Ordnern).
- **Wo.** `bin/simpici-executor:210-213, 269-281, 290-293`.
- **Abdeckung.** T: Workspace `ro` und kein rw-Workspace für Jobs (`t/80`), `/cicd:ro`
  (`t/80`, implizit), Event `ro` (`t/84`), `/artifacts` und `/inputs` samt Ausschluss
  der eigenen Phase und leerem Verzeichnis eines übersprungenen Jobs (`t/81`). —:
  `/output`, `ro` im Provider.
- **Plattform.** `-v` mit `:` im Host-Pfad (Laufwerksbuchstaben unter Windows),
  Pfadübersetzung Git Bash ↔ Windows, SELinux-Labels unter Podman/Fedora,
  Dateifreigaben von Docker Desktop.

### V21 Umgebung der Jobs

- **Was.** Jeder Job bekommt genau diese Werte als `-e NAME=WERT`:
  `CICD_RUN_NUMBER`, `CICD_SOURCE`, `CICD_EVENT`, `CICD_REPOSITORY`, `CICD_CLONE_URL`,
  `CICD_REF`, `CICD_BRANCH`, `CICD_TAG`, `CICD_COMMIT` (aus V5/V6), `CICD_PHASE`,
  `CICD_JOB`, `CICD_IMAGE_REF` (V13), `CICD_IMAGE_REPOSITORY` (aus der Umgebung, sonst
  leer; an **alle** Jobs, D12), `CICD_WORKSPACE=/workspace`,
  `CICD_EVENT_FILE=/run/simpici/event.json`, `CICD_ROOT=/cicd`,
  `CICD_OUTPUT=/output`, `CICD_ARTIFACTS=/artifacts`, `CICD_INPUTS=/inputs`. Sonst
  nichts aus der Umgebung des Executors (außer V22, V23). Die Liste ist zugleich die
  Liste der reservierten Secret-Namen.
- **Wo.** `bin/simpici-executor:248-258`. Dispatcher: `Dispatcher.pm:25-33`
  (`reserved_secret_names`).
- **Abdeckung.** Q: `t/62-grant-validation.t:171-185` vergleicht per Regex
  `-e\s+"?(CICD_[A-Z0-9_]+)=` über den **Quelltext** die Namen mit
  `reserved_secret_names`. T: Werte von `CICD_PHASE`, `CICD_JOB` (`t/80`, `t/81`),
  `CICD_INPUTS` (`t/81`), `CICD_CLONE_URL` (`t/84`). —: alle übrigen Werte.
- **Plattform.** Keine (Containerseite ist Linux).

### V22 Registry-Übergabe und Secrets

- **Was.** Nur für `publish` und `deploy` zusätzlich: `CICD_REGISTRY`,
  `CICD_REGISTRY_USER` (Werte aus der Umgebung, sonst leer), `CICD_PUBLISH_IMAGE`
  (Default `false`), `-e CICD_REGISTRY_PASSWORD` **nur als Name** (Docker übernimmt den
  Wert aus der Umgebung des CLI-Prozesses; ist er nicht gesetzt, fehlt die Variable im
  Container), und `--env-file $SIMPICI_SECRETS_DIR/<phase>.env`, wenn die Datei
  existiert. Der Executor liest keinen Secret-Wert selbst; Werte erscheinen nie in
  argv. Format und Vorrang regelt die Docker-CLI: `NAME=WERT` ohne Anführungszeichen,
  `#`-Zeilen sind Kommentare, ein bloßer `NAME` übernimmt den Wert aus der Umgebung,
  `-e` gewinnt gegen `--env-file`. Der Worker schreibt beide Dateien immer
  (`Worker.pm:402-411`), Namen nach `Role/Secrets.pm:12-16`, reservierte Namen
  verweigert der Dispatcher (`Dispatcher.pm:99`).
- **Wo.** `bin/simpici-executor:259-268`.
- **Abdeckung.** T: `t/80` (`publish` bekommt `publish.env`, andere Phasen keine Datei;
  weder Token noch Passwort in argv), `t/62` (Q: `CICD_REGISTRY_PASSWORD` ist die
  einzige reine Durchreichung), `t/81` (kein Secret namens `CICD_INPUTS`). —:
  `deploy.env` an `deploy`, Registry-Variablen nur in `publish`/`deploy`,
  `CICD_PUBLISH_IMAGE=false`, Passwort erreicht die Container-Umgebung.
- **Plattform.** Durchreichung per Name setzt voraus, dass ein Port der `docker`-CLI
  die eigene Umgebung mitgibt; `--env-file`-Parsing ist CLI-Verhalten.

### V23 Docker-Socket

- **Was.** Kandidat `/var/run/docker.sock`; bei `DOCKER_HOST=unix://<pfad>` dieser
  Pfad; sonst, wenn der Default kein Socket ist, `docker context inspect --format
  '{{.Endpoints.docker.Host}}'` (bei `unix://…`). Nur für `build` und `publish`, und nur
  wenn der Kandidat ein Socket ist: `-v <socket>:/var/run/docker.sock` und
  `-e DOCKER_HOST=unix:///var/run/docker.sock`. Ein `DOCKER_HOST=tcp://…` neben einem
  lokalen Default-Socket führt zum Mount des lokalen Sockets (D7). Die Ermittlung läuft
  je Job.
- **Wo.** `bin/simpici-executor:282-293`.
- **Abdeckung.** — (`t/83` setzt `DOCKER_HOST` nur, damit `docker context inspect`
  nicht aufgerufen wird).
- **Plattform.** Unix-Sockets. Windows: `npipe:////./pipe/docker_engine`; Docker
  Desktop auf macOS: Socket unter dem Home-Verzeichnis, im VM-Kontext ein anderer Pfad.

### V24 Ausgabe: stdout, stderr, Logdateien

- **Was.** stderr des Executors, je eine Zeile, genau so:
  `SimpiCI: provider <image>`, `SimpiCI: <phase>/<job> using <image>`,
  `SimpiCI: <phase>/<job> -> ok|skipped|failed (exit <rc>) (<dauer>)`,
  `SimpiCI: phase <phase> failed; later phases will not start`, dazu die Fehlerzeilen
  aus V6, V7, V8, V11, V12, V13, V14. stdout: jede Zeile der Job-Ausgabe (stdout und
  stderr des Containers zusammengeführt) als `[<phase>/<job>] <zeile>`, live, bei
  parallelen Jobs verschränkt; im Plan-only-Modus der Plan. Eine **letzte Zeile ohne
  Zeilenende fehlt im Strom** (nachgeprüft, D2), steht aber in
  `log.<phase>.<job>` (roh, ohne Präfix). Kein Aufrufer parst die Ausgabe: der Runner
  hängt stdout und stderr an das Log des Laufs (`Runner.pm:283-284`), der Worker
  schwärzt Secret-Werte und kürzt auf die letzten 4 MiB.
- **Wo.** `bin/simpici-executor:209, 294, 299-306, 368, 382`.
- **Abdeckung.** T: die Fehlerzeilen in `t/82`, `t/84`, `t/85`. —: Präfixformat,
  `using`, `->`, `phase … failed`, `provider`, Logdatei.
- **Plattform.** Byteweise Weitergabe: `read -r` mit `IFS=` lässt Backslashes,
  führende Leerzeichen und CR stehen und ist bytetransparent; ein Port, der als UTF-8
  dekodiert, verändert ungültige Bytes.

### V25 Dauer und Ergebnisdateien

- **Was.** Dauer in ganzen Sekunden über `date +%s`; Format `<s>s` unter 60, sonst
  `<m>m<ss>s`. Ergebnisse als Dateien `rc.*`/`dur.*`, die die Hintergrund-Subshell
  schreibt.
- **Wo.** `bin/simpici-executor:300, 307-308, 326-329, 361-362`.
- **Abdeckung.** —.
- **Plattform.** Keine.

### V26 Step-Summary

- **Was.** Nur wenn `GITHUB_STEP_SUMMARY` gesetzt ist: die Datei wird **überschrieben**
  mit `## SimpiCI`, einer Tabelle `| phase | job | image | time | result |` mit den
  Symbolen ✅/⏭️/❌, und bei Fehlern `### Failures` mit `<details>` und den letzten 40
  Zeilen von `log.<phase>.<job>`. Geschrieben nur beim Phasenfehler und am normalen
  Ende, nicht bei 64/65/127 oder Signal (D15).
- **Wo.** `bin/simpici-executor:312-339, 369-377, 381, 387`.
- **Abdeckung.** —.
- **Plattform.** Keine.

---

## 5. Signale und Aufräumen

### V27 Traps, cidfiles, kill vor rm

- **Was.**
  - `trap cleanup_containers EXIT` – läuft bei **jedem** Ende, auch bei Erfolg, auch
    bei 64/65/127.
  - `TERM` → `trap "" TERM INT; exit 143`; `INT` → `… exit 130`. Ab dem ersten Signal
    sind beide ignoriert; `cleanup_containers` ignoriert sie ebenfalls selbst, weil
    Runner und Service-Manager beide eines schicken können.
  - `cleanup_containers` sammelt alle nicht-leeren `<tmp>/*.cid` (Provider und Jobs,
    auch längst entfernte) und ruft **einmal** `docker kill <alle>` und danach
    **einmal** `docker rm -f <alle>` auf, Ausgabe verworfen, Fehler ignoriert. Erst
    kill, weil nicht jeder Daemon (Podman) beim `rm -f` sofort tötet und der Runner nur
    5 s Gnade gibt.
  - Ein Container, der beim Signal noch angelegt wird (cidfile noch leer), wird nicht
    gefunden; das deckt nur der Runner per Label (V28).
  - Die Hintergrund-Subshells der Jobs werden nicht beendet; sie schreiben `rc`/`dur`
    nach dem Ende des Executors weiter, bis der Runner die Gruppe mit `KILL` beendet
    (`Runner.pm:328`).
  - `HUP` hat keinen Trap: Bash führt den EXIT-Trap aus und stirbt am Signal 1
    (nachgeprüft: Aufräumen lief, Status „Signal 1“, D16). `QUIT` ignoriert Bash.
- **Wo.** `bin/simpici-executor:10-30`.
- **Abdeckung.** T: `t/83-executor-signals.t` (zweimal `TERM` → 143, nicht am Signal
  gestorben, genau `kill container-of-one container-of-two` und dann `rm -f …`). —:
  `INT` → 130 (nachgeprüft), Aufräumen am normalen Ende, Provider-cidfiles, `HUP`.
- **Plattform.** Windows hat weder `TERM` noch Prozessgruppen; Bun bekommt dort nur
  `SIGINT`/`SIGBREAK`-Äquivalente. Die Semantik „ab dem ersten Signal taub“ und „exit
  erst nach dem Aufräumen“ muss in einer Event-Loop explizit gebaut werden.

### V28 Was der Supervisor vom Executor erwartet

- **Was.** Der Runner startet den Executor in einer eigenen Prozessgruppe
  (`Runner.pm:269, 296`) mit einem Wächterprozess in derselben Gruppe
  (`Runner.pm:371-398`). Beim Ende des Laufs (Timeout, eigenes Signal) schickt er
  `TERM` an die Gruppe, wartet `termination_grace` = 5 s (`Runner.pm:77, 351-363`) und
  schickt dann `KILL` an die Gruppe; nach jedem Ende `KILL` an den Rest der Gruppe
  (`Runner.pm:328`). Nach jedem Exit ≠ 0, Signal oder Timeout sucht und entfernt er die
  Container mit dem Run-Label (`Runner.pm:407-420, 438-463`). Abbildung:
  Exit 0 → `success`, 78 → `skipped`, sonst `failed`, Timeout → `timed_out`/124,
  Signal → `signalled`/128+n, nicht startbar → 126 mit `SimpiCI::Runner cannot start
  the executor: <grund>` im Log. Daraus folgt für jeden Executor: er muss **im
  gestarteten Prozess selbst** laufen (ein Starter muss `exec`en), auf `TERM` binnen
  5 s inklusive `docker kill`/`rm` enden und für das Signal 143 liefern.
- **Wo.** `lib/SimpiCI/Runner.pm` wie angegeben.
- **Abdeckung.** T: `t/30`–`t/35` (Runner mit Stub-Executoren), `t/76` (Worker,
  Runner und echter Executor zusammen, Aufräumen per Label, `signalled`/143).
- **Plattform.** Ganz POSIX (Fork, Prozessgruppen, Signale).

---

## 6. Implizite Abhängigkeiten der Aufrufer

- **Exit-Codes des Executors selbst**: 0 (Erfolg, auch „alles übersprungen“, auch
  Plan-only), 1 (Phase fehlgeschlagen), 64 (Grammatik, Image, Duplikat, Instanz), 65
  (Ereignisfeld), 127 (keine Jobs), 130 (`INT`), 143 (`TERM`), Tod an `HUP`, und
  **jeder andere Code** aus `set -e`: Provider bzw. `docker run` des Providers
  (einschließlich 78 und 127), `mktemp`, `cp`, `mkdir`. Nur der Runner wertet ihn aus;
  die Composite Action macht daraus einen fehlgeschlagenen Step.
- **Ablage nur unter `RUNNER_TEMP`**: der Worker verlässt sich darauf, dass seine
  Räumung von `tmp/<run>` alle Kopien von Secret-haltigen Logs erfasst.
- **Secrets nur per Pfad und Name**: der Executor liest keine Secret-Werte und gibt sie
  nicht in argv; nur Container-Logs können sie enthalten.
- **Labels**: Format `simpici.instance=<32 hex>` und `simpici.run=<32 hex>.<run>` ist
  eine Schnittstelle zum Runner (`Runner.pm:486`). Der Executor nimmt auch die
  Run-Nummer `0` und führende Nullen an, der Runner sucht nur `[1-9][0-9]*` (D14).
- **Programmort**: `bin/simpici-executor` relativ zum Arbeitsverzeichnis oder
  `simpici-executor` im `PATH` (Runner), `--executor` (Worker, `bin/simpici-worker:21`), `--runner` (`simpici`, `lib/SimpiCI/App/Run.pm:36`),
  `../bin/simpici-executor` relativ zu `action/run.sh`; das `Containerfile` kopiert
  `bin/` nach `/opt/simpici` und muss für einen Port Bun mitbringen.
- **Tests rufen ausdrücklich Bash auf**: `t/80` (`system('bash',
  'bin/simpici-executor')`), `t/82`–`t/85` (`bash "$executor"`), `t/83` (`exec 'bash',
  $executor`). Ein Starter in POSIX-sh liefe unter Bash zwar, aber der Aufruf ist Teil
  des Testgerüsts und gehört angepasst.
- **Quelltext-Scan**: `t/62-grant-validation.t:171-185` leitet die reservierten
  Secret-Namen aus dem Bash-Text des Executors ab. Ein Port in TypeScript lässt diesen
  Test scheitern oder – schlimmer – leer vergleichen; er muss durch einen
  Verhaltenstest (Umgebung eines Job-Containers) ersetzt werden.
- **Umgebung des Supervisors**: der Runner reicht `%ENV` vollständig durch
  (`Runner.pm:194`). Damit wirken `LANG`/`LC_*` (V12, V14), `DOCKER_HOST`, `TMPDIR`,
  `SIMPICI_*`, `CICD_REGISTRY*`, `CICD_IMAGE_REPOSITORY` und sogar
  `GITHUB_STEP_SUMMARY` des Daemons auf den Lauf.
- **Ausgabe wird nicht geparst**: Runner, Worker und Dispatcher behandeln das Log als
  Text. Das Präfix- und Zeilenformat ist ein Vertrag mit Menschen, nicht mit Code.

---

## (a) Ungedeckte Vertragspunkte

„Ungedeckt“ heißt: kein Test in `prove -lr t/` behauptet den Punkt. Was nur
`t/action-runner.sh` oder nur der Quelltext-Scan prüft, zählt hier mit, weil ein Port
es nicht über `prove` absichern könnte.

| Nr. | Vertragspunkt | Wo | Heute |
| --- | --- | --- | --- |
| U1 | Workspace-Rangfolge `CICD_`/`GITHUB_`/`FORGEJO_WORKSPACE`/`$PWD` | `:6` | — |
| U2 | Defaults und Rangfolge von Run-Nummer, Quelle (inkl. `forgejo-actions`-Erkennung), Event | `:93-97` | — |
| U3 | `CICD_BRANCH`/`CICD_TAG` aus der Ref, Eingabewerte überschrieben | `:133-135` | — |
| U4 | Clone-URL-Default ohne Kontext (`/unknown.git`) | `:99` | — |
| U5 | Exaktes Layout und Feldreihenfolge von `event.json` | `:172-184` | — |
| U6 | Keine Jobs → 127 mit Meldung | `:228-231` | — |
| U7 | Grammatikfehler → genau 64 mit Meldung (Symlink, kein `+`, unbekannte Phase) | `:70-84` | teilweise (`t/80` nur ≠ 0) |
| U8 | Duplikat (Phase, Job) → 64 mit Liste | `:236-240` | — |
| U9 | Image-Auflösung: Aliase, Registry-Präfix, `localhost`, `docker.io/library`, Fehler 64 | `:40-65` | S |
| U10 | Plan-only: Plan auf stdout, exakt `true`, Provider laufen, kein Job | `:241` | S |
| U11 | Plan-Format und Reihenfolge innerhalb einer Phase | `:235` | S |
| U12 | Phasengrenze: Geschwister eines fehlgeschlagenen Jobs laufen zu Ende | `:356` | — |
| U13 | Phasenfehler → genau Exit 1 und Meldung | `:380-384` | teilweise (`t/80` nur ≠ 0) |
| U14 | Nebenläufigkeitsgrenze hält; Default 2; Rückfall bei ungültigem Wert | `:323-324, 354` | teilweise (`t/83` nur „zwei gleichzeitig“) |
| U15 | `/output` je Job beschreibbar, `CICD_OUTPUT` | `:245, 272` | — |
| U16 | Provider: Workspace `ro`, Umgebung, Argument, `CICD_PROVIDER_OUT` | `:210-220` | teilweise (`/cicd-out` nur als Erkennungsmerkmal) |
| U17 | Reihenfolge mehrerer Provider; früherer gewinnt | `:205, 221` | — |
| U18 | Providerfehler → Executor endet mit Fehler, kein Job | `:210` | — |
| U19 | `SIMPICI_PROVIDERS`: Leerraum-Trennung, nur erste Zeile | `:203` | — |
| U20 | `--workdir /workspace` und Ereignispfad als erstes Argument des Jobs | `:303-304` | — |
| U21 | Werte der Job-Umgebung außer `PHASE`/`JOB`/`INPUTS`/`CLONE_URL` | `:248-258` | Q (nur Namen) |
| U22 | Registry-Variablen nur in `publish`/`deploy`; `CICD_PUBLISH_IMAGE=false` | `:259-264` | — |
| U23 | `CICD_REGISTRY_PASSWORD` erreicht den Container (Durchreichung) | `:262` | — (nur „nicht in argv“) |
| U24 | `deploy.env` nur an `deploy` | `:265-267` | — |
| U25 | Docker-Socket nur in `build`/`publish`; Ermittlung über `DOCKER_HOST`/Default/Context | `:282-293` | — |
| U26 | Ausgabeformat: `[phase/job]`-Präfix, Zeilen `provider`, `using`, `->`, `phase … failed` | `:209, 294, 306, 368, 382` | — |
| U27 | Rohe Logdatei `log.<phase>.<job>` | `:299, 305` | — (nur von Stubs nachgebildet) |
| U28 | `GITHUB_STEP_SUMMARY` | `:312-339` | — |
| U29 | `INT` → 130 mit Aufräumen | `:30` | — |
| U30 | Aufräumen auch am normalen Ende, Provider-cidfiles eingeschlossen | `:16-26` | — |
| U31 | `HUP`-Verhalten (EXIT-Trap, Tod am Signal) | — | — |
| U32 | umask 077 / Rechte 0700 und 0600 | `:3` | — |
| U33 | Nichts außerhalb von `RUNNER_TEMP` | `:7` | — |

**33 ungedeckte Punkte.** Davon sind 3 nur durch `t/action-runner.sh` belegt (U9–U11),
1 nur durch den Quelltext-Scan (U21) und 4 nur teilweise durch `prove` (U7, U13, U14,
U16); die übrigen 25 behauptet nichts.

## (b) Die schwierigsten Teile eines Bun-Ports

1. **Signal- und Aufräumsemantik.** Ein Batch `kill`, dann ein Batch `rm -f`, taub ab
   dem ersten Signal, Exit 143/130 erst nach dem Aufräumen, EXIT-Pfad bei jedem Ende,
   binnen der 5 s Gnade des Runners, und das bei laufenden Kindprozessen der
   `docker`-CLI (Signal-Proxy!). In Bun heißt das: Signal-Handler, die laufende
   `Bun.spawn`-Promises nicht abbrechen lassen, synchrones oder zumindest
   abgewartetes Aufräumen vor `process.exit`, und ein Starter, der `exec`t, damit
   `TERM` an die PID (wie in `t/83`) den Bun-Prozess trifft. Unter Windows gibt es
   weder `TERM` noch Prozessgruppen; der Runner selbst ist dort ohnehin nicht lauffähig.
2. **Shell-Semantik, die heute stillschweigend Vertrag ist.** `sort` nach Locale,
   locale-abhängige Regex-Bereiche, `read -a` nur über die erste Zeile, `cp -rp`
   (Modi, Symlinks als Symlinks, Unterverzeichnisse) und `cp -rpn`, `pipefail` über
   `docker | tee | while`, das Verschlucken einer letzten Zeile ohne Zeilenende,
   `set -e` mit durchgereichtem Exit-Code. Jede Stelle muss bewusst entschieden werden:
   nachbauen oder ändern – und jede Änderung ist sichtbar (`Changes`-Eintrag und Test).
3. **Pfade, Mounts und Sockets außerhalb von Linux.** `-v` mit Laufwerksbuchstaben,
   Pfade, die der Daemon sehen muss (Docker Desktop, entfernte Daemons, Forgejo
   `runs-on: docker`), Socket-Ermittlung (`npipe` unter Windows, Desktop-Socket unter
   macOS), Rechte ohne umask, fehlende Ausführungsbits und CRLF in Skripten aus einem
   Windows-Checkout. Und die offene Frage aus k6: Linux-Images laufen unter
   Windows-Docker nicht.
4. **Byte-genaue, zeilenweise getaggte Live-Ausgabe paralleler Jobs** plus rohe
   Kopie: ohne UTF-8-Dekodierung (ungültige Bytes müssen durchgehen), ohne
   Zeilenvermischung innerhalb einer Zeile, mit der Entscheidung, ob die letzte Zeile
   ohne Zeilenende künftig erscheint.
5. **Testgerüst und Kopplungen.** `t/62` scannt den Bash-Quelltext, `t/80`–`t/85`
   starten den Executor ausdrücklich mit `bash`, die Stubs werten `docker`-argv
   positionsweise aus. Vor dem Port braucht es Black-Box-Tests (Schritt 2), die über
   argv und Umgebung des `docker`-Stubs prüfen, nicht über den Quelltext.
6. **Auslieferung der Runtime.** Der Starter lädt Bun beim ersten Lauf (Netz; der
   Worker im isolierten Netz erreicht nur src.ci), schreibt nach `GETTY_HOME`
   (außerhalb von `RUNNER_TEMP`) und meldet ein Signal während der Installation anders
   als der Executor. Bun muss ins `Containerfile` und ins Worker-Image/VM-Template.

## (c) Auffälligkeiten, Bugs und Drift (nicht behoben)

| Nr. | Befund | Wo | Status |
| --- | --- | --- | --- |
| D1 | Ein Provider, der mit 78 endet, beendet den Executor über `set -e` mit **78**; der Runner meldet den Lauf als `skipped`. `docs/executor.md` (Provider contract) sagt, ein Providerfehler lasse die Vorbereitung scheitern, „even with exit 78“. Allgemein wird jeder Provider-Exit durchgereicht; 127 ist dann nicht von „keine Jobs“ zu unterscheiden. | `bin/simpici-executor:210`, `Runner.pm:202` | nachgeprüft |
| D2 | Die letzte Ausgabezeile eines Jobs ohne Zeilenende fehlt im getaggten Strom und damit im Log des Runners und im Bericht des Workers; nur `log.<phase>.<job>` hat sie. | `:306` | nachgeprüft |
| D3 | Die Dateinamen-Grammatik hängt von der Locale ab: `linux+test.ä.sh` gilt in `en_US.UTF-8`/`de_DE.UTF-8`, nicht in `C`/`C.UTF-8`. | `:70` | nachgeprüft |
| D4 | Die Plan-Reihenfolge (Startreihenfolge, Plan-only-Ausgabe) hängt über `sort` von der Locale ab. | `:235` | nachgeprüft |
| D5 | Ohne Kontext wird die Clone-URL `/unknown.git` (bzw. `/<repo>.git` ohne Server-URL) – sieht aus wie ein absoluter Pfad. `docs/executor.md` nennt sie „if provided by the entry point“. | `:99` | nachgeprüft |
| D6 | `SIMPICI_PROVIDERS` wird nur bis zum ersten Zeilenende gelesen; die Doku sagt „whitespace-separated“. | `:203` | nachgeprüft |
| D7 | `DOCKER_HOST=tcp://…` und ein lokaler `/var/run/docker.sock`: der lokale Socket wird in `build`/`publish` gemountet, also ein anderer Daemon als der, der den Job ausführt. | `:282-291` | aus dem Code |
| D8 | Image-Ausdrücke werden nicht validiert: `a++b` → `docker.io/a/:b`, Großbuchstaben, ungültige Tags, `ghcr.io+13` → `ghcr.io:13` und `localhost+1` → `localhost:1` (von Docker als Library-Image gelesen). Sie scheitern erst beim Start (125), nach den früheren Phasen; Plan-only zeigt sie als gültig. | `:40-65` | nachgeprüft (Plan) |
| D9 | Ein Verzeichnis `.cicd/<image>+<phase>.sh` wird als Job geplant. | `:226` | nachgeprüft |
| D10 | Der `:`-Zweig der Registry-Erkennung ist unerreichbar, die Grammatik lässt kein `:` zu. | `:58` | aus dem Code |
| D11 | `umask 077` steht doppelt. | `:3, 183` | aus dem Code |
| D12 | `docs/executor.md` (Key host settings) sagt, `CICD_IMAGE_REPOSITORY` gehe „also to build jobs“; er geht an jeden Job. | `:254` | aus dem Code |
| D13 | Der Runner übergibt `CICD_EVENT_FILE` (Host-Pfad mit `payload`) und `CICD_ROOT`; der Executor ignoriert beide. Tote Übergabe, die Leser irreführen kann. | `Runner.pm:183-184` | aus dem Code |
| D14 | Der Executor nimmt die Run-Nummer `0` und führende Nullen für Labels an; der Runner sucht nur `[1-9][0-9]*`. Betrifft nur direkte Aufrufer mit `SIMPICI_INSTANCE`. | `:147`, `Runner.pm:486` | aus dem Code |
| D15 | Keine Step-Summary bei 64/65/127 oder Signal. | `:331-339` | aus dem Code |
| D16 | `HUP` hat keinen Trap; der Executor stirbt nach dem Aufräumen am Signal statt mit einem Exit-Code. Der Runner schickt nie `HUP`, Hosted- und Direktaufrufe können es. | `:26-30` | nachgeprüft |
| D17 | Provider-Images werden ungeprüft an `docker run` gegeben; ein Wert mit führendem `-` wird zur Option. Betreiberkonfiguration, also vertrauenswürdig – nur ein Hinweis. | `:220` | aus dem Code |
| D18 | Der Workspace wird nicht geprüft: relativ → Docker liest einen Volumenamen; fehlend → ein rootful Daemon legt ihn beim Provider-Start an. | `:6` | aus dem Code |
