# Thermometer

A dashboard for the ThermoPro TP920 Bluetooth meat thermometer: live temperatures, a history chart, target and range alarms, units, beeper, backlight and snooze.

## In the browser

Open <https://thermometer.jtwaugh.com> in Chrome or Edge on a computer or Android phone, click **Connect thermometer** and pick the TP920. Your browser lets the page reach only the thermometer you pick. The page talks to the thermometer directly over Web Bluetooth. Readings stay in the browser unless you share the cook or let AI apps read them. Safari, Firefox and iPhone browsers don't support Web Bluetooth. Brave turns it off by default: enable `brave://flags/#brave-web-bluetooth-api` and relaunch.

### Share a cook

Click **Share this cook** to follow it from your phone or let friends watch. It needs no account and no Mac app. The computer must stay awake, near the thermometer, with the page open.

- **Your phone:** scan the QR code, or open the page and type the code. That phone can change alarms and settings. It shows both probes, one above the other, and how old the reading is. After 30 seconds without a new one, the numbers turn grey and the page says why.
- **Friends:** send them the link. They can only watch.
- **Alerts:** tap **Get alerts here** on any device that joined. On an iPhone, first tap Share, then **Add to Home Screen**, open it from there, and join by typing a code.

While you share, the readings, alarms and settings go through this site's server. Stopping deletes them. If the computer goes quiet for two hours, nobody can open the cook any more, and it's deleted within about three days.

### Ask an AI app about it

An AI app such as Muse can read the thermometer from anywhere, as long as it can add a custom connector (a remote MCP server).

1. In the app, add a connector with the address `https://thermometer.jtwaugh.com/api/mcp`, and sign in when it asks. The first time, click **Turn on and allow**.
2. Ask it, for example, "Look for my kitchen thermometer." If nothing is connected yet, it gives you a link. Open the link in Chrome or Edge near the thermometer, click **Allow**, then connect the thermometer. You have to do this part yourself, because a browser only opens Bluetooth from a click.
3. Ask "How hot is probe 1?" or "How has it changed in the last hour?"
4. If you allow it, ask "Make the pork shoulder 2° higher and note why", "Look up lamb neck and save a setup for it" or "Start the pork shoulder."

You can also start on the page: click **AI apps**, name the thermometer and turn it on. To add an app that signs in from another browser or device, open **Add an AI app** there, click **Get a code** and type the code on the sign-in page. If someone else will be asking, **Copy steps for someone else** gives you a message to send them, with the address and a code that lasts 10 minutes.

- AI apps can read temperatures, up to 12 hours of history, alarms, battery level, and the thermometer's name and model. They can also light up its screen, which takes up to about 15 seconds. They can't change anything else unless you turn on one of the two switches below, which are in **AI apps** under **What apps may do**. Every answer says how old the reading is.
- **Let AI apps change alarms** lets them set, turn off and snooze alarms, and start a cook from a setup. You finish the cook yourself.
- **Let AI apps read and add setups** copies your [setups](#setups-and-cooks), with their notes, to this site's server. An app can add a version, marked with its name, but can't change or delete one. The app is told when a target is below the US safe minimum. Check what it saved before you cook from it. Turning the switch off deletes the server's copy and keeps the versions you have. Recorded cooks are never copied.
- It's off until you turn it on. While it's on and the thermometer is connected, that browser sends readings to this site's server. What an app reads goes to the company behind it.
- The computer must stay awake, near the thermometer, with the page open. With the [Mac app](#on-a-mac-without-chrome), no page has to be open.
- **AI apps** lists every app and browser you allowed. **Remove** stops one at once. **Turn off** signs out every app and deletes the readings and the server's copy of your setups.
- If a browser goes quiet for two hours, apps can't read its readings any more, and they're deleted within about three days. After 180 days without use, everything is signed out.

The browser where you first turned it on is the only one that can add or remove apps. If you clear that browser's data, you can no longer turn the old setup off from it, so turn it off first.

#### Let an AI app connect the thermometer by itself

A browser needs your click to use Bluetooth, but the Mac app doesn't. Turn on **AI apps** once on the Mac app's page and add the AI app there. After that, "Look for my kitchen thermometer" works with text alone, for as long as ThermoScan is running on that Mac.

- It connects to the thermometer you chose on the Mac before. If you haven't chosen one, it tells the AI app which thermometers are in range, and connects to the one you name. It never picks for you, because the only one in range could be a neighbor's.
- It won't switch away from a thermometer that is connected, or while a cook is being recorded.
- The Mac calls the website, and nothing can connect to the Mac. The permission to change alarms is checked on the Mac too, so turning it off there works even if the website can't be reached.

### Set up sharing and AI apps on your own copy

Both run on Vercel and keep their files in a [Cloudflare R2](https://developers.cloudflare.com/r2/) bucket. Until it's set up, the rest of the page works, and these two say they aren't set up.

1. In Cloudflare, create a private R2 bucket.
2. In the bucket's **Settings**, under **Object Lifecycle Rules**, add a rule that deletes objects starting with `temp/` after 2 days. Don't apply it to the whole bucket: the file `push-key` must stay, or everyone's alerts stop, and so must the files under `home/`, or every AI app is signed out.
3. On the R2 overview page, choose **Manage** next to **API Tokens** and create a token with **Object Read and Write**, for this bucket only. Copy both keys, because the secret one is shown once.
4. In the Vercel project, add the environment variables `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY`, then deploy again.

R2's free allowance of a million writes a month covers about 750 hours of sharing with someone following, and 1,400 without. A thermometer that AI apps can read adds about 360 writes an hour while it's connected, and the Mac app about 240 an hour while it isn't, because it keeps asking whether an AI app wants something.

## On a Mac, without Chrome

Needs the Xcode command line tools. The first time, click **Connect thermometer**, allow Bluetooth, and choose your thermometer from the list. ThermoScan then keeps to that one and ignores any others nearby. macOS allows Bluetooth for a whole app rather than for one device, so that limit is this app's own code.

ThermoScan shows a thermometer in the menu bar while it runs. Its menu has Disconnect, a way to choose a different thermometer, and Quit.

```bash
./dashboard.sh         # build if needed, start, and open http://127.0.0.1:8920
./dashboard.sh stop    # release the thermometer
./dashboard.sh web     # serve the browser version locally
./read-temp.sh 5       # print five readings as JSON, once you have chosen a thermometer
./make-certificate.sh  # optional, once: stops macOS asking about Bluetooth after every rebuild
```

The thermometer accepts one connection at a time, so close the phone app and any other copy of the dashboard first. **Disconnect** releases it for the TempPro app, and nothing reconnects until you click Connect.

### Setups and cooks

Click **Setups and cooks** to keep what you cook and how: the meat, the cut, where each probe goes, the alarms, the rest and your notes. The built-in setups use US safe minimum temperatures. Pick one, and it says where to put each probe and when the thermometer will beep.

- **Change or add a setup** opens the details. **Save new version** never changes an old one. The arrows beside "Version 3 of 4" move between versions without touching the thermometer.
- **Start cook** sends the version's alarms, reads them back, and records every reading until you click **Finish cook**. A cook survives quitting the app, and ends by itself after four hours without a probe plugged in. Finishing leaves the alarms on, and offers to turn them off. If you've changed the setup, the button is **Save and start cook**, and it saves a new version first.
- **Past cooks** lists what you recorded. **Export CSV** makes a spreadsheet of any cook, with temperatures and targets in °C.

- **Compare two cooks** draws one probe from each on one chart, from when each cook started.
- **Import setups** reads a CSV with one setup in each row, and shows what it holds before saving anything. An import only adds: a setup you already have by that name gets a new version. Targets below the US safe minimum are marked.

The Mac app keeps it all in `~/Library/Application Support/ThermoScan`. The hosted version keeps it in the browser you used, and nowhere else unless you share a cook or [let AI apps read your setups](#ask-an-ai-app-about-it). Clearing the site's data deletes it, and Safari may do that by itself after seven days without a visit.

The import needs a `Meat` column. The others are optional: `Cut`, `Probe 1 in`, `Probe 1 target (F)` or `(C)`, the same two for probe 2, `Rest (min)`, `Notes` and `Source`. [web/starter.csv](web/starter.csv) is an example, with a published source for every temperature.

The hosted version also has a demo, which needs no thermometer or account and works on an iPhone: **Play the demo** runs a made-up pork shoulder at 180 times real speed. Its two versions, wrapped and unwrapped, are there to switch between and compare.

Both versions estimate when a probe will reach its target. The estimate follows the recent trend, so it can't foresee a stall. During one it says "No estimate yet". Alerts don't depend on it.

### Claude and other AI apps on this Mac

An AI app on the same Mac can read the thermometer and set its alarms through MCP, the standard way to give AI apps tools. For Claude Code, run this once in this folder, after `./dashboard.sh` has built the app:

```bash
claude mcp add --scope user thermometer -- "$PWD/ThermoScan.app/Contents/MacOS/scan" mcp
```

For the Claude desktop app, open **Settings**, **Developer**, **Edit Config**, add this with the full path to this folder, and restart Claude:

```json
{"mcpServers": {"thermometer": {"command": "/path/to/thermometer/ThermoScan.app/Contents/MacOS/scan", "args": ["mcp"]}}}
```

Then start the dashboard, connect the thermometer, and ask, for example, "How hot is probe 1?" or "Set probe 2 to ring at 74 °C."

- It can read temperatures, history, setups and cooks, set or turn off an alarm, snooze, and light up the thermometer's screen. It can't connect, disconnect or change anything else.
- Every answer says how old the latest reading is, and warns when that is over 30 seconds.
- The dashboard names the AI app on any probe whose alarm it set or turned off, until that alarm changes again.
- It works only while the dashboard is running, and nothing outside this Mac can reach it. The hosted page has [its own way in](#ask-an-ai-app-about-it) for AI apps elsewhere. What the AI app reads goes to that app's own service, as with anything else you ask it.

## Alerts on your phone, from the Mac app

Your phone can open the Mac's dashboard from anywhere and get an alert when a probe is 5 °C from its target, when it gets there, when the battery is low, and after a minute without contact.

1. Install [Tailscale](https://tailscale.com/download) on the Mac and the phone, and sign in to both with the same account.
2. Run `./dashboard.sh phone`. The first time, Tailscale may give you a link to turn on HTTPS.
3. Open the address it prints on your phone. On an iPhone, tap Share, then **Add to Home Screen**, and open it from there.
4. Tap **Get alerts here**. A test alert should arrive.

The address works only on your private Tailscale network and only for your login. Alerts go through Apple's or Google's push service, encrypted so that only your phone can read them. The Mac must be on and online. It won't fall asleep by itself while an alarm is set or a cook is being recorded, but closing a laptop's lid still puts it to sleep. `./dashboard.sh phone off` undoes the setup.

## Tests

`./build.sh` and the hosted build check the Bluetooth promises, and fail if one is broken: the browser's chooser opens only from a click, it asks only for thermometers, only nine known commands are sent, a second thermometer is ignored, and Disconnect stays disconnected. They also check the estimate and the CSV, on a made-up cook with a stall, and that an import only adds. The hosted build also runs one shared cook through the sharing service, with a fake clock and a fake push service.

`./build.sh` also runs the Mac app against a fake thermometer and a fake clock. That covers every connection state, the alert rules, and a 12-hour cook with dropouts that is recorded across a restart and has an alarm set by an AI app, in under a second.

To run them alone:

```bash
node check_page.mjs                               # the page, against a stand-in thermometer
node check_share.mjs                              # the sharing service
node check_mcp.mjs                                # homes, sign-in, and what AI apps can do over the internet
ThermoScan.app/Contents/MacOS/scan check          # the Mac app, as last built
```

These run against a real thermometer through the Mac app, and restore its settings afterwards. The alarm beeps briefly.

```bash
./test_device.py
./test_device.py --range    # range alarms; you warm probe 1 in your hand
```

They are the only tests of the Mac's real Bluetooth. Nothing tests the browser's own Bluetooth connection to a real thermometer.

## How it works

`thermo.swift` is the Mac app and documents the protocol. `alerts.swift` decides when to alert, `cooks.swift` records cooks and stores setups, `mcp.swift` answers AI apps through the running dashboard, `push.swift` sends alerts to your phone, `check.swift` holds the fakes and checks, and `main.swift` starts it all. `dashboard.html` is the whole page, including its own copy of the protocol for Web Bluetooth.

`share.mjs` is the sharing service: who may do what, and when to alert. `api/share.mjs` runs it on Vercel with R2, and `web.mjs` runs it on your computer for `./dashboard.sh web`. `web/` holds what a phone needs for alerts, and the starter file of setups.

`home.swift` sends the Mac app's readings to a home and does what its AI apps ask. `home.mjs` keeps homes: which browsers send readings, which AI apps may read them, and the shared setups. `setups.mjs` says what a setup may hold, with the server's copy of the built-in ones. `mcp.mjs` signs AI apps in and answers them at `/api/mcp`. Each request looks the app up in its home, so removing one works at once. `api/home.mjs` and `api/mcp.mjs` run these on Vercel, `r2.mjs` stores the files for everything in `api/`, and `web.mjs` runs it all on your computer, with the files in memory.

Two things that are easy to get wrong:

- The TP920's two probes are channels 2 and 4 of six, for readings and for alarms. Alarms set on channel 1 are stored but don't ring.
- A target alarm rings as soon as the temperature is at or above the target. A range alarm rings only when the temperature moves out of the range.

The protocol was worked out by others: [petrkr/thermopro-tp902](https://github.com/petrkr/thermopro-tp902), [kwood1992/thermopro-tp25-ble](https://github.com/kwood1992/thermopro-tp25-ble), [Marty's Blog](https://martys-blog.pages.dev/posts/thermopro-3-raw-data) and [these TP920 notes](https://pastebin.com/WFvrtAaJ). This project isn't affiliated with ThermoPro.
