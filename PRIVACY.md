# Lifey privacy policy

Last updated: 2 December 2026

Lifey does not collect any data.

## What the app stores

Lifey saves your life totals, commander damage, counters and table setup on your own device using the system's standard storage (`UserDefaults`). That data never leaves the device. Deleting the app deletes it.

## Rules questions and voice

Rules questions you type or speak are answered on your device by Apple's on-device model. Spoken questions are turned into text with on-device speech recognition; the audio is not recorded, stored or sent anywhere. Lifey asks for microphone and speech recognition permission only when you first tap the microphone.

## What the app sends

Nothing about you. The only network requests Lifey makes are when you tap "Check for updates" under Rules data: it then downloads the public Comprehensive Rules from Wizards of the Coast (magic.wizards.com) and card data from Scryfall (scryfall.com). Those requests carry no information about you or your games. There is no account, no sign-in, no analytics, no advertising and no third-party SDKs of any sort.

## What we can see

Nothing about you or your games. We have no server and receive no reports from the app.

Apple may give us anonymous, aggregated figures such as download counts and crash reports through App Store Connect, under Apple's own terms and only if you have agreed to share analytics with Apple. Those figures are not tied to a person and we cannot use them to identify anyone.

## Children

Lifey is suitable for all ages and collects nothing from anybody, children included.

## Checking this for yourself

The full source code is public at https://github.com/Sausagerolls/lifey. The only networking code is the rules data download in `Lifey/Rules/Data/DataUpdater.swift`.

## Contact

Open an issue at https://github.com/Sausagerolls/lifey/issues
