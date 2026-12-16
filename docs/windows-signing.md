# Windows signing and troubleshooting

The standalone tray build can run without a signing configuration. The [paired release](../README.md#build-a-signed-pair) requires a signer. If your development account already has signing configured, keep using the usual build commands.

## Sign a local build

Use a code-signing certificate in `Cert:\CurrentUser\My` with a private key accessible to your development account. The [signing script](../scripts/sign.ps1) checks the certificate's validity period and code-signing usage.

Choose one way to tell the build which certificate to use.

- **Current shell.** Set `$env:MENU_NOOK_SIGN_THUMBPRINT` to the certificate's 40-character hexadecimal thumbprint.
- **Future builds.** Set `certificate_thumbprint` in `%USERPROFILE%\.config\menu-nook\development-signing.json`. The environment variable takes precedence.

From the repository root, build the tray and verify the signer before installing.

```powershell
.\build.ps1
.\scripts\sign.ps1 -Path .\out\menu-nook.exe -VerifyOnly
```

With signing configured, [build.ps1](../build.ps1) calls the signing script after linking. Look for the `Signed` message for `out\menu-nook.exe`. The installer compares the installed file's SHA-256 hash with the build artifact and preserves existing tray settings.

## If Windows blocks a file

1. Note the exact filename and time of the block. Check whether Windows named the tray, a test helper or a dependency.
2. Look for a matching event in Event Viewer under **Applications and Services Logs > Microsoft > Windows > CodeIntegrity > Operational**. On a machine with App Control for Business, `CiTool.exe -lp` lists deployed policies.
3. If the blocked file is the tray, run the verification command above. If the signer differs from the one you expected, check the shell override before changing the configuration file.

A successful signature check does not guarantee that Windows will allow the file to run. Follow the guidance for the control named in the event. On a managed device, ask the administrator to review the block. Preserve vendor signatures on dependencies such as Erlang.
