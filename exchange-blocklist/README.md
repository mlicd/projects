# Domain Blocklist (Exchange Online transport rule)

A local one-page app that adds and removes sender domains on an Exchange Online transport rule.
It consists of `Start-EXOBlocklist.ps1`, `index.html` and `config.example.psd1`. The only dependency is PowerShell 7 plus the ExchangeOnlineManagement module.

## 1. Try it in mock mode first (no Exchange needed)

```powershell
Copy-Item config.example.psd1 config.psd1   # config.psd1 is git-ignored; the example has MockMode = $true
pwsh ./Start-EXOBlocklist.ps1
```

Open http://localhost:8080. Changes are kept in memory only and are lost when you stop the server.

## 2. One-time setup for the real tenant

### a) Install
```powershell
Install-Module ExchangeOnlineManagement -Scope CurrentUser
```

### b) Create a certificate
**Windows** (the certificate stays in your user certificate store):
```powershell
$c = New-SelfSignedCertificate -Subject "CN=BlocklistApp" -CertStoreLocation Cert:\CurrentUser\My `
     -KeyExportPolicy NonExportable -KeySpec Signature -KeyLength 2048 -NotAfter (Get-Date).AddYears(2)
Export-Certificate -Cert $c -FilePath .\BlocklistApp.cer
$c.Thumbprint            # -> CertificateThumbprint in config.psd1
```
**macOS/Linux:**
```bash
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out BlocklistApp.cer -days 730 -nodes -subj "/CN=BlocklistApp"
openssl pkcs12 -export -out BlocklistApp.pfx -inkey key.pem -in BlocklistApp.cer   # set a password
rm key.pem               # -> CertificatePath in config.psd1
```

### c) Register the app in Entra (entra.microsoft.com)
1. Go to **App registrations → New registration**. Use the name "BlocklistApp", single tenant, and no redirect URI.
2. Go to **Certificates & secrets → Certificates → Upload** and choose `BlocklistApp.cer`.
3. Go to **API permissions → Add → APIs my organization uses → Office 365 Exchange Online → Application permissions**. Select **Exchange.ManageAsApp**, then click **Grant admin consent**.
4. Go to **Roles & admins → Exchange Administrator → Add assignments** and add the BlocklistApp application.
5. Copy the **Application (client) ID** into `AppId` in config.psd1.

### d) Edit config.psd1
Set the following values:
- `MockMode = $false`
- `Organization` to your `*.onmicrosoft.com` name
- `AppId`
- either `CertificateThumbprint` or `CertificatePath`
- `RulePrefix` to your rule's name

Add your own domain(s) to `ProtectedDomains`.

## 3. Run
```powershell
pwsh ./Start-EXOBlocklist.ps1
```
Changes take effect within a few minutes. Exchange's own propagation delay applies.

## Behavior
- **Input:** accepts `example.com`, `news.example.com`, `user@example.com` or a URL. The input is normalized to a lowercase domain.
- **Skipped without changes:** duplicates, and domains whose parent domain is already blocked.
- **Refused:** domains on the protected list. Removing the **last** domain from a rule is also refused, because an empty condition would make the rule apply to all mail.
- **Which rule is used:** every rule whose name starts with `RulePrefix` is managed. New domains go into the last one. If that rule is near the ~8 KB limit, the app tells you to clone it as "<prefix> 2" in the admin center. After that, new domains go there automatically.
- **Log:** each change is written to `changes.log`.
- **Access:** the server listens on localhost only. POST requests from other websites are rejected (Origin check).

## Security note
The certificate plus the app ID give Exchange Administrator rights over your tenant. Keep the .pfx file out of synced folders and git.
