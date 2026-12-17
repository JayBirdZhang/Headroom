# Display selection, clamshell fallback and full-screen Spaces

## Context

Headroom previously assumed a single primary display (`NSScreen` with a notch first, else main), which stranded the sensor on a closed built-in screen in clamshell mode and gave no way to follow the pointer across monitors or stay pinned to one screen (Roadmap #17 / issue #2). Switching Spaces for full-screen apps also needed care so closed sensors stay reachable without leaving an open glance stranded.

## Decisions

1. **Follow pointer by default with 0% idle CPU.**
   The saved preference (`Preferences.shared.display`, default `""` for *Follow pointer*) keeps one closed `NotchPanel` with its AppKit `NSTrackingArea` on every watched display instead of polling `NSEvent.mouseLocation` or registering a global mouse monitor. Hovering a display's sensor while the glance is open on another closes the old one immediately and opens on the new display.

2. **Stable display identifiers with deterministic fallback.**
   `DisplaySelection` identifies the built-in panel as `"builtin"` and external monitors by `"ext:\(vendor):\(model):\(serial)"` (falling back to localized name and left-to-right position disambiguation when monitors lack serial numbers). Pinning a specific display watches only that display while connected; if it disconnects (such as closing the lid in clamshell mode), `watchedScreens` falls back to the preferred connected display (notched first) without overwriting `Preferences.shared.display`, so opening the lid restores the pinned display automatically.

3. **Zero-clutter Settings.**
   Settings (`Behavior`) shows the **Display** picker only when more than one display is connected or a non-default display choice is saved.

4. **Screen-change, full-screen Space and window placement hygiene.**
   `NotchController` watches `NSApplication.didChangeScreenParametersNotification`, `NSWorkspace.activeSpaceDidChangeNotification`, and `Preferences.shared.display` changes via `withObservationTracking` (no timers). Closed sensors re-assert `orderFrontRegardless()` on Space switches so they continue working over full-screen Spaces, while an open non-greeting glance closes if the pointer moved away. Newly opened Dashboard and Settings windows center on the active screen (`notch?.activeScreen`), and first-run onboarding flies into the greeting frame on the onboarding window's own display.
