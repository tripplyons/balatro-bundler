# Modded Balatro on your phone

Play Balatro with your mods on Android, iPhone, or iPad, with touch controls
and no internet connection. This tool takes the modded game from your Mac and
packs it into a file your phone can run.

![Modded Balatro at phone size, with jokers from the Paperback mod](docs/images/modded-run.png)

## What you need

- A Mac with Balatro from Steam
- [Lovely](https://github.com/ethangreen-dev/lovely-injector) and
  [Steamodded](https://github.com/Steamodded/smods), plus any mods you want
- Python 3.11 or newer, and git
- [uv](https://docs.astral.sh/uv/), only for the Kiwix version

Start the modded game on your Mac once before you build, and again whenever
you add, remove, or update a mod. The build copies the mods from that last start.

## Pick your version

| Phone | Version | You need |
| --- | --- | --- |
| Android | [LÖVE file](#android) | The free LÖVE app |
| iPhone or iPad | [Kiwix file](#iphone-and-ipad-kiwix) | The free Kiwix app |
| iPhone or iPad | [Web app](#iphone-and-ipad-web-app) | Your own HTTPS server |

Run the commands below in this project's folder.

### Android

1. Build the game:

   ```sh
   python3 build_love.py
   ```

2. Install LÖVE 11.5 for Android on your phone.
3. Copy `dist/Balatro-modded.love` to the phone and open it with LÖVE.

### iPhone and iPad: Kiwix

Kiwix is an offline reader app that can also run the game.

1. Build the game:

   ```sh
   python3 build_all.py
   ```

2. Install Kiwix from the App Store.
3. Send `dist/Balatro-modded.zim` to the phone with AirDrop or the Files app,
   then open it in Kiwix.

To hide Kiwix's bars, swipe up on the strip above the game or tap the full
screen button.

### iPhone and iPad: web app

This version gets its own home screen icon.

1. Build the game:

   ```sh
   python3 build_love.py
   python3 web/build_pwa.py
   ```

2. Upload the `dist/web` folder to an HTTPS server you control. Keep the
   address private, because the folder contains the game.
3. Open the address in Safari and wait for the game to download and start.
4. Tap Share, then Add to Home Screen.
5. Open the game from its new icon once while online. After that it works offline.

To update, build again and upload the new `dist/web`. Your saves stay.

## Controls

- **Tap** a card to select it.
- **Hold** a card to read it.
- **Drag** a card to move it, or drop it on an area to buy, sell, or use it.

![Dragging a tarot card shows the Sell and Use areas](docs/images/drag-areas.png)

The drag areas come from the
[Sticky Fingers](https://github.com/eramdam/sticky-fingers) mod, which the
first build downloads for you.

## Good to know

- Change mods on your Mac, then build again. Do not turn mods on or off in the
  game's Mods menu on the phone.
- Saves on the phone are separate from your Mac's saves.
- Mods cannot update themselves or use the internet on the phone.
- On iPhone and iPad, sound starts after your first tap, and a seed gives a
  different run than on the Mac.
- The automated tests run on a Mac, not on real phones.
- The files you build contain Balatro and your mods. Keep them to yourself.

## If the build stops

If it says the Lovely dump is missing or older than a mod, start the modded
game once and build again. Or let the build start the game for you:

```sh
python3 build_love.py --refresh-dump
```

`build_all.py` takes the same option.

## More

- [How it works, build options, and limits](docs/how-it-works.md)
- [Running the tests](docs/testing.md)
