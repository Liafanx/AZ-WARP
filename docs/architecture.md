# 🏗 Архитектура WARPER

## Общая схема для доменов

```
AntiZapret-клиенты → kresd@1 → WARPER-домены → sing-box → WARP / WG / Slave / VLESS / Hysteria2 / OpenVPN
                             → остальное → обычная маршрутизация

FullVPN-клиенты → kresd@2 → всё → встроенный WARP AntiZapret (при VPN_WARP=2–4)
               → WARPER-домены → sing-box (при warper fullvpn on)
```

## Компоненты

| Компонент | Расположение | Назначение |
|---|---|---|
| warper.sh | /root/warper/ | Основной скрипт управления |
| sing-box | /usr/bin/sing-box | Прокси-ядро (tun + DNS + исходящее подключение) |
| kresd | /etc/knot-resolver/ | DNS-резолвер AntiZapret |
| config.json | /etc/sing-box/ | Конфиг sing-box |
| warper-domains.txt | /etc/knot-resolver/ | Активный список доменов |
| domains.txt | /root/warper/ | Мастер-файл доменов |
| warper.conf | /root/warper/ | Настройки (подсеть, TUN IP) |
| slave_mode.conf | /root/warper/ | Текущий режим и параметры Slave |
| outbound.json | /root/warper/ | Подключение режимов VLESS / Hysteria2 / OpenVPN (0600) |
| exits.json | /root/warper/ | Конфигурация дополнительных выходов (multi-outbound, 0600) |
| exits/\<id\>/ | /root/warper/exits/ | Отдельные `domains.txt` и `ip-ranges.txt` каждого доп. выхода |
| rules/ | /var/lib/sing-box/rules/ | Локальные `rule_set` v3 для дополнительных выходов sing-box |
| wg_mode.conf | /root/warper/ | Параметры WG-соединения |
| ip-ranges.txt | /root/warper/ | Желаемые CIDR (редактируется пользователем) |
| ip-ranges.applied | /root/warper/ |Последнее применённое состояние |
| warper-include-ips.txt | /root/antizapret/config/ | Экспорт в AntiZapret |
| catalog.json | /root/warper/ | Метаданные установленных каталогов |
| catalog-cache.json | /root/warper/ | Кэш списка категорий (TTL 24ч) |
| py/warper_api/ | /root/warper/py/ | Python API пакет |

## Модульная структура (WARPER ≥1.3.1)

Проект разделён на библиотеки и меню для лучшей поддерживаемости:

- `lib/utils.sh` – общие функции (валидация, цвета, загрузка файлов)
- `lib/config.sh` – работа с конфигурационными файлами
- `lib/domains.sh` – логика доменов
- `lib/singbox.sh` – управление sing-box
- `lib/kresd.sh` – патчинг kresd
- `lib/warp-keys.sh` – работа с WARP-ключами
- `lib/wg.sh` – WireGuard
- `lib/outbound.sh` – режимы VLESS / Hysteria2 / OpenVPN
- `lib/outbound-parse.py` – разбор ссылок `vless://`, `hy2://`, `ss://`, `.ovpn`, WG и WARP в объект sing-box
- `lib/exits.sh` – транзакционное управление дополнительными выходами (multi-outbound)
- `lib/config-build.py` – единый генератор `/etc/sing-box/config.json`, локальных `rule_set` v3, проверки пересечений и `exit test`
- `lib/ip-routes.sh` – маршрутизация IP-подсетей (CIDR)
- `lib/diagnostics.sh` – проверки, `doctor`, `status`
- `lib/update.sh` – безопасное обновление
- `lib/traffic.sh` – статистика трафика (счётчики, агрегация, хранение)
- `lib/catalog.sh` – каталог готовых доменных списков, поиск, импорт, обновление
- `menus/main.sh` – главное меню
- `menus/settings.sh` – меню настроек
- `menus/singbox-menu.sh` – меню управления sing-box
- `menus/ip-menu.sh` – меню управления IP-подсетями
- `menus/exits-menu.sh` – меню дополнительных выходов (multi-outbound)

## Маршрутизация по IP-подсетям

| Режим | Механизм |
|---|---|
| `antizapret` | `ip rule from AZ_NET lookup 100 priority 50` + маршруты в `table 100` |
| `all_vpn` | `ip rule from ALL_NET lookup 100 priority 50` + маршруты в `table 100` |
| `all` | маршруты в `main table` и активных таблицах WARP AntiZapret (`1`/`2`, ранее `1000`/`2000` или `13335`/`13336`) |

При синхронизации WARPER устанавливает правило с приоритетом `50` перед
правилами WARP AntiZapret (`100`/`200`) и снимает прежнее правило `500`.
В клиентских режимах CIDR остаются в таблице `100`, а в таблицах WARP
сохраняется маршрут fake-подсети для доменного трафика.

### Синхронизация

```
ip-ranges.txt → extract_ip_ranges()
                    ↓
              desired state
                    ↓
         comm -23 desired vs kernel → add_tmp (что добавить)
         comm -23 applied vs desired → del_tmp (что удалить)
                    ↓
         ip route replace/del → kernel routes
         ipset add/del → antizapret-forward
         save → ip-ranges.applied
                    ↓
         sync_ip_ranges_to_antizapret() → warper-include-ips.txt → doall.sh ip
```

## Режим WARP

```
kresd@1/ip route → fake-ip (10.224.0.0/16) → singbox-tun → WireGuard endpoint → Cloudflare WARP
```

## Режим Slave

```
kresd@1/ip route → fake-ip → singbox-tun → Shadowsocks outbound → slave-сервер:8444
```

## Режимы VLESS, Hysteria2, OpenVPN

```
kresd@1/ip route → fake-ip → singbox-tun → VLESS+Reality / Hysteria2 outbound → сервер
kresd@1/ip route → fake-ip → singbox-tun → resolve → OpenVPN endpoint → сервер
```

Ссылка или `.ovpn` разбирается `lib/outbound-parse.py` в готовый объект sing-box
с тегом `proxy` и сохраняется в `outbound.json`. Конфиг собирается из
`config-proxy.json.template`: VLESS и Hysteria2 добавляются в `outbounds` и
получают домен как есть, OpenVPN — L3-endpoint, поэтому перед ним стоит
правило `resolve`, как у WireGuard.

Переключение любого режима атомарное: конфиг собирается во временный файл,
проверяется `sing-box check` и только потом заменяет рабочий. При ошибке
возвращаются прежние режим и конфиг.

## Режим WG

```
kresd@1/ip route → fake-ip → singbox-tun → WireGuard endpoint → WG-сервер
```

## Дополнительные выходы (multi-outbound)

```
kresd@1 / ip route → singbox-tun → route.rules (в порядке приоритета 1..N):
                                     ├── rule_set exit-<id1> → [resolve →] exit-<id1>
                                     ├── rule_set exit-<id2> → [resolve →] exit-<id2>
                                     └── остальной трафик    → основной выход (default)
```

`kresd` и `ip-routes.sh` получают объединённый список доменов и CIDR основного
и всех включённых дополнительных выходов, а разделение по конкретным туннелям
происходит внутри одного процесса `sing-box` через локальные `rule_set` v3 в
`/var/lib/sing-box/rules/`. У каждого L3-выхода (`warp`, `wg`, `openvpn`)
создаётся свой DNS-сервер `dns-exit-<id>` с `detour` на этот выход и правило
`action: resolve`. Прокси-выходы (`vless`, `hy2`, `ss`) получают домен без
локального резолва.

### Интеграция с AntiZapret

```
При `IP_EXPORT_TO_ANTIZAPRET=y`:
1. WARPER записывает CIDR в `/root/antizapret/config/warper-include-ips.txt`
2. `parse.sh` читает `config/*include-ips.txt` — файл подхватывается автоматически
3. CIDR попадают в `result/route-ips.txt` → клиенты получают маршруты
4. CIDR попадают в `result/forward-ips.txt` → ipset `antizapret-forward` обновляется штатно

Хуки восстановления состояния:
- `/root/antizapret/custom-doall.sh` — вызывает `warper resync` после ночного `doall.sh`
- `/root/antizapret/custom-up.sh`    — вызывает `warper resync` после перезапуска `up.sh` (если `sing-box` уже активен)
```

## WARPERSLAVE

| Компонент | Расположение |
|---|---|
| warperslave.sh | /root/warperslave/ |
| slave.conf | /root/warperslave/ |
| exit.json | /root/warperslave/ (параметры выхода wg / openvpn / vless / hy2 / ss, 0600) |
| ovpn-auth.json | /root/warperslave/ (логины OpenVPN по путям .ovpn, 0600) |
| outbound-parse.py | /root/warperslave/ (разборщик ссылок и конфигов, общий с WARPER) |
| config.json | /etc/sing-box-slave/ |
| hy2.crt, hy2.key | /etc/sing-box-slave/ (самоподписанный сертификат Hysteria2) |
| sing-box-slave.service | /etc/systemd/system/ |

Донор настраивается по двум осям: протокол входа `SLAVE_PROTO`
(`ss`, `vless`, `hy2`) и выход `SLAVE_MODE` (`direct`, `warp`, `wg`,
`openvpn`, `vless`, `hy2`, `ss`). Выходы `wg` и `openvpn` — L3-endpoint'ы:
домены резолвятся через DNS внутри туннеля (`action: resolve`). Прокси-выходы
передают домен дальше. Необязательный вход `mixed` на `127.0.0.1:LOCAL_PORT`
отправляет трафик программ донора в тот же выход. Конфиг
собирает `warperslave` через `jq` из `slave.conf` — и при установке, и при
смене протокола или выхода. `warperslave link` печатает стандартную ссылку,
которую master принимает той же командой, что и ссылку стороннего сервера.
Для Hysteria2 в ссылке передаётся `spki` — хэш публичного ключа сертификата,
master пиннит его вместо проверки CA.

DNS через выход (`exit-dns` донора, `real-dns` master) по умолчанию идёт по
TCP: UDP DNS через туннель у части узлов теряется. Транспорт задаётся
`DNS_TRANSPORT=tcp|udp` в `warper.conf` и `slave.conf` (`warper dns`,
`warperslave dns`). На master его подставляет `install_singbox_config`
при любой сборке конфига. Конфиг, собранный прежней версией, обе программы
пересобирают при первом запуске.

## Шаблоны конфигураций

| Шаблон | Назначение |
|---|---|
| templates/config.json.template | WARPER в режиме WARP |
| templates/config-slave-master.json.template | WARPER в режиме Slave |
| templates/config-wg.json.template | WARPER в режиме WG |
| templates/config-proxy.json.template | WARPER в режимах VLESS / Hysteria2 / OpenVPN |
| templates/config-slave-direct/warp.json.template | Не используются; нужны обновлятору warperslave 1.0.x |

Файлы веб-панели установщик и `warper webupdate` скачивают по списку
`web/files.txt` — новый файл в `web/` или `py/warper_api/` нужно дописать туда.

Шаблоны WARPER должны оставаться валидными для sing-box 1.13: их собирает
и обновлятор 1.4.x. Поля новых версий (`dns_mode`) добавляются при сборке.

## Управление WARP-ключами

Источник выбирается при установке или командой
`warper mode warp system|wgcf|root|generate` и хранится в `WARP_KEY_SOURCE`:
- `local` (по умолчанию) — ключи из текущего config.json, `/root/warper/wgcf/wgcf-profile.conf`
  или `/root/wgcf-profile.conf`;
- `system` — системный конфиг AntiZapret: `/etc/wireguard/warp-vpn.conf`,
  `warp-antizapret.conf` или `warp.conf` (только с ключом Cloudflare).

Файлы WireGuard-соединений (не от Cloudflare) автоматически исключаются из поиска WARP-ключей.

## Статистика трафика

| Компонент | Расположение | Назначение |
|---|---|---|
| traffic.json | /root/warper/ | История трафика (hourly + сессии) |
| warper-traffic-snapshot.timer | /etc/systemd/system/ | Таймер snapshot'ов (каждые 10 мин) |
| warper-traffic-snapshot.service | /etc/systemd/system/ | Oneshot-сервис для snapshot |

### Источник данных

```
/sys/class/net/singbox-tun/statistics/rx_bytes  ← входящий трафик
/sys/class/net/singbox-tun/statistics/tx_bytes  ← исходящий трафик
```

Счётчики ядра Linux. Сбрасываются при пересоздании интерфейса (рестарт sing-box).

### Хранение

```
traffic.json
├── sessions[]      — завершённые сессии (макс. 100)
│   └── {started, stopped, rx, tx}
├── hourly{}        — почасовая агрегация (макс. 744 = 31 день)
│   └── "2025-06-04T10": {rx, tx}
└── last_snapshot   — последний снимок счётчиков
    └── {rx, tx, ts}
```

### Жизненный цикл данных

```
Загрузка системы → warper-autopatch → первый snapshot → hourly[текущий_час] += delta
Каждые 10 минут  → warper-traffic-snapshot.timer → snapshot → hourly += delta
Остановка sing-box через WARPER → traffic_finalize_session → sessions[] += текущая
Ребут/shutdown → ExecStop warper-autopatch → trafficfinalize → sessions[] += текущая
Crash sing-box → теряется <= 10 минут (между snapshot'ами)
```

### Автосинхронизация WARP-ключей

```
Загрузка системы → warper-autopatch → warpkeysync
  ├── Режим != warp → пропуск
  ├── WARP_KEY_SOURCE != system → пропуск
  └── Системный WARP-конфиг AntiZapret существует?
      ├── Да → ключи отличаются от config.json?
      │   ├── Да → пересборка config.json + restart sing-box
      │   └── Нет → ничего
      └── Нет → ничего
```

## Каталог готовых доменных списков

WARPER умеет использовать внешний community-каталог доменов на основе репозитория `v2fly/domain-list-community`.

### Как это работает

1. WARPER получает список доступных категорий через GitHub API
2. Список категорий кэшируется в `catalog-cache.json`
3. При добавлении категории WARPER скачивает соответствующий файл из `data/`
4. Директивы `include:` обрабатываются рекурсивно
5. Из правил берутся только совместимые записи:
   - `domain:`
   - `full:`
6. Правила `keyword:` и `regexp:` игнорируются
7. Домены оптимизируются:
   - удаляются дубликаты
   - лишние поддомены убираются если уже есть родительский домен
8. Итоговые домены добавляются в `domains.txt`

### Хранение состояния

Файл `catalog.json` хранит:
- какие категории были добавлены
- когда они были добавлены / обновлены
- сколько доменов было импортировано
- список доменов для корректного удаления и обновления

Это позволяет:
- удалять каталог целиком
- обновлять ранее добавленные каталоги
- не плодить дубликаты в `domains.txt`

## Патч DNS (kresd)

Блок WARPER читает `/etc/knot-resolver/warper-domains.txt` и направляет DNS-запросы для этих доменов на `127.0.0.1:40000` (sing-box DNS-in).

**AntiZapret с `custom*.lua` (с августа 2026).** `kresd.conf` не меняется. Блок лежит в отдельных файлах:

| Инстанс | Файл WARPER | Подключается из |
|---|---|---|
| `kresd@1` (AntiZapret) | `custom_az-warp.lua` | `custom.lua` |
| `kresd@2` (FullVPN) | `custom2_az-warp.lua` | `custom2.lua` |

В `custom.lua` / `custom2.lua` добавляется только подключение между маркерами `[AZ-WARP-START]...[AZ-WARP-END]`; если файла WARPER нет, оно ничего не делает. AntiZapret сохраняет `custom*.lua` при обновлении и кладёт их в свой бэкап, поэтому патч переживает обновление AntiZapret. Блоки, вставленные прежними версиями WARPER в `kresd.conf`, переносятся в эти файлы при первом `warper patch` / `warper update`.

Блок срабатывает раньше `deny.rpz` (блокировка рекламы AntiZapret) и раньше собственных WARP- и прокси-списков AntiZapret.

**Старый AntiZapret без `custom*.lua`.** Блок `[WARP-MOD-START]...[WARP-MOD-END]` вставляется прямо в секцию `kresd@1` в `kresd.conf`, для FullVPN — `[FULLVPN-WARP-START]...[FULLVPN-WARP-END]` в секцию `kresd@2`; чистая копия хранится в `kresd.conf.warper.bak`.

Начиная с версии 1.3.1 добавлена опциональная возможность патчить также kresd@2 для FullVPN-клиентов (см. FullVPN WARP-резолвинг).
