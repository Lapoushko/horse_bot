# Голосовой сервер ESP32 Toy

## Стоимость и настройки

В режиме SpeechKit API v1 синтез стоит 1 342 ₽ за миллион символов с НДС по опубликованному российскому тарифу. При 10 000 озвученных репликах по 100 символов это около 1 342 ₽. Распознавание, генерация, Cloud Functions и хранилище оплачиваются отдельно. Тариф зависит от договора.

Синтез включается параметром `--enable-tts`. При отключённом синтезе приложение получает текст и использует системную озвучку. Команды без реплики обходятся без синтеза. Текст реплики ограничен 240 символами. Сервер выполняет одну попытку синтеза с таймаутом и при ошибке оставляет текст. Для длительных тестов можно включать синтез только в нужной конфигурации сервера. Для серии можно переиспользовать аудио фиксированных фраз и задать бюджет в Yandex Cloud.

Документация Yandex Cloud

- [Тарифы SpeechKit](https://aistudio.yandex.ru/ru/docs/speechkit/pricing)
- [Голоса и амплуа](https://aistudio.yandex.ru/ru/docs/speechkit/tts/voices)
- [Лимиты API Gateway](https://yandex.cloud/ru/docs/api-gateway/concepts/limits)

## Публикация из PowerShell

Установщик разворачивает три функции с именами `esp32-voice-v2-*` и переключает маршруты существующего шлюза. Он переносит параметры сеансов и привязки с прежней функции. Сохраняет текущую спецификацию шлюза для отката. Ресурсы создаёт пользователь, который запускает команду.

Открой папку проекта. Создай закрытый бакет истории без версионирования. Суффикс ниже генерируется один раз. Сохрани значение `$bucket` для следующих публикаций.

```powershell
Set-Location "$env:USERPROFILE\OneDrive\Documents\ChatGPT\игрушка esp32"
py .\mobile_cloud\test_voice_release.py
py -m pip install PyYAML

$folder = $env:TOY_FOLDER_ID
$bucket = 'esp32-toy-history-' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
$functions = yc serverless function list --folder-id $folder --format json | ConvertFrom-Json
$mobile = $functions | Where-Object name -eq 'esp32-mobile-api'
$mobileVersion = yc serverless function version get-by-tag --function-id $mobile.id --tag '$latest' --format json | ConvertFrom-Json
if (-not $mobileVersion.service_account_id) { throw 'Не найден сервисный аккаунт мобильной функции.' }
$acl = "grant-type=grant-type-account,grantee-id=$($mobileVersion.service_account_id),permission=permission-full-control"
yc storage bucket create --folder-id $folder --name $bucket --grants $acl
yc storage bucket update --name $bucket --lifecycle-rules-from-file .\mobile_cloud\dialogue_lifecycle.json
Write-Host "Бакет истории $bucket"
```

Отдельная группа логов опциональна. Сервер пишет метрики в стандартный журнал, если ID группы не указан. Если Cloud Logging вернул `Unavailable`, опубликуй без `--log-group-id`. В запросах к AI Studio и SpeechKit сервер передаёт флаг отключения логирования данных.

```powershell
py .\mobile_cloud\deploy_voice.py --history-bucket $bucket
```

Для отдельной группы используй существующий ID или создай группу. Передавай параметр только после успешного получения ID.

```powershell
$logs = yc logging group create --folder-id $folder --name esp32-toy-voice-timing --retention-period 168h --format json | ConvertFrom-Json
if ($logs.id) {
    py .\mobile_cloud\deploy_voice.py --history-bucket $bucket --log-group-id $logs.id
}
```

Для включения облачного синтеза выдай сервисному аккаунту распознавания роль `ai.speechkit-tts.user` и повтори установку с тем же бакетом и группой логов.

```powershell
$recognize = yc serverless function version get-by-tag --function-id $env:TOY_RECOGNIZE_ID --tag '$latest' --format json | ConvertFrom-Json
if (-not $recognize.service_account_id) { throw 'Не найден сервисный аккаунт распознавания.' }
yc resource-manager folder add-access-binding --id $folder --role ai.speechkit-tts.user --subject "serviceAccount:$($recognize.service_account_id)"
py .\mobile_cloud\deploy_voice.py --history-bucket $bucket --enable-tts
```

Для отключения синтеза повтори установку с прежними бакетом и группой логов без `--enable-tts`. Для срока хранения отличного от 24 часов передай `--history-ttl` в секундах от 60 до 86400.

## Проверка и откат

Используй HTTPS с вывода установки и действующий пароль владельца. Тест проверит диалог, настройки и сохранённый план «Световой танец» с первым параллельным шагом `dance` и `blink`, за которым идёт ещё один `blink`.

```powershell
$base = Read-Host 'Базовый HTTPS шлюза'
py .\mobile_cloud\verify_voice.py $base
py .\mobile_cloud\verify_voice.py $base --require-audio
if ($logs.id) { yc logging read --group-id $logs.id --since 15m }
```

Для проверки распознавания добавь `--pcm .\question.pcm`. Файл должен содержать вопрос для диалога в PCM16 LE mono 16 кГц длительностью до пяти секунд. Для очистки контекста перед новым проверочным запросом добавь `--clear-history`. Для проверки разных голосов и стилей сохрани их через настройки build 19 и повтори проверку.

Для отката используй ID шлюза и путь `Rollback spec` из установщика. Прежние функции продолжат обслуживать исходные маршруты. История и новые команды с озвучкой сохранятся в хранилище для следующего включения. Обычные команды и настройки профиля хранятся в прежних объектах.

```powershell
$gatewayId = Read-Host 'Gateway ID из установки'
$rollback = ".\mobile_cloud\rollback\$gatewayId.yaml"
yc serverless api-gateway update --id $gatewayId --spec $rollback
Invoke-RestMethod "$base/health"
```

## Контракт для Flutter 0.1 build 19

Используй прежний базовый HTTPS и `X-Toy-Session`. Вход, Bluetooth-привязка, обновление сеанса, получение профилей и прежние HTTP-маршруты поддерживаются. Для ответа с озвучкой используй `audio_wav`, когда поле присутствует. При отсутствии поля озвучивай `say` системным голосом. При `say: null` и отсутствии аудио реплики нет.

| Маршрут | Запрос и ответ |
|---|---|
| GET /v1/preferences?profile_id=… | Возвращает `profile_id`, `voice`, `style`. |
| PUT /v1/preferences | Принимает `profile_id`, `voice`, `style`. `voice` принимает `soft`, `bright`, `calm`. Основные значения `style` — `friendly`, `playful`, `concise`. Ранее сохранённые значения продолжают читаться. |
| POST /v1/dialogue | Принимает `profile_id` и либо `text`, либо `audio` в Base64 с PCM16 LE mono 16 кГц до пяти секунд. Поле `history` поддерживается для прежних клиентов. При активной серверной памяти сервер использует свой контекст. |
| DELETE /v1/dialogue/history?profile_id=… | Очищает историю авторизованного владельца по выбранному профилю. Ответ 200 с `{"status":"cleared"}`. Если сеанс старой BLE-привязки требует обновления, ответ 409 с `refresh_session_for_history`. |
| POST /v1/commands/resolve | Принимает прежние `profile_id` и `text`. Возвращает результат команды с озвучкой при её наличии. |
| GET /v1/commands?profile_id=… | Возвращает прежний список. Для команд с озвучкой дополнительно возвращает `say`. |
| PUT /v1/commands | Принимает прежний формат и необязательное `say` до 240 символов. При наличии `say` включи действие `say` в `steps`. Для плана с озвучкой допускается до 16 шагов и до 4 действий `say` с одной общей репликой. |

У `chat`, `command_unknown` и `execute` поле `say` содержит строку или `null`. При успешном включённом синтезе добавляется строка `audio_wav`. Она содержит Base64 без префикса, максимум 1 280 060 символов. Декодированный WAV содержит PCM16 LE mono 16 000 Гц и 44-байтовый заголовок. Лимит составляет 30 секунд и 960 044 байта. Если синтез отключён, завершился ошибкой или вернул аудио сверх лимита, поле отсутствует.

```json
{
  "text": "Световой танец",
  "status": "execute",
  "action": null,
  "say": "Смотри, как я умею!",
  "steps": [["blink", "say"], ["dance"]],
  "mode": "dialogue"
}
```

Исполнитель запускает действия внутри каждого шага одновременно и ждёт завершения всех перед следующим шагом. Build 19 уже разбирает `voiceSteps` и `audio_wav`. В ветке передачи голосового плана на плату приложение отправляет все исходные шаги. Ветка с `speechAfter` воспроизводит речь и движение отдельно, поэтому её фактическую параллельность нужно проверять отдельно.

| Голос | SpeechKit API v1 |
|---|---|
| `soft` | `marina` с амплуа `friendly` и скоростью 0,95 |
| `bright` | `jane` с амплуа `good` и скоростью 1,08 |
| `calm` | `marina` с амплуа `neutral` и скоростью 0,87 |

Память содержит максимум пять пар за последние 24 часа. Вход владельца и BLE-привязки получают отдельные пространства. При BLE история привязана к устройству и конкретной установке приложения. Ранее выпущенный BLE-токен продолжает работать, а серверная память начнёт использоваться после обновления через прежний маршрут. Бакет физически очищает неактивные объекты по правилу жизненного цикла. Ошибка чтения истории возвращает 503, а при сбое записи уже сформированный ответ доставляется приложению.
