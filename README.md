# Thermometer

A dashboard for the ThermoPro TP920 Bluetooth meat thermometer: live temperatures, a history chart, target and range alarms, units, beeper, backlight and snooze.

## In the browser

Open <https://thermometer.jtwaugh.com> in Chrome or Edge on a computer or Android phone, click **Connect thermometer** and pick the TP920. The page talks to the thermometer directly over Web Bluetooth. Readings stay in the browser. Safari, Firefox and iPhone browsers don't support Web Bluetooth. Brave turns it off by default: enable `brave://flags/#brave-web-bluetooth-api` and relaunch.

## On a Mac, without Chrome

Needs the Xcode command line tools. macOS asks to allow Bluetooth the first time and after each rebuild.

```bash
./dashboard.sh         # build if needed, start, and open http://127.0.0.1:8920
./dashboard.sh stop    # release the thermometer
./dashboard.sh web     # serve the browser version locally
./read-temp.sh 5       # print five readings as JSON
```

The thermometer accepts one connection at a time, so close the phone app and any other copy of the dashboard first.

## Tests

These run against a real thermometer through the Mac app, and restore its settings afterwards. The alarm beeps briefly.

```bash
./test_device.py
./test_device.py --range    # range alarms; you warm probe 1 in your hand
```

They don't cover the browser's own Bluetooth connection.

## How it works

`thermo.swift` is the Mac app and documents the protocol. `dashboard.html` is the whole page, including its own copy of the protocol for Web Bluetooth.

Two things that are easy to get wrong:

- The TP920's two probes are channels 2 and 4 of six, for readings and for alarms. Alarms set on channel 1 are stored but don't ring.
- A target alarm rings as soon as the temperature is at or above the target. A range alarm rings only when the temperature moves out of the range.

The protocol was worked out by others: [petrkr/thermopro-tp902](https://github.com/petrkr/thermopro-tp902), [kwood1992/thermopro-tp25-ble](https://github.com/kwood1992/thermopro-tp25-ble), [Marty's Blog](https://martys-blog.pages.dev/posts/thermopro-3-raw-data) and [these TP920 notes](https://pastebin.com/WFvrtAaJ). This project isn't affiliated with ThermoPro.
