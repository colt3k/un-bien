// Import order is load-bearing: the polyfills must run before anything pulls in
// the un-bien client core, which uses `Buffer` at module scope.
import "./polyfills.js"
import "./styles.css"
import { App } from "./app.js"
import { buildStamp, shortStamp } from "./build-stamp.js"

// Stamp the page before the app starts: if the app itself fails to boot, the
// stamp is still the one thing that tells you which bundle you are looking at.
// The header shows the short form (the date ellipsises away on a phone and
// tells you nothing); the full stamp is the title, and the build directory.
const stamp = document.getElementById("buildStamp")
if (stamp) {
  const full = buildStamp()
  stamp.textContent = `build ${shortStamp(full)}`
  stamp.title = `client build ${full} — web-client/dist.build-${full}`
}

new App()
