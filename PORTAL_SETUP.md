# StreamScribe Web Portal — Setup

The web portal lets anyone on Windows, a phone, or another Mac use StreamScribe from a browser. StreamScribe keeps running exactly as it does today on the Mac Mini; the portal is just a second way to feed it work and read the results.

```
 Browser (Windows / iPhone / Mac)
        │  HTTPS
        ▼
 Cloudflare Access  ── email one-time code sign-in
        │
 Cloudflare Tunnel  ── outbound-only connection from the Mini; no router ports opened
        │
 cloudflared (on the Mac Mini) ──► http://127.0.0.1:8795
                                        │
                              StreamScribe.app (portal server, loopback only)
                                        │
                              Job queue ──► the one TranscriptionEngine
```

## How it behaves

- **Jobs run one at a time by default.** Web requests go into a first-come, first-served queue, and the first job runs on the engine the Mac window shows. A live stream holds its engine until someone presses Stop.
- **More than one at a time (Settings → Web Portal → Jobs at once).** Raising it above 1 lets further jobs run on extra engines in the background. They appear only in the portal, not in the Mac window. Every piece of per-session state is now per engine (media, speaker identities, settings, proxy rotation), so sessions can't interfere with each other. Hardware is the limit: each extra engine loads its own models (WhisperKit 0.6–1.5 GB, Parakeet about 2 GB, speaker models about 250 MB) and two jobs on the same accelerator slow each other down, since WhisperKit and the speaker models share the one Neural Engine. The combination that genuinely overlaps on a single Mac is a Parakeet live job (GPU) alongside a WhisperKit recording (Neural Engine). Leave it at 1 on the current Mini; raise it on a machine with memory to spare. Lowering it lets running jobs finish, then releases the extra engines.
- **The Mac stays in charge.** When the portal starts a job on the Mac window's engine, its link appears in the Mac's URL field and the transcript streams into the Mac window as usual. A session someone starts at the Mac occupies that engine: queued web jobs wait for it (or, with Jobs at once above 1, run on the extra engines). The Mac's Start button and URL field are locked only for the few seconds the portal takes to start a job there.
- **Links are checked as they're pasted.** Like the Mac's URL field, the page asks the Mini whether a link is a recording (and how long) or a live stream, and shows its title or why it can't be read. These checks never touch the Mac's own probe or a running job: they use a separate, stateless copy of the probe. Identical links share one check and a 10-minute cache, and at most two run at once, because each is a request from the Mini's internet connection. A failed check doesn't stop anyone submitting.
- **Per-job settings, then restored.** The form's **Options** pane holds source type (Auto / Live / Recording), engine (Auto / WhisperKit / Parakeet / Canary) and model. **Advanced** holds the speaker engine, expected speakers, language, start-from-the-beginning for live streams, and cleanup. Every control starts on the Mini's current setting. Only models already downloaded on the Mini can be chosen, so a job never starts a download mid-run. If an engine has nothing downloaded, portal admins see **Download to the Mac Mini** (with progress) in place of the model list; everyone else is asked to get an admin to do it. Downloads use the same R2 path as the Mac sidebar's Download buttons. After the job, the Mac's own settings are put back, unless someone changed that setting on the Mac mid-job, in which case their change is kept.
- **Speaker identities can be fixed from the web.** Each row in the **Speakers** panel shows how its name was decided (identified by voice, renamed, or the plain machine label) with **Identify** / **Change** and **Clear** next to it. Identify opens the same searchable list as the Mac's identify sheet: people already in this transcript first, then the enrolled catalog by category; typing a name that isn't enrolled is allowed. Picking a name identifies the whole speaker, including sentences still to come on a live job; Clear removes a wrong voice match and falls back to the machine label. The rename field still wins over the identity, as on the Mac. One thing to know on a job that is still running: Clear on an *automatic* match works the way it does on the Mac — the next matching pass may identify that speaker again as more audio arrives. Pick the right name instead to lock it in.
- **Transcript editing.** Tap a sentence to select it; shift-click selects a range, ctrl/⌘-click (or the **+** button on a phone) adds one at a time. The bar at the bottom then offers **Speaker** (move the selection to another speaker, split it off as a **New speaker**, or **Identify as someone…**, which is the Mac's "Identify These Segments": a new speaker with that name), **Edit** (rewrite one sentence; the original wording is kept), and **More** (download a clip of the selection, **Restore verbatim** to undo cleanup or an edit, and **Delete**). These are the Mac's context-menu actions with the same rules: edited sentences are protected from cleanup and refinement, and restoring puts back the exact ASR text. Not ported: carving a speaker change mid-sentence (word-level splitting) — select whole sentences instead.
- **Edits stay in sync while the Mac still has the transcript.** Until the next session starts, renames, identities, pins and every edit above made on the web go straight into the Mac app, and edits made on the Mac show up on the web. After that the web copy is kept on its own.
- **Exports match the Mac.** Downloads come from the same exporter and use the Mac's Settings → Transcript Export preferences.
- **Playback.** When a transcript finishes, its recording plays in a player above the transcript that stays in view while you scroll. The segment being spoken is highlighted and can be followed. Timestamps and "Play from here" jump to any point, and pinned quotes and selected sentences can be downloaded as video or audio clips. The Mac's media cache is wiped at every Start, so each job keeps its own copy of its recording, an APFS clone that takes no extra disk until one copy changes. Recordings are streamed in pieces, so seeking works over the tunnel and long videos never load into memory. Uploads that browsers can't play directly are converted once with the bundled ffmpeg. A transcript still running shows the player once it finishes.
- **Download media.** Below the transcript form, a second box takes a link and saves its video (or audio, as MP3) on the Mini — the Mac sidebar's **Download Video…** with the same yt-dlp/ffmpeg path, cookies, proxy and TLS settings — then offers the file to the browser with **Save file**. Links are checked as they're pasted; a live stream is refused (there is no file to save yet). Up to two downloads run at once and the rest queue; each person sees and manages only their own downloads (admins see all). Files live in `Portal/downloads/` and are removed after the period in Settings → Web Portal → *Keep media downloads* (default 7 days), so people should save them promptly. Web downloads never block or appear in the Mac window's own download row.
- **Export options.** Next to Download, **Export options** offers the same six settings as the Mac's Settings → Transcript Export. They start from the Mini's own settings and each browser remembers its changes.
- **Public share links.** On a transcript, **Share** opens a Google-Docs-style dialog: choose **Anyone with the link can view** (the default) or **Anyone with the link can edit**, then **Create link**. The link — `https://transcripts.yourdomain.com/s/<long random code>` — appears selected in a box and is copied to your clipboard; **Share** later shows the same link again, with **Copy**, and the dropdown changes its permission on the spot (the link itself stays the same). It opens *that one transcript* without signing in — for clients, or for colleagues who can't get through the login — and can play the recording, download it (**Download recording** under the player), download clips and export the transcript in any format. On an edit link the shared page still opens read-only; **Edit transcript** turns on the same edits as the portal (renames, identities, pins, moving, editing, restoring and deleting sentences), which land in the real transcript and on the Mac, and **Done editing** locks it again. A view-only link has no Edit transcript button and the Mini refuses edits through it; switching a link to view-only takes effect for open pages within a few seconds. Links made before this setting existed stay edit links. The link can't see the transcript list or any other job, stop, re-run or delete the job, turn the link off, or browse the enrolled voice catalog. The shared page also leaves out who submitted the job, internal notes such as "Stopped by …", and pin keywords. Anyone signed in can create a link for any transcript (not only its owner); people using a link can't create or change links; **Shared ▾ → Turn off link** cuts it off at once, and **New link** replaces it, so the old one stops working. Deleting the job, or retention removing it, also kills the link. Each link edit is logged on the Mini with the visitor's IP, and at most five clips are cut at once through links (each one runs ffmpeg). Share links need the extra Cloudflare step in **4c**.
- **Who can do what.** Transcripts are private: each person sees and can open only the ones they submitted, and can edit them (rename or identify speakers, pin quotes, move, edit, restore and delete sentences), stop, delete or re-run them, and create or turn off their share links. Someone else's transcript link answers as if it didn't exist; to show a colleague a transcript, send its share link. Admins (emails listed in Settings → Web Portal) and anyone using the portal on the Mini itself see everyone's transcripts and media downloads, with an **Everyone / Mine** switch, can do all of the above for any job, and can pause the queue. The status pill shows how many jobs are running and waiting for everyone, but names only your own.
- **Storage.** Transcripts, uploads and each job's playback copy live in `~/Library/Application Support/StreamScribe/Portal/`. Finished jobs are removed after the retention period set in Settings (default 30 days); deleting a job deletes its upload and playback copy. Downloaded clips are kept for an hour.

## 1. Prepare the Mac Mini

1. Install StreamScribe and confirm a normal transcription works on the Mini first, including downloading the models you'll use (WhisperKit and Parakeet at least).
2. **System Settings → Users & Groups → Automatically log in as** the account that runs StreamScribe. The app has to be running in a logged-in session.
3. **System Settings → Energy:** turn on *Prevent automatic sleeping when the display is off* and *Start up automatically after a power failure*. (StreamScribe also holds a no-idle-sleep assertion while the portal is on.)
4. **System Settings → General → Login Items:** add StreamScribe so it launches at login.
5. Leave the StreamScribe window open (minimizing is fine).

## 2. Turn the portal on

1. StreamScribe → **Settings → Web Portal → Serve the web portal**.
2. The Server line should read **Running on 127.0.0.1:8795**. If it says *Address already in use*, pick another port and press Return.
3. Click **Open Portal on This Mac** and submit a short test link. The job should appear in the Mac window as it runs.
4. Add your own email under **Admins**.

The server only listens on 127.0.0.1. Nothing else on the network can reach it; the tunnel is the only way in.

## 3. Create the tunnel

You need a domain whose DNS is on Cloudflare (a subdomain such as `transcripts.yourdomain.com` works). A domain that has existed for a while is less likely to be blocked by corporate web filters than a newly registered one. Cloudflare Zero Trust has a free plan that covers up to 50 users.

Dashboard route (simplest):

1. Cloudflare dashboard → **Zero Trust → Networks → Tunnels → Create a tunnel → Cloudflared**. Name it `streamscribe`.
2. Choose **macOS**. Install `cloudflared` on the Mini (`brew install cloudflared`, or the `.pkg` from the cloudflared GitHub releases), then run the `sudo cloudflared service install <TOKEN>` command the dashboard shows. This installs a launch daemon, so the tunnel starts at boot.
3. Add a **Public Hostname**: subdomain `transcripts`, your domain, service type **HTTP**, URL **127.0.0.1:8795** (use `127.0.0.1`, not `localhost`).
4. The tunnel's status should show **Healthy**.

## 4. Protect it with Cloudflare Access — do this before sharing the link

New Zero Trust accounts sign people in with a **Cloudflare account** by default, so the login page asks for a Cloudflare email and password. The emailed-code method (One-time PIN) has to be added first, then chosen for this application.

**4a. Turn on One-time PIN** (once per account)

1. **Zero Trust → Integrations → Identity providers → Add new identity provider → One-time PIN.**
2. It saves immediately; there is nothing to configure.

**4b. Create the application**

1. **Zero Trust → Access controls → Applications → Create new application → Self-hosted and private → Add public hostname.**
2. Hostname: the same one the tunnel uses (`transcripts.yourdomain.com`), no path.
3. **Access policies:** create a policy named *Team*, action **Allow**, with an **Include** rule of **Emails ending in** `@yourcompany.com`. Add more domains, or **Emails** for individual outside addresses, in the same rule.
4. **Login methods:** turn off **Accept all available identity providers**, tick only **One-time PIN**, and turn on **Apply instant authentication**. Users then go straight to the "enter your email" box instead of a list of login choices.
5. **Session duration:** something like 1 week, so people aren't asked for a code constantly.
6. **Create**.

Codes are only emailed to addresses the policy allows. Anyone else sees the same "check your email" screen but never receives a code, so the page doesn't reveal who has access. The code comes from Cloudflare's notification address. If a corporate mail filter quarantines it, ask IT to allow that sender.

**4c. Let share links through** (only if you'll use **Share**)

Everything a share link touches lives under `/s/`, so one extra Access application opens exactly that path and nothing else:

1. **Zero Trust → Access controls → Applications → Create new application → Self-hosted and private → Add public hostname.**
2. Hostname: the same `transcripts.yourdomain.com`, with **Path** `s/*`.
3. **Access policies:** a policy named *Share links*, action **Bypass**, **Include → Everyone**.
4. **Create**. Cloudflare applies the most specific path first, so `/s/…` is public while the rest of the site still asks for the emailed code.

Check it from a private window: `https://transcripts.yourdomain.com/s/test` should load the portal page saying the link has been turned off. If you see the Cloudflare login page instead, the Bypass app isn't matching. Without this step share links still work, but only for people who can sign in. The Bypass doesn't loosen anything else: outside `/s/` the portal still refuses any request without an Access identity, and inside `/s/` it answers only for a valid link's own transcript. The portal also refuses any path containing `.`/`..` segments or backslashes. Cloudflare decides Bypass on the cleaned-up path, so such a path could otherwise look like `/s/…` to Cloudflare and like a protected route to the Mac.

**4d. Let agents through** (only if you'll use the Agent API)

Agents can't type in an emailed code, so they use an API key instead, under `/api/agent/`. A second Bypass application opens exactly that path:

1. **Zero Trust → Access controls → Applications → Create new application → Self-hosted and private → Add public hostname.**
2. Hostname: the same `transcripts.yourdomain.com`, with **Path** `api/agent/*`.
3. **Access policies:** a policy named *Agent API*, action **Bypass**, **Include → Everyone**.
4. **Create.**

Check it from a terminal: `curl https://transcripts.yourdomain.com/api/agent/v1` should answer `{"error":"Missing or unknown API key…"}`. If you get Cloudflare's login page HTML instead, the Bypass app isn't matching. Inside `/api/agent/` every request needs a valid key and only sees that key's own transcripts; nothing else in the portal is reachable from there.

**Fail-safe:** if a request reaches the portal through Cloudflare *without* an Access identity (for example, the Access application is missing or its hostname has a typo), the portal refuses it with *"This portal must be reached through Cloudflare Access."* Seeing that message means Access isn't covering the hostname yet.

## 5. Check it end to end

- Open the hostname in a private window, or on a phone off Wi-Fi. You should see Cloudflare's "enter your email" page (not a Cloudflare account login). Enter an allowed address, type in the emailed code, and the portal should load with your email in the top-right corner.
- Submit a link, open the job, rename a speaker, pin a quote, and download a .docx.
- Tap a sentence and move it to another speaker; open **Identify** on a speaker and pick a name. Both should show up in the Mac window at once.
- On a finished transcript, **Share → Create link → Copy**, open the link in a private window (not signed in), and check it plays and downloads. Then **Turn off link** and reload it: it should say the link has been turned off.
- Paste a link into **Download media** and press Download; when the row says Ready, **Save file** should start a browser download.
- Upload a file larger than 100 MB. Uploads are sent in 16 MB pieces because Cloudflare rejects any single request over 100 MB. An interrupted piece is retried automatically.

## Agent API (for AI agents and scripts)

Lets an agent (Claude, a clips pipeline, a script) request a transcript of a link, wait for it, read it and get a share link.

**Set up**

1. On the Mini: **Settings → Agent API → New key name → Create Key**, then **Copy**. The key is shown once; only a hash is kept. Make one key per agent or pipeline so each can be revoked on its own.
2. Add the Cloudflare Bypass for `api/agent/*` (step 4d).

Each key sees only the transcripts it requested. Those jobs also appear in the portal for admins, as submitted by `agent: <key name>`.

Limits per key:
- **Transcripts:** at most 10 waiting or running at once.
- **Waits:** at most 4 calls holding open for a result at once.
- **Request size:** bodies up to 256 KB.
- **Links:** the link's host can't point at this Mac or its local network (loopback, private, link-local and similar addresses). Redirects followed during download aren't re-checked.

**MCP (Claude Code, Claude Agent SDK, other MCP clients)**

The endpoint is `https://transcripts.yourdomain.com/api/agent/mcp` (Streamable HTTP). For Claude Code:

```bash
claude mcp add --transport http streamscribe https://transcripts.yourdomain.com/api/agent/mcp \
  --header "Authorization: Bearer ssk_…"
```

In claude.ai or Claude Desktop, add it as a custom connector and enter the key as an `Authorization` request header. That option is currently in beta for some organizations; without it, use Claude Code or the Agent SDK.

Tools: `request_transcript`, `get_transcript` (with `wait_seconds` up to 55, paged text), `create_share_link`, `list_transcripts`, `cancel_transcript`.

**REST**

The OpenAPI description is at `/api/agent/v1/openapi.json`. Typical flow:

```bash
KEY=ssk_…; BASE=https://transcripts.yourdomain.com/api/agent/v1
# 1. Request (share: none | view | edit)
curl -s -X POST "$BASE/transcripts" -H "Authorization: Bearer $KEY" \
  -H "Content-Type: application/json" -d '{"url":"https://www.youtube.com/watch?v=…","share":"view"}'
# 2. Wait up to 55 s per call until "done": true, with the text
curl -s "$BASE/transcripts/<id>?wait=55&text=1" -H "Authorization: Bearer $KEY"
# 3. A file instead (docx, txt, md, rtf, srt, vtt, json)
curl -s -OJ "$BASE/transcripts/<id>/export?format=docx" -H "Authorization: Bearer $KEY"
# 4. Share link (returns share_url)
curl -s -X POST "$BASE/transcripts/<id>/share" -H "Authorization: Bearer $KEY" -d '{"can_edit":false}'
```

Text comes back as one paragraph per speaker turn, `[HH:MM:SS] Speaker: text`, in pages of up to 50,000 characters (`max_chars` up to 200,000); pass `text.next_offset` as `offset` for the next page. Asking again for a link this key already transcribed returns the existing transcript (`"reused": true`) unless you send `"reuse": false`. Livestreams run until the broadcast ends; their text is available while they run.

**Revoking:** Settings → Agent API → **Revoke**. It stops working on the next request, and its waiting or running transcripts are cancelled (text so far is kept). Its finished transcripts stay in the portal.

## If the Mini moves onto the Netskope-managed network

The portal was built so a move onto a managed network costs as little as possible:

- **Nothing listens for inbound connections**, so firewall changes on the inbound side don't matter.
- **The page uses plain HTTPS requests only** — no WebSockets, which inspecting proxies often break. That matters for viewers on the managed fleet too.
- **Uploads are chunked** well below proxy and Cloudflare body limits.

Two things *will* be affected. Test them before the migration if you can (plug the Mini into a managed port for ten minutes):

**1. The tunnel's own connection.** cloudflared connects out to Cloudflare on **port 7844** (TCP for `http2`, UDP for `quic`) to `region1.v2.argotunnel.com` and `region2.v2.argotunnel.com`. It does not use 443, and there's no documented 443 fallback. Managed networks often block non-web ports, and TLS interception of that connection would break it.

```bash
nc -vz region1.v2.argotunnel.com 7844      # TCP 7844 reachable?
cloudflared tunnel --protocol http2 run --token <TOKEN>     # force TCP if UDP/QUIC is blocked
```

For a dashboard-managed tunnel, you can instead set the protocol in `/Library/LaunchDaemons/com.cloudflare.cloudflared.plist` (add `--protocol` `http2` before `run`) and reload the daemon. If 7844 is blocked or intercepted, the tunnel stays down no matter what's set on the Mac.

**2. YouTube throughput.** On the managed network the Mini would share the building's single Netskope egress IP, the one YouTube already throttles for the fleet. The same remedies as on the laptops apply: a dedicated static ISP proxy in StreamScribe's proxy fallback list, and the TLS-check toggle for yt-dlp.

**The cleanest fix for both** is to keep the Mini on its own internet connection even after the LAN migration — for example, a small separate ISP line or a 5G router used only by the Mini. The tunnel and YouTube both stay off the managed egress, and nothing in the portal changes.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Browser shows *must be reached through Cloudflare Access* | The Access application doesn't cover this hostname. See step 4. |
| Cloudflare error 502 | The tunnel is up but StreamScribe isn't serving. Open the app and check Settings → Web Portal. |
| Cloudflare error 1033 | The tunnel is down. Check `sudo launchctl list \| grep cloudflared` and the tunnel's status in the dashboard. |
| Server line says *Address already in use* | Another app has the port. Pick a new port, then update the tunnel's service URL to match. |
| Job sits at *Waiting for a session started on the Mac to finish* | Someone is running a session on the Mac. It starts automatically when that ends. |
| Job failed with a model error | That engine's model isn't downloaded on the Mini. Download it in the Mac app. |
| "Your sign-in has expired" banner | The Access session timed out. Reload the page. |
| Agent gets Cloudflare's login page HTML | The `api/agent/*` Bypass app is missing or doesn't match. See step 4d. |
| Agent gets *Missing or unknown API key* | Wrong or revoked key, or it isn't sent as `Authorization: Bearer …` / `X-API-Key`. |
| Anything else | StreamScribe's log viewer: every portal line starts with `[Portal]`. |

## What changed in the code

New files (add to the StreamScribe target):

- `Services/Portal/PortalHTTP.swift` — loopback-only HTTP/1.1 server on Network.framework (Content-Length and chunked bodies, 64 MB cap, per-connection timeout).
- `Services/Portal/PortalModels.swift` — job model, per-job settings apply/restore, transcript revision index, wire types.
- `Services/Portal/PortalJobQueue.swift` — the queue that drives the engine, persistence, identity, and all API routes. Share links (`/s/<token>/…`) are routed before the Access identity check to a whitelist confined to the token's job (`handleShared`); tokens are 256 random bits. Media downloads (`/api/downloads`) run one `VideoDownloadService` instance each (its `init` is now internal; the Mac keeps `.shared`). Transcript edits (`/api/jobs/{id}/speakers/identify`, `/segments/reassign|text|delete|restore`, `GET …/identities`) call the engine's own methods (`reassignSpeaker`, `updateSegmentText`, `deleteSegments`, `restoreVerbatim`, `VoiceprintService.setManualIdentification/clearIdentification`) while the engine holds the session, and otherwise apply the same rules to the saved snapshot.
- `Services/Portal/PortalPage.swift` — the web page, generated from `portal-web/portal.html` by `python3 portal-web/gen_page.py`. Edit the HTML and regenerate rather than editing the Swift string.
- `Views/PortalSettingsSection.swift` — Settings → Web Portal.
- `Services/Portal/PortalAgentAPI.swift` — the Agent API: REST under `/api/agent/v1` and an MCP endpoint at `/api/agent/mcp`, routed before the Access identity check and confined to the calling key's own jobs (`PortalJob.agentKeyID`).
- `Services/Portal/PortalAgentKeys.swift` — API keys (`ssk_` + 256 random bits), stored as SHA-256 hashes in `Portal/agent-keys.json`.
- `Views/PortalAgentKeysSection.swift` — Settings → Agent API.

Small edits to existing files:

- `TranscriptionEngine.swift`:
  - `setTranscriptionEngineFromPortal(_:)` sets the engine without pinning it or firing the Sortformer autopair.
  - `portalEngineChoiceActive` stops the per-mode default (which re-runs inside `start()`) from overriding a job's engine choice.
  - `sessionGeneration` is bumped in `start()` and gives each session a stable identity (`sessionStartedAt` is cleared at every session end, so it can't serve).
  - `probeGeneration` / `lastProbeInput` are bumped in `beginProbe`.
- `StreamScribeApp.swift` — `.task { PortalJobQueue.shared.attach(engine:) }`.
- `ContentView.swift` — mirrors the portal's current job into the URL field.
- `SidebarView.swift` — Start, the URL field and Choose File are disabled while the portal is starting a job (`ContentView`'s file drop too), so the Mac can't re-probe a different input mid-dispatch.
- `SettingsView.swift` — adds `PortalSettingsSection()` and `PortalAgentKeysSection()`.
