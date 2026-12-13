import { Strophe, $iq } from "./strophe.esm.js";
const NS = "urn:xmpp-stack:admin:1",
  DISCO = "http://jabber.org/protocol/disco#items",
  CMD = "http://jabber.org/protocol/commands",
  XDATA = "jabber:x:data";
const $ = (id) => document.getElementById(id);
const domain = location.hostname;
const titles = {
  overview: "Обзор",
  users: "Пользователи",
  connections: "Соединения",
  rooms: "Конференции",
  modules: "Модули",
  commands: "Команды Prosody",
  mail: "Почта и аккаунты",
};
let conn = null,
  generation = 0,
  loginTimer,
  tab = "overview",
  requestGeneration = 0,
  modalAction = null;
$("host-label").textContent = domain;
$("jid").value = "admin@" + domain;
fetch("./version.txt", { cache: "no-store" })
  .then((r) => (r.ok ? r.text() : ""))
  .then((v) => {
    $("release").textContent = v.trim();
  })
  .catch(() => {});
function el(tag, text, cls) {
  const node = document.createElement(tag);
  if (text !== undefined) node.textContent = text;
  if (cls) node.className = cls;
  return node;
}
function status(text) {
  $("status").textContent = text;
  $("status").dataset.state =
    text === "Подключено"
      ? "online"
      : text === "Авторизация"
        ? "connecting"
        : "offline";
}
function message(text, error = false) {
  $("notice").hidden = !text;
  $("notice").textContent = text;
  $("notice").className = error ? "error" : "";
}
function loginUI(error = "") {
  clearTimeout(loginTimer);
  $("view").replaceChildren();
  message("");
  $("dashboard").hidden = true;
  $("login-view").hidden = false;
  $("logout").hidden = true;
  $("login-button").disabled = false;
  $("login-button").textContent = "Подключиться";
  $("password").value = "";
  $("login-message").textContent = error;
  status("Не подключено");
}
function stop(error = "") {
  generation++;
  requestGeneration++;
  const old = conn;
  conn = null;
  clearTimeout(loginTimer);
  if (old) {
    try {
      old.disconnect();
    } catch {}
  }
  if ($("modal").open) $("modal").close();
  modalAction = null;
  loginUI(error);
}
function iq(builder, timeout = 12000) {
  const current = conn;
  if (!current?.authenticated)
    return Promise.reject(new Error("Нет соединения"));
  return new Promise((resolve, reject) =>
    current.sendIQ(
      builder,
      resolve,
      (err) => {
        const t = err?.getElementsByTagNameNS(
          "urn:ietf:params:xml:ns:xmpp-stanzas",
          "text",
        )[0]?.textContent;
        reject(new Error(t || "Сервер отклонил запрос или не ответил"));
      },
      timeout,
    ),
  );
}
function query(action, attrs = {}, password) {
  const b = $iq({
    type:
      password !== undefined ||
      ["delete", "disable", "enable", "disconnect", "destroy-room"].includes(
        action,
      )
        ? "set"
        : "get",
    to: domain,
  }).c("query", { xmlns: NS, action, ...attrs });
  if (password !== undefined) b.c("password").t(password);
  return iq(b);
}
function rows(doc, name) {
  return Array.from(doc.getElementsByTagNameNS(NS, name));
}
function attr(n, k) {
  return n.getAttribute(k) || "";
}
$("login-form").addEventListener("submit", (e) => {
  e.preventDefault();
  if (conn || $("login-button").disabled) return;
  const jid = $("jid").value.trim(),
    password = $("password").value;
  if (
    Strophe.getDomainFromJid(jid) !== domain ||
    !Strophe.getNodeFromJid(jid) ||
    jid.includes("/")
  ) {
    $("login-message").textContent =
      "Введите локальный JID вида user@" + domain;
    return;
  }
  if (location.protocol !== "https:" && domain !== "localhost") {
    $("login-message").textContent = "Для входа требуется HTTPS";
    return;
  }
  $("login-button").disabled = true;
  $("login-button").textContent = "Подключение…";
  $("login-message").textContent = "";
  status("Авторизация");
  const serial = ++generation;
  const ws = new URL("/xmpp-websocket", location.href);
  ws.protocol = location.protocol === "https:" ? "wss:" : "ws:";
  const current = new Strophe.Connection(ws.href);
  conn = current;
  loginTimer = setTimeout(() => {
    if (serial === generation)
      stop("Истекло время подключения. Попробуйте снова.");
  }, 20000);
  current.connect(jid, password, async (s) => {
    if (serial !== generation) return;
    if (s === Strophe.Status.CONNECTED) {
      try {
        await query("overview");
        if (serial !== generation) return;
        clearTimeout(loginTimer);
        $("password").value = "";
        $("login-view").hidden = true;
        $("dashboard").hidden = false;
        $("logout").hidden = false;
        status("Подключено");
        await navigate("overview");
      } catch (e) {
        if (serial === generation)
          stop("Доступ запрещён или API недоступен: " + e.message);
      }
    } else if (
      [
        Strophe.Status.AUTHFAIL,
        Strophe.Status.CONNFAIL,
        Strophe.Status.ERROR,
        Strophe.Status.DISCONNECTED,
      ].includes(s)
    ) {
      stop(
        s === Strophe.Status.AUTHFAIL
          ? "Неверный JID или пароль"
          : "Соединение прервано. Повторите вход.",
      );
    }
  });
});
// Only enable submission once the XMPP handler is installed.
$("login-button").disabled = false;
$("logout").addEventListener("click", () => stop());
window.addEventListener("pagehide", () => {
  if (conn) {
    try {
      conn.disconnect();
    } catch {}
  }
});
function table(headers, data) {
  const wrap = el("div", undefined, "table-wrap"),
    t = el("table"),
    head = el("thead"),
    r = el("tr");
  headers.forEach((h) => r.append(el("th", h)));
  head.append(r);
  t.append(head);
  const body = el("tbody");
  for (const row of data) {
    const tr = el("tr");
    for (const v of row) {
      const td = el("td");
      if (v instanceof Node) td.append(v);
      else td.textContent = v ?? "—";
      tr.append(td);
    }
    body.append(tr);
  }
  if (!data.length) {
    const tr = el("tr");
    const td = el("td", "Нет данных для отображения", "empty-table");
    td.colSpan = headers.length;
    tr.append(td);
    body.append(tr);
  }
  t.append(body);
  wrap.append(t);
  return wrap;
}
function panel(title, body) {
  const p = el("section", undefined, "panel");
  if (title) p.append(el("h2", title));
  p.append(body);
  return p;
}
function button(text, fn, cls) {
  const b = el("button", text, cls);
  b.type = "button";
  b.addEventListener("click", fn);
  return b;
}
function formatDuration(s) {
  s = Math.max(0, Math.floor(Number(s)));
  if (!Number.isFinite(s)) return "—";
  const parts = [];
  if (s >= 86400) parts.push(Math.floor(s / 86400) + " д");
  if (s >= 3600) parts.push(Math.floor((s % 86400) / 3600) + " ч");
  parts.push(Math.floor((s % 3600) / 60) + " мин");
  return parts.join(" ");
}
function searchable(data, render) {
  const search = el("input", undefined, "search");
  search.type = "search";
  search.placeholder = "Поиск…";
  search.setAttribute("aria-label", "Поиск");
  const content = el("div");
  const update = () => {
    const q = search.value.toLowerCase();
    content.replaceChildren(
      render(
        data.filter((x) =>
          Object.values(x).join(" ").toLowerCase().includes(q),
        ),
      ),
    );
  };
  search.addEventListener("input", update);
  update();
  const box = el("div");
  box.append(search, content);
  return box;
}
function userActions(u) {
  const p = el("div");
  if (u.protected === "true") {
    p.append(el("span", "Оператор · защищён", "muted"));
    return p;
  }
  p.append(
    button("Пароль", () => accountDialog("password", u.name)),
    button(u.enabled === "false" ? "Включить" : "Отключить", () =>
      accountDialog(u.enabled === "false" ? "enable" : "disable", u.name),
    ),
    button("Сессии ×", () => accountDialog("disconnect", u.name)),
    button("Удалить", () => accountDialog("delete", u.name), "danger"),
  );
  return p;
}
async function navigate(next) {
  tab = next;
  const seq = ++requestGeneration;
  $("view-title").textContent = titles[tab];
  $("subtitle").textContent = domain;
  $("create-user").hidden = tab !== "users";
  $("tabs")
    .querySelectorAll("button")
    .forEach((b) => {
      if (b.dataset.tab === tab) b.setAttribute("aria-current", "page");
      else b.removeAttribute("aria-current");
    });
  message("Загрузка…");
  $("view").replaceChildren();
  try {
    let content;
    if (next === "commands") {
      content = await commandList();
    } else if (next === "mail") {
      content = await mailPanel();
    } else {
      const doc = await query(next);
      if (next === "overview") {
        const n = rows(doc, "overview")[0];
        if (!n) throw new Error("Пустой ответ API");
        content = el("div", undefined, "overview");
        const summary = el("section", undefined, "server-summary");
        const identity = el("div", undefined, "server-identity");
        const logo = el("img", undefined, "server-logo");
        logo.src = "/favicon.svg";
        logo.alt = "";
        const details = el("div");
        details.append(
          el("div", "Локальный узел · XMPP", "eyebrow"),
          el("h2", attr(n, "host")),
          el("p", "Prosody " + attr(n, "version"), "server-version"),
        );
        identity.append(logo, details);
        const uptime = el("div", undefined, "metric uptime");
        uptime.append(
          el("small", "Время работы сервера"),
          el("strong", formatDuration(attr(n, "uptime"))),
          el("span", "С момента запуска Prosody", "metric-description"),
        );
        summary.append(identity, uptime);
        const grid = el("div", undefined, "cards");
        for (const [title, key, label, destination, hint] of [
          [
            "Аккаунты",
            "users",
            "USERS",
            "users",
            "Зарегистрированные учётные записи",
          ],
          [
            "Онлайн",
            "online",
            "ONLINE",
            "connections",
            "Подключённые аккаунты",
          ],
          [
            "Клиентские сессии",
            "clients",
            "C2S",
            "connections",
            "Активные клиентские соединения",
          ],
          [
            "S2S входящие",
            "incoming",
            "S2S / IN",
            "connections",
            "Входящая федерация",
          ],
          [
            "S2S исходящие",
            "outgoing",
            "S2S / OUT",
            "connections",
            "Исходящая федерация",
          ],
          [
            "Модули",
            "modules",
            "MODULES",
            "modules",
            "Модули основного виртуального хоста",
          ],
        ]) {
          const c = el("article", undefined, "metric");
          const top = el("div", undefined, "metric-heading");
          top.append(el("small", title), el("span", label, "metric-code"));
          const link = button(
            "Подробнее →",
            () => navigate(destination),
            "metric-link",
          );
          c.append(
            top,
            el("strong", attr(n, key)),
            el("span", hint, "metric-description"),
            link,
          );
          grid.append(c);
        }
        const updated = el(
          "p",
          "Снимок данных: " +
            new Date().toLocaleTimeString("ru-RU") +
            " · Обновляется по кнопке «Обновить».",
          "snapshot",
        );
        content.append(summary, grid, updated);
      }
      if (next === "users") {
        const users = rows(doc, "user")
          .map((n) => ({
            name: attr(n, "name"),
            enabled: attr(n, "enabled"),
            sessions: attr(n, "sessions"),
            protected: attr(n, "protected"),
          }))
          .sort((a, b) => a.name.localeCompare(b.name));
        content = searchable(users, (list) =>
          table(
            ["Аккаунт", "Состояние", "Сессии", "Действия"],
            list.map((u) => [
              u.name + "@" + domain,
              u.enabled === "true"
                ? "Активен"
                : u.enabled === "false"
                  ? "Отключён"
                  : "Неизвестно",
              u.sessions,
              userActions(u),
            ]),
          ),
        );
      }
      if (next === "connections") {
        content = el("div");
        content.append(
          panel(
            "Клиенты",
            table(
              ["JID", "Транспорт", "Шифрование"],
              rows(doc, "client").map((n) => [
                attr(n, "jid"),
                attr(n, "transport"),
                attr(n, "secure") === "true" ? "Да" : "Нет",
              ]),
            ),
          ),
          panel(
            "Федерация",
            table(
              ["Сервер", "Направление", "Шифрование"],
              rows(doc, "server").map((n) => [
                attr(n, "host"),
                attr(n, "direction") === "in" ? "Входящее" : "Исходящее",
                attr(n, "secure") === "true" ? "Да" : "Нет",
              ]),
            ),
          ),
        );
      }
      if (next === "rooms") {
        const list = rows(doc, "room").map((n) => ({
          jid: attr(n, "jid"),
          name: attr(n, "name"),
          occupants: attr(n, "occupants"),
          persistent: attr(n, "persistent"),
        }));
        content = searchable(list, (l) =>
          table(
            ["Комната", "Название", "Участники", "Постоянная", "Действие"],
            l.map((r) => [
              r.jid,
              r.name,
              r.occupants,
              r.persistent === "true" ? "Да" : "Нет",
              button("Удалить комнату", () => roomDialog(r.jid), "danger"),
            ]),
          ),
        );
      }
      if (next === "modules") {
        const list = rows(doc, "module")
          .map((n) => ({ name: attr(n, "name"), scope: attr(n, "scope") }))
          .sort((a, b) => a.name.localeCompare(b.name));
        content = searchable(list, (l) =>
          table(
            ["Модуль", "Область"],
            l.map((m) => [m.name, m.scope]),
          ),
        );
      }
    }
    if (seq !== requestGeneration) return;
    $("view").replaceChildren(content);
    message("");
  } catch (e) {
    if (seq === requestGeneration) message(e.message, true);
  }
}
$("tabs").addEventListener("click", (e) => {
  const b = e.target.closest("button[data-tab]");
  if (b) navigate(b.dataset.tab);
});
$("refresh").addEventListener("click", () => navigate(tab));
$("create-user").addEventListener("click", () => accountDialog("create"));
function modal(title, description, fields, action, submit = "Подтвердить") {
  $("modal-title").textContent = title;
  $("modal-description").textContent = description;
  $("modal-fields").replaceChildren(...fields);
  $("modal-error").textContent = "";
  $("modal-submit").textContent = submit;
  $("modal-submit").disabled = false;
  modalAction = action;
  if (!$("modal").open) $("modal").showModal();
}
function field(label, name, type = "text", value = "") {
  const l = el("label", label),
    i = el("input");
  i.name = name;
  i.type = type;
  i.value = value;
  i.required = true;
  if (type === "password") {
    i.minLength = 8;
    i.autocomplete = "new-password";
  }
  l.append(i);
  return l;
}
$("modal-cancel").addEventListener("click", () => {
  $("modal").close();
});
$("modal").addEventListener("close", () => {
  if (!$("modal").open) {
    modalAction = null;
    $("modal-fields").replaceChildren();
  }
});
$("modal-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  if (!modalAction || $("modal-submit").disabled) return;
  const action = modalAction;
  $("modal-submit").disabled = true;
  $("modal-error").textContent = "";
  try {
    const refresh = await action(new FormData(e.target));
    if (modalAction === action) {
      $("modal").close();
      if (refresh !== false) await navigate(tab);
    }
  } catch (err) {
    $("modal-error").textContent = err.message;
  } finally {
    $("modal-submit").disabled = false;
  }
});
function accountDialog(action, user = "") {
  const labels = {
    create: "Создать аккаунт",
    password: "Сменить пароль",
    disable: "Отключить аккаунт",
    enable: "Включить аккаунт",
    delete: "Удалить аккаунт и его данные",
    disconnect: "Завершить все сессии",
  };
  const fields = [];
  if (action === "create") fields.push(field("Имя пользователя", "user"));
  if (["create", "password"].includes(action))
    fields.push(field("Новый пароль", "password", "password"));
  if (action === "delete")
    fields.push(field("Для подтверждения введите имя аккаунта", "confirm"));
  modal(
    labels[action],
    user ? user + "@" + domain : "Локальный аккаунт",
    fields,
    async (d) => {
      if (action === "delete" && d.get("confirm") !== user)
        throw new Error("Имя не совпадает");
      await query(
        action,
        { user: user || String(d.get("user")).trim() },
        d.has("password") ? String(d.get("password")) : undefined,
      );
    },
  );
}
function roomDialog(room) {
  modal(
    "Удалить конференцию",
    room,
    [field("Введите полный JID комнаты", "confirm")],
    async (d) => {
      if (d.get("confirm") !== room) throw new Error("JID не совпадает");
      await query("destroy-room", { room });
    },
  );
}
// Native XEP-0050 commands. Only read-only diagnostics are offered here;
// mutations use the explicit, locally scoped API and confirmations above.
const safeCommands = new Set([
  "http://jabber.org/protocol/admin#get-online-users-list",
  "http://jabber.org/protocol/admin#get-user-roster",
  "http://jabber.org/protocol/admin#user-stats",
  "http://prosody.im/protocol/modules#list",
  "http://prosody.im/protocol/s2s#list",
  "uptime",
]);
async function commandList() {
  const doc = await iq(
    $iq({ type: "get", to: domain }).c("query", { xmlns: DISCO, node: CMD }),
  );
  const items = Array.from(doc.getElementsByTagNameNS(DISCO, "item")).filter(
    (n) => safeCommands.has(attr(n, "node")),
  );
  const list = el("div", undefined, "command-list");
  for (const n of items)
    list.append(
      button(attr(n, "name"), () =>
        runCommand(attr(n, "jid") || domain, attr(n, "node")).catch((e) =>
          message(e.message, true),
        ),
      ),
    );
  if (!items.length)
    list.append(el("p", "Нет доступных диагностических команд."));
  return list;
}
async function runCommand(to, node, session, values) {
  const b = $iq({ type: "set", to }).c("command", {
    xmlns: CMD,
    node,
    ...(session
      ? { sessionid: session, action: "complete" }
      : { action: "execute" }),
  });
  if (values) {
    b.c("x", { xmlns: XDATA, type: "submit" });
    for (const [k, v] of values) {
      b.c("field", { var: k });
      for (const val of v) b.c("value").t(val).up();
      b.up();
    }
  }
  const doc = await iq(b),
    c = doc.getElementsByTagNameNS(CMD, "command")[0];
  if (!c) throw new Error("Пустой ответ команды");
  const form = c.getElementsByTagNameNS(XDATA, "x")[0];
  if (attr(c, "status") === "executing" && form) {
    const fields = [],
      hidden = new Map();
    for (const f of form.getElementsByTagNameNS(XDATA, "field")) {
      const name = attr(f, "var"),
        type = attr(f, "type"),
        vals = Array.from(
          f.getElementsByTagNameNS(XDATA, "value"),
          (n) => n.textContent,
        );
      if (type === "hidden") {
        hidden.set(name, vals);
        continue;
      }
      if (type === "fixed" || !name) continue;
      const l = el("label", attr(f, "label") || name);
      let input;
      if (type === "list-single" || type === "list-multi") {
        input = el("select");
        input.multiple = type === "list-multi";
        for (const opt of f.getElementsByTagNameNS(XDATA, "option")) {
          const v =
            opt.getElementsByTagNameNS(XDATA, "value")[0]?.textContent || "";
          const o = el("option", attr(opt, "label") || v);
          o.value = v;
          o.selected = vals.includes(v);
          input.append(o);
        }
      } else if (type === "boolean") {
        input = el("input");
        input.type = "checkbox";
        input.checked = vals.includes("1") || vals.includes("true");
      } else if (type === "text-multi" || type === "jid-multi") {
        input = el("textarea");
        input.value = vals.join("\n");
      } else {
        input = el("input");
        input.type = "text";
        input.value = vals[0] || "";
      }
      input.name = name;
      input.dataset.formType = type;
      input.required =
        type !== "boolean" &&
        !!f.getElementsByTagNameNS(XDATA, "required").length;
      l.append(input);
      fields.push(l);
    }
    modal(attr(c, "node"), "Диагностическая команда", fields, async () => {
      for (const input of $("modal-fields").querySelectorAll("[name]")) {
        const type = input.dataset.formType;
        let vals;
        if (type === "boolean") vals = [input.checked ? "1" : "0"];
        else if (input.multiple)
          vals = Array.from(input.selectedOptions, (o) => o.value);
        else if (type === "text-multi" || type === "jid-multi")
          vals = input.value.split("\n");
        else vals = [input.value];
        hidden.set(input.name, vals);
      }
      await runCommand(to, node, attr(c, "sessionid"), hidden);
      return false;
    });
  } else {
    const lines = [];
    for (const note of c.getElementsByTagNameNS(CMD, "note"))
      lines.push(note.textContent);
    if (form)
      for (const f of form.getElementsByTagNameNS(XDATA, "field")) {
        if (attr(f, "type") === "hidden") continue;
        lines.push(
          (attr(f, "label") || attr(f, "var")) +
            ": " +
            Array.from(
              f.getElementsByTagNameNS(XDATA, "value"),
              (n) => n.textContent,
            ).join("\n"),
        );
      }
    const result = el("pre", lines.join("\n\n") || c.textContent);
    result.className = "prewrap";
    $("view").replaceChildren(panel("Результат", result));
    message("Команда завершена");
  }
}

// Operator mail configuration uses the same authenticated XMPP connection.
// Only the configured root operator can change settings; server verifies the
// current password independently of browser permissions.
const MAIL_NS = "urn:xmpp-stack:mail:1";
async function mailRequest(action, data, password) {
  const b = $iq({type: data === undefined ? "get" : "set", to: domain}).c("query", {xmlns: MAIL_NS, action});
  if (data !== undefined) b.c("data").t(JSON.stringify(data)).up().c("password").t(password || "");
  const doc = await iq(b, action === "dns-check" ? 30000 : 15000);
  const payload = doc.getElementsByTagNameNS(MAIL_NS, "data")[0]?.textContent;
  if (!payload) throw new Error("Пустой ответ почтового API");
  return JSON.parse(payload);
}
function mailField(label, name, value = "", type = "text", required = true) {
  const l = el("label", label), input = el("input");
  input.name = name;
  input.type = type;
  input.required = required;
  input.value = value;
  if (type === "password") input.autocomplete = "off";
  l.append(input);
  return l;
}
function mailSelect(label, name, values, current) {
  const l = el("label", label), select = el("select");
  select.name = name;
  for (const [v,t] of values) {const option=el("option",t);option.value=v;option.selected=v===current;select.append(option);}
  l.append(select);return l;
}
function mailCheck(label,name,value) {
  const l=el("label",undefined,"mail-check"), input=el("input");
  input.type="checkbox";input.name=name;input.checked=Boolean(value);
  l.append(input,document.createTextNode(label));return l;
}
function mailForm(fields, label, action) {
  const f=el("form",undefined,"mail-form");f.method="post";
  const submit=el("button",label,"primary");submit.type="submit";
  const feedback=el("p");feedback.setAttribute("role","status");
  f.append(...fields,submit,feedback);
  f.addEventListener("submit",async e=>{
    e.preventDefault();if(submit.disabled)return;
    const values=Object.fromEntries(new FormData(f));
    f.querySelectorAll('input[type="password"]').forEach(i=>i.value="");
    submit.disabled=true;feedback.textContent="";
    try { await action(values,f); }
    catch(e){feedback.textContent=e.message;feedback.className="danger";}
    finally{submit.disabled=false;}
  });
  return f;
}
async function mailPanel() {
  const state=await mailRequest("status");
  const content=el("div");
  const summary=el("div");
  summary.append(el("p",["Почта выключена","Собственный исходящий SMTP","Внешний SMTP"][state.mode]||"Неизвестный режим"),
    el("p",state.policy.ready?"Получение тестового письма подтверждено.":"Доставка ещё не подтверждена."));
  if(state.mode===0){
    summary.append(el("p","Чтобы включить почту, установите ALLOW_EMAIL_NOTIFY=1 (собственный MTA) или 2 (внешний SMTP) в Portainer и обновите стек. Настройки выполняются здесь."));
    content.append(panel("Почтовая подсистема",summary));return content;
  }
  if(!state.worker)summary.append(el("p","Почтовый компонент недоступен. Проверьте контейнер mail.","danger"));
  else{
    const q=state.worker.queue||{};
    summary.append(el("p","Очередь: "+(q.queued||0)+" · Повтор: "+(q.retrying||0)+" · Ошибки: "+(q.failed||0)+" · SMTP принято: "+(q.accepted||0)+" · Передано Postfix: "+(q.handed_off||0)));
    summary.append(el("p","Принятие SMTP и получение письма — разные состояния.","muted"));
  }
  content.append(panel("Почтовая подсистема",summary));
  if(!state.root||!state.worker)return content;
  let cfg={};
  try {cfg=(await mailRequest("config")).config||{};}catch(e){summary.append(el("p",e.message,"danger"));return content;}
  const sender=[mailField("Адрес отправителя","from_address",cfg.from_address||"noreply@"+domain,"email"),mailField("Имя отправителя","from_name",cfg.from_name||"XMPP Server")];
  const rootPassword=()=>mailField("Текущий пароль главного оператора","operator_password","","password");
  let fields;
  if(state.mode===2){
    fields=[mailSelect("Провайдер","preset",[["custom","Другой SMTP / корпоративный relay"],["gmail","Gmail / Workspace"],["yandex","Яндекс Почта / 360"]],"custom"),
      mailField("SMTP-сервер","host",cfg.host||""),mailField("Порт","port",cfg.port||587,"number"),
      mailSelect("Шифрование","security",[["starttls","STARTTLS"],["tls","TLS (implicit)"]],cfg.security||"starttls"),
      mailField("Логин (пусто без авторизации)","username",cfg.username||"","text",false),
      mailSelect("Пароль SMTP","password_action",[["keep","Сохранить существующий"],["replace","Задать новый / пароль приложения"],["clear","Без авторизации"]],cfg.password_set?"keep":"replace"),
      mailField("Новый пароль SMTP (только при замене)","password","","password",false),...sender,rootPassword()];
  }else{
    fields=[...sender,mailField("Имя MTA (EHLO)","mta_name","mail."+domain),mailField("Подтверждённый публичный исходящий IPv4","outbound_ip",cfg.outbound_ip||""),mailField("Селектор DKIM","selector",cfg.selector||"xmpp"),rootPassword()];
    fields.find(x=>x.querySelector('[name="mta_name"]')).querySelector("input").readOnly=true;
  }
  const configForm=mailForm(fields,"Сохранить настройки",async d=>{
    const pw=d.operator_password;delete d.operator_password;
    if(state.mode===2){delete d.preset;d.port=Number(d.port);}
    await mailRequest("config",d,pw);
    if(tab==="mail")await navigate("mail");
  });
  if(state.mode===2){
    configForm.elements.preset.addEventListener("change",()=>{
      const preset=configForm.elements.preset.value;
      if(preset==="custom")return;
      configForm.elements.host.value=preset==="gmail"?"smtp.gmail.com":"smtp.yandex.com";
      configForm.elements.port.value=preset==="gmail"?587:465;
      configForm.elements.security.value=preset==="gmail"?"starttls":"tls";
      configForm.elements.password_action.value="replace";
    });
  }
  const configBody=el("div");
  configBody.append(el("p",state.mode===2?"Для Gmail и Яндекса обычно нужен пароль приложения. Проверьте разрешение SMTP и адрес отправителя у провайдера. TLS обязателен.":"Нужны публичный IPv4, доступный исходящий TCP 25 и возможность настройки PTR. Не открывайте входящий порт 25. Адрес исходящего трафика может отличаться от адреса XMPP."));
  configBody.append(configForm);content.append(panel("Настройки доставки",configBody));
  if(state.mode===1&&cfg.from_address){
    const dns=el("div"), rows=(await mailRequest("dns")).records||[];
    dns.append(el("p","Копируйте значения в DNS-панель. Не создавайте второй SPF и не ослабляйте действующий или унаследованный DMARC. PTR настраивает владелец IP."));
    for(const r of rows){
      const p=el("div",undefined,"dns-record");
      p.append(el("h3",r.type+" · "+r.name),el("pre",r.value,"prewrap"),el("p",r.note),
        button("Копировать значение",async()=>{try{await navigator.clipboard.writeText(r.value);message("Скопировано");}catch{message("Не удалось скопировать. Выделите текст вручную.",true);}}));
      dns.append(p);
    }
    const checks=el("div");const check=button("Проверить DNS",async()=>{
      check.disabled=true;checks.textContent="Проверка…";
      try{const response=await mailRequest("dns-check");checks.replaceChildren(table(["Тип","Имя","Состояние","Найдено"],(response.checks||[]).map(r=>[r.type,r.name,r.status,(r.observed||[]).join("\n")])));}
      catch(e){checks.textContent=e.message;}finally{check.disabled=false;}
    });
    dns.append(check,checks);content.append(panel("DNS для этого сервера",dns));
  }
  if(state.worker.configured){
    const test=mailForm([mailField("Куда отправить тестовое письмо","email","","email"),rootPassword()],"Отправить тестовое письмо",async d=>{
      await mailRequest("test",{email:d.email},d.operator_password);
      message("Запрос на отправку создан. Откройте ссылку из письма и подтвердите получение, затем обновите этот раздел.");
    });
    content.append(panel("Проверка доставки",test));
  }
  const p=state.policy;
  const policy=mailForm([mailCheck("Требовать подтверждения почты при регистрации","require_email",p.require_email),
    mailCheck("Разрешить самостоятельный сброс пароля","reset",p.reset),
    mailCheck("Отправлять приветственное письмо","welcome",p.welcome),
    mailCheck("Уведомлять об изменении пароля","notify",p.notify),
    mailCheck("Требовать уникальный почтовый адрес","unique",p.unique),
    mailField("Срок подтверждения (секунды, 3600–172800)","verify_ttl",p.verify_ttl,"number"),
    mailField("Срок сброса (секунды, 900–3600)","reset_ttl",p.reset_ttl,"number"),rootPassword()],
    "Сохранить политику",async (d,f)=>{
      const data={};for(const k of ["require_email","reset","welcome","notify","unique"])data[k]=f.elements[k].checked;
      data.verify_ttl=Number(d.verify_ttl);data.reset_ttl=Number(d.reset_ttl);
      await mailRequest("policy",data,d.operator_password);message("Политика сохранена.");
    });
  if(!p.ready)policy.prepend(el("p","Сначала подтвердите получение тестового письма. Обязательная проверка не отключается автоматически при сбое доставки.","muted"));
  content.append(panel("Политика регистрации и восстановления",policy));
  return content;
}
