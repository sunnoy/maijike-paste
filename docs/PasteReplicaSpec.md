# Paste Replica Spec

This project targets a Paste-for-Mac style clipboard HUD. The source of truth for behavior is the current Paste help center, the provided reference screenshot, and the local `/Applications/Paste.app` installation when verified below.

## References

- Search and filters: https://pasteapp.io/help/search-and-filters
- Keyboard shortcuts: https://pasteapp.io/help/keyboard-shortcuts
- Quick Paste: https://pasteapp.io/help/quick-paste-with-numbered-shortcuts
- Paste directly to other applications: https://pasteapp.io/help/paste-directly-to-other-applications
- Paste as Plain Text: https://pasteapp.io/help/paste-as-plain-text
- Paste Stack: https://pasteapp.io/help/using-paste-stack
- Jump to History: https://pasteapp.io/help/jump-to-history
- Pinboards: https://pasteapp.io/help/organize-with-pinboards
- Labels: https://pasteapp.io/help/how-do-i-label-items
- Edit before pasting: https://pasteapp.io/help/edit-items-before-pasting

## HUD Visual Spec

- Window is a borderless floating `NSPanel`, full-width near the bottom of the active screen, with a large translucent blurred material, rounded corners, and system shadow.
- Top toolbar is visually centered, not left-aligned: search icon, "Clipboard History" capsule, pinboard chips, plus button, and an ellipsis menu pinned to the far right.
- Pinboard chips use a small colored dot and medium-weight text. In the reference set: `mima` gray, `暂存` green, `常用` red.
- Cards are horizontal, large, and evenly spaced. Card selection uses a strong blue outline, not a white outline.
- Card header is a short app-colored band with item kind and relative time at left. The source app icon is large and pinned to the top-right corner.
- Card body is bright white. Image cards use fitted thumbnails over a checkerboard background so transparent images read like the original Paste preview.
- Footer metadata is compact: content size/character count/host at left, keyboard index at right.

## Clipboard Capture

- Capture text, rich text, HTML, links, files, colors, and images.
- Preserve source app bundle/name for visual color, app icon, and search filtering.
- Store both thumbnail and full image payload.
- Run OCR on copied images and persist recognized text so screenshots are searchable.
- De-duplicate by content hash and update `lastUsedAt` when a repeated item appears.

## Search Spec

- Opening the HUD should allow immediate typing to enter search mode.
- `Command-F` focuses search. When search is already active, `Command-F` opens the full filters panel.
- Search results update instantly while typing.
- Search corpus includes item title/label, plain text, URL, color hex, file names, source app name/bundle, pinboard name, content kind, and OCR text from images.
- Active filters are visible and easy to clear.
- Filters required for parity:
  - Type: Paste exposes text, image, link, color, multiple files, and unknown. Rich text/HTML are stored separately but presented under text.
  - Source app.
  - Date: today, yesterday, last 7 days, last 30 days.
  - Pinboard.
  - Device. Paste's index has a `device` column and the filter section is present in strings; the clone needs captured device metadata before this can be implemented correctly.
- Paste 6.5.2 does not have a separate global favorite/star field in its Core Data schema. "Kept" behavior maps to pinning into pinboards; the clone's `isFavorite` filter is clone-only unless the product decision changes.
- Search inside images should match OCR text captured at copy time.
- Jump to History: from a single search result, `Command-G` should exit search and scroll to the item in its original clipboard history or pinboard location.

## Keyboard Spec

- Show/hide Paste: `Control-Command-Z` (verified from Paste 6.5.2 stored prefs).
- Activate Paste Stack: `Shift-Command-C` (verified `keyCode 8 mods 0x120000` = shift+command).
- Pinboard navigation: `Command-Left` / `Command-Right` (verified from prefs).
- Dismiss: `Escape`.
- Navigate: left/right arrows.
- Extend selection: `Shift-Left` / `Shift-Right`.
- First/last item: `Command-Up` / `Command-Down`.
- Select all: `Command-A`.
- Paste selected items: `Return`.
- Paste selected items as plain text: `Shift-Return`.
- Quick paste visible items 1-9: `Command-1` through `Command-9`.
- Quick paste as plain text: `Shift-Command-1` through `Shift-Command-9`.
- Copy selected items to clipboard: `Command-C`.
- Quick Look: `Space`.
- Delete selected items: `Delete`.

## Paste Behavior

- Direct paste requires macOS Accessibility permission because the app sends system shortcuts to the frontmost app.
- If Accessibility is not granted, the clone should still be able to put the selected item back onto the system clipboard.
- Plain-text paste strips rich formatting for that operation.
- Multi-selection paste should preserve selected visual order.

## Paste Stack Spec

- Paste Stack is a temporary ordered collection activated by `Shift-Command-C`.
- While active, copied items append to the stack.
- `Command-V` pastes the stack in order.
- Re-used items disappear from the stack.
- Stack direction can be reversed.

## Pinboards, Labels, Editing

- Pinboards are named, colored collections for clips that should not expire.
- Items can belong to one pinboard at a time and can be moved between pinboards.
- New pinboards are created from the toolbar plus button.
- Item label/title can be renamed from the context menu or header click.
- Text items can be edited before pasting and become plain text after editing.

## Implementation Status

- Implemented/currently present:
  - Bottom HUD geometry, centered toolbar, larger cards, blue selected outline, large app badges, image checkerboard previews.
  - Default demo pinboards and migration from `Personal/Work/Code` to `mima/暂存/常用`.
  - Search mode from immediate typing and `Command-F`.
  - Filter panel for kind/source/date plus a clone-only favorites switch.
  - Search corpus expanded to source app, URL, color, pinboard, kind, and image OCR text.
  - OCR capture for new image clips using Vision.
  - Jump to History with `Command-G` from active search.
  - Quick paste and plain-text paste shortcuts.
  - Multi-selection navigation, select all, copy selected, delete selected, first/last, and pinboard navigation shortcuts.
  - Settings panes for General, Paste Items, Keyboard, iCloud Sync, History, Privacy, Pinboards, and About.
  - Privacy ingestion rules for `ConcealedType`, `TransientType`/`AutoGeneratedType`, and ignored bundle IDs.
  - Item action/context-menu model exists, but it is not fully wired into HUD card UI and handlers.
  - Paste Stack queue model and watcher append hook exist, but command-V interception, UI, reverse control, and end-to-end stack paste behavior are incomplete.
  - Pause state exists in `ClipboardWatcher`, but there is no menu/status UI for "Pause Paste" / "Pause for X" yet.
- Remaining for full parity:
  - Device filter and multi-device sync metadata.
  - Local `index.sqlite` equivalent: FTS5/spellfix vocabulary, OCR queue, query suggestions, and durable indexed device/type/app fields.
  - Lossless raw `NSPasteboardItem[]` persistence and paste-back for unknown/custom UTIs.
  - Full context menus, actual action handlers, item rename, text/image edit, and plus-button creation flows from the HUD.
  - Paste Stack UI and real `Command-V` stack pop integration.
  - Shared pinboards/collaboration.
  - Siri/Shortcuts App Intents.
  - What's New/version migration UI and sound effects.
  - Hotkey default drift: Paste 6.5.2 uses `Control-Command-Z`; current clone code defaults `showHUD` to `Control-Command-V`.

---

## Appendix A — Verified facts from Paste 6.5.2 reverse research

Source: `/Applications/Paste.app` (Paste 6.5.2, build 18539, Team `4788TTJ39Y`).
Method: `Info.plist`, `codesign --entitlements`, `defaults read`, container SQLite DBs, embedded `Localizable.strings`, binary strings.

### A.1 Bundle layout
- App: `com.wiheads.paste`, `LSUIElement=1`, `LSMinimumSystemVersion=14.0`.
- LoginItem helper: `Contents/Library/LoginItems/Paste Helper.app`, bundle id `com.wiheads.paste.mac-helper`, `LSBackgroundOnly=1`, `LSUIElement=1` (sandboxed, App Group only — registered via `SMAppService`, not a privileged helper).
- URL scheme: `paste://`.
- App Sandbox is **enabled** for the main app.
- Frameworks: only `Sentry.framework`. Everything else is Swift Packages compiled into `Resources/PastePackages_*.bundle`.

### A.2 Swift Package modules (compiled into the app)
- `PasteCore`: data model, persistence, sync, business logic.
- `PasteLicensingAppStore` and `PasteLicensingDirect`: dual purchase channels (MAS subscription + direct license key).
- `PasteSystemPermissions`: Accessibility + Pasteboard access onboarding.
- `PasteOnboarding`, `PasteWhatsNew`, `PasteLocalization`.
- Third-party: `Sentry`, `PostHog` (analytics), `PLCrashReporter`, `TPInAppReceipt`, `ASN1Swift`.

### A.3 Entitlements (main app)
```
com.apple.security.app-sandbox = true
com.apple.security.application-groups = [group.com.wiheads.paste]
com.apple.security.network.client = true
com.apple.security.files.user-selected.read-only = true
com.apple.developer.icloud-services = [CloudKit]
com.apple.developer.icloud-container-identifiers =
    [iCloud.com.wiheads.paste.container.v1, iCloud.com.wiheads.paste]
com.apple.developer.aps-environment = production
keychain-access-groups = [4788TTJ39Y.com.wiheads.paste]
```
Note: there is **no** Accessibility entitlement. AX is requested at runtime via `AXIsProcessTrustedWithOptions`; the localization key `accessibility-access.enable-accessibility-access.title` ("Paste to Any App") confirms this is an opt-in step, not a hard requirement.

### A.4 Default shortcuts (decoded from `~/Library/Containers/com.wiheads.paste/Data/Library/Preferences/com.wiheads.paste.plist`)
| Setting key | keyCode | modifiers (hex) | Combo |
|---|---|---|---|
| `activationShortcut` | 6 (Z) | `0x140000` | `⌃⌘Z` |
| `pasteStackShortcut` | 8 (C) | `0x120000` | `⇧⌘C` |
| `nextPinboardShortcut` | 124 (→) | `0x100000` | `⌘→` |
| `previousPinboardShortcut` | 123 (←) | `0x100000` | `⌘←` |

Modifier bitmask reference: shift=`0x20000`, control=`0x40000`, option=`0x80000`, command=`0x100000`. Persisted as base64-encoded JSON `{"keyCode":N,"internalModifiers":M}`.

### A.5 Stored prefs of interest
- `isSyncEnabled` (bool) — iCloud sync toggle.
- `selectedListIdentifier` — last-opened list. Built-ins: `sharedPasteboardHistory` (the "Clipboard History" tab), pinboard UUIDs for custom lists, and special identifier `useful_links` for the seeded "常用" board.
- `ignoredBundleIdentifiers` (JSON array) — default value is `["com.apple.keychainaccess"]`. No other apps are excluded by default.
- `pasteboardSyncCount`, `pasteboard-change-token`, `indexHistoryTokenData` — Core Data persistent history token (this is how Paste polls the DB for changes, not raw `NSPasteboard.changeCount`).
- `indexingState` — search index migration version.
- `feedbackPromptState`, `inAppNotifications`, `usage-period-data` — analytics/feedback bookkeeping.

### A.6 Clipboard ingestion rules (from `nspasteboard.com` types referenced in the binary)
Paste honours the community pasteboard hints:
- `org.nspasteboard.TransientType` — skip from history.
- `org.nspasteboard.ConcealedType` — skip from history (password managers).
- `org.nspasteboard.AutoGeneratedType` — opt-in skip via "Ignore transient content" setting.
- `org.nspasteboard.source` — provides explicit source bundle id, used in preference to `frontmostApplication?.bundleIdentifier`.

This is what the Settings → Privacy panel exposes:
- "Ignore confidential content" → maps to `ConcealedType`.
- "Ignore transient content" → maps to `AutoGeneratedType`/`TransientType`.
- "Ignore Applications" → manual `ignoredBundleIdentifiers`.

### A.7 SQLite schema (Core Data store at `~/Library/Containers/com.wiheads.paste/Data/Library/Application Support/Paste/db.sqlite`)

```sql
ZITEMENTITY (
    Z_PK, Z_ENT, Z_OPT,
    ZDISPLAYORDERINPINBOARD INTEGER,
    ZRAWTYPE INTEGER,           -- 0/1/2/3/4/5 → see A.8
    ZDATA INTEGER,              -- FK to ZITEMDATAENTITY
    ZDEVICE INTEGER,            -- FK to ZDEVICEENTITY
    ZLIST INTEGER,              -- FK to ZLISTENTITY (history or pinboard)
    ZSOURCEAPPLICATION INTEGER, -- FK to ZAPPLICATIONENTITY
    ZCREATEDAT, ZTIMESTAMP, ZUPDATEDAT TIMESTAMP,
    ZCHECKSUM VARCHAR,          -- dedupe key
    ZIDENTIFIER VARCHAR,        -- UUID
    ZTITLE VARCHAR,             -- user-editable label
    ZRAWPREVIEW BLOB            -- compressed preview cache
);

ZITEMDATAENTITY (
    Z_PK, Z_ENT, Z_OPT,
    ZITEM INTEGER,
    ZRAWPASTEBOARDITEMS BLOB    -- compressed binary plist of NSPasteboardItem[]
);

ZAPPLICATIONENTITY (
    Z_PK, Z_ENT, Z_OPT,
    ZRAWCOLOR INTEGER,          -- ARGB packed UInt32: a<<24 | r<<16 | g<<8 | b
    ZBUNDLEIDENTIFIER VARCHAR,
    ZNAME VARCHAR,
    ZRAWICON BLOB,
    ZCREATEDAT, ZUPDATEDAT TIMESTAMP
);

ZLISTENTITY (                    -- both history and pinboards live here
    Z_PK, Z_ENT, Z_OPT,
    ZRAWTYPE INTEGER,           -- 1=Clipboard History, 2=Pinboard
    ZMETADATA INTEGER,
    ZIDENTIFIER VARCHAR,        -- 'sharedPasteboardHistory' or UUID or 'useful_links'
    ZNAME VARCHAR,
    ZRAWATTRIBUTES BLOB,        -- icon, color, etc.
    ZRAWSHARERECORD BLOB        -- CKShare payload for shared pinboards
);

ZDEVICEENTITY (
    Z_PK, Z_ENT, Z_OPT,
    ZRAWTYPE INTEGER,           -- 2 = Mac
    ZIDENTIFIER VARCHAR,
    ZNAME VARCHAR,              -- e.g. "MacBook Pro"
    ZAPPVERSION VARCHAR
);

ZLISTMETADATAENTITY (
    Z_PK, Z_ENT, Z_OPT,
    ZINDEX INTEGER,             -- display order
    ZLIST INTEGER,              -- FK to ZLISTENTITY
    ZIDENTIFIER VARCHAR         -- e.g. list:<identifier>
);

ZOBJECTMETADATA (
    Z_PK, Z_ENT, Z_OPT,
    ZCLOUDKITRECORDNAME, ZCLOUDKITZONENAME, ZCLOUDKITZONEOWNERNAME,
    ZOBJECTURI,
    ZCLOUDKITRECORDDATA BLOB
);

ZOBJECTSHARE (
    Z_PK, Z_ENT, Z_OPT,
    ZROOTRECORDNAME, ZROOTRECORDTYPE,
    ZSHARERECORDNAME, ZSHARERECORDOWNER,
    ZSHARERECORDDATA BLOB
);
```
Also present: `ACHANGE`, `ATRANSACTION`, `ATRANSACTIONSTRING` (NSPersistentHistoryTransaction tables — Paste reads `NSPersistentHistoryToken` to poll for new items, not `NSPasteboard.changeCount`). Search data is not stored directly in this Core Data schema; see A.8.1.

### A.8 `ZRAWTYPE` distribution (from the live DB on 2026-05-25, 1618 items)
| value | count | meaning |
|---|---|---|
| 0 | 3 | unknown/special |
| 1 | 170 | text |
| 2 | 7 | rich text |
| 3 | 5 | link |
| 4 | 168 | image |
| 5 | 1265 | plain text (majority) |

`item-type.*` localized strings: `text`, `image`, `link`, `color`, `multiple-files`, `unknown`. Rich text and HTML are grouped under text in the UI even though the schema distinguishes them.

### A.8.1 Search index database
Paste maintains a separate SQLite search index at `~/Library/Containers/com.wiheads.paste/Data/Library/Application Support/Paste/index.sqlite`.

Observed schema:
```sql
items(id, app, timestamp, type, title, content, device);
items_fts USING fts5(app, type, title, content, device,
    content=items, tokenize='unicode61 tokenchars ''#${}[]''');
items_ocr(item_id, metadata);
ocr_queue(id, added_at);
fts_queue(id, added_at);
vocabulary USING spellfix1;
schema_version(version);
```

Observed counts on the local install: `schema_version=7`, `items=1909`, `items_ocr=154`, `ocr_queue=0`, `fts_queue=0`, `vocabulary_vocab=14485`. Indexed type distribution: Text 1576, Image 154, Link 134, File 22, Color 16, Unknown 7. All OCR rows joined to image items.

Binary strings show `PasteSearch`, `SpotlightIndex`, `SpotlightIndexer+OCR`, `OCRService`, `CoreDataSuggestionDataSource`, `QuerySuggestionProvider`, and `CSSearchableIndex`. Implication: full parity needs a durable index layer with FTS, OCR enrichment, typo/suggestion vocabulary, and device-aware filtering, not just in-memory `localizedStandardContains`.

### A.9 Default Lists (seeded)
| Z_PK | ZRAWTYPE | ZNAME | ZIDENTIFIER |
|---|---|---|---|
| 1 | 2 (Pinboard) | mima | UUID |
| 2 | 1 (History) | Clipboard History | `sharedPasteboardHistory` |
| 3 | 2 (Pinboard) | 暂存 | UUID |
| 4 | 2 (Pinboard) | 常用 | `useful_links` |

`useful_links` is reserved for the onboarding-seeded "Welcome Aboard" links. `sharedPasteboardHistory` is the global history. User pinboards get random UUIDs. `ZLISTMETADATAENTITY.ZINDEX` gives display order: history 0, `mima` 1, `暂存` 2, `常用` 3.

### A.10 App color cache — observed values
Paste pre-computes a single tint per source app and stores it on `ZAPPLICATIONENTITY.ZRAWCOLOR`. Decoded `#RRGGBB` of real samples (from the live DB):
| Bundle ID | App | Paste tint |
|---|---|---|
| com.apple.Preview | Preview | `#2B8DF3` |
| com.tencent.qq | QQ | **`#F92407`** (red — not the blue we picked) |
| com.googlecode.iterm2 | iTerm2 | `#200221` |
| com.apple.TextEdit | TextEdit | `#9C9C9C` |
| com.microsoft.VSCode | Code | `#0D76BD` |
| com.apple.finder | Finder | `#22697E` |
| dev.warp.Warp-Stable | Warp | `#7F7F7F` |
| com.apple.systempreferences | System Settings | `#3B70BD` |
| com.electron.kontena-lens | Lens | `#3266E7` |
| com.apple.shortcuts | Shortcuts | `#FFAEC4` (pink) |
| notion.id | Notion | `#000000` (true black) |
| com.apple.iWork.Keynote | Keynote | `#15A7E5` |

These look like dominant-icon-color values (not hand-tuned brand colors). Implication for this clone: **do not hand-map bundle IDs**. Use a real dominant-color extractor whose output matches the table above (red for QQ, deep purple for iTerm, etc.), then cache per `bundleID` in `ZAPPLICATIONENTITY`-equivalent storage.

### A.11 CloudKit topology
- Two containers: `iCloud.com.wiheads.paste.container.v1` (current schema) and `iCloud.com.wiheads.paste` (legacy, kept for migration of Paste 5 users).
- `CKSyncEngineState.2` / `CKSyncEngineState.3` zone state blobs in prefs — uses **`CKSyncEngine`** (the modern API), not `NSPersistentCloudKitContainer`. Two zones (one for each container above).
- Shared pinboards use CKShare: `ZLISTENTITY.ZRAWSHARERECORD` stores the share record.
- Sync errors surface to the user (`settings.sync.status.error.*` keys): `icloud-quota-exceeded`, `icloud-unavailable`, `icloud-unknown(code %@)`, `network`.

### A.12 i18n surface (Paste 6.5.2 en.lproj)
454 strings grouped by namespace:
- `general.*` (91) — action verbs, common labels.
- `onboarding.*` (86) — mostly iOS onboarding; the macOS-specific subset has its own `onboarding.macos.*` prefix.
- `licensing.*` (67) — paywall, trial, restore purchases, lifetime vs subscription.
- `settings.*` (62) — full settings tree (see A.13).
- `notifications.*` (30) — in-app prompts ("Enable Direct Paste", "Enable iCloud Sync", "Open at Login", "Run in Background", etc.).
- `alert.*` (25) — destructive confirms (delete pinboard, erase history, share-related).
- `whats-new.*` (15) — release notes.
- `accessibility-access.*` (12) — AX onboarding.
- `edit-item.*` (9) — rich-text edit toolbar: bold/italic/underline/strikethrough/Writing Tools, image rotate-left/right.
- `keyboard-extension.*` (8) — iOS keyboard ext only.
- `move-to-applications.*` (8) — first-run "move to Applications".
- `item-type.*` (6), `search.*` (6), `shortcut-recorder.*` (6).
- `diagnostics.*` (5), `sidecar.*` (5).
- `empty-state.*` (3), `preview.*` (3), `feedback.*` (3).
- `create-item.*` (2), `update.*` (1).

### A.13 Settings panel tree (from string keys)
- **General** (`settings.general.title`): Open at login, Run in background, Show in Menu Bar, Sound effects, Made with ♥ by Paste Team.
- **Paste Items** (`settings.paste-items.title`):
  - Destination: "To active app" (default, needs AX) | "To clipboard" (fallback when AX not granted).
  - "Always paste as Plain Text" toggle.
- **Keyboard** (`settings.keyboard.title`):
  - Shortcut recorder rows: Activate Paste, Activate Paste Stack, Plain Text mode, Quick Paste, Show previous/next Pinboard.
  - "Reset shortcuts to default" with confirmation.
  - "Collect Clipboard contents" mode (iOS): when-app-becomes-active vs when-keyboard-becomes-active. Mac equivalent likely "Allow Paste from Other Apps".
- **iCloud Sync** (`settings.sync.title`): On/Off, status row showing Syncing / Synced %@ / never / errors. Disable confirmation alert.
- **History** (`settings.history.title`): time-limit picker, `Forever` is an explicit option.
- **Privacy** (`settings.privacy.title`):
  - Ignore confidential content (Concealed type).
  - Ignore transient content (Autogenerated/Transient type).
  - Generate link previews (LPMetadataProvider — note privacy caveat).
  - Show during screen sharing.
  - Ignore Applications (per-app exclusion list with empty state).
- **Subscription** (`settings.subscription.title`): plan management, restore purchases, manage subscriptions.
- **Siri & Shortcuts** (`settings.siri-and-shortcuts.title`): App Intents surface. Metadata exposes `CreateItemIntent`, `CreatePinboardIntent`, `GetItemAtIndexIntent`, `GetLatestItemIntent`, `ListIntentEntity`, and `ItemIntentType` (`text`/`link`).
- **Widget** (`settings.widget.title`): iOS only.
- **Action Extension** (`settings.action-extension.title`): iOS Share Sheet.
- **Try Paste on Mac** (`settings.paste-for-mac.title`): iOS-only cross-sell.

### A.14 Item-level actions (from `general.action.*`)
Available verbs: `Pin`, `Unpin`, `Copy`, `Copy as Plain Text`, `Paste to %@`, `Paste as Plain Text`, `Edit`, `Rename`, `Delete`, `Duplicate`, `Share`, `Preview`, `Open`, `Open in %@`, `Open with %@`, `Reveal in Finder`, `Scan Document`, `Share Pinboard`, `Manage Shared Pinboard`. The context menu around an item is constructed from this set, filtered by item kind.

### A.15 Paste pause feature
Strings: `general.paste-paused` ("Paste Paused"), `general.action.pause-paste`, `general.action.pause-for %@`, `general.paused-until %@`, `general.action.resume`, `general.action.restart-paste`. Implication: there's a global "pause clipboard capture" toggle with a timed option (e.g. "pause for 1 hour"). The clone currently has a pause state in `ClipboardWatcher`, but no menu/status UI wired to it.

### A.16 Behaviors not in this clone (yet)
- `Paste Stack` (`⇧⌘C`) — model exists, but end-to-end behavior is incomplete. Real behavior: temporary ordered queue; new copies append; `⌘V` pastes top-of-stack and pops; ordering can be reversed; persists until cleared.
- `Shared Pinboards` via CKShare — invite link, viewer/editor/owner roles (`sidecar.collaboration-item.*`).
- `Pause / Pause for X` global capture toggle UI.
- `What's New` modal triggered by version bump (`lastLaunchedVersion` major/minor/patch tracking in prefs).
- Per-item rename / text editing with full RTF toolbar.
- Sound effects on copy/paste.
- Search index parity: FTS/spellfix suggestions, device field, OCR queue, and durable index migration state.
- Siri/Shortcuts App Intents.

### A.17 Confirmed non-features (Paste does **not** ship these on Mac)
- No floating mini bar / dock indicator beyond the menu bar item.
- Stored prefs on this install contain activation, Paste Stack, previous pinboard, and next pinboard shortcut objects. Quick Paste and plain-text mode are represented by modifier settings in binary strings (`quickPasteModifierFlags`, `plainTextModifierFlags`) rather than separate stored shortcut objects here.
- No always-on overlay or screen-edge trigger.
- No code-syntax highlighting in previews (text is rendered plain; rich text uses the RTF attributes only).
- No global "favorite/star" — favoriting is implemented as "Pin to a Pinboard", there is no separate isFavorite flag in the schema.

### A.18 Implementation pointers derived from research
- Use `NSPersistentHistoryToken` against the local store (not `NSPasteboard.changeCount`) to detect new items written by helper/extension/keyboard processes — this is how Paste survives sandbox boundaries.
- Read **all** `NSPasteboardItem` types in one snapshot and persist them verbatim as a binary plist blob, then derive `ZRAWTYPE` from the highest-priority UTI. This makes paste-back lossless even for unknown UTIs.
- Source app should prefer `org.nspasteboard.source` payload over `NSWorkspace.shared.frontmostApplication` when both are available.
- Build search on a persisted index (`index.sqlite` equivalent) with FTS5, OCR metadata, spellfix vocabulary, and a `device` field. The in-memory SwiftData filter is useful for a prototype but is not Paste parity.
- Do not model a separate global favorite/star as a Paste parity feature; pinboards are the durable "kept" model in Paste's schema.
- Dominant-color extraction must run once per app, cache in storage, and avoid the QQ-blue trap: do not down-weight saturated reds even when they're a minority of pixels — the icon's brand recognition tends to live in the most saturated pixels, not the majority.
- Helper/LoginItem should be sandboxed and limited to App Group + read-only file scope (mirroring `Paste Helper.app`); do not attempt a privileged helper for AX — request AX in the main app.
