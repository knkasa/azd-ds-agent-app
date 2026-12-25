# Deploy webapp (Data Scientist Agent webapp on Azure).
Need Node.js=22.13, Python=3.12, PowerShell>=7.0.  

Run **setup-local.ps1** to install local dependency.

Login to AZ CLI. `az login` and `azd config set auth.useAzCliAuth true`

Run as,
```
pwsh -NoProfile -File ./scripts/deploy.ps1 -ConfigFile ./config/deploy.json -Username 'admin' -Password 'xxxxxxxx'
```

## Note
- Currently, CSV cannot be swapped.
- feature/entra-id-login branch supports any CSV data, update ontology.json inside. (Also, use EntraID login)
