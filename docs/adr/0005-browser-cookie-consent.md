# Browser cookies for Gemini web app

Reading a Chromium browser's cookies can trigger a macOS Keychain prompt for that browser's "Safe Storage" key, and reaches further than reading a CLI's own login. Headroom only uses browser cookies for the Gemini web app (`gemini.google.com`), reading cookies for Google's domain and sending them only to that domain.

Safari is not supported because reading its cookies needs Full Disk Access.

It is off until the user turns on the Gemini switch in Settings. If macOS's question is declined, it turns itself off again and never asks on its own.
