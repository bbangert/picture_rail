---
title: Messages
description: What the frame's messages mean, and what to do about each.
---

The frame says in a few words what it is waiting for. Here is what each
message means.

## Instead of a photo

Shown at the bottom left when the frame has no photo to show.

| The frame says | What it means, and what to do |
| --- | --- |
| Tap to set up Wi-Fi | The frame is on no network and has no photos set up. Tap, and [join your Wi-Fi](/picture_rail/settings/wifi/). |
| Tap to set up photos | The frame is connected but has nowhere to get photos. Tap, and [set up a source](/picture_rail/photos/sources/). |
| Loading photos | The frame is fetching its first photos. Wait a moment. |
| No photos to show | The source works but has no photos. Add photos to the album, or choose another. |
| Immich offline, iCloud offline, Lightroom offline, Photos offline | The frame can't reach where the photos come from. Check the frame's Wi-Fi. For Immich, check that your server is running. |
| Immich API key rejected | Immich no longer accepts the key. [Make a new key](/picture_rail/photos/immich/). |
| No albums found | No album is chosen for Immich, or the ones you chose are gone. [Choose albums again](/picture_rail/photos/immich/#3-choose-your-albums). |
| The iCloud album link doesn't open | No iCloud album could be opened. [Check each link](/picture_rail/photos/icloud/). |
| The Lightroom album link doesn't open | No Lightroom album could be opened. [Check each link](/picture_rail/photos/lightroom/). |
| Every iCloud album is off, Every Lightroom album is off | Each album's own switch is off. Turn at least one on. |
| No photos yet. Open Setup to add some from your phone | Uploads is on and has no photos. [Send some](/picture_rail/photos/uploads/). |
| picture_rail.json has errors | The frame's saved settings were changed by hand and something in them is wrong. The frame carries on with the last settings that worked. Ask the person who set the frame up. |

With more than one source turned on, the frame shows one of these only
when it has no photos at all.

## In the panel

| The frame says | What it means, and what to do |
| --- | --- |
| Can't reach Home Assistant | The connection is down. See [Home Assistant](/picture_rail/settings/home-assistant/#if-something-goes-wrong). |
| Home Assistant refused the token | The access token is no longer accepted. Make a new token and enter it. |
| Home Assistant isn't set up | Nothing has been entered yet. [Set it up](/picture_rail/settings/home-assistant/), or ignore it if you don't use Home Assistant. |
| Loading | The frame is connected and fetching your home. Wait a moment. |
| Not in Home Assistant any more | The device or area you were looking at was removed. Tap BACK. |
| No areas | Home Assistant has no areas. Make areas in Home Assistant and put devices in them. |
| Nothing here | This area has nothing the frame can show. |
| No media players | Home Assistant has no media players. |
| All organised | Every device is in an area, so none are left over. |
| No energy dashboard in Home Assistant | The Energy page has nothing to draw. Set up the energy dashboard in Home Assistant. |

The bottom of the panel also says how the connection stands. See
[When the frame turns red](/picture_rail/using/panel/#when-the-frame-turns-red).

## In Setup

| The frame says | What it means, and what to do |
| --- | --- |
| Saved | Your changes are kept. |
| Connection works | TEST reached the source. Tap SAVE to keep the settings. |
| not saved | A switch you flipped couldn't be kept. Flip it again, or tap SAVE. |
| It was changed elsewhere | The setting was changed from another device meanwhile. Tap DISCARD to see it as it is now. |
| That was changed elsewhere, and is shown here as it is now | The switch you pressed was changed or removed from another device meanwhile. The page shows it as it is now. |
| Check the fields marked | Something is missing or wrong. Read the note beside each marked setting. |
| is required | A setting that can't be empty is empty. Fill it in. |
| must be entered again for a new server | You changed an address, so its key or token isn't reused. Enter the key or token again. |
| Nothing to choose from | There are no albums to list. Make an album first. |
| The albums were changed elsewhere. DISCARD shows them as they are now | Someone changed the albums from a phone or computer while you were editing. Tap DISCARD and make your change again. |
| Couldn't save that: they're paired again after a restart | FORGET DEVICES worked for now but couldn't be kept: after the frame restarts, the same devices are paired again. Tap FORGET DEVICES again. |

Messages about joining a network are on the
[Wi-Fi](/picture_rail/settings/wifi/#if-joining-fails) page.

## On your phone or computer

| The page says | What it means, and what to do |
| --- | --- |
| That code isn't right | The code doesn't match the one on the frame. Read the code from the frame again. It changes after five wrong tries. |
| Too many wrong codes | Pairing is paused. Wait, or tap FORGET DEVICES on the frame and use the code it shows then. |
| Pair first | This browser isn't paired, or its 12 hours are over. [Pair it](/picture_rail/settings/phone-or-computer/). |
| Wrong address | The page was opened by a name the frame doesn't answer to. Use the address the frame shows. |
| This page was open too long, or came from somewhere else | The page went stale. Go back and try again. |
| The albums changed meanwhile | Someone else changed the albums. Go back and try again. |
| The album is still there: it's the only one | A source needs at least one album. Turn the source off instead. |
| Paste the key again before saving | A typed key isn't kept until it is saved. Paste it again, then save. |
| Save the connection first, then choose here | Immich albums are listed from the saved address and key. Save, then choose the albums. |

Messages about sending photos are on the
[Photos from your phone or computer](/picture_rail/photos/uploads/#if-something-goes-wrong)
page.
