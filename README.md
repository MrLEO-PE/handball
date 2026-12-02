# Handball Class App (Year 9)

One-page PE app for a Year 9 handball term: lessons, warm-up levels in fixed teams, exercise bank with animations, self and teacher assessment.

Live: https://mrleo-pe.github.io/handball/

## Online data (Supabase)

1. In Supabase, open SQL Editor, paste `supabase.sql`, Run.
2. In Project Settings, API, copy the Project URL and the anon public key.
3. In `index.html`, fill `const SUPA={url:'',key:''};` with them.
4. Teacher PIN starts at 1234: change it in the app, Setup.

With `SUPA` empty the app runs in demo mode (data stays on the device).
