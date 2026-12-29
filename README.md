# Flectar Mail – Proxmox VE Installer

Repo: <https://github.com/HatchetMan111/FlectarMailProxmox> · App: <https://github.com/flectar/mail>

![Vorschaubild der Flectar-Mail-Oberfläche (Willkommensbildschirm)](docs/preview.png)

**Flectar Mail** ist ein nativer Desktop-Mail-Client (Rust + Slint, AGPL-3.0): IMAP, POP3, SMTP, JMAP, CalDAV, CardDAV, Kalender, Kontakte, Unified Inbox, Snooze, Send Später, OpenPGP – gebaut für Tempo (~20 MB privater Speicher im Leerlauf) und Offline-first durch lokale Mail-Datenhaltung. Es gibt **kein Web-Frontend**: Flectar Mail läuft als natives Desktop-Programm.

Dieser Installer legt deshalb mit **einem One-Liner** einen schlanken, unprivilegierten **Debian-13-LXC** mit **XFCE-Desktop + xrdp (Port 3389)** an, installiert das **offizielle `.deb`-Release** von GitHub (x64/arm64, Version automatisch ermittelt) und legt einen Desktop-Benutzer an, der Flectar Mail beim RDP-Login automatisch startet. Zugriff erfolgt per **RDP** (Windows `mstsc`, macOS Windows App, Linux `xfreerdp`/Remmina).

> Das Vorschaubild zeigt den echten Willkommensbildschirm der Live-UI (ohne Konten, ohne personenbezogene Daten). Mit eingerichtetem Postfach zeigt Flectar Mail Posteingang, Kalender, Kontakte und Dateien.

## Installation

Auf dem Proxmox-VE-Host als `root`:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)"
```

Mit Optionen direkt hinter dem schließenden Anführungszeichen:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)" -- --id 150 --memory 2048 --rootfs 10 --ip 10.120.1.50/24 --gateway 10.120.1.1
```

Der Installer legt einen unprivilegierten Container mit Hostname `flectarmail` an, wählt automatisch ein Storage mit Platzreserve und ein Debian-13/12-Template für die Host-Architektur, installiert XFCE, xrdp/xorgxrdp, Keyring (gnome-keyring), Desktop-Portal und Firefox ESR, lädt das aktuelle Flectar-Mail-`.deb` vom offiziellen GitHub-Release, richtet den Desktop-Benutzer mit Autostart ein und prüft Service, Port, Paket und GUI-Start (Xvfb-Smoke-Test).

### Was der Installer tut

1. Prüft root + `pct` und parst die Argumente (`$0`-Fallback für `bash -c "$(wget …)" -- …`, `--`-Trenner, `--opt=wert`).
2. Wählt Storage (Thin-Pool nur mit 25 %/mind. 5 GB Reserve, sonst `dir`/`lvm`, sonst Abbruch) und Debian-13/12-Template passend zur Host-Architektur (`amd64`/`arm64`).
3. Legt unprivilegierten LXC an: `2 vCPU`, `2048 MB RAM`, `1024 MB Swap`, `10 GB Disk`, `nesting=1,keyctl=1`, `onboot: 1`, `start: 1` – Hash aus `pct config` wird verifiziert.
4. Installiert im CT: `xfce4` (+ Terminal, Notifyd), `xrdp`/`xorgxrdp`, `dbus-x11`, `gnome-keyring` + `libpam-gnome-keyring`, `xdg-desktop-portal(-gtk)`, `firefox-esr`, `xvfb`/`xauth`/`scrot`, Locale `de_DE.UTF-8`, Zeitzone `Europe/Berlin`.
5. Ermittelt das neueste [flectar/mail](https://github.com/flectar/mail/releases)-Release per GitHub-API (Fallback: Release-Redirect) und installiert das passende `.deb` (`linux-x64.deb` bzw. `linux-arm64.deb`) per `apt-get` inkl. Abhängigkeiten.
6. Legt Desktop-Benutzer `flectar` an (Passwort generiert oder `--rdp-password`), gibt ihm `sudo`, setzt `.xsession` (`dbus-run-session -- startxfce4`), Autostart `~/.config/autostart/flectar-mail.desktop`, Firefox ESR als Standardbrowser (`~/.config/mimeapps.list`) und korrigiert die Ownership von `~/.config` (xfconfd braucht sie beim Benutzer).
7. Konfiguriert xrdp: Listener `[Globals] port=3389`, Session-Typen `[Xorg]`/`[Xvnc]` bleiben auf `port=-1` (wichtig, sonst „Error connecting to user session“), startet `xrdp-sesman` + `xrdp`.
8. Verifiziert: `xrdp` aktiv, Listener auf 3389, `flectar-mail` installiert (Paketversion), Benutzer vorhanden, `xrdp.ini` vorhanden, RDP-Port vom Host erreichbar (mit Retry), GUI-Smoke-Test (Flectar Mail startet 12 s unter Xvfb mit isoliertem HOME).
9. Zeigt Zusammenfassung mit RDP-Adresse, Benutzer, Passwort, Version, Ressourcen und Update-/Status-/Deinstall-Befehlen.

### Optionen

| Option | Bedeutung | Default |
|---|---|---|
| `--id ID` | Container-ID | nächste freie ID via `pvesh nextid` |
| `--hostname NAME` | CT-Hostname | `flectarmail` |
| `--storage NAME` | Storage für das rootfs | automatisch (Thin-Pool mit Reserve bevorzugt) |
| `--rootfs GB` | Disk-Größe | `10` (min. 6) |
| `--cores N` | vCPUs | `2` |
| `--memory MB` | RAM | `2048` |
| `--swap MB` | Swap | `1024` |
| `--bridge BR` | Netzwerk-Bridge | `vmbr0` |
| `--ip CIDR` / `--gateway GW` | statische IP statt DHCP | DHCP |
| `--password PW` | Root-Passwort des CTs | automatisch generiert |
| `--sshkey PFAD\|URL` | SSH-Public-Key für `root` im CT | – |
| `--rdp-user NAME` | Desktop-Benutzer für RDP | `flectar` |
| `--rdp-password PW` | Passwort des Desktop-Benutzers | automatisch generiert |
| `--locale NAME` | Locale im CT | `de_DE.UTF-8` |
| `--tz ZONE` | Zeitzone | `Europe/Berlin` |
| `--unprivileged` / `--privileged` | Container-Modus | unprivileged |
| `--force` | vorhandenen CT gleichen Hostnamens neu anlegen | – |
| `--update` | neuestes Release einspielen, `/home` + Mail-Daten behalten | – |
| `--status` | Container-, Service-, App- und RDP-Status | – |
| `--uninstall` | Container stoppen und löschen | – |
| `--yes`, `--non-interactive` | ohne Rückfragen | – |
| `--debug` | `bash -x`-Trace | – |

Nicht-interaktiv per Umgebungsvariablen: `CTID`, `CPU`, `RAM`, `DISK`, `SWAP`, `UNPRIV`, `BRIDGE`, `STATIC_IP`, `GATEWAY`, `STORAGE`, `CT_PASSWORD`, `SSHKEY`, `TZ_NAME`, `LOCALE_NAME`, `RDP_USER`, `RDP_PASSWORD`.

### Update, Status, Deinstall

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)" -- --update
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)" -- --status
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)" -- --uninstall
```

Das Update spielt das neueste GitHub-Release-`.deb` ein (ersetzt das Paket, aktualisiert Pakete/Konfiguration), behält `/home/flectar` (Konten, Mail-Daten, Einstellungen) und startet einen gestoppten CT vorher. **Achtung:** xrdp wird neu gestartet – eine laufende RDP-Sitzung trennt dabei kurz und kann neu verbunden werden. Ein generiertes Passwort wird nur bei der Installation bzw. bei `--rdp-password`/neuem `--rdp-user` gesetzt und angezeigt; ohne Angabe bleibt es unverändert. Ein vergessenes Passwort setzt du als Host-root mit `pct exec <ID> -- passwd flectar`.

`--uninstall` löscht den gesamten Container samt Mail-Daten und Konten (mit Rückfrage; nicht-interaktiv nur mit `--yes`).

## Ressourcen

| Lastprofil | vCPU | RAM | Disk |
|---|---|---|---|
| **Flectar Mail + XFCE (Default)** | **2** | **2048 MB** | **10 GB** |
| Kleines Postfach (wenige tausend Mails), 1 Nutzer | 1 | 1536–2048 MB | 8 GB |
| Großes Postfach / langer Offline-Cache | 2–4 | 2048–4096 MB | 15–20 GB+ |

- Gemessen im Live-CT: **Belegung 2,1 GB von 9,8 GB** direkt nach Installation (Debian 13 + XFCE + Firefox ESR + Flectar Mail 0.1.0~beta.2, ~160 MB Binary + pdfium). Der Rest ist frei für Mail-Cache, Anhänge und Firefox/OAuth.
- Disk jederzeit vergrößern: `pct resize <ID> rootfs +5G` (danach im CT `resize2fs` falls nötig – bei PVE-`dir`/raw-Volumes passiert das automatisch).
- Flectar Mail selbst braucht wenig RAM (~20 MB privat im Leerlauf), XFCE/xrdp/Firefox brauchen den Rest.

## Nach dem Paste: Schritt für Schritt

1. **Fragen/Defaults:** Ohne `--non-interactive` fragt der Installer CT-ID, CPU, RAM, Disk, unprivileged, optionale statische IP + Gateway, Root-Passwort (leer = generieren), RDP-Benutzer (`flectar`) und RDP-Passwort (leer = generieren). Mit `--non-interactive` werden Defaults + Env-Variablen verwendet.
2. **Template + Container:** Vorhandenes Debian-13/12-Template wird bevorzugt, sonst geladen; `pct create` mit `onboot: 1`, `unprivileged: 1`, `nesting=1,keyctl=1`; IP wird abgewartet, DNS 3× geprüft (Fallback-Nameserver bei Bedarf).
3. **In-Container-Setup:** Pakete, Locale, Zeitzone, DNS-Fix, Desktop-Benutzer, Session-/Autostart-Dateien, Download + Installation des Flectar-Mail-`.deb`, xrdp-Konfiguration, Listener-Check, GUI-Smoke-Test unter Xvfb.
4. **Verifikation:** `xrdp` aktiv, Port 3389 im CT und vom Host erreichbar, Paket `flectar-mail` installiert, Benutzer `flectar` vorhanden.
5. **Zusammenfassung:** RDP-Adresse `IP:3389`, Benutzer, generiertes Passwort, Root-Passwort, Version, Ressourcen, kopierbare Update-/Status-/Deinstall-Befehle.
6. **Verbinden:**
   - Linux: `xfreerdp /v:<CT-IP>:3389 /u:flectar /p:<PASSWORT> /cert:ignore` (oder Remmina)
   - Windows: `mstsc` → `<CT-IP>:3389` → Benutzer `flectar` + Passwort
   - macOS: „Windows App“ (Microsoft Remote Desktop) → PC hinzufügen
   - Beim ersten Mal das selbstsignierte xrdp-Zertifikat bestätigen.
7. **In der Sitzung:** XFCE startet, Flectar Mail öffnet sich automatisch (Autostart). Konto hinzufügen:
   - **Gmail:** „Use a Gmail app password“ (Google-Konto braucht 2-Faktor; App-Passwort erstellen) – oder eigenes Google-Cloud-Projekt in den Sign-in-Einstellungen.
   - **Outlook / Microsoft 365:** Flectars eigene App-Registrierung (Microsoft zeigt ggf. „nicht verifiziert“; Organisationen können Admin-Zustimmung verlangen).
   - **Andere:** IMAP/POP3/SMTP/JMAP (Fastmail, iCloud, Zoho, Stalwart, Proton Bridge …).
   - Passwörter/Tokens landen im **gnome-keyring** (Secret Service), nie in der App-Datenbank.

## Architektur

- **Kein Webdienst, kein Container-Server:** Flectar Mail ist eine native Slint/Rust-Desktop-App (X11). Der Installer liefert dafür eine komplette, kleine Desktop-Umgebung im LXC: XFCE + xrdp (xorgxrdp) + gnome-keyring + xdg-desktop-portal-gtk + Firefox ESR.
- **Warum LXC, nicht VM:** XFCE/xrdp/Flectar Mail brauchen keine Kernel-Module, keine GPU und kein Passthrough; unprivilegierter LXC mit `nesting=1,keyctl=1` reicht (wie beim bestehenden `proton-download-box`-Muster). Kein Docker, kein Node, kein Python.
- **Verzeichnisse:** App-Binary `/usr/bin/flectar-mail`, Daten unter `/home/flectar` (bleiben bei `--update`), Installer-Konfiguration `/etc/flectar-mail.conf` (ohne Passwort), Setup-Log `/var/log/flectarmail-setup.log`. Es gibt keinen systemd-Service für die App; sie startet in der XFCE-Sitzung per Autostart.
- **xrdp-Ports:** Listener `[Globals] port=3389`. Die Session-Typen `[Xorg]`/`[Xvnc]` müssen `port=-1` behalten (das Script erzwingt das per awk; eine pauschale `sed`-Ersetzung aller `port=`-Zeilen würde den xrdp-Session-Start zerstören).
- **Desktop-Benutzer:** `flectar`, Passwort per `chpasswd` (PAM unlocked damit auch den Login-Keyring), Mitglied in `sudo` (Terminal im RDP).
- **Kein PWA/Web-UI:** Manifest, Service Worker, Responsive-Breakpoints und Browser-Konsole entfallen, weil es keine Web-Oberfläche gibt. Die UI-Prüfung erfolgt über eine echte RDP-Sitzung (XFCE + Flectar Mail) und den Xvfb-Smoke-Test.

## Offline-Verhalten

- **Flectar Mail ist auf dem CT offline-first:** Postfach, Kalender und Kontakte werden lokal unter `/home/flectar` gespeichert; ohne Internet zeigt die App die synchronisierten Daten weiter. Zum Bedienen brauchst du eine RDP-Verbindung zum laufenden CT (im LAN); ohne Netzwerk zum CT gibt es keine Sitzung.
- **Server-seitig:** Ersteinrichtung, Konto-Sync und `--update` brauchen Internet (GitHub-Release-Download, apt). Die App prüft einmal täglich GitHub auf neue Releases (in Einstellungen → Über abschaltbar) und meldet sie nur; eingespielt wird per `--update`.
- **Kein Offline-HTTP/Cache-Thema** wie bei PWA-Apps: Es gibt keinen Browser-Cache und keine Service-Worker-Fallen.

## Sicherheit und Hinweise

- **Nur im LAN betreiben.** xrdp nutzt Standard-Port 3389 mit selbstsigniertem Zertifikat und Passwort-Login; nicht ins Internet freigeben. Für Fernzugriff lieber VPN (z. B. Tailscale/WireGuard) nutzen.
- **Unprivileged LXC** ist Default; `--privileged` nur bei Bedarf (nicht nötig).
- **Passwörter:** Root-Passwort des CT und RDP-Passwort werden generiert und einmal in der Zusammenfassung angezeigt. RDP-Passwort ändern: `pct exec <ID> -- passwd flectar`; Root-Passwort: `pct exec <ID> -- passwd root`.
- **Mail-Daten und Konten liegen im CT** (`/home/flectar`, inkl. Keyring des Benutzers). Vor `--uninstall` oder Neuaufsetzen Backup/Snapshot erwägen: `vzdump <ID>` auf dem Host.
- **Kein globales `umask 077`** (bricht Directory-Storage); `.config` gehört dem Desktop-Benutzer, sonst startet xfconfd nicht.
- **Flectar Mail ist Beta** (0.1.0-beta.2, AGPL-3.0) und der HTML-Renderer experimentell; komplexe Mails können abweichen. Updates kommen als GitHub-Previews.

## Bekannte Stolpersteine

| Problem | Ursache | Lösung im Installer |
|---|---|---|
| RDP verbindet, dann „Error connecting to user session“ / Client-Timeout | `[Xorg]`/`[Xvnc]` in `xrdp.ini` auf `port=3389` statt `-1` (pauschales `sed` auf `^port=`) | awk setzt nur `[Globals] port=3389`; `[Xorg]`/`[Xvnc]` bleiben `port=-1` (auch bei `--update`) |
| XFCE startet halb (kein Panel/xfwm4, kein Autostart), `xfconfd: Einstellungsordner "(null)"` | `~/.config` gehört root (von `install -d` erzeugt) | `.config` + `.config/autostart` explizit `chown flectar:flectar` |
| GUI-Smoke-Test bei `--update` scheitert: „Flectar Mail is already running …“ | App sperrt `instance.lock` im Profil-Datenverzeichnis; laufende RDP-Sitzung hält den Lock | Smoke-Test nutzt isoliertes HOME/XDG-Verzeichnis unter `/tmp/flectar-smoke` |
| xfreerdp: „Timeout waiting for activation“, xrdp-Log „client supports gfx protocol“ | oben: falscher Xorg-Port | s. o.; nach Fix verbindet FreeRDP 2.6.1 stabil |
| RDP-Port-Check direkt nach Installation mal rot | kurzer Übergang nach xrdp-Restart | 5 Versuche mit 1 s Pause |
| Gmail-Login ohne eigenes Google-Projekt geht nicht | Google verlangt CASA-Prüfung (Flectar-Sponsoring) | Gmail-App-Passwort nutzen oder eigenes Google-Cloud-Projekt in den Sign-in-Einstellungen |
| Outlook meldet „nicht verifizierte App“ | Microsoft-Zertifizierung ausstehend; Org-Policies | für private Konten ok; ggf. Admin-Zustimmung |
| Kein Tray/Notification im Flatpak | Flatpak-Sandbox | .deb-Installation (dieser Installer) hat Tray + Benachrichtigungen |
| Disk voll bei großem Postfach | lokaler Mail-Cache wächst | `pct resize <ID> rootfs +5G` |
| Update trennt laufende RDP-Sitzung | `systemctl restart xrdp` | kurz warten, RDP neu verbinden; `/home/flectar` bleibt erhalten |

## Live-Test-Nachweis

**Real auf Proxmox VE 9.1.1 getestet (2026-12-29, ProxSmartHome 10.120.1.11):**

- **Getesteter Stand:** Installer-Commit `b53280b` (Script-SHA256 `9f21b7e3a6da30f453abe8c762934e809e2b82185c26758c872253b57f8ea6f6`), Raw-URL HTTP 200, SHA mit lokal identisch.
- **Frischer Install über den veröffentlichten One-Liner** (`raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh --non-interactive`) → **Exit 0** (nachdem die zwei Live-Bugs `.config`-Ownership und xrdp-Port gefixt und gepusht waren; siehe Stolpersteine).
- **Container:** CT `109` `flectarmail` @ `10.120.1.242:3389`, unprivileged `1`, `onboot: 1`, `features: nesting=1,keyctl=1`, `2 vCPU`, `2048 MB RAM`, `1024 MB Swap`, `10 GB Disk` auf Storage `local` (Thin-Pool `local-lvm` wurde wegen 25 %-Reserve-Regel korrekt übersprungen), `rootfs: local:109/vm-109-disk-0.raw,size=10G`.
- **Verifikation im Lauf:** `xrdp` + `xrdp-sesman` = `active`; Listener `*:3389`; Paket `flectar-mail` = `0.1.0~beta.2`; Benutzer `flectar` vorhanden; `/etc/xrdp/xrdp.ini` vorhanden; Host-TCP-Check `10.120.1.242:3389` = OK; GUI-Smoke-Test = „Flectar Mail lief 12 s unter Xvfb“; Disk 2,1 GB / 9,8 GB belegt. Gesamt-Exit 0.
- **Echter RDP-Test:** `xfreerdp 2.6.1` vom WorkThinkStation → Anmeldung als `flectar` → XFCE-Session (`xfce4-session`, `xfwm4`, `xfce4-panel`, `xfdesktop`, `xfconfd`), **Flectar Mail per Autostart gestartet** (`/usr/bin/flectar-mail`), fokussiertes Fenster 1320×800 → `docs/preview.png` (Willkommensbildschirm, keine Konten/Personendaten). Log: „Session in progress on display :10“ in `xrdp-sesman.log`.
- **Reboot-Test:** `pct reboot 109` → `xrdp` wieder `active`, `onboot: 1`, Port 3389 lauscht, Host-TCP OK, IP unverändert `10.120.1.242`; erneute RDP-Verbindung → XFCE + Flectar-Mail-Autostart wieder aktiv.
- **Update-Test:** derselbe veröffentlichte One-Liner mit `--update` → **Exit 0** (auch bei laufender RDP-Sitzung, Smoke-Test mit isoliertem HOME); Marker-Datei `/home/flectar/Documents/update-marker.txt` SHA-256 vorher/nachher identisch (`bbaa00333d6c35c7…`), `.config` weiter `flectar:flectar`; Service/Port/Paket wieder grün. Zusammenfassung zeigt kein Passwort (unverändert).
- **Status-Test:** `--status` über den One-Liner → Container running, xrdp läuft, App `0.1.0~beta.2`, Benutzer `flectar`, RDP `10.120.1.242:3389 (Port offen)`, Mail-Daten `/home/flectar`.
- **Uninstall-Test:** `--uninstall --yes` über den One-Liner → **Exit 0**, „Container 109 gelöscht“, `pct list` ohne `flectarmail`; danach frischer Install (s. o.) grün.
- **UI/PWA-Status:** Keine Web-UI vorhanden → kein Manifest/Service Worker/Breakpoints/Browser-Konsole. Native Slint-UI wurde in echter RDP-Sitzung und im Xvfb-Smoke-Test geprüft (Desktop-Auflösung 1440×900 angefragt, App-Fenster 1320×800). „Zum Home-Bildschirm“/PWA entfällt; Offline siehe Abschnitt Offline-Verhalten.
- **Vorschaubild:** `docs/preview.png` (1320×800, echte Flectar-Mail-UI aus der Live-RDP-Sitzung), oben im README per relativem Pfad eingebunden, im Repo versioniert.

## Lizenz

Installer-Skripte: MIT (siehe `LICENSE`). Flectar Mail selbst: AGPL-3.0 (Upstream `flectar/mail`).
