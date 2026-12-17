#!/bin/bash
set -e
umask 077
export LC_ALL=C

REPORT_FILE="${1:-PASSPORT/inventory.txt}"
LOG_FILE="PASSPORT/log/report.log"

usage() {
    echo "Использование: $0 [-h] [путь_к_файлу_отчёта]"
    echo "По умолчанию отчёт сохраняется в PASSPORT/inventory.txt"
    exit 0
}

die() {
    echo "КРИТИЧЕСКАЯ ОШИБКА: $1" >&2
    exit "${2:-1}"
}

cleanup() {
    rm -rf -- "$TMP_DIR"
}

check_privileges() {
    if [ "$EUID" -ne 0 ]; then
        die "Недостаточно прав! Запустите скрипт от имени root или через sudo."
    fi
}

check_tool() {
    local tool="$1" pkg="$2"
    if ! command -v "$tool" >/dev/null; then
        echo "[ВНИМАНИЕ] Утилита '$tool' не найдена. Установите пакет $pkg" >&2
        return 1
    fi
}

write_section() {
    local title="$1" src_file="$2"
    {
        echo "==================== $title ===================="
        if [ -s "$src_file" ]; then
            cat "$src_file"
        else
            echo "Нет данных"
        fi
        echo
    } >> "$REPORT_FILE"
}

log_run() {
    mkdir -p "$(dirname "$LOG_FILE")"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Сформирован отчёт (формат v4) в файл $REPORT_FILE (пользователь ${SUDO_USER:-$USER})" >> "$LOG_FILE"
}

collect_storage() {
    local dir=$1 name type dev size target src actual model
    lsblk -dnro NAME,TYPE,SIZE -e7 > "$dir/devices"
    echo "Устройство | Объём | Сектор, байт | Секторов по 512 байт | Модель" > "$dir/disks"
    echo "Раздел | Диск | Размер | Таблица | PARTUUID" > "$dir/parts"
    echo "Устройство | Тип | UUID | Метка | Размер ФС | Занято | Использовано" > "$dir/filesystems"
    while read -r name type size; do
        [[ $type == disk ]] || continue
        dev=/dev/$name
        model=$(lsblk -dno MODEL "$dev")
        printf '%s | %s | %s | %s | %s\n' "$dev" "$size" \
            "$(blockdev --getss "$dev")" "$(blockdev --getsz "$dev")" "${model:-—}" >> "$dir/disks"
        if ! lsblk -nro TYPE "$dev" | grep -x part >/dev/null; then
            echo "— | $dev | — | — | —" >> "$dir/parts"
        fi
    done < "$dir/devices"

    # В raw-режиме lsblk экранирует пробелы внутри значений.
    # Один пробел между колонками сохраняет пустые поля.
    lsblk -pnro NAME,TYPE,SIZE,PKNAME,PTTYPE,PARTUUID,FSTYPE,UUID,LABEL,FSSIZE,FSUSED,FSUSE% \
        -e7 | sort -u > "$dir/nodes"
    awk -F '[ ]' -v parts="$dir/parts" -v files="$dir/filesystems" '
        function value(s) { return s == "" ? "—" : s }
        BEGIN { OFS = " | " }
        $2 == "part" { print $1, value($4), $3, value($5), value($6) >> parts }
        !seen[$1]++ && ($7 != "" || $2 == "part" || ($2 == "disk" && !$5)) {
            print $1, value($7), value($8), value($9), value($10), value($11), value($12) >> files
        }
    ' "$dir/nodes"

    findmnt -rn -o SOURCE,TARGET,FSTYPE,OPTIONS | awk '$1 ~ /^\/dev\//' > "$dir/mounts"
    echo "Проверка /etc/fstab" >> "$dir/mounts"
    while read -r src target type; do
        [[ $type != swap && $target != none ]] || continue
        actual=$(findmnt --first-only -nro SOURCE -M "$target" || :)
        if [[ -z $actual ]]; then
            echo "$src $target — не смонтировано"
        elif [[ $(readlink -f "$src" || :) != "$(readlink -f "$actual" || :)" ]]; then
            echo "$src $target — подключено другое устройство ($actual)"
        else
            echo "$src $target — смонтировано"
        fi
    done < <(findmnt --fstab --evaluate -rn -o SOURCE,TARGET,FSTYPE) >> "$dir/mounts"

    if command -v pvs >/dev/null && command -v vgs >/dev/null && command -v lvs >/dev/null &&
       pvs --noheadings -o pv_name > "$dir/pv" && grep -q '[^ ]' "$dir/pv"; then
        {
            pvs --separator ' | ' -o pv_name,vg_name,pv_size,pv_free
            vgs --separator ' | ' -o vg_name,pv_count,lv_count,vg_size,vg_free
            lvs -a --separator ' | ' -o vg_name,lv_name,lv_size,segtype,copy_percent,devices
        } > "$dir/lvm"
    else
        echo "LVM не используется" > "$dir/lvm"
    fi
}

case "${1:-}" in -h|--help) usage ;; esac
(( $# <= 1 )) || die "Слишком много аргументов" 2
check_privileges
mkdir -p PASSPORT "$(dirname "$REPORT_FILE")"
TMP_DIR=$(mktemp -d PASSPORT/tmp.XXXXXXXX)
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Этап 1. Сбор сырых данных
uname -a > "$TMP_DIR/kernel.tmp"
cat /etc/os-release > "$TMP_DIR/os.tmp"
lscpu > "$TMP_DIR/cpu.tmp"
free -h > "$TMP_DIR/mem.tmp"
if check_tool dmidecode dmidecode; then
    dmidecode -t baseboard > "$TMP_DIR/mb.tmp" 2>/dev/null || :
    dmidecode -t bios > "$TMP_DIR/bios.tmp" 2>/dev/null || :
fi
if check_tool lspci pciutils; then
    lspci > "$TMP_DIR/pci.tmp"
fi

while IFS=: read -r uname _ uid _ _ _ _; do
    if [[ $uid == 0 || $uid -ge 1000 ]]; then
        groups_list=$(id -nG "$uname")
        pass_change=$(chage -l "$uname" | awk -F ': ' '/Last password change/{print $2}')
        last_login="нет данных"
        if command -v lastlog2 >/dev/null; then
            last_login=$(lastlog2 -u "$uname" | awk -v u="$uname" '$1==u {$1=""; print}')
        fi
        echo "Пользователь: $uname | UID: $uid | Группы: [$groups_list] | Смена пароля: ${pass_change:-нет данных} | Последний вход: ${last_login:-нет данных}"
    fi
done < <(getent passwd) > "$TMP_DIR/users.tmp"

if check_tool sshd openssh-server; then
    {
        echo "Эффективные значения (sshd -T)"
        keys='(permitrootlogin|port|logingracetime|maxauthtries|passwordauthentication|pubkeyauthentication)'
        sshd -T | grep -E "^$keys " || :
        echo "Явно заданные параметры"
        grep -rihE "^[[:space:]]*$keys[[:space:]]+" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ || echo "Нет переопределений"
    } > "$TMP_DIR/sshd.tmp"
fi

ps -eo pid,ppid,user,%mem,comm --sort=-%mem | head -n 6 > "$TMP_DIR/top_mem.tmp"
{
    echo "Пользователи с пустым паролем"
    empty_pass=$(awk -F: '$2 == "" {print $1}' /etc/shadow)
    echo "${empty_pass:-Не обнаружено}"
    echo "Пользователи с UID 0, кроме root"
    uid_zero=$(awk -F: '$3 == 0 && $1 != "root" {print $1}' /etc/passwd)
    echo "${uid_zero:-Не обнаружено}"
} > "$TMP_DIR/suspicious.tmp"
find /usr/bin /usr/sbin -perm -4000 -type f > "$TMP_DIR/suid.tmp"
collect_storage "$TMP_DIR"

# Этап 2. Формирование отчёта
{
    echo "ОТЧЁТ ИНВЕНТАРИЗАЦИИ И АУДИТА БЕЗОПАСНОСТИ (ФОРМАТ v4)"
    echo "Дата генерации: $(date)"
    echo
} > "$REPORT_FILE"

write_section "Ядро и система" "$TMP_DIR/kernel.tmp"
write_section "Операционная система" "$TMP_DIR/os.tmp"
write_section "Процессор" "$TMP_DIR/cpu.tmp"
write_section "Оперативная память" "$TMP_DIR/mem.tmp"
write_section "Материнская плата" "$TMP_DIR/mb.tmp"
write_section "BIOS" "$TMP_DIR/bios.tmp"
write_section "Устройства PCI" "$TMP_DIR/pci.tmp"
write_section "Пользователи системы" "$TMP_DIR/users.tmp"
write_section "Параметры sshd" "$TMP_DIR/sshd.tmp"
write_section "Топ-5 процессов по потреблению памяти" "$TMP_DIR/top_mem.tmp"
write_section "Подозрительные учётные записи" "$TMP_DIR/suspicious.tmp"
write_section "Файлы с установленным SUID" "$TMP_DIR/suid.tmp"
write_section "Диски" "$TMP_DIR/disks"
write_section "Разделы" "$TMP_DIR/parts"
write_section "Файловые системы" "$TMP_DIR/filesystems"
write_section "Точки монтирования" "$TMP_DIR/mounts"
write_section "LVM" "$TMP_DIR/lvm"

# Этап 3. Логирование
log_run
echo "Готово! Отчёт сохранён в $REPORT_FILE"
