import { chromium, firefox } from "playwright";
import assert from "node:assert/strict";
const url = process.env.XMPP_TEST_URL;
if (!url) throw new Error("XMPP_TEST_URL required");
const domain = new URL(url).hostname;
if (domain !== "xmpp.example.org")
  throw new Error("Run only against the isolated fixture");
const timeout = 20000;
for (const engine of [chromium, firefox]) {
  const browser = await engine.launch(
    engine === chromium
      ? {
          ...(process.env.XMPP_TEST_CHROME
            ? { executablePath: process.env.XMPP_TEST_CHROME }
            : {}),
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
  try {
    const context = await browser.newContext({
      ignoreHTTPSErrors: true,
      httpCredentials: {
        username: "admin",
        password: "ci-only",
        origin: new URL(url).origin,
      },
    });
    const page = await context.newPage();
    const errors = [];
    page.on("pageerror", (err) => errors.push(err.message));
    for (let attempt = 0; ; attempt++) {
      try {
        await page.goto(url);
        break;
      } catch (e) {
        if (attempt >= 2) throw e;
        await page.waitForTimeout(1000);
      }
    }
    await page.locator("#jid").fill("admin@" + domain);
    await page.locator("#password").fill("wrong-fixture-password");
    await page.locator("#login-button").click();
    await page
      .locator("#login-message")
      .filter({ hasText: "Неверный" })
      .waitFor({ timeout });
    await page.locator("#password").fill("ci-only");
    // Two submit events in the same tick must create one connection only.
    await page.locator("#login-form").evaluate((form) => {
      form.requestSubmit();
      form.requestSubmit();
    });
    await page.locator("#dashboard:not([hidden])").waitFor({ timeout });
    await page.locator(".metric").first().waitFor({ timeout });
    assert.equal(await page.locator("#status").textContent(), "Подключено");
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
    await other.goto(url);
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
    await page.locator("#modal:not([open])").waitFor({ state: "attached", timeout });
    await page.locator("td").filter({ hasText: "admin@" + domain }).waitFor({ timeout });
    await row.waitFor({ state: "detached", timeout });
    await page.locator("#notice[hidden]").waitFor({ state: "attached", timeout });
    assert.equal(await row.count(), 0);
    await page.locator("#logout").click();
    await page.locator("#login-view:not([hidden])").waitFor({ timeout });
    assert.deepEqual(errors, []);
    console.log(
      engine.name() +
        ": login, retry, duplicate-submit, user CRUD, authorization, navigation, logout OK",
    );
  } finally {
    await browser.close();
  }
}
