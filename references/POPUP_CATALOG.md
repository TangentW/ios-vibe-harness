# Popup Catalog

Reference for the rules in `data/popup_rules.json`. iOS shows blocking dialogs constantly — permissions, system alerts, app modals. This skill recognizes the common ones and dismisses them with a defensible default.

## Categories the dismisser knows


| ID                         | Trigger (regex)                                     | Default action             | Override with                              |
| -------------------------- | --------------------------------------------------- | -------------------------- | ------------------------------------------ |
| `permission_location`      | "would like to use your location"                   | Allow While Using App      | `--deny` for permission tests              |
| `permission_camera`        | "access the camera"                                 | Allow / OK                 | `--deny`                                   |
| `permission_microphone`    | "access the microphone"                             | Allow / OK                 | `--deny`                                   |
| `permission_photos`        | "access your photos"                                | Allow Access to All Photos | `--deny` (Limit Access)                    |
| `permission_contacts`      | "access your contacts"                              | Allow / OK                 | `--deny`                                   |
| `permission_notifications` | "send you notifications"                            | Allow                      | `--deny`                                   |
| `permission_motion`        | "access motion"                                     | Allow / OK                 | `--deny`                                   |
| `permission_bluetooth`     | "use bluetooth"                                     | Allow / OK                 | `--deny`                                   |
| `permission_localnetwork`  | "find and connect to devices on your local network" | Allow                      | `--deny`                                   |
| `permission_tracking`      | "track your activity" (ATT)                         | **Ask App Not to Track**   | `--allow`                                  |
| `ios_software_update`      | "ios x.x is available"                              | Later / Not Now            | (don't override)                           |
| `trust_this_computer`      | "trust this computer"                               | Don’t Trust                | user handles initial trust                                   |
| `save_password`            | "save this password"                                | Not Now                    | `--allow`                                  |
| `rate_app`                 | "enjoying X?" / "rate this app"                     | Not Now / No Thanks        | (don't override)                           |
| `subscribe_apple`          | "sign in with apple id"                             | Cancel                     | (handle manually if testing Apple sign-in) |
| `passwords_keychain`       | "use saved password"                                | Not Now                    | (handle manually)                          |
| `siri_setup`               | "set up hey siri"                                   | Set Up Later in Settings   | `--allow`                                  |
| `icloud_signin`            | "sign in to icloud"                                 | Not Now                    | (handle manually)                          |
| `in_app_purchase_confirm`  | "buy with face id" / "subscribe for"                | Cancel                     | `--allow` only on dev/sandbox              |
| `generic_open_in`          | "wants to open ... in"                              | Open                       | `--deny`                                   |
| `external_url_warn`        | "open external url"                                 | Open                       | `--deny`                                   |


## How matching works

1. The skill reads visible alerts/sheets (`describe --nested --alerts-only --limit 0`).
2. It joins every visible `label`, `name`, and `value` into one big string.
3. It runs each rule's `signals` (case-insensitive regex) against that string. The first signal that matches wins — order in `popup_rules.json` is significant.
4. It picks one of the rule's button kinds (`allow` / `deny` / `default`) per the `--policy`:
  - `--auto` (default): use the rule's `auto` recommendation.
  - `--allow`: require the `allow` button.
  - `--deny`: require the `deny` button.
5. It looks for an element whose label/name/value matches one of the chosen button labels (case-insensitive exact match, enabled buttons only).
6. It taps that element's center.

If no button matches, the rule "doesn't apply" — the dismisser moves to the next rule. If no rule applies, returns `{found: false}` — your code is free to handle the popup itself.

## What the rules don't cover

- **Custom in-app modals**: any popup that's part of your own app's UI — not iOS's HIG dialogs. Handle those with `scan` + `tap-on`.
- **Wheel pickers / date pickers**: technically modal but interactive; not "dismissable" — the user is supposed to interact with them.
- **System keyboards**: not a popup; they auto-show when you focus a text field.
- **Action sheets where every option is "real"**: if there's no Cancel and every choice is meaningful, the dismisser will refuse rather than guess.

## Adding a new rule

Edit `data/popup_rules.json`. Example:

```json
{
  "id": "permission_face_id",
  "signals": [
    "would like to use face id",
    "use face id to sign in"
  ],
  "buttons": {
    "allow": ["OK", "Continue"],
    "deny":  ["Cancel"],
    "default": []
  },
  "auto": "allow"
}
```

Order matters. Put more-specific rules above more-generic ones.

## Auditing dismiser decisions

Every successful dismissal writes a `popup.dismiss` event to the active session's `transcript.jsonl` with the category, decision, and label. Inspect with:

```bash
jq 'select(.kind == "popup.dismiss")' ~/.ios-vibe-harness/sessions/*/transcript.jsonl
```

If the AI suspects a popup was incorrectly dismissed (e.g. allowed tracking when the test wanted to deny), it should re-`reset-privacy`, re-launch the app, and call `dismiss-popup --deny` on the second pass.

## Rapid iteration tip

To draft a new rule:

1. Trigger the popup manually on the device.
2. `bin/ios-harness describe --nested > /tmp/screen.json`
3. Look at the labels/names/values to design `signals` and pick `buttons` from what you see.
4. Drop the rule into `data/popup_rules.json`.
5. `bin/ios-harness dismiss-popup` to verify.

The rule file is hot-reloaded on every dismisser call — no skill restart needed.