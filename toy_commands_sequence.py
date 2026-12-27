import os
import argparse
import json
import subprocess
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener


ADMIN_URL = "https://functions.yandexcloud.net/" + os.getenv("TOY_ADMIN_ID", "missing-TOY_ADMIN_ID")
RECOGNIZE_URL = "https://functions.yandexcloud.net/" + os.getenv("TOY_RECOGNIZE_ID", "missing-TOY_RECOGNIZE_ID")
PROFILES = {"demo-light", "demo-dance"}
LOOPBACK = "127.0.0.1"

PAGE = """<!doctype html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Команды игрушки</title>
  <link rel="stylesheet" href="/style.css">
  <script src="/app.js" defer></script>
</head>
<body>
<main>
  <header>
    <div>
      <h1>Команды игрушки</h1>
      <p>У каждой игрушки свой список фраз и действий.</p>
    </div>
    <label for="profile">Игрушка
      <select id="profile">
        <option value="demo-light">Свет · demo-light</option>
        <option value="demo-dance">Танец · demo-dance</option>
      </select>
    </label>
  </header>

  <div class="columns">
    <section class="card commands" aria-labelledby="commands-title">
      <h2 id="commands-title">Сохранённые команды</h2>
      <p id="list-status" role="status"></p>
      <ul id="command-list"></ul>
    </section>

    <div class="tools">
      <section class="card" aria-labelledby="form-title">
        <h2 id="form-title">Новая команда</h2>
        <form id="command-form">
          <label for="phrase">Фраза
            <input id="phrase" name="phrase" type="text" maxlength="100"
                   placeholder="Например, Комета" required>
          </label>
          <fieldset id="steps-editor">
            <legend>Шаги команды</legend>
            <p class="step-help">Действия в одном шаге запускаются вместе. Следующий шаг начнётся после завершения всех текущих действий.</p>
            <div id="steps"></div>
            <button type="button" class="secondary" id="add-step">Добавить шаг</button>
          </fieldset>
          <div class="buttons">
            <button type="submit" id="save">Сохранить</button>
            <button type="button" class="secondary" id="cancel" hidden>Отмена</button>
          </div>
          <p id="save-status" class="feedback" role="status"></p>
        </form>
      </section>

      <section class="card" aria-labelledby="check-title">
        <h2 id="check-title">Проверить фразу</h2>
        <form id="check-form">
          <label for="check-text">Что услышит игрушка
            <input id="check-text" name="text" maxlength="300" required
                   placeholder="Например, давай потанцуем">
          </label>
          <button type="submit" id="check" class="secondary">Проверить</button>
          <p id="check-status" class="feedback" role="status"></p>
        </form>
      </section>
    </div>
  </div>
</main>
</body>
</html>
"""

STYLE = """
:root {
  color-scheme: light;
  --paper: #f7f6f2;
  --ink: #1c2523;
  --muted: #4a5a55;
  --accent: #145844;
  --accent-pale: #eaf3ed;
  --line: #d7dfd9;
  --error: #952e30;
  font: 16px/1.45 "Segoe UI", system-ui, sans-serif;
}
*, *::before, *::after { box-sizing: border-box; }
body { margin: 0; background: var(--paper); color: var(--ink); }
main { max-width: 1040px; margin: 0 auto; padding: 48px 24px; }
header {
  display: flex; justify-content: space-between; align-items: end;
  gap: 24px; padding-bottom: 24px; margin-bottom: 24px;
  border-bottom: 1px solid var(--line);
}
h1 { margin: 0; font-size: clamp(2rem, 5vw, 2.8rem); line-height: 1.15; }
h2 { margin: 0 0 14px; font-size: 1.24rem; }
p { color: var(--muted); margin: 8px 0 0; }
.columns { display: grid; grid-template-columns: minmax(0, 1.35fr) minmax(0, 1fr); gap: 18px; }
.tools { display: grid; align-content: start; gap: 18px; }
.card { background: white; border: 1px solid var(--line); border-radius: 14px; padding: 22px; }
.commands { align-self: start; min-height: 190px; }
form { display: grid; gap: 12px; }
label { display: grid; gap: 6px; font-size: .9rem; font-weight: 600; }
input, select, button { font: inherit; }
input, select {
  width: 100%; color: var(--ink); background: white; min-height: 42px;
  border: 1px solid #aebcb3; border-radius: 8px; padding: 7px 10px;
}
input[readonly] { background: #f1f3f0; }
button {
  justify-self: start; padding: 8px 14px; border-radius: 8px;
  border: 1px solid var(--accent); background: var(--accent);
  color: white; font-weight: 600; cursor: pointer;
}
button.secondary { color: var(--accent); background: white; }
button:disabled, select:disabled, input:disabled { opacity: .65; cursor: wait; }
button:hover:enabled { filter: brightness(.91); }
button:focus-visible, input:focus-visible, select:focus-visible {
  outline: 3px solid #2b7690; outline-offset: 3px;
}
.buttons { display: flex; gap: 10px; align-items: center; }
.feedback { margin: 0; overflow-wrap: anywhere; }
.feedback:empty, #list-status:empty { display: none; }
[data-tone="ok"] { color: var(--accent); }
[data-tone="error"] { color: var(--error); }
ul { padding: 0; margin: 0; list-style: none; }
li { display: flex; justify-content: space-between; align-items: center; gap: 10px; padding: 12px 0; }
li + li { border-top: 1px solid var(--line); }
.phrase { display: block; font-weight: 650; overflow-wrap: anywhere; }
.action { display: inline-block; margin-top: 4px; padding: 2px 7px; color: var(--accent);
  background: var(--accent-pale); border-radius: 5px; font-size: .85rem; overflow-wrap: anywhere; }
fieldset { min-width: 0; border: 0; margin: 0; padding: 0; }
legend { padding: 0; font-size: .9rem; font-weight: 650; }
.step-help { margin: 3px 0 11px; font-size: .85rem; }
.step {
  display: grid; gap: 7px; margin: 0 0 10px; padding: 8px 10px 11px;
  border: 1px solid var(--line); border-radius: 8px;
}
.step legend { padding: 0 4px; color: var(--muted); }
.choice { display: flex; align-items: center; gap: 8px; font-weight: 400; }
.choice input { width: auto; min-height: 0; margin: 0; accent-color: var(--accent); }
.step button { font-size: .82rem; padding: 3px 8px; }
@media (max-width: 670px) {
  main { padding: 28px 16px; }
  header { align-items: start; flex-direction: column; gap: 14px; }
  .columns { grid-template-columns: 1fr; }
}
"""

SCRIPT = """
const profile = document.querySelector("#profile");
const commands = document.querySelector("#command-list");
const listStatus = document.querySelector("#list-status");
const commandForm = document.querySelector("#command-form");
const formTitle = document.querySelector("#form-title");
const phrase = document.querySelector("#phrase");
const stepsEditor = document.querySelector("#steps-editor");
const steps = document.querySelector("#steps");
const addStep = document.querySelector("#add-step");
const save = document.querySelector("#save");
const cancel = document.querySelector("#cancel");
const saveStatus = document.querySelector("#save-status");
const checkForm = document.querySelector("#check-form");
const check = document.querySelector("#check");
const checkText = document.querySelector("#check-text");
const checkStatus = document.querySelector("#check-status");
const labels = new Map([["dance", "Танцевать"], ["blink", "Мигать огнями"]]);
let listRequest = 0;
let draftSteps = [[]];

function message(element, text, tone = "") {
  element.textContent = text;
  element.dataset.tone = tone;
}

async function api(url, method = "GET", data) {
  const options = { method };
  if (data) {
    options.headers = { "Content-Type": "application/json" };
    options.body = JSON.stringify(data);
  }
  const result = await fetch(url, options);
  const body = await result.json();
  if (!result.ok) throw new Error(body.error || "Запрос не выполнен.");
  return body;
}

function resetForm() {
  commandForm.reset();
  draftSteps = [[]];
  renderSteps();
  phrase.readOnly = false;
  cancel.hidden = true;
  formTitle.textContent = "Новая команда";
}

function stepsFor(record) {
  if (Array.isArray(record.steps) && record.steps.length) return record.steps;
  return record.action ? [[record.action]] : [];
}

function planText(record) {
  return stepsFor(record).map(step =>
    step.map(action => labels.get(action) || action).join(" + ")
  ).join(" → ");
}

function renderSteps() {
  const rows = draftSteps.map((step, index) => {
    const row = document.createElement("fieldset");
    row.className = "step";
    const title = document.createElement("legend");
    title.textContent = `Шаг ${index + 1}`;
    row.append(title);
    for (const [action, name] of labels) {
      const option = document.createElement("label");
      option.className = "choice";
      const checkbox = document.createElement("input");
      checkbox.type = "checkbox";
      checkbox.checked = step.includes(action);
      checkbox.addEventListener("change", () => {
        draftSteps[index] = Array.from(row.querySelectorAll("input"))
          .filter(input => input.checked).map(input => input.value);
      });
      checkbox.value = action;
      option.append(checkbox, document.createTextNode(name));
      row.append(option);
    }
    if (draftSteps.length > 1) {
      const remove = document.createElement("button");
      remove.type = "button";
      remove.className = "secondary";
      remove.textContent = "Убрать шаг";
      remove.setAttribute("aria-label", `Убрать шаг ${index + 1}`);
      remove.addEventListener("click", () => {
        draftSteps.splice(index, 1);
        renderSteps();
        const remaining = steps.children[Math.min(index, steps.children.length - 1)];
        remaining.querySelector("input").focus();
      });
      row.append(remove);
    }
    return row;
  });
  steps.replaceChildren(...rows);
}

addStep.addEventListener("click", () => {
  draftSteps.push([]);
  renderSteps();
  steps.lastElementChild.querySelector("input").focus();
});

function commandItem(command) {
  const row = document.createElement("li");
  const details = document.createElement("div");
  const title = document.createElement("span");
  title.className = "phrase";
  title.textContent = command.phrase;
  const label = document.createElement("span");
  label.className = "action";
  label.textContent = planText(command);
  details.append(title, label);
  const edit = document.createElement("button");
  edit.type = "button";
  edit.className = "secondary";
  edit.textContent = "Изменить";
  edit.setAttribute("aria-label", `Изменить шаги для фразы «${command.phrase}»`);
  edit.addEventListener("click", () => {
    if (save.disabled) return;
    phrase.value = command.phrase;
    draftSteps = stepsFor(command).map(step => [...step]);
    renderSteps();
    phrase.readOnly = true;
    cancel.hidden = false;
    formTitle.textContent = "Изменить команду";
    message(saveStatus, "");
    steps.querySelector("input").focus();
  });
  row.append(details, edit);
  return row;
}

async function loadCommands() {
  const request = ++listRequest;
  commands.replaceChildren();
  message(listStatus, "Загружаю команды…");
  try {
    const data = await api("/api/commands?" + new URLSearchParams({profile_id: profile.value}));
    if (request !== listRequest) return;
    message(listStatus, data.commands.length ? "" : "Здесь пока нет сохранённых команд.");
    commands.replaceChildren(...data.commands.map(commandItem));
  } catch (error) {
    if (request === listRequest) message(listStatus, error.message, "error");
  }
}

profile.addEventListener("change", () => {
  resetForm();
  message(saveStatus, "");
  message(checkStatus, "");
  loadCommands();
});

cancel.addEventListener("click", () => {
  resetForm();
  message(saveStatus, "");
  phrase.focus();
});

commandForm.addEventListener("submit", async event => {
  event.preventDefault();
  if (save.disabled) return;
  const data = { profile_id: profile.value, phrase: phrase.value.trim(), steps: draftSteps };
  if (!data.phrase) {
    message(saveStatus, "Введи фразу.", "error");
    return;
  }
  if (draftSteps.some(step => !step.length)) {
    message(saveStatus, "Выбери хотя бы одно действие в каждом шаге.", "error");
    return;
  }
  save.disabled = profile.disabled = cancel.disabled = phrase.disabled = stepsEditor.disabled = true;
  message(saveStatus, "Сохраняю…");
  try {
    const result = await api("/api/commands", "PUT", data);
    checkText.value = result.phrase;
    resetForm();
    message(checkStatus, "");
    message(saveStatus, `Команда «${result.phrase}» сохранена.`, "ok");
    await loadCommands();
  } catch (error) {
    message(saveStatus, error.message, "error");
  } finally {
    save.disabled = profile.disabled = cancel.disabled = phrase.disabled = stepsEditor.disabled = false;
  }
});

checkForm.addEventListener("submit", async event => {
  event.preventDefault();
  if (check.disabled) return;
  const selected = profile.value;
  const text = checkText.value.trim();
  if (!text) {
    message(checkStatus, "Введи фразу для проверки.", "error");
    return;
  }
  check.disabled = true;
  message(checkStatus, "Проверяю…");
  try {
    const result = await api("/api/check", "POST", { profile_id: selected, text });
    if (selected !== profile.value) return;
    if (result.status === "execute") {
      message(checkStatus, "Выполнится " + planText(result), "ok");
    } else if (result.status === "command_unknown") {
      message(checkStatus, "У этой игрушки такой команды пока нет.");
    } else {
      message(checkStatus, "Фраза пропущена.");
    }
  } catch (error) {
    if (selected === profile.value) message(checkStatus, error.message, "error");
  } finally {
    check.disabled = false;
  }
});

renderSteps();
loadCommands();
"""

ASSETS = {
    "/": ("text/html; charset=utf-8", PAGE),
    "/style.css": ("text/css; charset=utf-8", STYLE),
    "/app.js": ("text/javascript; charset=utf-8", SCRIPT),
}


class ServiceError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


CLOUD_HTTP = build_opener(NoRedirect())


def iam_token():
    try:
        result = subprocess.run(
            ["yc", "iam", "create-token"],
            capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=40,
        )
    except FileNotFoundError as error:
        raise RuntimeError("Команда yc не найдена в PATH.") from error
    except subprocess.TimeoutExpired as error:
        raise RuntimeError("Yandex Cloud не ответил на запрос авторизации.") from error
    token = result.stdout.strip()
    if result.returncode or len(token.split()) != 1:
        raise RuntimeError("Не удалось получить IAM-токен. Проверь вход через yc init.")
    return token


def cloud_call(url, method, token, data=None):
    body = json.dumps(data, ensure_ascii=False).encode("utf-8") if data is not None else None
    headers = {"Authorization": f"Bearer {token}"}
    if body is not None:
        headers["Content-Type"] = "application/json; charset=utf-8"
    request = Request(url, method=method, headers=headers, data=body)
    try:
        with CLOUD_HTTP.open(request, timeout=32) as reply:
            result = json.load(reply)
        if not isinstance(result, dict):
            raise ValueError("Expected object")
        return result
    except HTTPError as error:
        if error.code in (401, 403):
            raise ServiceError(
                error.code, "Yandex Cloud отклонил запрос. Проверь свой вход через yc init и перезапусти страницу настроек."
            ) from error
        if error.code == 409:
            raise ServiceError(409, "Профиль обновился. Попробуй сохранить ещё раз.") from error
        raise ServiceError(error.code, f"Функция Yandex Cloud вернула HTTP {error.code}.") from error
    except (URLError, TimeoutError, ValueError) as error:
        raise ServiceError(502, "Не удалось получить ответ от Yandex Cloud.") from error


def valid_profile(value):
    if not isinstance(value, str) or value not in PROFILES:
        raise ServiceError(400, "Выбери игрушку из списка.")
    return value


def valid_text(value, limit):
    if not isinstance(value, str) or len(value) > limit or not any(c.isalnum() for c in value):
        raise ServiceError(400, f"Введи фразу длиной до {limit} символов.")
    return value.strip()


class CommandsHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def reply(self, body, content_type, status=200):
        content = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
        )
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def json_reply(self, data, status=200):
        self.reply(json.dumps(data, ensure_ascii=False), "application/json; charset=utf-8", status)

    def read_json(self):
        if self.headers.get_content_type() != "application/json":
            raise ServiceError(415, "Ожидается JSON.")
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 8192:
                raise ValueError("Invalid content length")
            data = json.loads(self.rfile.read(length))
            if not isinstance(data, dict):
                raise ValueError("Expected object")
        except ValueError as error:
            raise ServiceError(400, "Не удалось прочитать данные формы.") from error
        return data

    def dispatch(self, method):
        try:
            if self.headers.get("Host") != self.server.local_host:
                raise ServiceError(403, "Открой страницу по локальному адресу из терминала.")
            if method != "GET" and self.headers.get("Origin") != self.server.origin:
                raise ServiceError(403, "Изменять команды можно только со страницы настроек.")

            target = urlsplit(self.path)
            if method == "GET" and target.path in ASSETS:
                kind, body = ASSETS[target.path]
                self.reply(body, kind)
                return

            token = self.server.token
            if method == "GET" and target.path == "/api/commands":
                query = parse_qs(target.query)
                profile = valid_profile(query.get("profile_id", [""])[0])
                url = ADMIN_URL + "?" + urlencode({"profile_id": profile})
                result = cloud_call(url, "GET", token)
                if not isinstance(result.get("commands"), list):
                    raise ServiceError(502, "Функция вернула неполный список команд.")
            elif method == "PUT" and target.path == "/api/commands":
                data = self.read_json()
                profile = valid_profile(data.get("profile_id"))
                phrase = valid_text(data.get("phrase"), 100)
                steps = data.get("steps")
                if not isinstance(steps, list) or not steps:
                    raise ServiceError(400, "Добавь хотя бы один шаг.")
                result = cloud_call(
                    ADMIN_URL, "PUT", token,
                    {"profile_id": profile, "phrase": phrase, "steps": steps},
                )
                if result.get("status") != "saved":
                    raise ServiceError(502, "Сервер не подтвердил сохранение.")
            elif method == "POST" and target.path == "/api/check":
                data = self.read_json()
                profile = valid_profile(data.get("profile_id"))
                text = valid_text(data.get("text"), 300)
                result = cloud_call(
                    RECOGNIZE_URL, "POST", token, {"profile_id": profile, "text": text}
                )
                if result.get("status") not in ("execute", "command_unknown", "ignored"):
                    raise ServiceError(502, "Сервер вернул неизвестный результат проверки.")
            else:
                raise ServiceError(404, "Страница не найдена.")
            self.json_reply(result)
        except ServiceError as error:
            self.json_reply({"error": str(error)}, error.status)

    def do_GET(self):
        self.dispatch("GET")

    def do_PUT(self):
        self.dispatch("PUT")

    def do_POST(self):
        self.dispatch("POST")


def make_server(port, token):
    server = ThreadingHTTPServer((LOOPBACK, port), CommandsHandler)
    server.local_host = f"{LOOPBACK}:{server.server_port}"
    server.origin = f"http://{server.local_host}"
    server.token = token
    return server


def main():
    parser = argparse.ArgumentParser(description="Локальная страница настройки команд игрушки.")
    parser.add_argument("--port", type=int, default=8765, help="Порт страницы на этом ПК.")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Порт должен быть от 1 до 65535.")

    try:
        token = iam_token()
        server = make_server(args.port, token)
    except (OSError, RuntimeError) as error:
        parser.exit(1, f"Не удалось открыть страницу: {error}\n")

    with server:
        print(f"Страница настроек: {server.origin}", flush=True)
        print("Для остановки нажми Ctrl+C.", flush=True)
        webbrowser.open(server.origin)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            print("\nСтраница настроек остановлена.")


if __name__ == "__main__":
    main()
