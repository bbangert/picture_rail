---
title: Troubleshooting
description: Find what is wrong by what you see, and the page that fixes it.
---

Find what you see below. If the frame is showing a message, look it up
under [Messages](/picture_rail/help/messages/) first.

## Photos

### No photos at all

The bottom left of the screen says why. Look the words up under
[Messages](/picture_rail/help/messages/#instead-of-a-photo).

### The same photos keep coming back

The frame picks photos at random from the albums you chose.

- With a small album, repeats are soon.
- Check that the albums you expect are chosen and switched on, under
  [Where photos come from](/picture_rail/photos/sources/).
- A source that is turned off, or an album that is turned off, shows
  nothing.

### New photos don't appear

- iCloud and Lightroom albums are read again about every ten minutes.
- A photo you edited in Lightroom can take a day.
- Turning the frame the other way and back makes it look straight away.

### Photos have black bars

A photo that isn't the shape of the screen leaves bars beside it. Choose
what the frame does about it under
[Photos that leave black bars](/picture_rail/settings/slideshow/#photos-that-leave-black-bars).

### Some photos never show

- With [**Only photos that fit**](/picture_rail/settings/slideshow/#only-photos-that-fit)
  turned on, photos of the other shape are skipped. Turn the frame the
  other way to see them.
- Videos are left out.

### A tap doesn't do what I expect

- In portrait, every tap opens the panel. See
  [Tapping the photos](/picture_rail/using/photo-taps/).
- While a photo is held, a tap only lets it go.
- After dark, the first touch only lights the screen.

## Screen

### The screen is dark

- Touch it. If it lights for a minute,
  [display hours](/picture_rail/settings/screen/#display-hours) are
  turned on and it is outside them.
- If the hours are wrong, check the **Time zone**.
- If nothing happens, check that the frame has power.

### The screen is too dim or too bright

Change [**Brightness**](/picture_rail/settings/screen/#brightness). On the
10-inch frame, **Dim with the room** lowers it in a dark room. Turn it off
to keep one brightness.

### The picture is the wrong way up

Stand the frame the way you want it and wait a second. Laying it flat
doesn't turn the picture. See
[Landscape and portrait](/picture_rail/using/turning-the-frame/).

## Panel

### The frame is red

It isn't connected to Home Assistant. The bottom of the panel says why. See
[Home Assistant](/picture_rail/settings/home-assistant/#if-something-goes-wrong).

### Buttons are grey

Grey buttons can't be used at the moment: the device is switched off at
the wall, out of reach, or Home Assistant can't be reached.

### The panel closes too soon

Make [**Panel hides after**](/picture_rail/settings/panel/#panel-hides-after)
longer.

### Tapping opens the controls instead of switching

Make [**Long press**](/picture_rail/settings/panel/#long-press) longer.

## Connections

### The frame won't join Wi-Fi

See [If joining fails](/picture_rail/settings/wifi/#if-joining-fails).
The frame goes back to its old network when a new one doesn't work.

### My phone or computer won't pair

See [If the code is refused](/picture_rail/settings/phone-or-computer/#if-the-code-is-refused)
and [If the page doesn't open](/picture_rail/settings/phone-or-computer/#if-the-page-doesnt-open).

### The frame seems out of date

See [Updates](/picture_rail/help/updates/#if-the-frame-seems-out-of-date).

## When nothing else helps

Restart the frame: unplug it, wait a few seconds and plug it in again.
Your settings and the photos you sent to the frame are kept. Photos from
Immich, iCloud and Lightroom are fetched again after the restart, so
their service has to be reachable.
