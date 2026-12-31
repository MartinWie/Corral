# Corral push relay

Apple delivers notifications to an iPhone app only from whoever holds the app's push key. This small server holds it, so
your Mac and servers don't have to. It takes a note, hands it to Apple and forgets it.

- **It can't read your notes.** Your iPhone makes a key per pairing and gives it to your Mac over SSH. Titles and texts are
  sealed with it (ChaCha20-Poly1305) before they leave the Mac. The relay and Apple see the iPhone's push token, the size,
  the time, whether it makes a sound, and a mark that is the same for notes of one chat (it says nothing about which).
- It stores nothing and logs neither tokens nor notes. Only counters for its limits are kept, in memory, by address and push token.
- One file, no dependencies, Node 20 or newer.

Notifications are off until you turn them on in Corral › Settings › Notifications.

## Run your own

Apple ties the push key to the app's developer. So there are two ways:

| You use | Your relay | Set |
|---|---|---|
| The iPhone app from TestFlight or the App Store | passes the sealed notes on to the relay the app comes with. Your Mac and servers talk only to yours | `UPSTREAM=https://…` |
| An app you built with your own Apple developer account | talks to Apple directly | `APNS_KEY`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC` (your bundle ID) |

```sh
cd relay
UPSTREAM=https://relay.example.com docker compose up -d
curl http://127.0.0.1:8080/health
```

Put it behind HTTPS (Corral takes no other address, except on localhost), then enter it in Corral › Settings › Notifications.

| Variable | |
|---|---|
| `UPSTREAM` | The relay to pass notes on to. The `APNS_…` ones aren't needed then |
| `APNS_KEY` or `APNS_KEY_FILE` | The `.p8` key from Apple's developer site (its text, or a file with it) |
| `APNS_KEY_ID`, `APNS_TEAM_ID` | Its ID, and your team's |
| `APNS_TOPIC` | The app's bundle ID, `dev.corral.Corral` by default |
| `PORT` | 8080 by default |
| `TRUST_PROXY` | `1` behind a reverse proxy that sets `X-Forwarded-For` (as `compose.yml` expects): limits count per caller. Without it all callers behind the proxy count as one |

## The request

`POST /v1/push` with `{"token": "<hex>", "sandbox": false, "sealed": "<base64>", "collapse": "<id>", "sound": true}`

`200` Apple took it · `410` the iPhone is gone, forget its token · `429` too many (30 a minute and 1000 a day per iPhone, 120 a
minute per caller, and callers who keep sending to iPhones that don't exist) · `400` not a note · `502` Apple or the next relay didn't take it

Tests: `node --test relay/relay.test.mjs`
