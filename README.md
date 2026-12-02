<p align="center">
  <img src="Curador/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" alt="Curador icon">
</p>

# Curador

A native macOS app that helps you curate your Apple Photos library: it groups photos into moments, scores them, picks the best set for an album, and improves the ones you choose.

Curador works on the library you already have in the Photos app. It does not copy or move your photos.

## What it does

- **Moments.** Groups photos by time and place into events and trips, and suggests an album for each one. Moments can be merged by hand and given a title.
- **People.** Filters photos by person, using either Curador's own face recognition or the people you already named in Photos.
- **Scores.** Rates every photo from 0 to 10 on aesthetics, framing, sharpness and faces, all computed on the Mac.
- **Selection.** Suggests the best set of photos for a moment: no repeated scenes, the people covered, the whole event represented. The selection can focus on specific people.
- **Scenes.** Groups near-identical shots taken in a row and highlights the best of each group.
- **Enhance.** Auto light and color, straighten, crop, ten manual adjustments, ready-made styles and a fill light for backlit photos. Works from the camera RAW when the photo has one. Edits are saved to Photos as reversible edits.
- **Albums.** Creates an album in Photos from the photos you select.
- **Claude (optional).** With your own Anthropic API key, Claude can critique a photo, suggest adjustments, curate a moment as a set and suggest titles.

The interface is available in English and Brazilian Portuguese and follows the system language.

## Privacy

- Scoring, face recognition, scenes and local selection run entirely on the Mac.
- Nothing is sent anywhere unless you use a Claude feature. Those send downsized copies of the photos involved to the Anthropic API, along with the place, date and the names you gave to people. By default the app asks before each send.
- The API key is stored in the macOS Keychain.
- Analysis can download photos that are only in iCloud so they can be scored. This can be turned off in Settings.

## Requirements

- macOS 15 or later
- Xcode 16 or later, to build
- An Anthropic API key, only for the Claude features

## Building

1. Open `Curador.xcodeproj` in Xcode.
2. In the target's *Signing & Capabilities*, choose your own development team. The project is set to a specific team with manual signing, which will not work on another account.
3. Build and run. On first launch, allow access to the Photos library.

Signing with a stable identity matters: with ad-hoc signing, macOS asks for Photos access again after every build.

## Notes and limits

- **People from Photos** reads the Photos library's internal database, read-only. This is not an official Apple interface and may stop working in a future macOS version. Curador's own recognition does not depend on it.
- **Saving an edit** replaces the photo in your library with the edited version. Photos keeps the original, and the edit can be undone from Curador or from Photos.
- **Claude usage** is billed to your own Anthropic account.

## Third-party components

Face recognition uses the SFace model from the [OpenCV Zoo](https://github.com/opencv/opencv_zoo), under the Apache License 2.0, converted to Core ML. See [`Models/sface`](Models/sface) for the license, the upstream README and the conversion script.

## License

MIT. See [LICENSE](LICENSE). The SFace model keeps its own license, noted above.
