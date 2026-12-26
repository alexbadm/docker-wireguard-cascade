# WireGuard на двух VPS

Клиенты подключаются к первому VPS. Для внешних IPv4-адресов из списка выбранных стран первый VPS служит выходом в интернет. Остальной внешний IPv4-трафик идёт через туннель на второй VPS.

## Схема

В примере `client_subnet` равен `10.10.0.0/24`, а `link_subnet` — `10.10.1.0/30`. Первый доступный адрес клиентской сети занимает `20-in`. Клиенту можно назначить, например, `10.10.0.5`.

```text
Клиент 10.10.0.5
  │ WireGuard, UDP 51820
  ▼
Первый VPS
  20-in  10.10.0.1/24
  ├─ eth0 → интернет через первый VPS
  └─ 10-out  10.10.1.1/30
       │ WireGuard, UDP 51821
       ▼
     Второй VPS
       10-exit  10.10.1.2/30 → eth0 → интернет
```

## От локального конфига до контейнеров

На рабочем компьютере скрипт `./cascade` читает [локальный конфиг](README.md#локальный-конфиг) и подключается к VPS по SSH. Команда `build` собирает образ `wg-cascade:local` на каждом VPS. Команда `deploy` генерирует конфиги WireGuard, подставляет приватные ключи на самих VPS и пересоздаёт контейнеры.

На каждом VPS скрипт `/opt/wg-cascade/start.sh` читает имя образа из файла `image` и запускает `wg-cascade` с `NET_ADMIN` и политикой перезапуска `unless-stopped`. Docker публикует UDP-порт WireGuard и монтирует `/opt/wg-cascade/config` в `/config`. В контейнере включена пересылка IPv4 и отключена проверка обратного пути `rp_filter`.

## WireGuard

Файлы интерфейсов находятся в `/config/wg_confs/` внутри контейнера. Для всех трёх интерфейсов скрипт задаёт MTU `1420`.

| Файл | Назначение | Параметры |
| --- | --- | --- |
| `20-in.conf` | Приём клиентов на первом VPS | UDP `51820`. Каждый адрес клиента из `clients` входит в `AllowedIPs` его пира с маской `/32` |
| `10-out.conf` | Туннель с первого VPS на второй | Адрес из `second.endpoint`, UDP `51821`, `AllowedIPs = 0.0.0.0/0`, `PersistentKeepalive = 25`, `Table = off` |
| `10-exit.conf` | Приём трафика первого VPS | UDP `51821`. Для пира первого VPS в примере задано `AllowedIPs = 10.10.1.1/32, 10.10.0.0/24`. Ответы клиентам возвращаются через `10-exit` |

## Выбор выхода на первом VPS

В `10-out.conf` параметр `Table = off` отключает автоматическое добавление маршрута по `AllowedIPs`. Хуки `20-in.conf` создают таблицу `51820` с маршрутом `default dev 10-out`.

Скрипт `scripts/refresh.sh` загружает из RIPE списки IPv4-префиксов для стран из `/config/country` и обновляет набор `wg_direct_v4` через `ipset swap`. На первом VPS обновление запускает `cron`. Вручную его можно запустить с рабочего компьютера командой `./cascade refresh`.

В цепочке `mangle/PREROUTING` правило для входящего трафика с `20-in` ставит бит метки `0x40000000`, если адрес назначения входит в `wg_direct_v4`. Для внешних адресов действуют два правила в порядке приоритета.

| Приоритет | Условие | Таблица | Выход |
| --- | --- | --- | --- |
| `9990` | Пакет с `20-in` с битом метки `0x40000000` | `main` | Через `eth0` первого VPS |
| `10000` | Остальной трафик с `20-in` | `51820` | Через `10-out` на второй VPS |

## Пересылка и NAT

В обоих контейнерах политика `FORWARD` — `DROP`. Для разрешённых направлений обратный трафик принимается в состояниях `ESTABLISHED,RELATED`.

- На первом VPS разрешена пересылка из `20-in` через `eth0` и `10-out` для всей клиентской сети.
- Через `10-out` клиентский адрес сохраняется. На втором VPS разрешена пересылка из `10-exit` через `eth0` для той же сети.
- На обоих VPS при выходе через `eth0` применяется `MASQUERADE` для клиентской сети.

## Ручная проверка

На рабочем компьютере команда `./cascade status` показывает состояние обоих контейнеров. Для отдельных проверок выполни команды ниже на соответствующем VPS. Примеры используют `sudo`. При входе под `root` запускай `docker` напрямую.

### На обоих VPS

```bash
sudo docker exec wg-cascade ip -o link show
sudo docker exec wg-cascade ip -4 rule show
sudo docker exec wg-cascade ip -4 route show
sudo docker exec wg-cascade iptables -vnL FORWARD
sudo docker exec wg-cascade iptables -t nat -vnL POSTROUTING
sudo docker exec wg-cascade wg show all latest-handshakes
```

В последней команде значение `0` означает, что рукопожатия с пиром ещё не было. На втором VPS проверь маршрут к клиентской сети через `10-exit`.

### На первом VPS

```bash
sudo docker exec wg-cascade ip -4 route show table 51820
sudo docker exec wg-cascade iptables -t mangle -vnL PREROUTING
sudo docker exec wg-cascade ipset list wg_direct_v4 -terse
sudo docker exec wg-cascade ping -M do -I 10.10.1.1 -s 1392 -c 3 10.10.1.2
```

Для проверки маршрутов введи два внешних IPv4-адреса по запросу. Первый должен входить в набор стран, второй — находиться вне него. Подставь адрес своего клиента вместо `10.10.0.5`.

```bash
read -r -p 'IPv4 из набора: ' direct_ip
read -r -p 'IPv4 вне набора: ' cascade_ip
sudo docker exec wg-cascade ipset test wg_direct_v4 "$direct_ip"
sudo docker exec wg-cascade ipset test wg_direct_v4 "$cascade_ip"
sudo docker exec wg-cascade ip -4 route get "$direct_ip" from 10.10.0.5 iif 20-in mark 0x40000000
sudo docker exec wg-cascade ip -4 route get "$cascade_ip" from 10.10.0.5 iif 20-in
```

`ip route get` проверяет выбор маршрута без отправки пакета. Для первого запроса метку нужно передать явно, поскольку запрос обходит `PREROUTING`. Ожидаемые интерфейсы — `eth0` и `10-out` соответственно.

### С рабочего компьютера через VPN

Укажи IPv4-адрес узла, который отвечает на ICMP. Для проверки внешнего адреса укажи имя HTTPS-сервиса, который возвращает IP клиента в ответе, например `api.ipify.org`.

```bash
printf 'IPv4 для ping: '
read -r test_ip
printf 'Имя сервиса проверки IP: '
read -r ip_service
case "$(uname -s)" in
  Darwin) ping -D -c 3 -s 1392 "$test_ip" ;;
  Linux)  ping -4 -M do -c 3 -s 1392 "$test_ip" ;;
esac
curl -4fsS --noproxy '*' "https://$ip_service/"
```

Для IPv4 полезная нагрузка `1392` байта вместе с заголовками IP и ICMP даёт пакет размером `1420` байт. Если небольшие пакеты проходят, а этот тест с запретом фрагментации завершается ошибкой, проверь MTU на клиенте и на обоих VPS. Для проверки обоих выходов сравни адреса, которые возвращают сервисы внутри и вне набора стран.

## Обслуживание первого VPS

Для прямого SSH с рабочего компьютера через Wi-Fi укажи имя интерфейса, его локальный IPv4-адрес и SSH-адрес из `first.ssh`.

```bash
printf 'Интерфейс Wi-Fi: '
read -r wifi_interface
printf 'Локальный IPv4-адрес Wi-Fi: '
read -r wifi_ip
printf 'SSH-адрес первого VPS: '
read -r first_ssh
ssh -4 -b "$wifi_ip" -B "$wifi_interface" "$first_ssh"
```

Если ты вручную изменил список пиров в `20-in.conf`, применить его без перезапуска можно через `wg syncconf`. Подстановка процесса требует Bash внутри контейнера.

```bash
sudo docker exec wg-cascade bash -c 'wg syncconf 20-in <(wg-quick strip /config/wg_confs/20-in.conf)'
```

Изменения MTU, адресов, маршрутов и хуков требуют отдельного применения. Чтобы сохранить изменения пиров при следующем развёртывании, обнови список `clients` в локальном конфиге. Команды `./cascade deploy first` и `sudo docker restart wg-cascade` временно прерывают клиентские подключения.
