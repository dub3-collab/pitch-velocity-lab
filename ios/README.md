# PitchLab for iPhone

Live 240 fps pitch tracking. Point the phone at the bullpen from the side, calibrate once, and it shows
release velocity, extension, perceived velocity and release height a moment after each catch. It can also
say the velocity out loud. Nothing is uploaded; all processing runs on the phone.

## Install on your iPhone (about 10 minutes, free)

You need a Mac with Xcode 15 or later (free from the Mac App Store) and an iPhone on iOS 17 or later.

1. Download this repository (green **Code** button → **Download ZIP**) and unzip it.
2. Double-click `ios/PitchLab.swiftpm`. It opens in Xcode.
3. In Xcode, click **PitchLab** at the top of the left sidebar, then the **Signing & Capabilities** tab.
   Under **Team**, choose **Add an Account…** and sign in with your Apple ID, then pick your name
   ("Personal Team"). If Xcode says the bundle identifier is taken, change `com.pitchlab.velocity`
   to something unique, like `com.yourname.pitchlab`.
4. Plug in your iPhone with a cable. On the phone, tap **Trust**. Turn on Developer Mode if asked
   (Settings → Privacy & Security → Developer Mode, then restart).
5. At the top of Xcode, pick your iPhone as the run destination and press the ▶ Run button.
6. The first time, iPhone blocks the app: go to Settings → General → VPN & Device Management,
   tap your Apple ID and tap **Trust**. Open PitchLab again and allow the camera.

With a free Apple ID the app works for 7 days, then you run it from Xcode again (step 5).
A paid Apple Developer account ($99/year) extends that to a year and allows TestFlight for teammates.

## Using it

- Tripod, phone sideways (charging port on the right), perpendicular to the rubber-to-plate line, far
  enough back that the rubber and the plate are both in view. Zoom in Settings if needed, before calibrating.
- Pick the setup (Bullpen, Catch, Net/wall). In the bullpen press **Find** (or turn on automatic finding in Settings) to locate
  the rubber and plate. For catch play or a net, set the distance with the stepper and tap the thrower's spot and the target.
- **Behind** (run and ride): put the phone behind the mound, up high and a little to one side, tap **Set up** and drag to both
  front corners of the rubber, then both front corners of the plate. Pick Right- or Left-handed. Each pitch then shows run,
  ride, release side and height, and where it crossed the plate, and the phone says the velocity, run and ride.
- Pick the pitch type in the side panel; it is saved with each pitch and can be changed in the Log.
- To place the marks by hand, tap **Tap**, drag the crosshair to the front edge of the rubber, lift, then to the back point of home plate.
  Gold ticks then mark every 10 ft; check that they look right. The calibration is kept until you change zoom.
- Pitch. After each catch the numbers appear, the screen flashes and the phone says the velocity.
- **Log** shows a session summary (per pitcher and pitch type: count, top and average velocity, IVB, extension) and every pitch. Type in the Trackman or Rapsodo numbers to see how far off the app is, apply the
  suggested correction, and export a CSV.
- The status bar shows the frame rate actually arriving. If it shows well under 240 (orange), the phone is too hot
  or in Low Power Mode.
- Fast shutter (Settings) keeps the ball sharp but needs good light. Turn it off indoors if the picture is too dark.

## What's in here

- `PitchCore.swift`: detection and physics, plain Swift. The same algorithm as the web app.
- `CameraController.swift`: 240 fps capture, fast shutter, zoom.
- `ContentView.swift`, `LogViews.swift`, `Store.swift`: screens and saved data.
- `BehindCore.swift`: the behind-the-mound (run and ride) detector and math.
- `../detector-tests/behind/main.swift`: runs the behind-the-mound detector on raw NV12 video.
- `../detector-tests/main.swift`: runs the detector on raw NV12 video files, used to test it off the phone:
  `swiftc -O PitchLab.swiftpm/PitchCore.swift PitchLab.swiftpm/BehindCore.swift detector-tests/main.swift -o harness` then
  `./harness clip.nv12 1920 1080 240 rubberX rubberY plateX plateY` (make the file with
  `ffmpeg -i clip.mp4 -f rawvideo -pix_fmt nv12 clip.nv12`).
