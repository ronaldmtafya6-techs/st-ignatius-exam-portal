# School portal email reset setup

## Supabase connection

The portal is connected to the Supabase project `st ignatius exam portal`.

- Project URL: `https://qoweplkzlnrkcorqbtmf.supabase.co`
- Browser API key: the publishable/anon key is included in `index.html` and is safe for browser use.
- Shared tables: `school_accounts`, `student_marks`, `portal_reset_codes`, and `portal_settings`.
- Browser operations use PostgreSQL security-definer functions with the tables protected by RLS.

The publishable key is not a database password or service-role key. Do not add the database password or service-role key to the HTML.

The portal's admin/teacher access password is stored in this browser. The reset code is sent to the configured school admin inbox and verified by the local server before the password is changed in the current browser.

## Configure SMTP

1. Copy `.env.example` to `.env` (in PowerShell: `Copy-Item .env.example .env`).
2. Set `SMTP_USER` and `SMTP_FROM` to the account that will send reset emails.
3. Set `SMTP_PASSWORD` to that account's SMTP/app password. For Gmail, use a Google App Password; do not use or share your normal Google password.
4. Confirm `ADMIN_RESET_EMAIL` is the school inbox that should receive the reset code.

For Gmail, use a Google App Password (2-Step Verification must be enabled) and remove any spaces from the app password. The `.env` file is ignored by Git. Never put SMTP credentials in `index.html` or share them in chat.

## Run the portal

Open PowerShell in this folder and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\portal-server.ps1
```

Keep that window open, then open `http://127.0.0.1:8765/` in your browser. The reset email feature does not work when opening `index.html` directly as a `file://` page.

From the Admin Dashboard, select **Send reset code**, enter the emailed 6-digit code, and choose a new shared access password (8-64 characters). Codes expire after 10 minutes and allow up to five attempts; requests are limited to one per minute.

## Important limitations

This server listens only on this computer (`127.0.0.1`). The portal's accounts, marks, and shared access password remain in browser-local storage; changing the password updates the current browser only. This is a local demo, not a secure school-wide deployment. A network deployment needs a hosted backend, HTTPS, and centralized account storage.
