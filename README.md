# Pitch velocity lab

Measures pitch velocity, extension, release height and perceived velocity from video of a pitcher, filmed from the side.

- `index.html`: the web app. Load slo-mo clips, record through the phone camera, or use Live camera mode. Everything runs in the browser; video never leaves the phone.
- `ios/`: the iPhone app (240 fps live detection), added separately.

## Setups

- **Bullpen**: the app finds the rubber and plate by itself (turn on "Find rubber and plate automatically", or press Find). If it misses, tap the front edge of the rubber and the back point of home plate (60 ft 6 in apart).
- **Catch play** and **Net, 9-pocket or wall**: enter the throwing distance (or pick a preset) and tap the thrower's feet and the target once. The app then reads how far each throw actually travelled from where the ball was caught or stopped, and shows it with the velocity.

- **Bullpen, behind the mound (run and ride)**: film from behind the mound, up high (8 ft or more) and a few feet to one side so the pitcher does not hide the plate; behind the catcher also works. Tap both front corners of the rubber and both front corners of the plate. The rubber (24 in) and plate (17 in) widths tell the app how far away the ball is from its size, so it can measure run (horizontal break), ride, release side and height, and where the pitch crossed the plate. Set Throws to R or L so run reads arm side or glove side.

## Live camera

Press Live camera once and leave the phone there: each pitch is caught, logged and shown in a radar-gun box on the video until the next one, with a pitch count and the session's top velocity. Browsers usually get 30 to 60 fps from the camera, enough for velocity; the iPhone app runs live at 240 fps.

## What it reports

- Release velocity (3D, including the up/down part, like Trackman), plate velocity, time to plate.
- Extension, release height and perceived velocity (bullpen, 120+ fps slo-mo or the iPhone app).
- Induced vertical break (IVB) and vertical approach angle (VAA), estimated from the side-view path. These are approximate: a side camera cannot see horizontal movement.
- A pitch log with pitch types, a per-pitcher session summary, Trackman/Rapsodo comparison with a suggested correction, and CSV export.

