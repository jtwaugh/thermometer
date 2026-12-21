# Spec

What we are building, in order, and the Bluetooth rules every step must keep. The IDs, such as B9, are for use in commits and pull requests.

## Bluetooth rules

The app touches one thermometer, only after you ask, and always shows what it is doing.

The two ways to connect don't give the same guarantee, and the app should say so. In the browser version, the browser itself limits the page to the one device you pick. On a Mac, macOS allows or blocks Bluetooth for the whole app, so limiting it to one thermometer is the job of our code.

| ID | Rule | Today |
| --- | --- | --- |
| B1 | **Ask only on a click.** The Bluetooth chooser never opens when the page loads. | Done |
| B2 | **Explain first.** The panel below appears before the browser's own prompt. | Step 1 |
| B3 | **Keep the filter narrow.** Ask only for the thermometer's own service. Never use `acceptAllDevices` or request extra services. | Done |
| B4 | **Always show status.** A permanent label reads "Bluetooth: this thermometer only", "Bluetooth: off" or "Bluetooth: through your Mac". | Step 1 |
| B5 | **Limit the commands.** The app can send only nine: hello, backlight, units, beeper, set alarm, read alarm, status, snooze and firmware version. Code refuses anything else, including requests that arrive through MCP. | Step 1 |
| B7 | **Make stopping easy.** Disconnect releases the thermometer for other apps and turns off automatic reconnection until you connect again. | Step 1 |
| B9 | **Pin the Mac app to one thermometer.** It shows what it found, lets you choose, and then ignores all others. Today it connects to the first match, which could be a neighbour's. | Step 1 |
| B10 | **Show the Mac app in the menu bar.** The icon shows Bluetooth use and offers Disconnect and Quit. | Step 1 |
| B11 | **Say it in the macOS prompt.** "Connects only to the ThermoPro thermometer you choose. It does not connect to any other device." | Step 1 |
| B12 | **Sign the Mac app consistently.** With the current temporary signature, macOS asks again after every rebuild, which teaches people to click through the prompt. | Step 1 |
| B13 | **Keep the page locked down.** The hosted page's headers block outside scripts and stop embedded pages from using Bluetooth. | Done |
| B14 | **Test the promises.** Automated checks fail the build if the filter widens, a new command appears or the chooser opens without a click. | Step 1 |

The panel for B2:

> **Connect to your thermometer**
>
> This page can:
> - Read the two probe temperatures and the battery level
> - Change alarms, units, beeper and backlight
>
> This page cannot:
> - See or connect to your headphones, keyboard, phone or any other device
> - Connect to a thermometer you haven't picked
>
> Next, your browser will show a list. Only compatible thermometers appear in it.
>
> **Choose thermometer** · Not now

## Where each rule lives

Each rule is written once, in the part that can always enforce it. Everything else shows or stores the result.

| Rule | Written in | Because |
| --- | --- | --- |
| Connection states: off, choosing, connecting, connected, lost, blocked | Each connection's own code: the Mac app, or the page for the browser's Bluetooth | Everything else goes by the name. Messages are only for people to read, and nothing is decided from one. |
| Alerts | The Mac app, `alerts.swift` | They must work with the page closed. |
| Who may open the Mac's page | The Mac app, `allowed` in `thermo.swift` | Tailscale says who is asking. The app decides. |
| Cook recording | The Mac app | It must work with the page closed. |
| Setup versions | The page | It is the same page in both places. The Mac app and the browser only store what it gives them. |
| Finish-time estimate and CSV export | The page | They must also work in the browser version, without the Mac app. |

Alerts are a pure function: the state so far, one event and the time go in, and the new state and any alerts come out. Cook recording follows the same pattern, so a whole cook can be tested without a thermometer.

The one exception is the thermometer's own protocol, with its limits on what can be sent. The Mac app and the page each have a copy, because each talks to the thermometer directly.

`check.swift` runs the Mac app with a fake thermometer and a fake clock. It exists to make development faster, so keep it small: extend a run that is already there, and add a check only for a rule those runs can't reach.

## Build steps

Each step is useful alone. Nothing joins the build without its own step or a change to a "Done when".

### 1. The right thermometer

Build the Bluetooth rules marked "Step 1" above.

**Done when** the Mac app ignores a second thermometer, and Disconnect frees yours for the phone app.

### 2. Phone alerts

The Mac keeps the Bluetooth connection, and your phone opens the Mac's page over a private network.

- The Mac app still listens only on the Mac itself. It accepts one extra address, and only the owner's login.
- Alerts cover reaching the target, an early warning 5 °C before it, battery at 20% or less, and a minute without contact. Each event sends one alert. The rules are in `alerts.swift`, and `push.swift` sends them.
- The Mac stays awake while an alarm is set, until half an hour after the last reading.

This comes early because it is the least certain part. Test first whether web notifications work from a page on a private network.

**Done when** a locked phone on mobile data gets the target, early-warning and lost-contact alerts.

### 3. Phone screen

- A simple page shows both probes, one above the other, with alarms and snooze.
- It always shows the age of the reading. After 30 seconds without one, the numbers turn grey and the page says why.

**Done when** you can read both probes and change an alarm from a phone away from home.

### 4. Cooks and setups

- A setup holds the meat, cut, probe roles, alarms, rest time and notes.
- Versions never change. Saving makes a new one, and one pair of arrows, such as ‹ 3/4 ›, switches the whole setup.
- Browsing versions never changes the thermometer. Start cook sends the alarms and reads them back before showing "Set".
- Each cook is saved to disk as it happens and linked to the version it used. The Mac app records it, by a pure function like the one for alerts.
- The page makes the versions. The Mac app and the browser only store them.
- Built-in setups use US safe minimum temperatures.
- Each probe with a target shows an estimated finish time, as a range. It is a pure function of the readings and the target. When the temperature stalls or there are too few readings, it says "No estimate yet" instead of guessing. Alerts never depend on it.
- Any cook can be exported as a CSV: one row per reading, with the time, both probe temperatures in °C and their targets. The file is made on the device and is not uploaded.

**Done when** you can cook from version 2 of a setup, quit the Mac app, reopen it and find both the version and the cook. The cook exports to a CSV that opens in a spreadsheet, and a recorded cook with a stall gives an estimate before the stall and none during it.

### 5. Public demo

- The hosted page needs no account. It can replay a sample cook, always labelled "Demo", in any browser.
- Setups and cooks can be saved in the browser and stay there.
- Two saved cooks can be compared on one chart.
- Setups can be imported from a CSV, with a preview first. An import never overwrites anything, and targets below the safe minimum are marked.
- A small starter file gives a published source for every temperature.

**Done when**, without an account, someone can play the sample cook, switch versions and compare two cooks on an iPhone, and can import the starter file in Chrome and still have its setups after a reload.

### 6. MCP on the Mac

- There are five tools: read temperatures, read history, read setups and cooks, set alarm, and snooze.
- The server uses the Mac app's existing calls, never opens its own Bluetooth connection, and works only for programs on the Mac.
- Every answer includes the age of the reading. The dashboard shows any alarm that an AI app set.

**Done when** Claude on the Mac reads both probes and sets an alarm, and the dashboard shows the change.

### 7. MCP from anywhere

- One public address serves MCP only, never the dashboard. It requires a sign-in and is off until you turn it on.
- It is read-only. Changing alarms from outside the Mac is a second switch, also off by default.

**Done when** an AI app on a phone reads the temperatures but can't change an alarm, and a request without sign-in is refused.

## Later: a light cloud

We expect to add a small cloud service, first for account security: sign-in, and seeing and revoking the devices and AI apps that have access. It is not a build step yet. Until it is, the steps above should leave room for it:

- Keep the check of who is asking separate from what they may do, so another sign-in can replace Tailscale's.
- Give setups, versions and cooks IDs that stay unique across devices, so they can be synced later without renaming.
- Bluetooth, alarms, alerts and recording keep working on the Mac when the cloud can't be reached.
- The hosted demo still needs no account, and no cook leaves the device unless its owner turns that on.
