# overshoot

An iPhone camera app that takes the photos and movies of old digital cameras:

- compacts: Fujifilm FinePix F30, Canon Digital IXUS 70 and PowerShot G9 and A3400 IS, Nikon Coolpix L11, Sony Cyber-shot W80, and "Washed-out Coolpix", a look that no real camera has
- phones: Sony Ericsson K800i, Nokia N95, iPhone 3GS and 4, Samsung Galaxy S and S II
- large sensors: Nikon D40, Leica M9

It follows how each camera exposes, zooms, renders colour, smears detail and compresses its files, measured on real photos.

## Build

Run every command inside the devshell (`nix develop -c <command>`).

```sh
zig build lint                                       # zig fmt check and TigerStyle lint
zig build test                                       # core unit tests
zig build compare                                    # the viewfinder's shader against the core, on this Mac's GPU
zig build xcframework                                # zig-out/OvershootCore.xcframework
zig build --release=safe                             # zig-out/bin/overshoot-cli
zig build app -Dapp-destination=simulator -Dapp-sign=false
zig build app                                        # signed device build
```

Signed builds use automatic signing. Pass an App Store Connect API key so Xcode can create the provisioning profiles itself:

```sh
zig build app -Dasc-key-path=<AuthKey.p8> -Dasc-key-id=<key ID> -Dasc-issuer-id=<issuer ID>
zig build testflight -Dbuild-number=$(date +%Y%m%d%H%M) -Dasc-key-path=… -Dasc-key-id=… -Dasc-issuer-id=…
```

`testflight` archives to `zig-out/Overshoot.xcarchive` and uploads the build to App Store Connect (add `-Dtestflight-upload=false` to only export `zig-out/testflight/Overshoot.ipa`). The archive and export sign manually with a keychain Apple Distribution identity and the "Overshoot App Store CI" provisioning profile, which must be installed in `~/Library/Developer/Xcode/UserData/Provisioning Profiles`. The build number must grow with every upload.

## Continuous integration

On the `xcode-27` runner, `.github/workflows/build.yml` lints, tests, compares the viewfinder with the core and builds the app unsigned for every pull request. `.github/workflows/testflight.yml` lints, tests and uploads a TestFlight build numbered with the UTC time for every push to `main`. Repository secrets:

| Secret | Content |
|---|---|
| `DIST_P12_BASE64`, `DIST_P12_PASSWORD` | Base64 of the CI Apple Distribution identity (`.p12`) and its password |
| `PROFILE_BASE64` | Base64 of the "Overshoot App Store CI" provisioning profile |
| `ASC_KEY_P8_BASE64`, `ASC_KEY_ID`, `ASC_ISSUER_ID` | Base64 of the App Store Connect API key (`.p8`), its key ID and issuer ID |

## Tuning

`overshoot-cli render --camera <camera> --input <image> --output <jpg>` renders a photo through the core pipeline (run `overshoot-cli` without arguments for the cameras); `overshoot-cli stats <image>...` prints the tone, noise, grain and sharpness used for calibration.

To tune against the app's real RAW-derived input, launch a development build with `xcrun devicectl device process launch --device <udid> co.aidanpinard.overshoot -- -dumpcapture` and take photos. Each capture writes `capture-<time>.f16` (linear RGBA f16 staging input), `.args` (the matching render arguments), `.jpg`, `-live.png` (the camera's live frame) and `-preview.png` (the viewfinder picture made from it) to the app's Documents. Pull them with `xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier co.aidanpinard.overshoot --source Documents/<file> --destination <file>`, then reproduce the photo with `overshoot-cli render --input-f16 capture-<time>.f16 $(cat capture-<time>.args) --output out.jpg`.

To add a camera, add its `Camera` case at the end, its `Profile` and its line in `all` in `src/profiles.zig`; the app and the CLI pick it up from there.

The viewfinder and movies are drawn by `app/Overshoot/Viewfinder.msl`, which repeats the core's passes on the GPU. Change both together: the app compiles the shader when it starts, and only `zig build compare` notices before that when the two disagree.

Zig code follows [`docs/TIGER_STYLE.md`](docs/TIGER_STYLE.md).

## License

`docs/TIGER_STYLE.md` is under the Apache License 2.0; see [`docs/TIGER_STYLE.LICENSE`](docs/TIGER_STYLE.LICENSE).
