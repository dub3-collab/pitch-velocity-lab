# Pitch velocity lab

Measures pitch velocity, extension, release height and perceived velocity from video of a pitcher, filmed from the side.

- `index.html`: the web app. Load slo-mo clips, record through the phone camera, or use Live camera mode. Everything runs in the browser; video never leaves the phone.
- `ios/`: the iPhone app (240 fps live detection), added separately.

## Setups

- **Bullpen**: the app finds the rubber and plate by itself (turn on "Find rubber and plate automatically", or press Find). If it misses, tap the front edge of the rubber and the back point of home plate (60 ft 6 in apart).
- **Catch play** and **Net, 9-pocket or wall**: enter the throwing distance (or pick a preset) and tap the thrower's feet and the target once. The app then reads how far each throw actually travelled from where the ball was caught or stopped, and shows it with the velocity.

## What it reports

- Release velocity (3D, including the up/down part, like Trackman), plate velocity, time to plate.
- Extension, release height and perceived velocity (bullpen, 120+ fps slo-mo or the iPhone app).
- Induced vertical break (IVB) and vertical approach angle (VAA), estimated from the side-view path. These are approximate: a side camera cannot see horizontal movement.
- A pitch log with pitch types, a per-pitcher session summary, Trackman/Rapsodo comparison with a suggested correction, and CSV export.

