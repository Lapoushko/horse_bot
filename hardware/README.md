# Horse Bot · ESP32-S3

[Проект v4 — сайты и маршруты SITE=1](SITE_ACTIONS.md)

Основная прошивка — [hardware/esp32_wifi_test/esp32_wifi_test.ino](esp32_wifi_test/esp32_wifi_test.ino).
В каталоге скетча находятся его заголовки и таблица разделов. Имя
`esp32_wifi_test` сохранилось от первого прототипа. Эта версия управляет
кнопкой, микрофоном CU21, усилителем MAX98357A, дисплеем GC9A01 и RGB.
Она принимает планы и готовую речь от телефона. Для действия `dance`
используется таймер. Управление приводами пока не реализовано.

## Сборка из корня чистого клона

Целевая плата ESP32S3 Dev Module, N16R8, flash 16 МБ, PSRAM 8 МБ OPI,
USB CDC On Boot Disabled, монитор через USB-UART 115200. Настройка
`huge_app` задаёт лимит приложения. Скетч поставляет собственный
[partitions.csv](esp32_wifi_test/partitions.csv) с двумя слотами по 3 МиБ.
Сохраняйте его рядом с INO. Сверьте [распиновку](PINOUT.md) до подключения.

Проверено с Arduino CLI 1.6.0 и ядром Espressif 4.0.0. В PowerShell
после установки Arduino CLI в PATH выполните следующие команды.
Используйте обычные кавычки вокруг FQBN.

```powershell
$index = 'https://espressif.github.io/arduino-esp32/package_esp32_index.json'
arduino-cli core update-index --additional-urls $index
arduino-cli core install esp32:esp32@4.0.0 --additional-urls $index
arduino-cli lib update-index
arduino-cli lib install "Adafruit BusIO@1.17.4"
arduino-cli lib install "Adafruit GFX Library@2.0.0"
arduino-cli lib install "Adafruit GC9A01A@1.2.0"
$board = 'esp32:esp32:esp32s3:FlashSize=16M,PSRAM=opi,CDCOnBoot=default,PartitionScheme=huge_app'
arduino-cli compile --fqbn $board hardware/esp32_wifi_test
```

WiFi, Network, BLE, Preferences, SPI, ESP_I2S, cJSON и PSA Crypto входят
в поставку ядра. Для сборки не нужны плата, приложение, сервер и ключи.
При отсутствии настроек сети остаются USB и BLE. Для работы с роутером
скопируйте [wifi_example.h](esp32_wifi_test/wifi_example.h) в
`hardware/esp32_wifi_test/wifi_local.h`, задайте SSID сети 2,4 ГГц и пароль
только в локальной копии и пересоберите. Не публикуйте бинарники с настройками.

С версии 3 после привязки можно [настроить роутер по BLE](WIFI_SETUP.md) без пересборки.

## Первый запуск на стенде

Только для подготовленной платы и после проверки порта. Загрузка заменяет
прошивку и таблицу разделов. Не включайте стирание всей флеш-памяти.
При занятом порте закройте Serial Monitor. В примере замените COM6 на свой порт.

```powershell
arduino-cli board list
arduino-cli compile --fqbn $board --upload --port COM6 hardware/esp32_wifi_test
arduino-cli monitor --port COM6 --config baudrate=115200
```

В терминале отправляйте строки с LF. Проверьте `CAPS`, `WIFI STATUS`,
`PAIR STATUS`, `AUDIO STATUS` и `FACE DEMO`. В режиме LOCAL два коротких
нажатия GPIO4 начинают и заканчивают запись с локальным повтором. Для диалога
телефон авторизуется, запрашивает `CAPS`, отправляет `PROTO 2` и `AUDIO DIALOG`.
Поддержку MUDP проверяйте именно через авторизованный TCP. По USB флаг равен нулю.

## Утилиты и проверки

Нужны Python 3.11+ с pyserial 3.5 и Node.js 20+ для UDP и OTA.
Проверенные версии Python 3.14.7 и Node.js 24.21.0.

```powershell
python -m pip install -r hardware/requirements.txt
python -B hardware/test_offline.py -v
node --check hardware/toy_ota.mjs
python hardware/make_test_audio.py
```

Генератор создаёт два разных пятисекундных тестовых тона PCM16 LE mono
16 кГц в `hardware/hello.wav` и `hardware/hello_pavel.wav`. Существующие
файлы пропускает. Исторические имена сохранены для стендов. Личные записи
не входят в репозиторий.

Остальные тесты требуют физической платы. Освободите COM-порт и отключите
приложение. Открытие порта может сбросить устройство. Стенды могут изменять
громкость, заменять запись в ОЗУ или воспроизводить звук.

| Команда из корня | Назначение |
|---|---|
| `python hardware/toy_usb_sequence.py --port COM6 --demo` | План через USB без облака. Для опционального режима --text нужны yc и доверенный HTTPS-адрес TOY_RECOGNIZE_URL |
| `python hardware/read_microphone_wav.py --port COM6 hardware/local.wav` | Локальная запись с микрофона |
| `python hardware/send_voice.py hardware/hello.wav --port COM6 --volume 35` | Передача WAV по локальной сети |
| `python hardware/stream_bench.py COM6` | Поток, отмена, несколько реплик, повторные циклы |
| `python hardware/raw_mic_bench.py COM6` | Сверка MIC RAW |
| `python hardware/mic_udp_bench.py COM6` | Сверка MUDP с MIC READ |
| `python hardware/udp_audio_bench.py COM6` | Поток ответа UDP. Дополнительно --compare или --dialog |

Отдельные диагностические скетчи `esp32_usb_check`, `esp32_microphone_test`,
`esp32_speaker_test` и `round_test` собираются той же командой compile
с заменой пути. Для симулятора кнопки выполните
`arduino-cli compile --fqbn $board --output-dir hardware/wokwi-button/build hardware/wokwi-button`,
затем `Copy-Item hardware/wokwi-button/build/wokwi-button.ino.bin hardware/wokwi-button/firmware.bin`.
Откройте каталог с [wokwi.toml](wokwi-button/wokwi.toml). Диагностические
скетчи без локальной таблицы разделов не загружайте поверх основной прошивки
без проверки разметки.

## Контракты

- [Привязка, авторизация, BLE NUS, TCP, планы и WAV v2](PROTOCOL_V2.md)
- [Потоковый ответ](STREAMING_EXTENSION.md) и [UDP, MUDP, MIC RAW](UDP_AUDIO.md)
- [Совместимость v1](VOICE_PROTOCOL.md)
- [Проверка CLOUD PROOF](CLOUD_PAIR_BENCH.md) для демонстрационного ID `esp32-demo-01`
- [Автообновление из dev](AUTO_OTA.md) после переноса Wi-Fi в NVS
- [Обслуживание OTA](OTA.md) с отдельным ключом вне репозитория

Порты по Wi-Fi — обнаружение UDP 4210, управление TCP 4211, звук на плату
UDP 4212, звук с микрофона UDP 4213. Предварительно согласуйте возможности
обоих направлений. Исторические измерения в спецификациях относятся к
предыдущим стендовым запускам. Не передавайте ключи, одноразовые URL и
записи в журналы или Git.
