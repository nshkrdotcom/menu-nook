# Chrome host

Build the publisher first. Load integrations/chrome as an unpacked extension in a disposable Chrome profile. Run register.ps1 -ExtensionId ID -ProfileDirectory PROFILE -Navigation SOURCE_ID with optional -Interaction and -Document IDs for the same selected origin. Registration writes a current-user Chrome Native Messaging entry and configuration beside the development executable.

Click the extension in the intended tab. Re-arm after disconnect. Navigation excludes query and fragment. Document capture requires a visible explicitly marked pre[data-jarvis-document] element. Use only approved non-sensitive pages. Native tab events and a small text snapshot avoid history imports, ActivityWatch services and rrweb DOM replay. Live browser qualification is outstanding.
