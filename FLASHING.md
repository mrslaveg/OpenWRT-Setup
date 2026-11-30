# Cudy WR3000S v1 — прошивка U-Boot layout

Инструкция для **Cudy WR3000S v1** и Fedora Linux. Целевая версия — OpenWrt 25.12.6. Для других моделей и ревизий скрипт не предназначен.

> Внимание: замена BL2/FIP и форматирование UBI могут вывести устройство из строя. Не отключайте питание во время записи. Храните резервные копии каждого экземпляра роутера отдельно. Используйте прямое кабельное подключение к LAN.

## 1. Подготовка роутера

Через веб-интерфейс установите подписанную переходную прошивку Cudy, затем официальный [OpenWrt 25.12.6 для обычной разметки](https://downloads.openwrt.org/releases/25.12.6/targets/mediatek/filogic/openwrt-25.12.6-mediatek-filogic-cudy_wr3000s-v1-squashfs-sysupgrade.bin) без сохранения настроек. Проверьте контрольную сумму по [официальному списку](https://downloads.openwrt.org/releases/25.12.6/targets/mediatek/filogic/sha256sums).

Если обычный OpenWrt 25.12.6 уже установлен, этот этап пропустите. Роутеру потребуется интернет для установки kmod-mtd-rw.

## 2. Подготовка Fedora

Интернет компьютера оставляем через Wi-Fi, кабель используем только для отладки роутера.

```bash
sudo dnf install dnsmasq curl openssh-clients
nmcli device status
curl --version | grep Protocols
```

В списке протоколов curl должен присутствовать tftp. В примере Ethernet — enp10s0; при необходимости замените имя интерфейса.

Если отдельного профиля ещё нет:

```bash
sudo nmcli connection add type ethernet ifname enp10s0 \
  con-name "OpenWrt Debug" ipv4.method manual \
  ipv4.addresses 192.168.1.10/24 ipv4.never-default yes \
  ipv6.method disabled connection.autoconnect yes \
  connection.autoconnect-priority 100
sudo nmcli connection up "OpenWrt Debug"
```

Подключите кабель к LAN Cudy. Проверьте, что маршрут до 192.168.1.1 идёт через Ethernet, а интернет — через Wi-Fi:

```bash
ip route get 192.168.1.1
ip route get 1.1.1.1
ssh root@192.168.1.1
```

После проверки выйдите из SSH командой exit.

## 3. Запуск прошивальщика на Fedora

```bash
wget -O convert-ubootmod.sh https://raw.githubusercontent.com/mrslaveg/OpenWRT-Setup/main/convert-ubootmod.sh && \
bash -n convert-ubootmod.sh && \
bash convert-ubootmod.sh 192.168.1.1 enp10s0
```

Скрипт проверяет модель и разметку, сохраняет BL2, u-boot-env, Factory, bdinfo и FIP на компьютере, скачивает четыре образа и проверяет SHA-256, подготавливает TFTP и устанавливает kmod-mtd-rw.

| Запрос | Действие |
|---|---|
| Full backup including UBI? | y — дополнительно сохранить UBI (рекомендуется); n — только заводские разделы |
| FLASH-WR3000S-V1 | Ввести точную фразу после успешных проверок и готовности TFTP |
| Cold power cycle router now | После FLASH SUCCESS отключить питание на 5–10 секунд и включить |
| Press Enter after recovery has booted | Нажать Enter только после загрузки Recovery |
| FORMAT-UBI | Ввести точную фразу после проверки Recovery и Signature check OK |

Не закрывайте терминал с прошивальщиком во время загрузки Recovery. TFTP использует 192.168.1.254. В отдельном терминале можно проверить Recovery:

```bash
ssh -o ConnectTimeout=5 root@192.168.1.1 'cat /tmp/sysinfo/board_name; cat /proc/mtd'
```

Ожидается cudy,wr3000s-v1-ubootmod и mtd5 размером 07a40000. Изменение SSH-ключа при смене прошивки ожидаемо, но подтверждайте его только для непосредственно подключённого проверенного устройства.

После FORMAT-UBI не отключайте питание. Разрыв SSH при sysupgrade возможен; скрипт проверяет итоговую загрузку. Успешное завершение обозначается SUCCESS.

## 4. Проверка результата

```bash
ssh root@192.168.1.1 'cat /tmp/sysinfo/board_name; cat /etc/openwrt_release; cat /proc/mtd; df -h; ubinfo -a'
```

Ожидаемые результаты: OpenWrt 25.12.6, cudy,wr3000s-v1-ubootmod, UBI 122,25 МиБ, overlay около 94 МиБ, четыре тома ubootenv, ubootenv2, fit и rootfs_data. На тестовом экземпляре свободно 89,6 МиБ.

## 5. Продолжение после сбоя

Если загрузчик уже записан и роутер находится в RAM Recovery, но скрипт прервался до финальной установки, используйте существующую папку резервных копий:

```bash
bash convert-ubootmod.sh --resume /путь/к/wr3000s-YYYYMMDD-HHMMSS.XXXXXX
```

Не запускайте повторную запись BL2/FIP. Режим resume предназначен только для подтверждённого RAM Recovery; он не является универсальным восстановлением после повреждения загрузчика. Если финальная система уже загрузилась, повторное форматирование не требуется. При ошибке проверьте final-verification.log и фактическое состояние роутера.

## 6. Настройка OpenWrt и SSClash-Go

После успешной прошивки подключитесь к роутеру по SSH. Следующую команду выполняйте **на роутере**, не на Fedora:

```sh
wget -O /tmp/setup-openwrt.sh https://raw.githubusercontent.com/mrslaveg/OpenWRT-Setup/main/setup-openwrt.sh && \
sh /tmp/setup-openwrt.sh
```

Задайте пароли root и SSClash-Go. После установки откройте LuCI, выберите SSClash-Go в главном меню, добавьте подписку и нажмите Start. Если заводская Wi-Fi сеть открыта, сразу задайте пароль. SSClash-Go доступен по HTTP на LAN, порт 9091; удалённый LuCI — HTTPS TCP/7777 (при достижимом WAN IPv4).

## Статус проверки

Основные этапы конвертации и настройки успешно проверены на физическом Cudy WR3000S v1. Последние редакции обоих скриптов пока не проверены единым непрерывным запуском. Не удаляйте резервные копии.
