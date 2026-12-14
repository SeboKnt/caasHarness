# Identity-Aware Proxy (IAP) — Browser Login für Cloud Run

Dieser Leitfaden dokumentiert, wie Cloud Run Dienste (z. B. FreeLLMAPI) mit Googles Identity-Aware Proxy (IAP) geschützt werden, sodass Entwickler sich im Webbrowser direkt mit ihrem Google-Konto (`@gmail.com` oder Google Workspace) anmelden können, **ohne** einen lokalen Proxy (`localhost:8080`) betreiben zu müssen.

---

## Hintergrund: Die zwei Schleusen von IAP

IAP prüft zwei unabhängige Stufen:

```
[ Webbrowser ]
       │
       ▼
1. Schleuse: OAuth-Consent / Brand  ──► Wer darf sich einloggen? (Audience)
       │                                 (Standard-Client: nur Workspace-Org / keine externen @gmail.com)
       │                                 (Custom-Client: Extern / beliebige Google-Konten)
       ▼
2. Schleuse: IAP IAM               ──► Wer hat Zugriffsrechte? (roles/iap.httpsResourceAccessor)
       │
       ▼
[ Cloud Run Service ]
```

* **Warum ein Google Workspace Account NICHT erforderlich ist:**
  Der standardmäßige Google-managed OAuth Client von IAP ist auf die interne Workspace-Organisation beschränkt. `@gmail.com`-Konten werden als „Out-of-Org / Extern“ abgewiesen (Fehler: *„You don't have access“*).
  Sobald ein eigener OAuth-Client mit Nutzertyp **Extern** hinterlegt ist, lässt Schleuse 1 jedes berechtigte Google-Konto durch!
* **Warum dieser Schritt einmalig manuell in der Google Konsole erfolgen muss:**
  Google untersagt aus Sicherheits- und Anti-Phishing-Gründen die Erstellung externer OAuth 2.0 Web Clients rein per API/Terraform. Der Entwickler muss den Zustimmungsbildschirm einmalig in der Google Cloud Console anlegen.

---

## Einmalige Einrichtung in einem NEUEN Google Cloud Projekt (Dauer: ~2 Minuten)

Wenn du diese Infrastruktur in einem neuen, sauberen Google Cloud Projekt ausrollst:

### 1. Neues GCP-Projekt vorbereiten
```bash
gcloud config set project <DEIN-NEUES-PROJEKT-ID>
```

### 2. OAuth-Client in der Google Cloud Console erstellen
1. Öffne die Anmeldedaten-Seite deines Projekts:
   👉 `https://console.cloud.google.com/apis/credentials?project=<DEIN-PROJEKT-ID>`
2. Falls noch kein Zustimmungsbildschirm existiert:
   - Unter **OAuth-Zustimmungsbildschirm** / **Google Auth Platform** auf **Jetzt starten** klicken.
   - Nutzertyp: **Extern (External)** auswählen.
   - App-Name (z. B. `AI Lab`), Support-E-Mail und Entwickler-E-Mail angeben und speichern.
3. Klicke auf **+ Anmeldedaten erstellen** ➔ **OAuth-Client-ID**.
4. Wähle als Anwendungstyp: **Webanwendung**.
5. Name vergeben (z. B. `IAP Cloud Run`).
6. Trage unter **Autorisierte Weiterleitungs-URIs** ein:
   ```text
   https://iap.googleapis.com/v1/oauth/clientIds/<DEINE_CLIENT_ID>:handleRedirect
   ```
   *(Tipp: Du kannst das Feld im ersten Klick leer lassen, den Client erstellen, die erzeugte Client-ID kopieren und dann die URI mit `:handleRedirect` nachtragen und speichern).*
7. Kopiere die **Client-ID** und das **Client-Secret**.

### 3. Werte in `terraform.tfvars` eintragen
Füge die beiden Werte in deine `terraform/terraform.tfvars` ein:
```hcl
freellm_iap_client_id     = "123456789-xyz.apps.googleusercontent.com"
freellm_iap_client_secret = "GOCSPX-..."
```

### 4. Terraform ausführen
```bash
cd terraform
terraform apply
```
*(Oder `./build.sh` aus dem Projekt-Root).*

---

## Was Terraform danach vollautomatisch übernimmt

Sobald die beiden Variablen gesetzt sind, automatisiert Terraform alle weiteren Schritte:
* Aktiviert die API `iap.googleapis.com`.
* Aktiviert natives IAP auf dem Cloud Run Dienst (`gcloud run services update ... --iap`).
* Bindet die OAuth-Client-ID und das Secret an die IAP-Einstellungen (`gcloud iap settings set`).
* Weist dem IAP-Dienstkonto (`service-<PROJECT_NUMBER>@gcp-sa-iap.iam.gserviceaccount.com`) die Rolle `roles/run.invoker` zu, damit IAP Anfragen an Cloud Run weiterleiten darf.
* Vergibt `roles/iap.httpsResourceAccessor` an deine E-Mail (`user:sebastian.alxr@gmail.com`) und an die Agent-Dienstkonten.

---

## Testen & Fehlerbehebung

* **Wichtig:** Immer in einem **neuen Inkognito-/Privatfenster** testen. Browser cachen abgewiesene IAP-Sitzungen bis zu 10 Minuten.
* **Test-URL:** `https://<service-name>-<hash>-<region>.run.app`
* Wenn Google nach dem Klick fragt, melde dich mit deinem autorisierten Google-Konto an. Du wirst sofort auf die geschützte Web-App weitergeleitet.
