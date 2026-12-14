# SyncDeploy-Installer

Richtet SyncDeploy auf einem Ubuntu-Server (22.04 oder neuer, x86_64) vollständig ein: Docker, alle Dienste,
Konfiguration und Zugangsdaten. Am Ende zeigt das Skript Adresse, Benutzer und Passwort der WebUI.

```bash
curl -fsSL https://raw.githubusercontent.com/CelduinX/syncdeploy-installer/main/install.sh | sudo bash
```

Die Docker-Images kommen fertig gebaut aus den [Releases](https://github.com/CelduinX/syncdeploy-installer/releases),
auf dem Server wird nichts kompiliert.

Derselbe Befehl aktualisiert eine bestehende Installation. Alle Optionen:

```bash
curl -fsSL https://raw.githubusercontent.com/CelduinX/syncdeploy-installer/main/install.sh | bash -s -- --help
```

## Lizenzhinweise

Die Images enthalten freie Software unter eigenen Lizenzen, darunter iPXE (GPLv2, angepasst), den Linux-Kernel und
Pakete aus Alpine Linux und Debian. Die Quellen des angepassten iPXE liegen jedem Release als `ipxe-quellen.tar.gz`
bei, die Quellen der unveränderten Pakete stellen Alpine Linux und Debian bereit. SyncDeploy selbst: alle Rechte vorbehalten.
