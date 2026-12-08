# Login regression on iPhone or Simulator

Use a test account and an authorized test app. Observe between steps and adapt labels to the app. Privacy reset changes permission grants, not authentication state. Reinstalling may leave Keychain/server state behind.

## Prepare

```bash
bin/ios-harness devices
bin/ios-harness use <udid>
bin/ios-harness setup
bin/ios-harness session start login-regression
bin/ios-harness launch com.example.myapp
```

If already signed in, use the app's logout flow and verify the login screen. Use a documented test reset only when logout is unavailable. Do not uninstall user data just to begin a test.

## Successful login

```bash
bin/ios-harness scan --query Email --query Password --query 'Sign In'
# Verify all results[].matched before acting.
bin/ios-harness tap-on Email --wait 5s
bin/ios-harness type 'test@example.com'
bin/ios-harness tap-on Password
bin/ios-harness type '<test-password>'
bin/ios-harness tap-on 'Sign In'
bin/ios-harness wait-for Home --timeout 10s
bin/ios-harness screenshot --name logged-in
```

Inspect `preview_path` for layout and the full image/crop for fine details. Dismiss a known permission dialog when it appears, then verify the intended screen.

## Persistence

While successfully signed in, terminate and relaunch. Verify Home without entering credentials again:

```bash
bin/ios-harness terminate com.example.myapp
bin/ios-harness launch com.example.myapp
bin/ios-harness wait-for Home --timeout 10s
bin/ios-harness screenshot --name persisted-login
```

## Wrong password

**First log out through the app and verify Email/Password fields.** A relaunch or `reset-privacy` does not establish this prerequisite. Then:

```bash
bin/ios-harness tap-on Email --wait 5s
bin/ios-harness clear-text
bin/ios-harness type 'test@example.com'
bin/ios-harness tap-on Password
bin/ios-harness clear-text
bin/ios-harness type 'ObviouslyWrong!'
bin/ios-harness tap-on 'Sign In'
bin/ios-harness wait-for Invalid --timeout 6s
bin/ios-harness screenshot --name wrong-password
```

If the error uses another label, inspect the screen before changing the assertion. An existing authenticated session is not evidence that the app accepted a bad password.

## Evidence

```bash
bin/ios-harness logs --bundle com.example.myapp --since 30s --max 50
bin/ios-harness crashlog --bundle com.example.myapp --latest
bin/ios-harness session stop
```

Physical logs require optional `idevicesyslog` and capture live output; historical `--since` applies to Simulator. Report unsupported capabilities separately from test failures. The archive is ready only when `session stop` succeeds. Summarize each scenario with observed evidence and artifact paths.
