# Open360 – Supabase

Datenbank-Migrationen für alle Open360-Apps. Konten liegen in Firebase Authentication,
Supabase vertraut den Firebase-ID-Tokens über „Third-Party Auth“. Die Nutzer-ID ist die
Firebase-UID (`public.firebase_uid()`, Text).

| Migration | Inhalt |
| --- | --- |
| `20261203090000_profiles.sql` | `firebase_uid()`, Tabelle `profiles` (Website) |
| `20261203100000_orbit.sql` | Orbit: Ordner, Dateien, Versionen, Freigaben, Storage-Bucket `orbit` ([open360-orbit](https://github.com/git-noah2026/open360-orbit)) |

## Einspielen

Dieser Ordner ist das `supabase/`-Verzeichnis des CLI-Projekts (Projektwurzel ist `C:\open360`):

```
supabase link --project-ref <ref>
supabase db push
```

Vorher in `20261203090000_profiles.sql` `__FIREBASE_PROJECT_ID__` durch die Firebase-Projekt-ID ersetzen.
Die Orbit-Migration wird im Orbit-Repo mit PGlite getestet (`npm test`).

## Projekt

- Supabase: `ellotxqcmifycogifqth` (Open360, eu-central-1 / Frankfurt), URL `https://ellotxqcmifycogifqth.supabase.co`
- Firebase: `open360-andrerer` – in Supabase als Third-Party Auth eingetragen (Management API,
  `config push` übernimmt diesen Teil von `config.jsonc` nicht)
- CLI immer mit Projektwurzel `C:\open360` aufrufen: `supabase db push --remote --workdir C:/open360`
- Datenbank-Passwort nur lokal in `.env.local` (nicht im Repo)
