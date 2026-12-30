# Мобильный API ESP32

## Local setup (Windows PowerShell, repository root)

Use Python 3.14. Server functions use the standard library. PyYAML is for deployment and tests.
The remaining packages support Windows audio and USB. Tests use synthetic data and require no cloud login.

~~~powershell
py -m venv .venv-server
. .\.venv-server\Scripts\Activate.ps1
python -m pip install -r mobile_cloud/requirements.txt
python mobile_cloud/test_voice_release.py
python test_profile_style.py
python toy_mobile_bridge.py --help
python toy_usb_sequence.py --help
~~~

Run the suites as separate processes because the style tests replace modules in sys.modules.
For connected operation, authenticate with yc and set these variables in the same shell.
Use private function IDs (20 lowercase letters or digits), not API keys or gateway URLs.

~~~powershell
$env:TOY_RECOGNIZE_ID = Read-Host 'Recognition function ID'
$env:TOY_ADMIN_ID = Read-Host 'Preferences/admin function ID'
$env:TOY_FOLDER_ID = Read-Host 'Cloud folder ID'
~~~

- Run one launcher at a time from the root with PowerShell, e.g. .\run\Start-dialogue-cloud.cmd
- Start-dialogue.cmd expects models/vosk-model-small-ru-0.22/am/final.mdl and the rest of the unpacked Vosk model. Both clients use Windows audio. Install a Russian System.Speech voice.
- Start-commands.cmd opens the loopback editor. Start-settings.cmd manages preferences.
- python toy_mobile_bridge.py runs the loopback HTTP bridge. For Android USB use adb reverse tcp:8766 tcp:8766.
- python toy_usb_sequence.py --port COM6 --demo sends a local plan to a connected board. Replace COM6. The validator lives in sequence_server/profiles.py.
- python toy_voice_mic.py --list-mics lists input devices. Audio created with --check-mic stays private.

## Cloud prerequisites

[Flutter contract](FLUTTER_API_SPEC.md) uses a placeholder host. Set the client base to your HTTPS gateway.
Package voice_server contents at ZIP root. Private handlers are index.handler and preferences_api.handler.
Both need PROFILE_BUCKET and service accounts with appropriate storage permissions. Recognition needs model and speech access.
The installer assumes these functions already exist. deploy.py provisions mobile_api.handler and rotates credentials.
Use deploy_voice.py for upgrades with the original function IDs, a private history bucket and an existing mobile gateway.
For direct PC calls after upgrading, select the newly deployed recognition and admin IDs.
Keep deployment output, device keys and rollback files private. The following commands modify cloud resources.


Настройка голосов, история и публикация голосового сервера описаны в [VOICE_RELEASE.md](VOICE_RELEASE.md).

После входа в Yandex Cloud CLI выполни в PowerShell из папки проекта:

```powershell
py .\mobile_cloud\deploy.py --deploy
```

Скрипт создаёт API Gateway и приватную функцию в каталоге esp32-toy. Он проверяет наличие двух прежних функций, даёт отдельному сервисному аккаунту право их вызывать, публикует шлюз и проверяет HTTPS, вход, запрет доступа к другому профилю и чтение настроек. Сами прежние версии функций не переопубликовываются.

Используй напечатанный HTTPS как Base URL. Логин owner-demo и сгенерированный пароль предназначены для одного тестового владельца профиля demo-light. Пароль вводится в приложении и не зашивается в сборку. Повторный запуск установки выпускает новый пароль и завершает существующие сеансы.

## Контракт для Flutter

| Запрос | Данные |
|---|---|
| GET /health | Доступность API |
| POST /v1/auth/login | JSON с username и password. Ответ access_token, token_type, expires_in в секундах и profiles. |
| GET /v1/profiles | JSON с массивом profiles. |
| POST /v1/commands/resolve | JSON с profile_id и text. Формат ответа соответствует USB-мосту. |
| POST /v1/dialogue | JSON с profile_id, history и одним полем text либо audio. Формат аудио соответствует toy-recognize. |
| GET /v1/commands?profile_id=demo-light | Список команд |
| PUT /v1/commands | profile_id, phrase и steps |
| GET /v1/preferences?profile_id=demo-light | Голос и стиль |
| PUT /v1/preferences | profile_id, voice и style |

На запросы после входа добавляй заголовок X-Toy-Session с access_token. Время сеанса составляет 12 часов. При 401 покажи экран входа. При 403 у пользователя нет доступа к профилю.

Этот комплект предназначен для закрытого теста с одним заданным владельцем. Саморегистрация, восстановление пароля и управление владельцами в интерфейсе пока не реализованы.

## Привязка по Bluetooth без ввода пароля

Режим предназначен для одного заранее зарегистрированного тестового устройства.
Сервер связывает его только с профилем demo-light. Обычный вход владельца остаётся доступен.
Для теста подготовь закрытый файл ключа вне проекта и выполни:

```powershell
py .\mobile_cloud\deploy.py --deploy --pair-device esp32-demo-01 --device-key-file "$env:LOCALAPPDATA\ESP32-Toy\esp32-demo-01.key"
```

При первом запуске создаётся ключ из 32 случайных байтов, записанный как 64 строчных hex-символа.
Тот же ключ нужно записать в конкретную плату при настройке прошивки. Файл ключа хранится на ПК,
а значение передаётся только в конфигурацию сервера и платы. В код Flutter, общий репозиторий
и сообщения помещать его нельзя. При повторном запуске используется тот же файл ключа.
Установщик обновляет существующий шлюз и выводит его базовый HTTPS-адрес. Как и прежде,
повторная публикация меняет тестовый пароль и сбрасывает действующие сеансы.

### Первый запуск Flutter

1. Считать по BLE идентификатор устройства (для теста esp32-demo-01).
2. Создать случайные 32 байта verifier. Отправить POST /v1/pairing/start с полями
   device_id и verifier_hash (SHA-256 от исходных 32 байтов, 64 строчных hex-символа).
   Ответ содержит challenge, nonce и expires_in (120 секунд).
3. Передать на плату по BLE только nonce. Дождаться действия пользователя на плате.
   Приложение получает proof с платы, но не её ключ.
4. Отправить POST /v1/pairing/finish с challenge, verifier (64 строчных hex-символа) и proof.
   Ответ содержит access_token, profiles и refresh_token. Сохранить verifier и refresh_token
   в защищённом хранилище телефона. Для API передавать access_token в X-Toy-Session.
5. Если access_token истёк, выполнить POST /v1/auth/refresh с refresh_token и verifier.
   Сервер вернёт новый access_token без кнопки и экрана входа. Первую привязку повторять
   после истечения 30 дней, стирания данных приложения или ротации серверного ключа.

### Что реализовать на ESP32

Плата сообщает свой device_id и принимает nonce по BLE. После локального подтверждения кнопкой
она вычисляет HMAC-SHA-256 с ключом устройства (исходные 32 байта). Сообщение состоит из ASCII
`esp32-toy-pair-v1:<device_id>:<nonce>`, без пробелов и перевода строки. Возвращается proof
в виде 64 строчных hex-символов. Прошивка должна подписывать только один запрос на физическое
подтверждение и сбрасывать ожидание при отключении BLE. Формат GATT и фрагментация передаваемых
строк согласуются между прошивкой и Flutter.

Сервер проверяет подпись, срок вызова и связь с секретом приложения. Повтор того же запроса от
того же приложения в течение 120 секунд допустим. Передачи прав между владельцами и реестра
серийных устройств в этом тестовом режиме нет.

## SITE=1 · ESP32 v4

[Сервер доставки и миграция](../site_server/README.md) · [Контракт Flutter](SITE_API.md) · [Задание Flutter](FLUTTER_SITE_PROMPT.md)

## DEVICE=1 · автономный режим

[Бинарный диалог, настройки Flutter и публикация](DEVICE_API.md)
