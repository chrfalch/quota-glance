# Quota Glance

Quota Glance is a small macOS menu bar app written in Swift. Each named subscription gets a square with its provider’s color mark and a quota-colored border. Click the squares to see the remaining quota and reset time for each window the provider supplies.

The bundled [Claude color](https://unpkg.com/@lobehub/icons-static-svg@1.107.0/icons/claude-color.svg), [Gemini color](https://unpkg.com/@lobehub/icons-static-svg@1.107.0/icons/gemini-color.svg), and [OpenAI knot](https://unpkg.com/@lobehub/icons-static-svg@1.107.0/icons/openai.svg) marks come from LobeHub Icons 1.107.0. Quota Glance renders the OpenAI knot in ChatGPT teal. See [Third-party notices](THIRD_PARTY_NOTICES.md) for the license.

## Run on your Mac

Use macOS 14 Sonoma or later and Xcode 15 or later.

1. Open **QuotaGlance.xcodeproj** in Xcode.
2. Select the **Quota Glance** scheme and **My Mac**. Press **⌘R**. Settings opens on first launch.
3. Select **Add Subscription**, pick a provider, and click **Connect**. A name such as **Claude Work** is optional.

To keep the app in Applications, open Terminal in this folder and build a local copy.

```sh
xcodebuild -project QuotaGlance.xcodeproj -scheme 'Quota Glance' \
  -configuration Release -derivedDataPath ./build build
open ./build/Build/Products/Release
```

Quit any running copy of Quota Glance, then drag **Quota Glance.app** from Finder to **Applications** and open it there. The project uses local ad hoc signing and requires no Apple Developer account or third-party libraries. For automatic launch on sign-in, add the installed app under **System Settings → General → Login Items & Extensions**.

## Connect accounts

Choose a provider in **Settings → Add Subscription**, enter an optional name, and click **Connect**. Quota Glance opens the provider’s authorization page in your default browser. When the provider supplies a code, the connection sheet shows where to enter it.

- **Claude** uses [Claude Code](https://code.claude.com/docs/en/setup) and displays the Claude subscription’s quota windows.
- **ChatGPT · Codex** uses the [Codex CLI](https://developers.openai.com/codex/cli) and displays the Codex allowance included with the ChatGPT account. It starts with browser sign-in and requests a device code if the CLI rejects that flow.
- **Gemini · Antigravity** uses the [Antigravity CLI](https://antigravity.google/download) and reads Gemini coding quota with `agy usage --json`. Use Antigravity CLI 1.5.22 or newer. Gemini web usage is a separate metric.

Each new subscription gets its own provider-managed CLI profile under your Mac’s Application Support folder. To track multiple Claude accounts, add a subscription for each and choose the intended account in your browser. Install missing CLIs using the links shown in Settings, then retry **Connect**.

Quota Glance can also use a local Antigravity executable at `~/Library/Application Support/Quota Glance/Runtimes/Antigravity/antigravity` or an existing T3-managed executable. Install or update either runtime separately from Quota Glance.

## Refresh and status

Usage refreshes at launch, after your Mac wakes, and every five minutes by default. Settings offers intervals from one to 30 minutes. Click the refresh arrow in the popover to check immediately.

The square reflects the quota window with the least remaining capacity. **Green** means above 30%, **yellow** means above 10% through 30%, and **red** means 10% or less. **Gray** means a current reading is unavailable. If a scheduled fetch fails, the popover shows the error and any last known reading with its original timestamp.

Existing Claude and Gemini subscription names and refresh settings carry forward. Select **Reconnect** to link each account to its provider CLI. Existing Codex profiles continue to work.
