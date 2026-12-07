# Quota Glance

Quota Glance is a small macOS menu bar app written in Swift. Each named subscription gets a square marked **C** for Claude, **G** for Gemini, or **O** for ChatGPT’s Codex quota. Click the squares to see the remaining quota and reset time for each window the provider supplies.

## Run on your Mac

Use macOS 14 Sonoma or later and Xcode 15 or later.

1. Open **QuotaGlance.xcodeproj** in Xcode.
2. Select the **Quota Glance** scheme and **My Mac**. Press **⌘R**. Settings opens on first launch.
3. Select **Add Subscription**, pick a provider, and give the account a name such as **Claude Max** or **Claude Work**. Follow the connection instructions below or in the editor.

To keep the app in Applications, open Terminal in this folder and build a local copy.

```sh
xcodebuild -project QuotaGlance.xcodeproj -scheme 'Quota Glance' \
  -configuration Release -derivedDataPath ./build build
open ./build/Build/Products/Release
```

Quit any running copy of Quota Glance, then drag **Quota Glance.app** from Finder to **Applications** and open it there. The project uses local ad hoc signing and requires no Apple Developer account or third-party libraries. For automatic launch on sign-in, add the installed app under **System Settings → General → Login Items & Extensions**.

## Connect accounts

### Claude

Sign in to the account in Chrome, then open [Claude’s usage page](https://claude.ai/settings/usage). Press **⌥⌘I**, select **Network**, reload, and select the request with a path ending in `/usage` on `claude.ai`. In the request’s **Cookies** tab, copy the **sessionKey** value into the Claude field in Quota Glance. You can also paste the request’s full Cookie header, and Quota Glance will keep only `sessionKey`.

For another Claude account, repeat this in a separate browser profile or private window and add another subscription in Settings. For multiple Claude workspaces in a single login, copy each workspace’s UUID from the request URL between `/organizations/` and `/usage` and enter it on the corresponding subscription.

### Gemini

Sign in to the account in Chrome and open [Gemini’s usage page](https://gemini.google.com/usage). In Chrome’s **Network** panel, reload and select an `executeQuery` request on `gemini.google.com`. Open **Headers → Request Headers** and copy the **Cookie** value into Quota Glance. Set the Google account index to the number in your dashboard URL’s `/u/N/` segment, or **0** for the default account.

Quota Glance reads the Gemini web app’s reported 5-hour and weekly limits where available.

### ChatGPT · Codex

Install the [Codex CLI](https://developers.openai.com/codex/cli), then run `codex login` and use your ChatGPT account. Add **ChatGPT · Codex** in Settings. If you installed the CLI in a custom location, run `command -v codex` in Terminal and paste its absolute path into **Codex executable**.

To use two ChatGPT accounts, create another CLI login and enter its directory in the second subscription’s **Codex home** field.

```sh
CODEX_HOME="$HOME/.codex-work" codex login
```

Use `~/.codex-work` as that subscription’s Codex home. Quota Glance reads the included **Codex** limits via the local CLI. ChatGPT conversation caps are outside this app’s coverage.

## Refresh and status

Usage refreshes at launch, after your Mac wakes, and every five minutes by default. Settings offers intervals from one to 30 minutes. Click the refresh arrow in the popover to check immediately.

The square reflects the quota window with the least remaining capacity. **Green** means above 30%, **yellow** means above 10% through 30%, and **red** means 10% or less. **Gray** means a current reading is unavailable. If a scheduled fetch fails, the popover shows the error and any last known reading with its original timestamp.

Claude and Gemini session credentials are stored in the Mac’s Keychain. The app sends them only to their respective provider and blocks redirects. These browser-backed integrations depend on the providers’ usage pages, which can change. When a browser session expires or is revoked, open the usage dashboard again and replace its session in **Settings → Edit**.
