# The app's own Google sign-in for the Gemini web app

Google has no official way to read the Gemini app's limits, only the request its own page makes, and that needs a signed-in session. Headroom opens Google's sign-in page in a small window and keeps a session of its own.

We used to read the browser's cookies. That made macOS ask for the browser's "Safe Storage" key after every new build, worked only for some browsers, and had to guess between profiles and spaces (a school account next to a personal one). A session of the app's own has none of those problems, and the user picks the account by signing in to it.

What it costs:

- **Whoever has the session's cookies is signed in to that Google account.** They are in `gemini-session.json` in the app's support folder: readable only by the user, left out of backups, and no more of them than Google needs (usually two). It isn't encrypted, so another program running as the user could read it. The Keychain would be better, but an ad-hoc signed app gets a Keychain question after every build. Move it there once the app has a real signature.
- Google may refuse sign-in inside an app. The window uses WebKit's own user agent and doesn't pretend to be Safari. Passkeys don't work there, so the page is told they aren't available and asks for the password.
- Linking WebKit adds about 0.5 MB at launch.

The cookies go only to `gemini.google.com`, and to `accounts.google.com/RotateCookies` to renew them when they have gone stale, as Google's own pages do. Removing Gemini in Settings deletes them; its switch only hides the dial. The session itself can be ended at myaccount.google.com, under "Your devices".

If the window doesn't work, its button "Use my browser's login" goes back to reading the browser's cookies, after a question. Safari's can't be read without Full Disk Access. If macOS's own question is declined, Gemini turns itself off and doesn't ask again.
