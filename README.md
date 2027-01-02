# transcribe-thing

Dictation for macOS: hold **fn**, speak, let go, and the text appears at your cursor in any app.

## Install

Takes about two minutes. Requires macOS 26 on Apple silicon.

1. Download the latest `transcribe-thing-<version>.zip` from [Releases](https://github.com/xcviko/transcribe-thing/releases)
   and unzip it.
2. Move `transcribe-thing.app` to Applications.
3. The app isn't notarized by Apple, so the first time, right-click it and choose Open. Or run this in Terminal:

   ```sh
   xattr -dr com.apple.quarantine /Applications/transcribe-thing.app
   ```

4. Setup walks you through the rest: Microphone and Accessibility permissions, the speech model download (about
   410 MB) and a practice round. The cloud models are in Models and their key goes in API Keys, whenever you want
   them.

A new version installs itself when you're not dictating or on a call, and the app restarts in a second. To decide
yourself, turn off Install updates automatically in General → Software Update: the app then tells you about a new
version, and Update Now installs it.

## Dictate

| To | Do |
|---|---|
| Dictate | hold **fn**, speak, let go |
| Dictate without holding a key | **fn Space** to start, a tap of **fn** to finish |
| Take a break in a hands-free dictation | click **pause** on the pill, then click it again or press **fn Space** |
| Cancel | **esc** (Undo brings it back) |
| Switch model while you talk | **fn ⇥** |
| Get the message you meant, not every word (Gemini) | **fn P**, or click the **wand** on the pill |
| Polish and say how to write it, such as "no slang" (Gemini) | point at the **wand**, then **With instruction** |
| Say what to write, and Gemini writes it | **fn I**, or click the **pencil** on the pill |
| Say what to do with text you've selected, such as "in English" (Gemini) | select it, then **fn I** or the **pencil** |
| Hear text you've selected | select it, then **fn S**; hold it to hear a summary |
| Press Return once the text is pasted (sends a chat message) | **fn ↩**, or click the **paper plane** on the pill |
| Teach the cloud models a word or a name | select it, hold **fn**, press **D** |
| Paste the last transcript again | **⌘ fn V** |

A small pill at the bottom of the screen shows that you're recording; General → Show the pill chooses always, only while
you dictate, or never. Point at the pill while you dictate, or while its text is on the way, and the wand, the pencil
and the paper plane come out beside it; hold the pointer on one for its name, then point at the "i" there to read what it
does. A click, or fn P, fn I and fn ↩, turns one on or off for that dictation; while texts are on their way, the keys go
to the newest. Pressing fn while a text is on its way brings them out for it too. Change the keys (all but esc) in
Shortcuts.

You don't have to wait for the text. To start the next dictation while the last one is still being written, press fn
twice: hold the second press and talk, or tap it and talk hands-free, on the same model, until a tap of fn finishes
(fn Space starts a hands-free one right away too). Press fn once and the pill says "fn again to dictate", with a soft
click. The earlier one moves up onto a smaller, paler pill of its own (point at it to see it full size, with its
buttons), and each text is pasted as soon as it's ready, in the order you dictated. A text that's ready while an older
one is still being written says "ready" on its pill; Paste now beside it pastes it first. Each dictation keeps its own
Send: Return is pressed after each text that has it. Esc cancels the dictation you're recording, or, when you're not
recording, the newest one still on its way.

Moved on before the text came? Click somewhere else, or switch to another app, after you stop and before the text is
pasted, and it waits on a card instead, to paste or copy. The pill's outline turns dashed and the pill turns grey until
you point at it. Click the pill or tap fn to paste it after all, with Send back on if it was; its paper plane or fn ↩
pastes it with Return. Dictate again instead (press fn twice, as above) and only the new text is pasted: the earlier one
stays on its card. Turn this off in General → Pasting → Hold the paste after a click. Either way, Send presses
Return only where you dictated: a click elsewhere or a switch to another app before the paste turns it off for that
dictation.

Pasting leaves your clipboard as it was. To copy a transcript, use Copy in History.

Instruct, Read Aloud and fn D read the selected text through Accessibility. In apps that don't share it that way
(Chrome, and Electron apps such as VS Code or Claude), they copy it with ⌘C and put your clipboard back right after. A
clipboard manager may still keep the selected text.

## Models

- **GigaAM v3** (the default) runs on your Mac: Sber's model for Russian. It's fast, works offline and needs no key.
  It hears Russian only and writes plain lowercase text without punctuation; English words come out in Cyrillic
  letters, as it hears them. For punctuation, capitals or another language, dictate on Gemini.
- **Gemini 3.8 Flash** runs in the cloud and is very accurate. It thinks before it writes, so it's slower than
  GigaAM.
- **Gemini 4 Neon** runs in the cloud too: Google's Gemini 4, newer than Flash. It costs about 3.6 times as much as
  Flash per token, and Google says that will go up.

Neon is off until you switch it on in Models. Gemini 4 Hydrogen, Gemini Helium (Hydrogen's successor, at the same
price) and Gemini 4 Carbon are there to try too: Add Model, beside Your models in Models, adds one at the end of the
list, switched off.

On Gemini, press fn P (or click the wand on the pill) and it pastes the message you meant, without the false starts,
detours and repeats.

Press fn I (or click the pencil) for Instruct, and what you say is an instruction, not the text. Say what to write
("tell her I'm late, politely") and Gemini writes it, fixing facts you got wrong. With text selected as Instruct comes
on, say what to do with it: rewrite it, shorten it, translate it, answer it, explain it. The pill says how many words it
took. The result is never pasted by itself. It comes up on a card, with what Gemini fixed, added or changed: Paste Here
puts it at your cursor, or in place of the selection if it's still there, and Copy copies it. Gemini checks facts from
what it knows, without searching the web, so read the card. Instruct and Polish don't go together: turning one on turns
the other off.

To add to an instruction before it goes, such as a link or a name that's easier to type, hold the pointer on the pencil
while you talk and click With additional instructions. A field opens over the pill. Type in it, and keep talking if you
like. When you finish, nothing is sent yet: type more, or hold fn to dictate more into the field, then click the check or
press Return to send it all. Continue on the pill, or esc, goes back to recording the instruction; esc again cancels it.

The X on the field drops only what's in the field: the recording goes on, or, if you've finished, the instruction is sent
without it. Changed your mind? Until the result comes up, With additional instructions brings the field back with your
text.

To translate, use Instruct and name the language: say "in English" and then your message, or select a text and say "into
Spanish".

On GigaAM, fn P can also take text you've selected: Gemini polishes it, and the result comes up on a card with Paste Here
and Copy. With nothing selected, it moves the dictation to Gemini. Either way you need a Gemini switched on in Models.

To polish and also tell Gemini how to write it, point at the wand for a moment, click With instruction, and say it in
the same dictation ("and no slang"): it's done, and left out of the message.

In Models:

- **Your models** picks the model every dictation starts on (the dot), which models fn ⇥ steps through while you talk
  (the switches, in the order of the list, which you can drag), and each one's pill color. Only these models show up
  in the pill, fn ⇥, Hands-free, History's menus and General → Calls. Add Model, beside the list, adds another; point
  at a row for Remove, which takes it out (what it wrote stays in History). The main model and the one calls go to
  can't be removed until you pick another. Each Gemini's row also has a Reasoning menu, under its name: how long it
  thinks before it writes, Low, Medium or High (Flash, Hydrogen and Helium start on Medium, Neon and Carbon on Low).
  Helium has Minimal too. Higher is slower and costs more. It applies to dictations, Polish, Instruct, files and
  History; calls, Read Aloud's summaries and dictionary suggestions have their own.
- **Hands-free** picks the model fn Space starts on.
- **On this Mac** downloads GigaAM v3 and shows how it's doing. Delete it there once it's neither the main model nor
  switched on. Files of models the app no longer uses are listed there too, each with its size and Delete.

Gemini runs on your own [OpenRouter](https://openrouter.ai) key, and you pay OpenRouter per use. Each dictation goes
to Gemini once. If Gemini sometimes thinks for a long time before it writes, try General → Experimental → Race
requests (off by default): at 2 or 3, each Gemini dictation is sent that many times at once, the first answer is
pasted and the rest are stopped. A dictation can then cost up to 2 or 3 times as much. Selected text, files and History
aren't affected.

Parakeet v3, GigaAM v3 e2e and GigaAM Multilingual are gone. Wherever you had picked Parakeet (your main model, fn ⇥,
hands-free), GigaAM v3 takes its place; if it isn't downloaded yet, its row in Models has Download (about 410 MB).
Transcripts they made stay in History under their names. Their files stay on your Mac until you delete them in
Models → On this Mac. Parakeet through OpenRouter went earlier; its transcripts stay as "Parakeet v3 · Cloud".

Gemini 4 Argon is gone: wherever you had picked it, Gemini 3.8 Flash took its place, and its transcripts stay in
History under its name. Gemini 4 Hydrogen and Gemini 4 Carbon, gone in 0.6.0 and 0.6.1, are back: if you used them,
add them again with Add Model.

Gemini can also go through another service you pay for, if it has an OpenAI-compatible API. API Keys → Provider picks
one of the two, OpenRouter or Custom endpoint, for every Gemini request: dictations, Polish, Instruct, files, calls,
Read Aloud's summaries and dictionary suggestions. Requests never go to the other one, even when the picked one
fails or isn't set up yet. Only the picked one's fields show; the other's key (and the endpoint's URL) stay saved, so
switching back is instant.

For Custom endpoint, enter its base URL (the one that ends in `/v1`, like `https://api.example.com/v1`) and its API key.
An endpoint on your own network can be plain `http://`; your key and audio then go unencrypted. A URL without a path is
read as `<address>/api/v1`, so an endpoint saved by its address alone keeps working. The app checks the key without
spending anything and says whether it works. Until both are saved, Gemini shows "Needs endpoint". The endpoint gets the
same request OpenRouter would, audio included, with OpenRouter's model name (`google/gemini-3.8-flash`,
`google/gemini-4-hydrogen`, `google/gemini-helium`, `google/gemini-4-neon`, `google/gemini-4-carbon`), so it has to
accept those names. If it fails, the error says it came from your endpoint. Costs in History are what your endpoint
reports, and History names it by its address.

If you had an endpoint set up with "Use for Gemini" on, Custom endpoint is picked for you. Everyone else starts on
OpenRouter.

## Dictionary

Words, names and terms you use, and how they're spelled. Gemini gets them as a hint, so a dictation
spells "Wispr Flow" the way you do; GigaAM takes no hints. Add one with fn D over selected text, or in the
app's Dictionary page, where you can also sort them into groups by dragging. Groups are only for you: the models get
every word.

The app also suggests names only you would know (clients, projects, people), once you've said one in five Gemini
dictations and Gemini got it wrong in at least two. They wait at the top of the Dictionary page, and nothing goes in
until you click Add. To find them, a Gemini model reads your recent Gemini dictations again once a day, on your key:
Gemini 4 Neon at High until you pick another. The page shows what the last check cost. Pick a cheaper model or a weekly
check there, or turn off Suggest names from your Gemini dictations. Dictations made on GigaAM aren't read.

## Read Aloud

Select text in any app and press fn S: a voice reads it to you. Hold fn S for half a second and you hear a summary
instead, written by Gemini. The pill turns into a player: drag along the bars to move, pause, or stop. Point at it for
back 10 seconds, speed (1× to 2×) and the summary. fn S again pauses, esc stops. If you start dictating, it waits and
then reads on.

The voices are [Fish Audio](https://fish.audio)'s, so you need your own Fish Audio key: paste it in API Keys. Pick a
female or male voice, the speed, and the model for summaries in Read Aloud. The app uses `s3-pro-free`, which Fish Audio
lists at $0 within fair use. It was announced as free through December 31, 2026, so check
[Fish Audio's prices](https://docs.fish.audio/developer-guide/models-pricing/pricing-and-rate-limits) if your account
has credit on it. A summary also costs a small Gemini request.

## Transcribe a file

Have a recording already, say a voice note or a call? Drop the file on Dictations, or press ⌘O there, and pick the
model. The transcript shows up in History under the file's name instead of being pasted. From there it works like any
dictation: transcribe it again with another model, or polish it.

It takes MP3, M4A, WAV, Telegram voice notes (.ogg) and the sound of a video, up to three hours. Files don't count
toward the numbers on Dictations: words, speed and dictations are only what you said.

## Calls

The app records your calls and transcribes them with who said what. They're in the Calls tab.

### Coming from calls-thing

Calls were a separate app, calls-thing, for a while. The first time this version opens, it copies your calls and their
settings from calls-thing: the model and its Reasoning, Record calls and call notices. calls-thing has to
quit first, since it records calls too: the app asks, and Not Now asks again at the next launch. Nothing in calls-thing
is changed or deleted. Once your calls are here, you can delete calls-thing. Its browser extension can't talk to this
app: remove it in each browser profile and add this app's in General → Browser Extension.

### What counts as a call

The app notices calls only in the apps and sites on its list, in General → Calls. At first that's Discord and Telegram.
A call starts once one of them uses your microphone and plays sound at the same time for 20 seconds.

- **Apps:** Add App… in General → Calls adds another, like Zoom. Adding Phone or FaceTime covers both, iPhone calls you
  take on the Mac too.
- **Sites** are added in Chrome, with the browser extension (General → Browser Extension → Install). Open the site of
  your call, like Google Meet or Telemost, click the extension's button in Chrome's toolbar (pin it there from the
  puzzle-piece menu), then Record Calls Here. A site covers its subdomains too.

To take an app or a site off, click − next to it in General → Calls, or Stop Recording Here on the site's page. Without
the extension, no call in a browser is noticed. With it, the app also hears from inside the page which tab has the
call, when you mute, in a background tab too, and the moment the call ends. Music and recording apps never count, even
added: GarageBand, Logic Pro, Ableton Live, OBS, QuickTime Player, Voice Memos, Simulator, Audio Hijack, Loopback,
Final Cut Pro, DaVinci Resolve and Audacity. To record anything else, Start Call Recording in the menu bar records your
mic and everything the Mac plays.

Your side is recorded from the Mac's current input, the one call apps use by default, and follows it if you put on
headphones mid-call. The microphone you picked for dictation doesn't matter here. If your call app is set to a mic of its
own, pick the same one in Microphone → Calls.

### When a call starts

Recording starts too, and the app asks "Transcribe your call in Google Meet?":

- **Transcribe** keeps it.
- **Don't Keep** deletes the recording.

If you don't answer, the call waits in the Calls tab, and nothing is sent until you click Transcribe there. To transcribe
every call without asking, or to stop noticing calls, change General → Calls → Record calls.

### When a call ends

A kept call is transcribed two minutes after it ends. If you come back to the call in that time (your connection
dropped, you restarted Discord, you left and joined again), it's the same call: the second part goes after the first,
with the break as silence, and the whole call is transcribed once. Transcribe Now in the Calls tab skips the wait.

To spend nothing without asking, set General → Calls → Transcribe calls to When I Click Transcribe. Then the question
asks "Keep your call in Google Meet?", and a kept call waits in the Calls tab until you click Transcribe. The button
shows about what it will cost, from what your calls on that model cost so far.

Two calls that should be one: right-click the later one in the Calls tab, then Merge with Previous Call. If both are
transcribed, their transcripts are joined as they are and only the summary is made again; otherwise the merged call is
transcribed as one when you click Transcribe.

On a call's page, the price after its length opens what it cost, request by request: the model and its Reasoning
level, how long each request took, and the tokens it read, thought and wrote.

### The transcript and the summary

The model picked in General → Calls → Model (any Gemini in Your models) writes the transcript, at the Reasoning level
picked there: Gemini 4 Neon at Medium until you pick another. Each model keeps its own level for calls, apart from the
one in Models that dictation uses. Calls go on your OpenRouter key or through your own endpoint. Someone whose name
comes up in the call is named; the rest are "Participant 1", "Participant 2", and anyone in the room with you is "Nearby
1". On the call's page, click a name to rename them (in the summary, under the waveform or in the transcript; it changes
everywhere in that call), or a phrase to move the player to it; right-click a phrase to play from there. Once you've
played it, the play/pause key (F8 on Apple keyboards), your headphones' button and Control Center pause and resume it,
until you leave the page. Space works too.

A call over 45 minutes is transcribed in parts, and you can read each one as soon as it's ready.

To keep a call as a file, click Save Recording at the top of its page: both sides in one .m4a. For a dictation, it's in
its "…" menu on Dictations.

The player plays a call as your Mac heard and played it, at 48 kHz, with both sides equally loud. Calls recorded before
play as they were.

Above the transcript, each call gets a summary in the call's language: what it was about, the key points, what was
decided, the tasks people took on, and the questions left open. Tick a task off when it's done; the Calls tab shows how
many are, like "2/3 tasks". A call up to 45 minutes gets its summary in the same request as its transcript. A longer one
sends its transcript once more, as text, which costs a little extra. If a summary fails, the transcript is still there,
and Summarize tries again. Copy as Images puts the summary on the clipboard as pictures, to paste into a chat with one
⌘V. The summary also gives the call a short title, like "Friday release and slow long files": the Calls tab and the
call's page show it, with where the call happened under it. Search finds a call by either.

### Your mute and the other side

In Zoom, Discord, Slack, Google Meet, Telemost and Telegram, the app follows your mute: while you're muted, your
microphone isn't recorded, so what you say then is neither kept nor transcribed. Your first words right after you
unmute may be cut too. When the app can't tell whether you're muted, it records you. In other apps, and in a menu bar
recording, what you say while muted is recorded and may end up in the transcript.

To record the other side, turn on transcribe-thing in System Settings → Privacy & Security → Screen & System Audio
Recording, under System Audio Recording Only. Without it, their side comes out silent and the call says so. In a
browser, the app records all of the browser's sound, so music in another tab ends up in the recording.

On your Mac's speakers, your microphone hears the other side too. When a call is kept, the app takes their voices out of
your microphone's track, using the call app's own sound, so the transcript mixes you up with them less. With headphones
there's nothing to take out, and your microphone stays as it was recorded. That original is kept in the call's folder as
`mic-raw.m4a` and deleted with the call.

## Your data

History, the recordings, your dictionary and your API keys (OpenRouter's, your own endpoint's and Fish Audio's) stay on
your Mac, in `~/Library/Application Support/transcribe-thing`. Each key is in a file only you can read. Audio leaves
your Mac only when Gemini transcribes it, a call's too: through OpenRouter, or through your own endpoint when it's the
provider. GigaAM v3 is downloaded once, from this project's releases on GitHub, into the same folder, and hears your
audio on your Mac. Text leaves it only when:

- you use Instruct or Polish on text you selected: it goes to Gemini;
- you use Read Aloud: the selected text goes to Fish Audio, and for a summary to Gemini first;
- a long call's transcript goes back to Gemini for its summary;
- dictionary suggestions are on (they are until you turn them off): your recent Gemini dictations go to Gemini again.

Your dictionary's words go along with your dictations and calls when Gemini gets them.

The same folder keeps a log of what the app did in the last 7 days, without your dictations, your selected text or
your key. It stays there until you send it: General → Troubleshooting → Export Logs… saves it as a file.

History keeps every dictation with its recording, and a copy of the sound of every file you transcribe, until you
delete it, so you can transcribe it again with another model, or polish it. General → History can
delete entries older than 1, 7, 30 or 90 days. Calls are kept in the same folder until you delete them, about 130 MB an
hour of call. History's setting doesn't touch them: General → History → Auto-delete calls has its own period, Never
until you pick one.

If the app quits or crashes, or the Mac shuts down, while you dictate or wait for the transcript, the recording isn't
lost. The next time the app starts, it's in History marked "Interrupted". Continue records more where you stopped and
then transcribes all of it, or, if you had already stopped, transcribes it. Nothing goes to a model until you click it.
A call the app was recording then is kept up to that point, in the Calls tab with Transcribe.

## If something doesn't work

- **The keyboard is still on English after you dictate in Russian:** turn on General → Experimental → Russian keyboard
  after pasting Russian for the models you dictate on. It switches back after 15 seconds without typing, or after as
  long as you pick.
- **fn opens the emoji picker or switches the keyboard layout:** set System Settings → Keyboard → "Press 🌐 key to"
  → Do Nothing. Setup points this out too.
- **The app's sounds are too quiet or play on the wrong device:** they play as alerts. System Settings → Sound → Alert
  volume sets how loud they are, and Play sound effects through sets where.
- **The transcript stays on the clipboard after a paste:** macOS is set to ask before transcribe-thing reads the
  clipboard, or never to let it. Allow it in System Settings → Privacy & Security → Paste from Other Apps.

## Build from source

You need Xcode 26 or newer. Python 3 is needed only to regenerate the sounds (`make sounds`).

```sh
make install      # build, sign and copy to /Applications
make run          # build and launch
make test         # unit tests
make snapshots    # render every screen to build/snapshots (ONLY=hub- APPEARANCE=dark to narrow)
```

Create a signing certificate once, or macOS quietly stops honoring the Accessibility permission after every rebuild:
Keychain Access → Certificate Assistant → Create a Certificate…, name it `transcribe-thing Developer`, Identity Type
**Self-Signed Root**, Certificate Type **Code Signing**. The Makefile uses it whenever it's in your keychain. Without
it, run `make reset-tcc` after a rebuild and grant access again.

The binary also works without the UI, for checking the models:

```sh
.build/debug/transcribe-thing --transcribe memo.m4a --engine gigaam --download
.build/debug/transcribe-thing --transcribe memo.m4a --engine geminiFlash --effort high
```

Cloud runs use the app's saved key, or `OPENROUTER_API_KEY` when it's set. They think at Medium unless `--effort`
says otherwise; the level picked in the app's Models isn't read. Gemini runs go to the provider picked in the app,
and `--model-status` says which one it is. `Sources/TranscribeThing/App/EngineCLI.swift`
lists every flag.

### Releasing

`make release VERSION=x.y.z` builds, signs and zips the app into `dist/` and drafts the release notes there. It never
pushes or publishes: it prints the `git push` and `gh release create` commands to run yourself.

Always sign releases with the same `transcribe-thing Developer` certificate, and keep it backed up. Installed copies
accept only updates signed with it, so a new certificate means everyone installs the next version by hand.
