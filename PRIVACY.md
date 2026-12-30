# Privacy

**Last updated:** 2026-12-30 · Applies to ShellVibe 1.18.0 for macOS,
Windows, Linux, iOS and Android.

ShellVibe is a terminal, SSH and SFTP client. It runs on your machine and talks
to the servers you point it at. This document describes every case in which it
sends anything anywhere, because for a tool that holds server credentials that
is the only part of a privacy policy worth reading.

## The short version

ShellVibe has no analytics, no telemetry and no automatic crash reporting.

**Without an account** — the default — nothing you type, no host you connect
to and no credential you store is transmitted to us. The app works fully
signed out.

**With an account**, which is optional and exists for cloud backup and sync
between your devices, we run a server at `api.shellvibe.dev`. It holds your
name, your email address, a list of your signed-in devices, and your backups
and sync history **in encrypted form**. The key that encrypts them, and the
passphrase and recovery code that unlock it, never leave your devices
readable, so we cannot read your hosts, credentials, snippets or anything else
inside them.

The rest of this page is the detail behind those two paragraphs.

## What is stored on your device

Everything ShellVibe knows lives in a database file on your own device, in the
per-user application-support directory your operating system provides (on iOS
and Android, the app's private storage, which other apps cannot read):

| Data | Notes |
| --- | --- |
| Hosts, groups, ports, usernames, jump hosts | Plain text in the local database |
| Identities (SSH keys, passwords) | Encrypted before they are written |
| Environment variables kept in the vault | Names in plain text; values encrypted before they are written |
| Known host keys | The fingerprints your client has accepted |
| Snippets, runbooks, saved layouts, workspaces | Plain text in the local database |
| Settings | Theme, fonts, timers, preferences |
| Account session, backup account key | In the operating system's keychain or credential store, only when you sign in and set up backup. An account that has not yet moved to an account key keeps the backup passphrase there instead |
| Crash logs | A local file; see **Crashes** below |

Identity secrets and vault environment variables are encrypted (AES-256-GCM)
with a random key that is kept in your operating system's keychain or
credential store (the Keychain on macOS and iOS, Keystore-backed storage on
Android), never in the database file. Someone who copies only the database
file cannot read them.

The master password is optional. Without one, that key sits in the keychain
as it is, so anyone who can use your unlocked operating-system account can
use your secrets. With one, the key is stored only wrapped under a key derived
from the password (Argon2id), and the secrets cannot be read without the
password, including from a copy of the keychain. A forgotten master password
cannot be recovered; resetting the vault deletes the secrets it protected.

On macOS and Linux the database file is readable by your user account only.
On Android it is excluded from cloud backup and from device-to-device
transfer.

## When ShellVibe uses the network

**The servers you connect to.** SSH, Mosh and SFTP sessions go directly from
your machine to the host you named. There is no relay and no proxy of ours in
between. What travels is what you typed and what the server answered.

**Checking for updates — at launch, at most once a day, and when you ask.**
The macOS, Windows (installer and portable) and Linux builds check whether a
newer release is out when they start, at most once a day, and show a notice
when one is. Settings → About turns this off ("Check at launch") and has a
"check for updates" button for a check on demand. Each check is one
unauthenticated HTTPS request to GitHub's public releases API for this project.
The request carries no identifier of any kind; GitHub sees what it sees for any
anonymous visitor, namely your IP address and your HTTP client's user agent
(the app name and version), under
[GitHub's privacy statement](https://docs.github.com/site-policy/privacy-policies/github-privacy-statement).
Because the launch check runs on its own, GitHub can tell from it that an
instance was started that day at that address. ShellVibe keeps the time of the
last check and a version you chose to skip on your device. The iOS, Android and
Microsoft Store builds never check: they are updated by the App Store, Google
Play and the Microsoft Store.

**Fonts.** Every interface and terminal font ShellVibe offers ships inside the
app. Choosing one in Settings makes no network request, and no font is ever
downloaded.

**Device Link.** Pairing a phone with a desktop session communicates over your
local network, directly between the two devices. Nothing leaves your network.
This version has no relay for Device Link.

**Auto access for AI agents — only if you turn it on.** On a host whose AI
Access level is Auto, ShellVibe asks Jev, a service of TypeSafe, how risky a
command from an agent is. This needs your own Jev API key, which is kept in the
operating system's keychain or credential store. For commands that would change
something, the command text and the directory it runs in go from your machine
to `api.typesafe.ai` with that key, under TypeSafe's own privacy terms; nothing
passes through us. The host's name and address and the command's output are not
added to the request, though a command can name them itself. Commands that look
like they contain a password or token are not sent, but that check works on
patterns and can miss unusual forms. Saving the key sends one harmless test
command (`uptime`). Without a key, or on any other access level, nothing is
sent.

**Your ShellVibe account — only if you sign in.** Everything in the next
section happens only while you are signed in. Signing out stops it.

## Permissions on iOS and Android

The phone and tablet builds ask for a few permissions. Each is used for one
thing, and only when you start it:

- **Camera** — to scan the QR code a desktop shows when you pair it for Device
  Link. The code is read on the device; no picture is stored or sent anywhere.
- **Local network** (iOS) — to find and connect to your paired desktop for
  Device Link.
- **Notifications and a foreground service** (Android) — while an SSH session
  or a port forward is open, Android shows a "connected" notification with a
  Disconnect all button, which keeps those connections alive when you switch
  to another app. It goes away when the last connection closes. ShellVibe
  sends no other notifications on Android or iOS.

## Your account and our server

### What the server holds

| Data | Readable by us? | Kept for |
| --- | --- | --- |
| Name and email address you registered with | Yes | Until you delete the account |
| Password, if you set one | No — stored as a bcrypt hash | Until you delete the account |
| Google or GitHub account you sign in with: the provider's name and its ID for your account (no access tokens) | Yes | Until you delete the account |
| Each device you signed in on: its name, platform (macOS, Windows, …), app version and when it was last seen | Yes | Until you delete the account. Removing a device signs it out but keeps the entry, marked removed |
| Public keys each device generated for itself | Public by design | Until you delete the account |
| Cloud backups | **No** — encrypted on your device with your account key (AES-256-GCM); older accounts' with the backup passphrase (Argon2id, AES-256-GCM) | The newest 10 revisions; older ones are deleted automatically |
| Account key record: your account key, encrypted once with a key derived from your backup passphrase and once from your recovery code (Argon2id, AES-256-GCM) | **No** | Until you delete the account or reset encryption in the web panel |
| Adding another device: two encrypted messages passed between your devices | **No** — encrypted with a key the two devices agree through the QR code, which never reaches us | 3 minutes, or until either device closes it |
| Size, checksum, time and originating device of each backup | Yes | As long as the backup it describes |
| Sync history: one encrypted record per change | **No** — encrypted with a key that exists only on your devices and inside your encrypted backups | 90 days |
| Order, time and originating device of each sync record | Yes | 90 days |

A device's name is your computer's network name as the operating system
reports it (for example `alices-macbook`). Where the operating system gives no
useful name, as phones often do, it is a generic one such as `iPhone` or
`Android device`.

Sync records are labelled with keyed hashes rather than the names of what
changed, so we cannot tell a host from a snippet. What the metadata above does
reveal is *when* you made changes, *from which device*, and roughly *how many*.

The recovery code shown when you set up backup can open your backups if you
forget the passphrase. We never receive it, and neither the passphrase nor the
recovery code is stored on your devices once the account key is set up. If you
lose both and no device of yours still holds the key, nobody — including us —
can recover the contents. The web panel's **Reset encryption** then deletes
the key record, your backups and your sync history, so you can start again
without deleting the account.

### The web panel

`shellvibe.dev/panel` lets you sign in from a browser to see your devices and
backups. Viewing a backup's contents there asks for your backup passphrase or
recovery code and decrypts **inside your browser**; neither is sent to us. The code
that does this is served by our server, so using the panel means trusting that
code the same way you trust the app. The panel uses a session cookie while you
are signed in.

### Server logs

Traffic to shellvibe.dev and api.shellvibe.dev passes through Cloudflare, which
carries it to our server and filters abuse. Cloudflare sees each request,
including your IP address, under its own privacy terms.

Our server records each request's time, method, path, status, duration and the
account or device it came from, and the web server that terminates TLS records
the requesting IP address. Authorization headers, cookies and tokens are
stripped before anything is written. Logs are used to operate and secure the
service and for nothing else.

### Where it runs

The server runs on a virtual machine we rent from Contabo GmbH. Copies of its
database are kept for 14 days, so data you delete disappears from them within
14 days.

We do not sell or share account data, send marketing email, or use it for
advertising. No one else receives it except the hosting provider that stores it
on our behalf and Cloudflare, which carries the traffic.

## Backups to a file

The encrypted backup in Settings can also be written to a file at a location you
choose. It is encrypted before it is written, and ShellVibe does not upload it
anywhere. Where that file then goes — an external disk, a synced folder, a cloud
drive — is your decision, and that destination's privacy terms apply to it
rather than ours.

## Mobile beta sign-up

The form at shellvibe.dev/#beta collects the email address you enter, the
platform you pick (Android or iPhone/iPad) and, if you give one, your name. We
store them on our server only to invite you to test builds: for Android we
enter your email in Google Play Console's closed-test tester list, and for
iPhone and iPad we enter it in App Store Connect to send a TestFlight invite, so
Google or Apple receive it under their own privacy terms. Nothing else is
shared, and your IP address is not stored with it. We delete the list when the
beta ends, or sooner if you ask at info@shellvibe.dev.

The beta form and the panel's sign-in and sign-up forms use Cloudflare
Turnstile to tell people from bots. It runs a check in your browser, and
Cloudflare processes your IP address and browser signals for that check under
its own privacy terms; our server also sends your IP address along when it
asks Cloudflare whether the check passed. We keep only the answer.

## Crashes

If ShellVibe crashes it appends the error and stack trace to a log file on your
device. The app never transmits it.

On the next launch after a crash, and from Settings → About → Report a problem,
ShellVibe offers to open a **public** GitHub issue with the error log filled in.
Your home folder, IP addresses and `user@host` pairs are masked first, but a
host name or a path can still slip through, so read the report before you
submit it. Nothing is sent unless you submit the issue yourself in your
browser, under GitHub's privacy statement.

## Children

ShellVibe is a tool for system administration and software development. It is
not directed at children and does not knowingly collect data from them.

## Your rights

Under the GDPR, the Turkish KVKK and comparable laws you have rights of access,
rectification, erasure and portability over personal data we hold. Most of them
are self-service, in the app or the web panel:

- **Export** — the panel's account export downloads everything the server holds
  about you. Backup contents are listed there and downloaded from the panel's
  backup page, since each can be several megabytes.
- **Erase** — Settings → Account → Delete Account… in the app, after asking
  for your password again, deletes your account, every device, every backup,
  the account key record and your sync history immediately; the panel's danger zone does the same.
  Hosts, keys and settings on the device are not touched. Database copies age
  it out within 14 days.
- **Rectify, or anything else** — write to the contact below.

Data that never left your device is under your control there; deleting the
application's data directory, or removing the app from a phone or tablet,
removes it. iOS may keep the app's keychain entries until the device is
erased.

## Changes

This document is versioned in the repository alongside the code. Material
changes are noted in `CHANGELOG.md` and this file's "last updated" date moves.

## Contact

The data controller is Mustafa Kılıç. Privacy requests: `info@shellvibe.dev`.
Security reports: `security@shellvibe.dev` (see `SECURITY.md`). Anything else: open an issue in
the repository.
