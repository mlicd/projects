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

### Before you start: the transport rule must already exist
The app only edits the domain list of an existing rule. It never creates a rule or changes its action. The rule must:

1. **Have a name that starts with `RulePrefix`** from config.psd1 (default `Block Domain`).
2. **Use the condition "The sender's domain is…"** (`SenderDomainIs`). This is the only condition the app reads and writes. If the rule matches senders some other way, the app adds a second condition, and because a message must match all conditions, this silently changes what the rule blocks.
3. **List at least one domain.** A rule with no condition applies to all mail.
4. **Have its action set**: delete, reject or quarantine. You choose this in the admin center or when creating the rule; the app leaves it alone.

Check an existing rule:
```powershell
Get-TransportRule 'Block Domain' | Format-List Name, State, SenderDomainIs, FromAddressContainsWords, DeleteMessage, RejectMessageReasonText, Quarantine
```

Or create one (pick one action; `example.com` is a placeholder you can remove once real domains are added):
```powershell
New-TransportRule -Name 'Block Domain' -SenderDomainIs 'example.com' -DeleteMessage $true
# alternatives: -Quarantine $true   or   -RejectMessageReasonText 'Sender blocked'
```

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
4. Copy the **Application (client) ID** into `AppId` in config.psd1.
5. Go to **Enterprise applications → BlocklistApp → Overview** and note its **Object ID**. You need it in the next step.

Do **not** assign the Exchange Administrator role; the next step grants a much narrower permission.

### c2) Grant only the Transport Rules permission in Exchange
The app needs only Exchange's **Transport Rules** role. It is granted through a custom role group in Exchange Online.

An Entra app has three IDs; two are used here. Don't mix up the two Object IDs:

| ID | Where to find it | Used for |
|---|---|---|
| Application (client) ID | App registrations → BlocklistApp → Overview | `AppId` in config.psd1, `-AppId` below |
| Object ID of the **enterprise application** | Enterprise applications → BlocklistApp → Overview | `-ObjectId` and `-Member` below |
| Object ID of the app registration | App registrations → BlocklistApp → Overview | **Not used** |

Run this once in Exchange Online PowerShell, signed in as an admin (`Connect-ExchangeOnline`):

```powershell
$appId = '<Application (client) ID>'
$spId  = '<Enterprise application Object ID>'

# 1. Make the app known to Exchange. If this fails with "...already exists",
#    the reference is already there: skip it and continue.
New-ServicePrincipal -AppId $appId -ObjectId $spId -DisplayName 'EXO Blocklist App'

# 2. Check that the reference points to this app (AppId and ObjectId must match the values above).
Get-ServicePrincipal -Identity $spId | Format-List DisplayName, AppId, ObjectId

# 3. Create a role group with only the Transport Rules role and add the app to it.
New-RoleGroup -Name 'EXO Blocklist App' -Roles 'Transport Rules' -Description 'Manages the domain block rule(s)'
Add-RoleGroupMember -Identity 'EXO Blocklist App' -Member $spId
```

Notes:
- `Exchange.ManageAsApp` with admin consent (section c, step 3) is still required. The role group decides *what* the app may do; the API permission lets it sign in to Exchange at all.
- Role changes can take a while to apply. If the first run of the app fails with a permissions error or "not recognized as a cmdlet", wait and retry before changing anything.
- Exchange can't limit this role to one rule. The app can change **any** mail flow rule in the tenant.
- Simpler but much broader alternative: skip this section and assign the Entra role **Exchange Administrator** to the app (Roles & admins → Exchange Administrator → Add assignments).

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
- **Input:** accepts `example.com`, `mail.example.com`, `user@example.com` or a URL. The input is normalized to a lowercase domain.
- **Several at once:** separate entries with spaces, commas, semicolons or new lines (up to 200 per submission). All accepted domains are written in **one** Exchange update, so a batch takes about as long as a single domain. The page lists what was added, skipped and rejected, and leaves rejected entries in the box for correction. If the rule fills up mid-batch, what fits is added and the rest is rejected with a note.
- **Skipped without changes:** duplicates, and domains whose parent domain is already blocked.
- **Refused:** domains on the protected list. Removing the **last** domain from a rule is also refused, because an empty condition would make the rule apply to all mail.
- **Which rule is used:** every rule whose name starts with `RulePrefix` is managed. New domains go into the last one. If that rule is near the ~8 KB limit, the app tells you to clone it as "<prefix> 2" in the admin center. After that, new domains go there automatically.
- **Log:** each change is written to `changes.log`.
- **Access:** the server listens on localhost only and refuses any connection that doesn't come from this machine, independent of firewall settings. POST requests from other websites are rejected (Origin check).

## Security note
Whoever has the certificate and the app ID can change any mail flow rule in your tenant. That includes creating a rule that forwards all mail to an outside address. (With the Exchange Administrator alternative, they control all of Exchange.) Keep the .pfx file out of synced folders and git.
