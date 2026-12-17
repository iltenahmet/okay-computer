# Okay Computer

Control your Mac by voice without looking at the screen. It's a menu bar app that listens, passes what you say to Codex, and speaks the answer.

- "Computer on" starts listening. After that, just talk.
- "Stop" cancels what it's doing. "That's it" sends a long request right away.
- "Computer off" stops listening.

A faint hum means it's working. A single soft note means it's your turn.

Click the menu bar icon to see the conversation, pick the voice and speed, or turn it on and off.

## Before you use it

Codex runs with full access to your Mac and doesn't ask for approval. It is told to check with you before it messages people, deletes things or spends money, but nothing enforces that.

Speech recognition and the voice run on your Mac. What you say while it's on goes to Codex, through your own ChatGPT account.

## Build

You need a Mac with Apple silicon and macOS 15 or later, Xcode, and Codex signed in to ChatGPT.

```
./build.sh
open "Okay Computer.app"
```

The first launch downloads the speech and voice models, which takes a few minutes.

## License

[MIT](LICENSE)
