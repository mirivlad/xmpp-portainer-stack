import { chromium, firefox } from "playwright";
import assert from "node:assert/strict";
import { mkdir } from "node:fs/promises";
import { join } from "node:path";
const url = process.env.XMPP_TEST_URL;
if (!url) throw new Error("XMPP_TEST_URL required");
const domain = new URL(url).hostname;
if (domain !== "xmpp.example.org")
  throw new Error("Run only against the isolated fixture");
// UI connection deadline is 20 seconds; wait beyond it to diagnose the
// actual terminal message rather than racing the UI timer.
const timeout = 30000;
const pathOnly = (value) => {
  try {
    return new URL(value).pathname;
  } catch {
    return "<invalid URL>";
  }
};
function monitor(page, events, errors) {
  const add = (value) => {
    if (events.length < 100) events.push(value);
  };
  page.on("pageerror", (error) => {
    errors.push(error.name);
    add("pageerror: " + error.name);
  });
  page.on("requestfailed", (request) =>
    add(
      "request failed: " +
        pathOnly(request.url()) +
        " " +
        request.failure()?.errorText,
    ),
  );
  page.on("response", (response) => {
    if (response.status() >= 400)
      add("HTTP " + response.status() + " " + pathOnly(response.url()));
  });
  page.on("websocket", (socket) => {
    add("WebSocket created: " + pathOnly(socket.url()));
    // Record frame counts only; never record SASL, credentials or message contents.
    let sent = 0,
      received = 0;
    socket.on("framesent", () => {
      sent++;
      if (sent <= 3) add("WebSocket sent frame " + sent);
    });
    socket.on("framereceived", () => {
      received++;
      if (received <= 3) add("WebSocket received frame " + received);
    });
    socket.on("socketerror", () => add("WebSocket transport error"));
    socket.on("close", () =>
      add("WebSocket closed: sent=" + sent + ", received=" + received),
    );
  });
}
async function checkWebSocket(page, domain) {
  // Probe from the actual admin page, with the same CSP, hostname, port,
  // certificate and reverse proxies as Strophe. No authentication is sent.
  const result = await page.evaluate(
    (host) =>
      new Promise((resolve) => {
        const url = new URL("/xmpp-websocket", location.href);
        url.protocol = "wss:";
        let socket;
        let finished = false;
        const finish = (status) => {
          if (finished) return;
          finished = true;
          clearTimeout(timer);
          if (socket) {
            try {
              socket.close();
            } catch {}
          }
          resolve(status);
        };
        const timer = setTimeout(() => finish("timeout"), 5000);
        try {
          socket = new WebSocket(url.href, "xmpp");
        } catch {
          finish("constructor-error");
          return;
        }
        socket.onopen = () => {
          socket.send(
            '<open xmlns="urn:ietf:params:xml:ns:xmpp-framing" to="' +
              host +
              '" version="1.0"/>',
          );
        };
        socket.onmessage = (event) => {
          const doc = new DOMParser().parseFromString(event.data, "text/xml");
          if (
            doc.getElementsByTagNameNS(
              "urn:ietf:params:xml:ns:xmpp-sasl",
              "mechanism",
            ).length
          ) {
            socket.send('<close xmlns="urn:ietf:params:xml:ns:xmpp-framing"/>');
            finish("ok");
          }
        };
        socket.onerror = () => finish("transport-error");
        socket.onclose = () => finish("closed-before-features");
      }),
    domain,
  );
  assert.equal(result, "ok", "Browser WebSocket/SASL features preflight");
}
const screenshots = process.env.XMPP_TEST_SCREENSHOTS;
if (screenshots) await mkdir(screenshots, { recursive: true });
for (const engine of [chromium, firefox]) {
  const browser = await engine.launch(
    engine === chromium
      ? {
          ...(process.env.XMPP_TEST_CHROME
            ? { executablePath: process.env.XMPP_TEST_CHROME }
            : { channel: "chromium" }),
          args: [
            "--host-resolver-rules=MAP xmpp.example.org 127.0.0.1",
            "--no-proxy-server",
            "--disable-quic",
          ],
        }
      : {
          firefoxUserPrefs: {
            "network.proxy.type": 0,
            "network.dns.localDomains": domain,
          },
        },
  );
  const events = [],
    errors = [];
  let page;
  console.log(engine.name() + ": starting browser integration test");
  try {
    const context = await browser.newContext({
      ignoreHTTPSErrors: true,
      httpCredentials: {
        username: "admin",
        password: "ci-only",
        origin: new URL(url).origin,
      },
    });
    page = await context.newPage();
    monitor(page, events, errors);
    for (let attempt = 0; ; attempt++) {
      try {
        await page.goto(url);
        break;
      } catch (e) {
        if (attempt >= 2) throw e;
        await page.waitForTimeout(1000);
      }
    }
    const repo = "https://github.com/mirivlad/xmpp-portainer-stack";
    const landing = await context.newPage();
    await landing.goto(new URL("/", url).href);
    assert.equal(
      await landing.locator("footer a[href='" + repo + "']").count(),
      1,
    );
    assert.equal(
      await landing.locator("html").getAttribute("data-theme"),
      "dark",
    );
    assert.equal(
      await landing.locator(".network-visual svg").isVisible(),
      true,
    );
    assert.equal(
      await landing.locator(".hero a[href='/register/']").isVisible(),
      true,
    );
    if (screenshots)
      await landing.screenshot({
        path: join(screenshots, engine.name() + "-landing.png"),
        fullPage: true,
      });
    await landing.locator("[data-theme-toggle]").click();
    assert.equal(
      await landing.locator("html").getAttribute("data-theme"),
      "light",
    );
    await landing.setViewportSize({ width: 360, height: 800 });
    assert.equal(
      await landing.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
      true,
      "Landing mobile overflow",
    );
    await landing.close();
    await page.reload();
    assert.equal(
      await page.locator("html").getAttribute("data-theme"),
      "light",
    );
    assert.equal(
      await page.locator("footer a[href='" + repo + "']").count(),
      1,
    );
    await page.locator("[data-theme-toggle]").click();
    assert.equal(await page.locator("html").getAttribute("data-theme"), "dark");
    await page.setViewportSize({ width: 360, height: 800 });
    assert.equal(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
      true,
      "Login mobile overflow",
    );
    await page.setViewportSize({ width: 1280, height: 800 });
    await page.waitForFunction(
      () => !document.getElementById("login-button").disabled,
      {},
      { timeout },
    );
    await checkWebSocket(page, domain);
    console.log(engine.name() + ": WebSocket preflight passed");
    await page.locator("#jid").fill("admin@" + domain);
    await page.locator("#password").fill("wrong-fixture-password");
    await page.locator("#login-button").click();
    await page
      .locator("#login-message")
      .filter({ hasText: /\S/ })
      .waitFor({ timeout });
    assert.equal(
      await page.locator("#login-message").textContent(),
      "Неверный JID или пароль",
      "Expected SASL authentication failure, not transport failure",
    );
    await page.locator("#password").fill("ci-only");
    // Two submit events in the same tick must create one connection only.
    await page.locator("#login-form").evaluate((form) => {
      form.requestSubmit();
      form.requestSubmit();
    });
    await page.locator("#dashboard:not([hidden])").waitFor({ timeout });
    await page.locator(".metric").first().waitFor({ timeout });
    assert.equal(await page.locator("#status").textContent(), "Подключено");
    assert.equal(
      await page.locator("#status").getAttribute("data-state"),
      "online",
    );
    assert.equal(await page.locator(".cards .metric").count(), 6);
    assert.equal(await page.locator(".server-summary .uptime").count(), 1);
    if (screenshots)
      await page.screenshot({
        path: join(screenshots, engine.name() + "-dashboard.png"),
        fullPage: true,
      });

    await page.setViewportSize({ width: 360, height: 800 });
    assert.equal(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
      true,
      "Dashboard mobile overflow",
    );
    await page.setViewportSize({ width: 1280, height: 800 });
    await page.locator(".cards .metric-link").first().click();
    await page
      .locator("td")
      .filter({ hasText: "admin@" + domain })
      .waitFor({ timeout });
    await page.setViewportSize({ width: 360, height: 800 });
    assert.equal(
      await page.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
      true,
      "Users mobile overflow",
    );
    await page.setViewportSize({ width: 1280, height: 800 });

    await page.locator('[data-tab="users"]').click();
    await page
      .locator("td")
      .filter({ hasText: "admin@" + domain })
      .waitFor({ timeout });
    await page.locator("#create-user").click();
    await page.locator('#modal input[name="user"]').fill("fixture-user");
    await page
      .locator('#modal input[name="password"]')
      .fill("fixture-password");
    await page.locator("#modal-submit").click();
    const row = page
      .locator("tr")
      .filter({ hasText: "fixture-user@" + domain });
    await row.waitFor({ timeout });
    await row.getByRole("button", { name: "Отключить", exact: true }).click();
    await page.locator("#modal-submit").click();
    await row.getByText("Отключён", { exact: true }).waitFor({ timeout });
    await row.getByRole("button", { name: "Включить", exact: true }).click();
    await page.locator("#modal-submit").click();
    await row.getByText("Активен", { exact: true }).waitFor({ timeout });
    await row.getByRole("button", { name: "Пароль", exact: true }).click();
    await page
      .locator('#modal input[name="password"]')
      .fill("fixture-new-password");
    await page.locator("#modal-submit").click();
    await page
      .locator("#modal:not([open])")
      .waitFor({ state: "attached", timeout });
    // Attempt ordinary-account login and API operation on the same origin.
    const other = await context.newPage();
    monitor(other, events, errors);
    await other.goto(url);
    await other.waitForFunction(
      () => !document.getElementById("login-button").disabled,
      {},
      { timeout },
    );
    await other.locator("#jid").fill("fixture-user@" + domain);
    await other.locator("#password").fill("fixture-new-password");
    await other.locator("#login-button").click();
    await other
      .locator("#login-message")
      .filter({ hasText: "Доступ запрещён" })
      .waitFor({ timeout });
    assert.equal(await other.locator("#dashboard").isVisible(), false);
    // Denied on the server, not just hidden UI.
    const denied = await other.evaluate(async (d) => {
      const { Strophe, $iq } = await import("./strophe.esm.js");
      const ws = new URL("/xmpp-websocket", location.href);
      ws.protocol = "wss:";
      return await new Promise((resolve, reject) => {
        const c = new Strophe.Connection(ws.href);
        const timer = setTimeout(() => {
          c.disconnect();
          reject(new Error("denial test timeout"));
        }, 12000);
        c.connect("fixture-user@" + d, "fixture-new-password", (s) => {
          if (s === Strophe.Status.CONNECTED) {
            c.sendIQ(
              $iq({ type: "set", to: d }).c("query", {
                xmlns: "urn:xmpp-stack:admin:1",
                action: "delete",
                user: "admin",
              }),
              () => {
                clearTimeout(timer);
                c.disconnect();
                resolve(false);
              },
              (err) => {
                clearTimeout(timer);
                c.disconnect();
                resolve(
                  !!err?.getElementsByTagNameNS(
                    "urn:ietf:params:xml:ns:xmpp-stanzas",
                    "forbidden",
                  ).length,
                );
              },
              5000,
            );
          }
        });
      });
    }, domain);
    assert.equal(denied, true);
    await other.close();
    for (const tab of ["connections", "rooms", "modules", "commands"]) {
      await page.locator('[data-tab="' + tab + '"]').click();
      await page
        .locator("#notice[hidden]")
        .waitFor({ state: "attached", timeout });
      assert.equal(await page.locator("#notice").isVisible(), false, tab);
    }
    await page.getByRole("button", { name: "Get uptime", exact: true }).click();
    await page
      .locator("#view")
      .getByText("Результат", { exact: true })
      .waitFor({ timeout });
    await page.locator('[data-tab="users"]').click();
    await row.waitFor({ timeout });
    await row.getByRole("button", { name: "Удалить", exact: true }).click();
    await page.locator('#modal input[name="confirm"]').fill("fixture-user");
    await page.locator("#modal-submit").click();
    await page
      .locator("#modal:not([open])")
      .waitFor({ state: "attached", timeout });
    await page
      .locator("td")
      .filter({ hasText: "admin@" + domain })
      .waitFor({ timeout });
    await row.waitFor({ state: "detached", timeout });
    await page
      .locator("#notice[hidden]")
      .waitFor({ state: "attached", timeout });
    assert.equal(await row.count(), 0);
    await page.locator("#logout").click();
    await page.locator("#login-view:not([hidden])").waitFor({ timeout });
    assert.deepEqual(errors, []);
    console.log(
      engine.name() +
        ": login, retry, duplicate-submit, user CRUD, authorization, navigation, logout OK",
    );
  } catch (error) {
    console.error(
      engine.name() + ": browser failure; events:",
      JSON.stringify(events),
    );
    if (page && !page.isClosed()) {
      // Only application status and known UI state, never input values.
      const state = await page
        .evaluate(() => ({
          status: document.getElementById("status")?.textContent,
          loginMessage: document.getElementById("login-message")?.textContent,
          loginDisabled: document.getElementById("login-button")?.disabled,
          dashboardVisible: !document.getElementById("dashboard")?.hidden,
        }))
        .catch(() => null);
      console.error("Browser state:", JSON.stringify(state));
    }
    throw error;
  } finally {
    await browser.close();
  }
}
