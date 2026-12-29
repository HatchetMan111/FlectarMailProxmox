# Flectar Mail – Proxmox VE Installer

> **Hinweis:** Diese README wird nach dem Live-Test auf Proxmox VE final aktualisiert (Vorschaubild, Nachweise, Ressourcen, Optionen).

Ein One-Liner erstellt einen unprivilegierten Debian-13-LXC mit XFCE-Desktop + xrdp (Port 3389) und installiert **Flectar Mail** – den nativen Desktop-Mail-Client (Rust + Slint, IMAP/POP3/SMTP/JMAP/CalDAV/CardDAV) – als offizielles `.deb`-Release von [flectar/mail](https://github.com/flectar/mail).

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FlectarMailProxmox/main/install/flectarmail.sh)"
```

Details folgen nach dem Live-Test.
