# GitHub App Webhook & Migration Guide

Dieser Leitfaden beschreibt, wie die GitHub App (`gcloud-ai-swarm`) mit dem Google Cloud Run Dispatcher kommuniziert und **was zu tun ist, wenn sich die Dispatcher-URL ändert oder das Projekt umzieht**.

---

## 📍 Wo ist der Webhook hinterlegt?

In deiner GitHub App unter:  
👉 **[github.com/settings/apps](https://github.com/settings/apps)** ➔ Wähle **`gcloud-ai-swarm`** (oder deine App) ➔ **General** ➔ Abschnitt **Webhook**.

- **Webhook URL:** `https://<dispatcher-service-url>/webhook`
- **Aktuelle URL:** `https://ai-lab-dev-dispatcher-309392925177.europe-west3.run.app/webhook`
- **Webhook secret:** *(leer lassen)*
- **SSL verification:** `Enable SSL verification`
- **Active:** `[x] Active`

---

## ⚠️ Wann MUSS die Webhook-URL geändert werden?

Die Webhook-URL in der GitHub App muss aktualisiert werden, wenn:

1. **Projekt-Umzug:** Du ziehst in ein anderes Google Cloud Projekt um.
2. **Regionswechsel:** Du wechselst z. B. von `europe-west3` (Frankfurt) nach `us-central1` (Iowa), um den Cloud Run Free Tier zu nutzen. (Cloud Run URLs enthalten die Regions- und Projektnummer).
3. **Neues Deployment:** Der Dispatcher-Dienst wird unter einem neuen Namen oder Account deployed.
4. **Custom Domain:** Du bindest eine eigene Domain an Cloud Run an (z. B. `https://swarm.deinedomain.com/webhook`).

---

## 🔄 Schritt-für-Schritt: Webhook-URL nach Umzug aktualisieren

### Schritt 1: Neue Dispatcher-URL auslesen
Führe im Terminal aus:
```bash
gcloud run services describe ai-lab-dev-dispatcher \
  --region=<deine-region> \
  --project=<dein-projekt-id> \
  --format="value(status.url)"
```
*(Beispielausgabe: `https://ai-lab-dev-dispatcher-xyz.a.run.app`)*

### Schritt 2: Webhook in der GitHub App anpassen
1. Gehe auf **[github.com/settings/apps](https://github.com/settings/apps)**.
2. Klicke auf deine App (z. B. `gcloud-ai-swarm`).
3. Scrolle auf der Seite **General** nach unten zu **Webhook**.
4. Trage die neue URL mit dem Suffix `/webhook` ein:
   ```text
   https://<neue-dispatcher-url>/webhook
   ```
5. Klicke auf **Save changes**.

### Schritt 3: Event-Abonnement prüfen (Nur bei Neuerstellung)
Unter **Permissions & events** ➔ ganz unten bei **Subscribe to events**:
- Sicherstellen, dass der Haken bei **Issues** aktiv ist.

---

## 🔍 Troubleshooting & Webhook-Prüfung

Wenn nach dem Erstellen eines Issues mit `ai:task` kein Job anspringt:

1. Gehe in deiner GitHub App auf **Advanced** ➔ **Recent Deliveries**.
2. Dort siehst du jeden einzelnen HTTP-Request, den GitHub an Cloud Run geschickt hat:
   - **Grüner Haken (200 OK):** Webhook ist angekommen und Cloud Run hat den Worker gestartet.
   - **Rotes Ausrufezeichen (404 / 502 / Timeout):** Die URL ist falsch oder der Cloud Run Dispatcher schläft/ist nicht erreichbar.
3. Klicke auf die jeweilige Delivery, um den genauen Fehlercode und die Antwort des Dispatchers einzusehen.
