import argparse
from http.server import ThreadingHTTPServer
from threading import Lock

from toy_commands_sequence import (
    LOOPBACK,
    RECOGNIZE_URL,
    CommandsHandler,
    ServiceError,
    cloud_call,
    iam_token,
    valid_profile,
    valid_text,
)


class MobileHandler(CommandsHandler):
    def setup(self):
        self.request.settimeout(8)
        super().setup()

    def dispatch(self, method):
        try:
            if self.headers.get("Host") != self.server.local_host or self.headers.get("Origin"):
                raise ServiceError(403, "Этот адрес используется приложением через USB.")
            if method != "POST" or self.path != "/v1/commands/resolve":
                raise ServiceError(404, "Маршрут не найден.")

            data = self.read_json()
            profile = valid_profile(data.get("profile_id"))
            text = valid_text(data.get("text"), 300)
            if not self.server.request_lock.acquire(blocking=False):
                raise ServiceError(429, "Предыдущий запрос ещё обрабатывается.")
            try:
                token = self.server.token
                try:
                    result = self.resolve_phrase(token, profile, text)
                except ServiceError as error:
                    if error.status not in (401, 403):
                        raise
                    self.server.token = iam_token()
                    result = self.resolve_phrase(self.server.token, profile, text)
            finally:
                self.server.request_lock.release()
            self.json_reply(result)
        except ServiceError as error:
            self.json_reply({"error": str(error)}, error.status)
        except (RuntimeError, OSError):
            self.json_reply({"error": "Не удалось связаться с облаком с этого ПК."}, 502)

    @staticmethod
    def resolve_phrase(token, profile, text):
        result = cloud_call(RECOGNIZE_URL, "POST", token, {"profile_id": profile, "text": text})
        if result.get("status") not in ("execute", "command_unknown", "ignored"):
            raise ServiceError(502, "Неизвестный ответ функции.")
        return result


def make_server(port, token):
    server = ThreadingHTTPServer((LOOPBACK, port), MobileHandler)
    server.local_host = f"{LOOPBACK}:{server.server_port}"
    server.request_lock = Lock()
    server.token = token
    return server


def main():
    parser = argparse.ArgumentParser(description="Сервер для локальной проверки Android через USB.")
    parser.add_argument("--port", type=int, default=8766)
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("Порт должен быть от 1 до 65535.")

    try:
        server = make_server(args.port, iam_token())
    except (RuntimeError, OSError) as error:
        parser.exit(1, f"Не удалось запустить сервер: {error}\n")
    with server:
        print(f"Готово: http://{server.local_host}. Для остановки нажми Ctrl+C.", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
