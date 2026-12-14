# SyncDeploy-Installer

Richtet SyncDeploy auf einem Ubuntu-Server (22.04 oder neuer, x86_64) vollständig ein: Docker, alle Dienste,
Konfiguration und Zugangsdaten. Am Ende zeigt das Skript Adresse, Benutzer und Passwort der WebUI.

```bash
curl -fsSL https://raw.githubusercontent.com/CelduinX/syncdeploy-installer/main/install.sh | sudo bash
```

Der Quellcode von SyncDeploy ist privat. Das Skript fragt deshalb nach einem GitHub-Token mit Leserecht
(fine-grained Token, nur Repository `syncdeploy`, *Contents: Read-only*). Es wird nicht gespeichert.

Derselbe Befehl aktualisiert eine bestehende Installation. Alle Optionen:

```bash
curl -fsSL https://raw.githubusercontent.com/CelduinX/syncdeploy-installer/main/install.sh | bash -s -- --help
```
