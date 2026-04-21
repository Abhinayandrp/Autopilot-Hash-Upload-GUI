# Autopilot Hash Upload Tool

A simple desktop tool that registers your Windows device to **Microsoft Intune Autopilot** in one click — no need to manually export files or upload through the portal.

---

## What it does

- Opens a browser for you to sign in with your admin account
- Automatically sets up everything needed in your tenant (first time only)
- Reads your device's unique hardware identity and uploads it to Intune
- Assigns a **Group Tag** so the device picks up the right Autopilot profile

---

## Screenshots

> Hash Upload Tab — tracks each step in real time

> Settings Tab — configure Tenant ID and Group Tag

---

## Requirements

| Requirement | Detail |
|---|---|
| OS | Windows 10 / Windows 11 |
| PowerShell | Version 5.1 |
| Account | Global Admin or Application Admin in Azure AD |
| Internet | Required (for Microsoft sign-in and Intune upload) |

No additional software or module installation needed — everything is bundled.

---

## How to use

1. **Run** `Gather Hash_1.ps1` as Administrator
2. Click **Start Autopilot Collection**
3. A browser window opens — sign in with your admin account
4. Wait for all 4 steps to complete:
   - ✅ Copy Libraries
   - ✅ Authenticate
   - ✅ Upload Hash
   - ✅ Complete
5. Device is now registered in Intune Autopilot

> On first run, the tool creates an App Registration in your tenant automatically. You only sign in once — credentials are saved for future runs.

---

## Settings

Go to the **Settings** tab to configure:

| Setting | Description |
|---|---|
| **Tenant ID** | Your Azure AD Tenant ID (auto-detected from sign-in if left blank). Masked by default — use the toggle to reveal. |
| **Group Tag** | The Autopilot Group Tag to assign to the device |

- **Save Settings** — saves your changes
- **Reset App Registration** — clears saved credentials so you can re-authenticate from scratch

---

## Logs

Logs are saved automatically to:
```
C:\AutopilotLogs\AutopilotLog_<timestamp>.txt
```

---

## Bundled Libraries

All required Microsoft libraries are included — no internet-based installation needed:

- `WindowsAutoPilotIntune` v5.0
- `Microsoft.Graph.Intune` v6.1907.1.0
- `AzureAD` v2.0.2.140

---

## Authentication

Uses **browser-based sign-in** (OAuth2) — the same experience you get with other Microsoft tools. No passwords are stored. A short-lived app secret is saved locally in `AutopilotApp_Config.json` and renewed automatically when it expires.

---

## License

MIT License — see [LICENSE](LICENSE) for details.

---

**Developed by Abhinay Pal**
