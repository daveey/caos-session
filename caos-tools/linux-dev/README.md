# Chromium in linux-dev

The image has the Chromium, headless shell and video encoder of nixpkgs'
Playwright (`flake.lock` pins it; now 1.65.2). `worker.sh` links them into
`PLAYWRIGHT_BROWSERS_PATH` before each command.

For a repository that uses Playwright:

- **Same version:** start the browser as usual. Leave out `playwright install`;
  if a script runs it for Chromium, it downloads nothing.
- **Another version, any Chromium will do:** pass
  `executablePath: process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH`
  (Python: `executable_path=os.environ[...]`). Nothing is downloaded, but
  Playwright doesn't promise that it drives a build other than its own.
- **Another version that needs its own build or a branded channel:** run
  `npx playwright install chromium` in the same call, as before.

A program that starts Chromium itself uses `CHROMIUM_PATH`
(`chromium-no-sandbox`), which always runs the image's Chromium.
