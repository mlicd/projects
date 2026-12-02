@{
    # $true = in-memory fake rule, no Exchange connection. Use it to try the UI first.
    MockMode              = $true

    # Exchange Online app-only auth (see README for setup)
    Organization          = 'yourtenant.onmicrosoft.com'
    AppId                 = '00000000-0000-0000-0000-000000000000'
    CertificateThumbprint = ''   # Windows: certificate in Cert:\CurrentUser\My
    CertificatePath       = ''   # macOS/Linux: path to .pfx (password prompted at start)

    # Every transport rule whose name starts with this is managed.
    # New domains go into the last one (sorted by name).
    RulePrefix            = 'Block newsletters'

    Port                  = 8080

    # Domains the app refuses to block (exact match, or a parent of one of these).
    ProtectedDomains      = @(
        'gmail.com', 'outlook.com', 'hotmail.com', 'live.com', 'yahoo.com',
        'icloud.com', 'me.com', 'microsoft.com', 'onmicrosoft.com'
        # add your own domain(s) here
    )
}
