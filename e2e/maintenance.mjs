// Browser checks for placement and box maintenance, against the demo
// control plane with stand-in agents that answer (e2e/demo.exs with
// DEMO_AGENTS=answer): a new environment that Auto places, and a box
// rebooted with its environments suspended first, through the pages, the
// way people do it. Screenshots go to OUT (tmp/e2e/maintenance).
// Exits non-zero on a failure.
//
//   cd apps/foreman && DEMO_AGENTS=answer PORT=4100 mix run --no-start ../../e2e/demo.exs &
//   node e2e/maintenance.mjs
import { mkdirSync } from "node:fs"
import { launch } from "./cdp.mjs"

const base = process.env.FOREMAN_E2E_URL || "http://localhost:4100"
const binary = process.env.BROWSER || "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"
const out = process.env.OUT || "tmp/e2e/maintenance"
mkdirSync(out, { recursive: true })

const browser = await launch({ binary, profile: "tmp/demo/maintenance-profile", width: 1360, height: 960 })
let step = "start"

const text = selector => browser.evaluate(`document.querySelector(${JSON.stringify(selector)})?.textContent ?? ""`)
const has = (selector, needle) =>
  `(document.querySelector(${JSON.stringify(selector)})?.textContent ?? "").includes(${JSON.stringify(needle)})`

// The state badges of the box page's environments table, by slug.
const states = () => browser.evaluate(`Object.fromEntries([...document.querySelectorAll("#box-environments tbody tr")]
  .map(tr => [tr.querySelector("td")?.textContent.trim(), tr.textContent]))`)

try {
  step = "sign in"
  await browser.goto(`${base}/dev/sign-in/mona`)

  step = "a new environment placed by Auto"
  await browser.goto(`${base}/environments/new`)
  await browser.fill("#new-environment select[name='environment[box_id]']", "auto")
  await browser.waitFor(`document.querySelector("#auto-pick") !== null`, 10000)
  const pick = await text("#auto-pick")
  const picked = pick.match(/goes on ([a-z0-9-]+):/)?.[1]
  if (!picked) throw new Error(`Auto didn't name a box: ${pick}`)
  await browser.screenshot(`${out}/new-auto.png`, { fullPage: false })
  await browser.clickText("#new-environment button[type='submit']", "Create")
  await browser.waitFor(`location.pathname.startsWith("/environments/") && location.pathname !== "/environments/new"`, 15000)
  await browser.waitFor(`[...document.querySelectorAll("a[href^='/boxes/']")].some(a => a.textContent.trim() === ${JSON.stringify(picked)})`, 15000)
  await browser.waitFor(`document.querySelector("#away") === null`)

  step = "find the box"
  await browser.goto(`${base}/boxes`)
  const href = `[...document.querySelectorAll("a")].find(a => a.textContent.includes("desktop") && a.getAttribute("href")?.startsWith("/boxes/"))?.getAttribute("href")`
  await browser.waitFor(`(${href}) != null`)
  const boxPath = await browser.evaluate(href)
  await browser.goto(base + boxPath)

  step = "open the reboot dialog"
  await browser.clickText("#box-operations button", "Reboot")
  await browser.waitFor(`document.querySelector("#reboot-modal-content") !== null && ${has("#reboot-modal", "running on it")}`)
  await browser.screenshot(`${out}/reboot-dialog.png`, { fullPage: false })

  step = "suspend first"
  await browser.clickText("#reboot-modal button", "Suspend them, then reboot")
  await browser.waitFor(has("#box-reboot-plan", "Suspending environments before the reboot"), 10000)
  await browser.screenshot(`${out}/reboot-waiting.png`, { fullPage: false })

  step = "an environment's page during the wait"
  const envHref = `document.querySelector("#box-environments a[href^='/environments/']")?.getAttribute("href")`
  const envPath = await browser.evaluate(envHref)
  if (envPath) {
    await browser.goto(base + envPath)
    await browser.waitFor(`document.querySelector("#reboot-suspended") !== null || ${has("main", "running")}`, 15000)
    await browser.goto(base + boxPath)
  }

  step = "the box reboots once they're suspended"
  await browser.waitFor(has("#box-reboot-plan", "Rebooting desktop"), 30000)

  step = "they resume once it's back"
  await browser.waitFor(`document.querySelector("#box-reboot-plan") === null`, 30000)
  await browser.waitFor(`![...document.querySelectorAll("#box-environments tbody tr")].some(tr => /suspend/i.test(tr.textContent))`, 30000)
  await browser.screenshot(`${out}/reboot-done.png`, { fullPage: false })

  if (browser.consoleErrors.length) throw new Error(`console errors: ${browser.consoleErrors.join("; ")}`)
  console.log("ok: maintenance")
} catch (error) {
  console.error(`FAILED at "${step}": ${error.message}`)
  console.error(await text("main").catch(() => ""))
  await browser.screenshot(`${out}/failure.png`).catch(() => {})
  process.exitCode = 1
} finally {
  await browser.close()
}
