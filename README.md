![Ferrila working at a laptop with a cup of tea](docs/brand/ferrila-banner.png)

<h1 align="center"><sub>ChatGPT → Codex → Grok&nbsp;Bot →</sub> <strong>Calm&nbsp;Agent</strong></h1>

<p align="center">A new paradigm for human–agent interaction.</p>

<p align="center">macOS · <a href="https://github.com/CLaSLoVe/Calm-Agent/releases/download/v1.15.0/Ferrila-WebKit-1.15.0-78.zip">Download for Mac</a> · <a href="https://claslove.github.io/Calm-Agent/?lang=en#watch">Watch the 57-second demo</a> · <a href="https://claslove.github.io/Calm-Agent/?lang=en">Explore Ferrila</a> · <a href="#get-started">Get started</a> · <a href="README.zh-CN.md">简体中文</a></p>

## Turn one sentence into an interactive desktop card

Tasks keep running in the background. Cards sit quietly at the edge of your screen, ready for a quick glance or adjustment.

- **Enter a request**　Press <kbd>⌥</kbd> + <kbd>Space</kbd> to type or hold to speak. Use <kbd>→</kbd> to autocomplete, <kbd>↓</kbd> to select, and <kbd>Return</kbd> to run.
- **Use a card**　Click a capsule to expand it or drag it out to float it. Hold <kbd>⌘</kbd> to close or <kbd>⌘</kbd> + <kbd>Shift</kbd> to move to Trash while dragging it out or clicking the card’s top-left button. You have 3 seconds to undo a move to Trash.

---

**Play some jazz, bring up a color wheel and start a 40-second focus timer.**

<p align="center">
  <a href="https://claslove.github.io/Calm-Agent/?lang=en#watch"><img src="docs/assets/ferrila-create.gif" width="720" alt="Ferrila opens a music player, a color wheel and a focus timer on the same desktop."></a>
</p>

**Frame a concert photo for a poster and a square thumbnail at the same time.**

<p align="center">
  <a href="https://claslove.github.io/Calm-Agent/?lang=en#watch-14"><img src="docs/assets/ferrila-refine.gif" width="720" alt="As the photo moves, Live Crop updates the festival poster and thumbnail together."></a>
</p>

**Keep working in PowerPoint while Ferrila finds the source of a quote.**

<p align="center">
  <a href="https://claslove.github.io/Calm-Agent/?lang=en#watch-30"><img src="docs/assets/ferrila-source.gif" width="720" alt="Ferrila finds Mark Weiser’s 1991 article. The citation goes back onto the slide."></a>
</p>

*Sped-up clips from the [57-second simulated desktop demo](https://claslove.github.io/Calm-Agent/?lang=en#watch). Click a clip to watch that scene with sound.*

## Why Calm Agent?

Your attention is intermittent. Your intentions evolve. You can change how you and the agent share the work as you go.

## Get started

<details>
<summary>Set up Ferrila on your Mac</summary>

The WebKit edition requires macOS 14 or later. Unzip the package and drag `Ferrila-WebKit.app` into Applications. This build is signed locally and has not been notarized by Apple.

1. Open **Settings → Models** in Ferrila and enter your OpenAI API key. If the key field is missing, hold <kbd>⌥</kbd> and select **GPT**. Choose **Custom** for other providers.
2. Click **Test connection**. Once it succeeds, click **Save changes**.
3. Press <kbd>⌥</kbd> + <kbd>Space</kbd>. Type “Make a color wheel that shows the hex value” and press Return. Pick a color in the new card to see its value.

</details>

<details>
<summary>Data and costs</summary>

Ferrila stores cards and conversations on your Mac. It sends relevant context to your configured model provider when handling a request. It stores API keys in a local plaintext file that only your user account can read or write.

Background predictions, ranking and memory summaries can incur API charges even when you don't press Return. See [Privacy](PRIVACY.md) and [Model settings](docs/model-connections.md).

</details>

<details>
<summary>Build the WebKit edition from source</summary>

The build machine needs Xcode and Python 3. The first build downloads [standalone CPython](https://github.com/astral-sh/python-build-standalone/releases/tag/20261208) and checks the archive hashes in `scripts/bundle_python.py`. Release packages both Mac architectures. End users can run project code with the bundled interpreter or macOS JavaScriptCore. The script signs the app locally. Apple has not notarized this build.

```sh
python3 scripts/app_backup.py dist/Ferrila-WebKit.app  # if a release already exists
./scripts/build.sh Release
codesign --verify --deep --strict --all-architectures dist/Ferrila-WebKit.app
open dist/Ferrila-WebKit.app
```

</details>
