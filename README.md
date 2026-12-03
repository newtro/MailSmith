# MailSmith

A native Mac mail client that puts Gmail and Remail accounts in one inbox, with AI triage and
draft replies through the locally installed `codex` CLI. Mail is fetched straight from each
provider; credentials stay in the Keychain and the cache is a local SQLite file.

## Build

Needs Xcode 16+, macOS 15+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The Xcode
project is generated from `project.yml` and not committed.

```bash
make run        # build and open "MailSmith Dev" (Debug)
make test       # the unit tests
make install    # build Release and install /Applications/MailSmith.app
make icons      # redraw the app icons from Tools/make-icon.swift
```

Debug builds are **MailSmith Dev** (`ai.johnnycode.mailsmith.debug`): their own defaults, Keychain
items and mail cache, and they never update themselves. Release is **MailSmith**
(`ai.johnnycode.mailsmith`).

Gmail needs your own Google OAuth client (Desktop type, Gmail API enabled): paste its client ID
and secret in Settings ▸ Gmail.

## Releases and updates

Installed copies update themselves with [Sparkle](https://sparkle-project.org): they read
`appcast.xml` from `main` once a day (or MailSmith ▸ Check for Updates…) and download the signed
zip from GitHub Releases.

```bash
Tools/release.sh 1.0.1
```

That checks the tree is clean and in sync, runs the tests, archives, notarizes with the Apple ID
signed in to Xcode, packages a zip and a DMG, signs the zip with the Sparkle key in the login
Keychain, adds the release to `appcast.xml`, publishes the GitHub Release and pushes. `--draft`
publishes nothing to the feed; `--skip-tests` skips the tests.
