# shellcheck shell=bash
# Модуль usfc: подключается из setup.sh, отдельно не запускается.
# Порядок загрузки — в src/MODULES.
# ── Пункт меню: ZRAM + swap + earlyoom ─────────────────────────────────────────
usfc_item zram защита "ZRAM + swap + earlyoom" \
    "сжатая память + резервный своп + защита от OOM" \
    "ZRAM + swap + earlyoom" \
    "compressed memory, backup swap, OOM protection"
usfc_item_toggle zram
usfc_item_manage zram

usfc_item_full zram "zram — сжатая память прямо в оперативке (по умолчанию 75% RAM, приоритет 100),
плюс резервный swap-файл на диске с приоритетом 10, чтобы использовался только
когда zram закончился.

Размер свопа считается как min(RAM, свободно/4), зажатое в 512–4096 МБ. Если
swap-файл уже есть и его размер расходится с рекомендацией больше чем на 10%,
пункт предложит пересоздать. Разделы и LVM не трогаются.

Плюс vm.swappiness=80 / vm.vfs_cache_pressure=50 и опционально earlyoom —
защита от полного зависания сервера при нехватке памяти.

Повторный выбор настроенного пункта открывает экран «Память»: размер zram,
алгоритм сжатия (из тех, что умеет ядро), размер swap-файла, swappiness
с объяснением и готовыми вариантами, earlyoom и выключение zram." \
"Three things about memory at once.

zram is compressed memory used as swap: several times faster than a disk
swap file, and it does not wear out an SSD. Priority 100, so the kernel uses
it first.

A backup swap file on disk, priority 10 — the reserve for when zram runs out.
Its size is min(RAM, free/4), clamped to 512-4096 MB: swap here backs zram up,
so it follows memory, and dividing by four keeps it from eating a small disk.

Plus vm.swappiness=80 / vm.vfs_cache_pressure=50, and optionally earlyoom —
it kills the heaviest process before the machine freezes completely.

Picking the configured item again opens the Memory screen: zram size, the
compression algorithm (from those the kernel supports), swap file size,
swappiness with an explanation and presets, earlyoom, and turning zram off."


usfc_item_rollback zram "sudo apt purge zram-tools earlyoom
     sudo swapoff /swapfile && sudo rm -f /swapfile
     sudo sed -i '/^\\/swapfile /d' /etc/fstab
     sudo rm -f /etc/sysctl.d/99-zram.conf && sudo sysctl --system
     # снимать своп имеет смысл, только если памяти заведомо хватает" \
"sudo apt purge zram-tools earlyoom
     sudo swapoff /swapfile && sudo rm -f /swapfile
     sudo sed -i '/^\\/swapfile /d' /etc/fstab
     sudo rm -f /etc/sysctl.d/99-zram.conf && sudo sysctl --system
     # removing swap only makes sense if you are certain memory is plentiful"

# Оставлять zramswap.service в failed нельзя: он краснеет в `systemctl status`
# при каждой загрузке и уводит внимание от настоящих поломок. Именно по этой
# красной строке проблема с отсутствующим модулем и обнаружилась.
zram_stand_down() {
    systemctl is-enabled zramswap.service >/dev/null 2>&1 || return 0
    log_info_t "Выключаю zramswap.service, чтобы он не падал при каждой загрузке" \
"Disabling zramswap.service so it stops failing on every boot"
    systemctl disable --now zramswap >/dev/null 2>&1 || true
    # Одного disable мало: состояние failed у юнита остаётся записанным, и
    # `systemctl --failed` показывает его дальше — ровно ту красную строку,
    # ради которой всё это и делалось. Проверено на живой машине
    systemctl reset-failed zramswap.service >/dev/null 2>&1 || true
}

# zram_ensure_module — 0, если zram на этой машине поднять реально (возможно,
# после установки недостающего пакета). 1 — нельзя, причина уже напечатана,
# и вызывающий спокойно идёт дальше к свопу и sysctl.
#
# Проверяем ДО установки zram-tools: ставить пакет, который заведомо не
# заработает, и оставлять после себя падающую службу — худший из исходов.
zram_ensure_module() {
    local kver pkg ru_size='' en_size=''
    zram_module_state
    case "$REPLY_ZRAM_MOD" in
        ok) return 0 ;;
        container)
            log_warn_t "Машина работает в контейнере: ядро у неё общее с хозяином, и загрузить в него модуль zram нельзя" \
"This machine runs in a container: it shares the host kernel, and the zram module cannot be loaded into it"
            log_info_t "zram здесь невозможен в принципе — резервный swap-файл и sysctl настрою как обычно" \
"zram is simply not possible here — the backup swap file and sysctl will be set up as usual"
            zram_stand_down
            return 1 ;;
        stale)
            kver="$(uname -r)"
            log_warn_t "Ядро обновлено, а машина всё ещё работает на ${BOLD}${kver}${NC} — каталога модулей для него больше нет" \
"The kernel was upgraded but the machine still runs ${BOLD}${kver}${NC} — its module directory is gone"
            log_info_t "Перезагрузите сервер и прогоните пункт ещё раз" \
"Reboot the server and run this item again"
            zram_stand_down
            return 1 ;;
    esac

    kver="$(uname -r)"
    pkg="linux-modules-extra-${kver}"
    log_warn_t "Модуля ядра zram нет в /lib/modules/${kver}" \
"The zram kernel module is missing from /lib/modules/${kver}"
    log_info_t "На части образов Ubuntu он лежит в отдельном пакете модулей, которого на облачных образах обычно не бывает" \
"On some Ubuntu images it lives in a separate kernel-modules package that cloud images usually do not ship"

    ensure_apt_updated
    if ! pkg_candidate_mb "$pkg"; then
        # Причину не называем: доступных фактов ровно два — модуля нет и пакета
        # нет. Почему именно, отсюда не видно, а угаданный диагноз в сообщении
        # живёт дольше и врёт убедительнее, чем его отсутствие
        log_error_t "Модуля нет, и пакета ${pkg} в apt тоже нет — доставать неоткуда" \
"The module is missing and apt has no ${pkg} either — there is nowhere to get it from"
        log_info_t "Так бывает с ядрами, собранными провайдером. Посмотреть своё: ${BOLD}uname -r${NC}, ${BOLD}apt policy linux-image-generic${NC}" \
"This happens with provider-built kernels. Check yours: ${BOLD}uname -r${NC}, ${BOLD}apt policy linux-image-generic${NC}"
        zram_stand_down
        return 1
    fi
    if [ "$REPLY_PKG_MB" -gt 0 ]; then
        ru_size=", скачать ${REPLY_PKG_MB} МБ"   # i18n-ok: пара — en_size строкой ниже
        en_size=", ${REPLY_PKG_MB} MB to download"
    fi
    if ! ask_yn_t "Установить ${pkg}${ru_size}?" "Install ${pkg}${en_size}?"; then
        log_info_t "Пропускаю zram — резервный swap-файл и sysctl настрою как обычно" \
"Skipping zram — the backup swap file and sysctl will be set up as usual"
        zram_stand_down
        return 1
    fi
    t "модули ядра" "kernel modules"
    if ! ensure_pkg "$REPLY_T" "$pkg"; then
        log_error_t "Установка ${pkg} не удалась" "Installing ${pkg} failed"
        zram_stand_down
        return 1
    fi
    # В сухом прогоне пакет не ставился, модуля не появится, и общая ветка
    # ниже честно объявила бы неудачу — про установку, которой не было
    if [ "$USFC_DRY_RUN" = true ]; then
        log_info_t "Сухой прогон: дальше считаю, что модуль появился" \
"Dry run: assuming the module is available from here on"
        return 0
    fi
    modprobe zram 2>/dev/null || true
    zram_module_state
    if [ "$REPLY_ZRAM_MOD" != ok ]; then
        log_error_t "Пакет установлен, но модуль zram так и не появился — скорее всего нужна перезагрузка" \
"The package is installed but the zram module still is not there — a reboot is most likely needed"
        zram_stand_down
        return 1
    fi
    log_success_t "Модуль zram доступен" "The zram module is available"
    return 0
}

# Печатается, когда zram-tools стоит и настроен, а устройство не поднялось.
# Модуль к этому моменту уже проверен, поэтому причину не выдумываем, а
# отправляем туда, где она написана, — в журнал самой службы.
zram_report_start_failure() {
    log_error_t "Не удалось поднять zram" "Could not bring zram up"
    log_info_t "Что говорит служба: ${BOLD}journalctl -u zramswap -n 20 --no-pager${NC}" \
"What the service says: ${BOLD}journalctl -u zramswap -n 20 --no-pager${NC}"
    zram_stand_down
}

# ── Настройка самого zram ────────────────────────────────────────────────────
# Раньше /etc/default/zramswap перезаписывался целиком тремя строками, и всё,
# что там правили руками, пропадало. Теперь меняются только наши ключи, а SIZE
# (он перебил бы PERCENT) комментируется с пометкой.
#
# zram бывает поднят не zram-tools, а systemd-zram-generator (Fedora-подход,
# встречается и на Ubuntu). Ставить zram-tools поверх нельзя: две службы
# дерутся за /dev/zram0, и после перезагрузки одна из них падает. Поэтому
# в этом случае настраивается сам генератор.
zram_uses_generator() {
    dpkg-query -W -f='${Status}' systemd-zram-generator 2>/dev/null | grep 'install ok installed' >/dev/null
}

zramswap_write_conf() {
    local pct="$1" algo="${2:-${ZRAM_ALGO_BULK:-lz4}}" f=/etc/default/zramswap content
    zram_algo_known "$algo" || algo=lz4
    content="$(cat "$f" 2>/dev/null)"
    # Два прохода: сперва узнать, у каких ключей есть активная строка. Новое
    # значение пишется в первую активную (а без неё — в первую закомментированную),
    # остальные активные комментируются: при `source` побеждает последняя, и
    # забытый ниже PERCENT=30 молча перебил бы наш
    content="$(printf '%s\n' "$content" | awk -v pct="$pct" -v algo="$algo" '
        BEGIN { want["ALGO"] = algo; want["PERCENT"] = pct; want["PRIORITY"] = "100" }
        { line[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                k = line[i]; sub(/^[[:space:]]*/, "", k)
                key = k; sub(/=.*/, "", key)
                if (k ~ /^[A-Z_]+=/ && (key in want)) active[key] = 1
            }
            for (i = 1; i <= NR; i++) {
                isact = (line[i] ~ /^[[:space:]]*[A-Z_]+=/)
                k = line[i]; sub(/^[[:space:]]*#?[[:space:]]*/, "", k)
                key = k; sub(/=.*/, "", key)
                if (k ~ /^[A-Z_]+=/ && (key in want)) {
                    if (key in done) {
                        if (isact) print "# usfc: " key " is set above: " line[i]; else print line[i]
                        continue
                    }
                    if ((key in active) && !isact) { print line[i]; continue }
                    print key "=" want[key]; done[key] = 1; continue
                }
                if (line[i] ~ /^[[:space:]]*SIZE=/) { print "# usfc: PERCENT is used instead: " line[i]; continue }
                if (line[i] != "" || i > 1) print line[i]
            }
            for (key in want) if (!(key in done)) print key "=" want[key]
        }')"
    printf '%s\n' "$content" | write_file "$f"
}

# zram_swapoff_fits — можно ли сейчас снять /dev/zram0. Перенастройка
# останавливает zram, и всё, что в нём лежит, распаковывается обратно в RAM.
# Не влезет — OOM-killer, а на маленьком VPS и зависание. Порог тот же, что
# у swap_set_pri и resize_swapfile
zram_swapoff_fits() {
    local used_mb avail_mb
    used_mb="$(human_to_mb "$(swapon --show --noheadings --raw 2>/dev/null | awk '$1=="/dev/zram0" {print $4; exit}')")"
    avail_mb="$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=0
    if [ "$used_mb" -gt 0 ] && [ "$used_mb" -ge $(( avail_mb - 200 )) ]; then
        log_warn_t "В zram занято ${used_mb} МБ, а свободной памяти ${avail_mb} МБ — перенастройка сейчас рискует уронить процессы, не трогаю" \
"zram holds ${used_mb} MB and only ${avail_mb} MB of memory is free — reconfiguring now risks killing processes, leaving it alone"
        log_info_t "Освободи память (или перезагрузись) и вернись в этот пункт" \
"Free some memory (or reboot) and come back to this item"
        return 1
    fi
    return 0
}

# Путь вынесен в переменную ради tests/test_fstab_swap.sh; в работе всегда умолчание
ZRAM_GENERATOR_CONF="${ZRAM_GENERATOR_CONF:-/etc/systemd/zram-generator.conf}"

# zram_generator_write_conf <процент> — поправить конфиг генератора на месте.
# Раньше файл писался целиком, и пропадали чужие секции ([zram1] и др.) и
# опции. Теперь меняются только три наших ключа секции [zram0]; повтор ключа
# внутри секции комментируется, нет ключа — дописывается в конец секции,
# нет секции — дописывается секция
zram_generator_write_conf() {
    local pct="$1" algo="${2:-${ZRAM_ALGO_BULK:-lz4}}" f="$ZRAM_GENERATOR_CONF" cur=''
    zram_algo_known "$algo" || algo=lz4
    # Файл читается целиком до записи: чтение и запись в один путь через
    # конвейер гоняются друг с другом. Завершающий \n возвращаем явно (подстановка
    # команд его съедает), чтобы новая секция не склеилась с последней строкой
    [ -f "$f" ] && cur="$(command cat "$f")"
    if [ -n "$cur" ]; then printf '%s\n' "$cur"; fi | awk -v pct="$pct" -v algo="$algo" '
        BEGIN { nk = 3
                key[1] = "zram-size";             val[1] = "ram * " pct " / 100"
                key[2] = "compression-algorithm"; val[2] = algo
                key[3] = "swap-priority";         val[3] = "100" }
        function flush(   i) {
            for (i = 1; i <= nk; i++) if (!(key[i] in done)) print key[i] " = " val[i]
            if (held != "") printf "%s", held
            held = ""; delete done
        }
        /^[[:space:]]*\[.*\]/ {
            name = $0; sub(/^[[:space:]]*\[/, "", name); sub(/\].*/, "", name)
            if (insec) flush(); else if (held != "") { printf "%s", held; held = "" }
            insec = (name == "zram0"); if (insec) seen = 1
            print; next
        }
        !insec { print; next }
        /^[[:space:]]*$/ { held = held $0 "\n"; next }
        {
            if (held != "") { printf "%s", held; held = "" }
            k = $0
            if (k ~ /^[[:space:]]*[A-Za-z-]+[[:space:]]*=/) {
                sub(/^[[:space:]]*/, "", k); sub(/[[:space:]]*=.*/, "", k)
                for (i = 1; i <= nk; i++) if (k == key[i]) {
                    if (key[i] in done) print "# usfc: duplicate: " $0
                    else { print key[i] " = " val[i]; done[key[i]] = 1 }
                    next
                }
            }
            print
        }
        END {
            if (insec) flush()
            else if (!seen) {
                if (NR > 0) print ""
                print "[zram0]"; flush()
            }
        }' | write_file "$f"
}

# zram_configure <процент> [алгоритм] — настроить и поднять zram; 0 — zram работает
zram_configure() {
    local pct="$1" algo="${2:-${ZRAM_ALGO_BULK:-lz4}}"
    zram_check_algo "$algo"; algo="$REPLY_ZRAM_ALGO"
    if zram_uses_generator; then
        log_info_t "zram управляется systemd-zram-generator — настраиваю его, zram-tools не ставлю" \
"zram is managed by systemd-zram-generator — configuring it instead of installing zram-tools"
        zram_generator_write_conf "$pct" "$algo"
        systemctl daemon-reload
        systemctl restart systemd-zram-setup@zram0.service 2>/dev/null
    else
        ensure_pkg "zram-tools" zram-tools || {
            log_error_t "Установка zram-tools не удалась" "Installing zram-tools failed"; return 1; }
        systemctl stop zramswap 2>/dev/null
        swapoff /dev/zram0 2>/dev/null || true
        zramswap_write_conf "$pct" "$algo"
        # После disable_zram или zram_stand_down юнит выключен — возвращаем в автозагрузку
        systemctl enable zramswap >/dev/null 2>&1 || true
        if ! systemctl start zramswap; then
            sleep 2
            systemctl start zramswap
        fi
    fi
    [ "$USFC_DRY_RUN" = true ] && return 0
    swapon --show --noheadings --raw 2>/dev/null | awk '{print $1}' | grep '^/dev/zram' >/dev/null
}

# ── Алгоритм, процент и sysctl: общие читатели ───────────────────────────────
# Алгоритмы, которые usfc готов записать в конфиг. Что из них есть в ядре
# этой машины, говорит /sys/block/zram0/comp_algorithm — по нему и сверяемся
ZRAM_ALGOS_KNOWN='lz4 zstd lzo-rle lz4hc lzo'
zram_algo_known() {
    case " ${ZRAM_ALGOS_KNOWN} " in *" ${1:-?} "*) return 0 ;; esac
    return 1
}

# zram_kernel_algos → REPLY_ZRAM_ALGOS (что умеет ядро, через пробел) и
# REPLY_ZRAM_CUR_ALGO (текущий — в квадратных скобках). Код 1 — устройства
# zram0 нет, и спросить ядро не у кого
REPLY_ZRAM_ALGOS=''
REPLY_ZRAM_CUR_ALGO=''
zram_kernel_algos() {
    REPLY_ZRAM_ALGOS=''; REPLY_ZRAM_CUR_ALGO=''
    local f="${USFC_SYSFS}/block/zram0/comp_algorithm" line w words=()
    [ -r "$f" ] || return 1
    read -r line < "$f" || [ -n "$line" ] || return 1
    # Через массив, а не `for w in $line`: «[lz4]» — это ещё и глоб-шаблон,
    # и файл «l» в текущем каталоге подменил бы имя алгоритма
    read -ra words <<< "$line"
    for w in "${words[@]}"; do
        if [[ "$w" == \[*\] ]]; then w="${w#[}"; w="${w%]}"; REPLY_ZRAM_CUR_ALGO="$w"; fi
        REPLY_ZRAM_ALGOS="${REPLY_ZRAM_ALGOS}${REPLY_ZRAM_ALGOS:+ }${w}"
    done
    [ -n "$REPLY_ZRAM_ALGOS" ]
}

# zram_read_conf → REPLY_ZRAM_PCT и REPLY_ZRAM_CONF_ALGO из того конфига, которым
# zram на самом деле управляется: генератор или zram-tools. Пусто — не задано.
# До 5.4 ручная перенастройка брала процент только из zramswap, а алгоритм не
# брала вовсе — и молча сбрасывала выбранный когда-то zstd обратно в lz4
REPLY_ZRAM_PCT=''
REPLY_ZRAM_CONF_ALGO=''
# Читатель берёт путь из переменной ради тестов; пишет zramswap_write_conf
# по-прежнему в /etc/default/zramswap (его тесты подменяют cat)
ZRAMSWAP_CONF="${ZRAMSWAP_CONF:-/etc/default/zramswap}"
zram_read_conf() {
    REPLY_ZRAM_PCT=''; REPLY_ZRAM_CONF_ALGO=''
    local line insec=false
    local re_size='^[[:space:]]*zram-size[[:space:]]*=.*ram[[:space:]]*\*[[:space:]]*([0-9]+)[[:space:]]*/[[:space:]]*100'
    local re_galgo='^[[:space:]]*compression-algorithm[[:space:]]*=[[:space:]]*([a-z0-9-]+)'
    local re_pct="^[[:space:]]*PERCENT=[\"']?([0-9]+)"
    local re_algo="^[[:space:]]*ALGO=[\"']?([a-z0-9-]+)"
    if [ -f "$ZRAM_GENERATOR_CONF" ] && zram_uses_generator; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ "$line" =~ ^[[:space:]]*\[ ]]; then
                if [[ "$line" =~ ^[[:space:]]*\[zram0\] ]]; then insec=true; else insec=false; fi
                continue
            fi
            [ "$insec" = true ] || continue
            if [[ "$line" =~ $re_size ]]; then REPLY_ZRAM_PCT="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ $re_galgo ]]; then REPLY_ZRAM_CONF_ALGO="${BASH_REMATCH[1]}"; fi
        done < "$ZRAM_GENERATOR_CONF"
    elif [ -f "$ZRAMSWAP_CONF" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ "$line" =~ $re_pct ]]; then REPLY_ZRAM_PCT="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ $re_algo ]]; then REPLY_ZRAM_CONF_ALGO="${BASH_REMATCH[1]}"; fi
        done < "$ZRAMSWAP_CONF"
    fi
    return 0
}

# zram_default_algo → REPLY_ZRAM_ALGO: флаг/файл ответов, затем уже записанный
# конфиг, затем lz4. Текущий алгоритм ядра сюда сознательно не входит: у
# голого устройства это заводской lzo-rle, а не чей-то выбор
REPLY_ZRAM_ALGO=lz4
zram_default_algo() {
    local a="${ZRAM_ALGO_BULK:-}"
    if [ -z "$a" ]; then
        zram_read_conf
        zram_algo_known "$REPLY_ZRAM_CONF_ALGO" && a="$REPLY_ZRAM_CONF_ALGO"
    fi
    zram_algo_known "$a" || a=lz4
    REPLY_ZRAM_ALGO="$a"
}

# zram_default_pct → REPLY_ZRAM_PCT_DEF: флаг/файл ответов, затем текущий
# размер (конфиг или фактический disksize, см. zram_current_pct), затем 75
REPLY_ZRAM_PCT_DEF=75
zram_default_pct() {
    local p="${ZRAM_BULK_PERCENT:-}"
    if [ -z "$p" ]; then zram_current_pct; p="$REPLY_ZRAM_PCT_CUR"; fi
    [[ "$p" =~ ^[0-9]+$ ]] && [ "$((10#$p))" -ge 1 ] && [ "$((10#$p))" -le 400 ] || p=75
    REPLY_ZRAM_PCT_DEF="$((10#$p))"
}

# zram_ask_percent <дефолт> → процент 1..400 в stdout (как ask_value).
# Вне диапазона — дефолт: при 0% устройство не поднимется, а 5000% отдали
# бы под zram в 50 раз больше памяти, чем есть. Флаг --zram это и так
# проверял, а ручной ввод — нет
zram_ask_percent() {
    local def="${1:-75}" v
    [[ "$def" =~ ^[0-9]+$ ]] && [ "$def" -ge 1 ] && [ "$def" -le 400 ] || def=75
    v="$(ask_value_t "Размер zram в % от RAM?" "zram size, % of RAM?" "$def")"
    if ! [[ "$v" =~ ^[0-9]+$ ]] || [ "$v" -lt 1 ] || [ "$v" -gt 400 ]; then
        log_warn_t "Процент zram — от 1 до 400, беру ${def}" "The zram percentage must be 1 to 400 — using ${def}"
        v="$def"
    fi
    echo "$v"
}

# zram_check_algo <алгоритм> → REPLY_ZRAM_ALGO: тот же, если ядро его знает
# (или спросить ядро не у кого), иначе lz4 — с объяснением. Неизвестный ядру
# алгоритм не поднимет устройство, и своп молча останется без zram
zram_check_algo() {
    local a="${1:-lz4}"
    zram_algo_known "$a" || a=lz4
    REPLY_ZRAM_ALGO="$a"
    zram_kernel_algos || return 0
    case " ${REPLY_ZRAM_ALGOS} " in *" ${a} "*) return 0 ;; esac
    log_warn_t "Ядро этой машины не умеет ${a} (есть: ${REPLY_ZRAM_ALGOS}) — беру lz4" \
"This kernel does not support ${a} (available: ${REPLY_ZRAM_ALGOS}) — using lz4"
    REPLY_ZRAM_ALGO=lz4
}

# Свой файл sysctl. Путь — переменная ради тестов
ZRAM_SYSCTL_CONF="${ZRAM_SYSCTL_CONF:-/etc/sysctl.d/99-zram.conf}"

# zram_sysctl_target → REPLY_SW_TARGET / REPLY_VFS_TARGET: что должно стоять.
# Флаг --swappiness, затем наш же файл (человек мог выбрать своё значение на
# экране «Память» — тогда это и есть цель, а не «отклонение от 80»), затем
# рекомендация 80/50. Без этого аудит называл бы выбранные 10 «не под zram»,
# а следующий прогон предлагал бы их перезаписать
REPLY_SW_TARGET=80
REPLY_VFS_TARGET=50
zram_sysctl_target() {
    REPLY_SW_TARGET=80; REPLY_VFS_TARGET=50
    local line
    if [ -f "$ZRAM_SYSCTL_CONF" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line//[[:space:]]/}"
            case "$line" in
                vm.swappiness=*)          [[ "${line#*=}" =~ ^[0-9]+$ ]] && REPLY_SW_TARGET="${line#*=}" ;;
                vm.vfs_cache_pressure=*)  [[ "${line#*=}" =~ ^[0-9]+$ ]] && REPLY_VFS_TARGET="${line#*=}" ;;
            esac
        done < "$ZRAM_SYSCTL_CONF"
    fi
    [ -n "${SWAPPINESS_BULK:-}" ] && REPLY_SW_TARGET="$SWAPPINESS_BULK"
    return 0
}

# zram_write_sysctl <swappiness> <vfs_cache_pressure> — записать, применить и
# перечитать /proc. 0 — значения реально встали
zram_write_sysctl() {
    local sw="$1" vfs="$2" cur_sw cur_vfs new_sw new_vfs
    cur_sw="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null || echo '?')"
    cur_vfs="$(cat "${USFC_PROC_VM}"/vfs_cache_pressure 2>/dev/null || echo '?')"
    printf 'vm.swappiness=%s\nvm.vfs_cache_pressure=%s\n' "$sw" "$vfs" | write_file "$ZRAM_SYSCTL_CONF"
    sysctl --system >/dev/null 2>&1
    # Не верим на слово: перечитываем /proc. Раньше здесь безусловно
    # печаталось «sysctl применён» сразу под строкой со СТАРЫМИ числами —
    # и это читалось как «рекомендуется, но не сделано». Теперь видно
    # результат, а если файл кто-то переопределяет — видно и это
    new_sw="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null || echo '?')"
    new_vfs="$(cat "${USFC_PROC_VM}"/vfs_cache_pressure 2>/dev/null || echo '?')"
    if [ "$USFC_DRY_RUN" = true ] || { [ "$new_sw" = "$sw" ] && [ "$new_vfs" = "$vfs" ]; }; then
        log_success_t "sysctl применён: swappiness ${cur_sw} → ${sw}, vfs_cache_pressure ${cur_vfs} → ${vfs}" \
"sysctl applied: swappiness ${cur_sw} → ${sw}, vfs_cache_pressure ${cur_vfs} → ${vfs}"
        return 0
    fi
    log_warn_t "sysctl не применился: swappiness=${new_sw}, vfs_cache_pressure=${new_vfs}" \
"sysctl did not take effect: swappiness=${new_sw}, vfs_cache_pressure=${new_vfs}"
    log_info_t "Что-то перебивает ${ZRAM_SYSCTL_CONF} — смотри ${BOLD}sysctl --system${NC}" \
"Something overrides ${ZRAM_SYSCTL_CONF} — check ${BOLD}sysctl --system${NC}"
    return 1
}

# Вопросы пакетного режима — те же, что задаёт apply_zram (см. lib/bulk.sh)
preask_zram() {
    read_swap_state
    if [ "$ZRAM_ACTIVE" = true ] && [ "$ZRAM_PRIO" != "100" ]; then
        # До 5.0 здесь спрашивался процент, а сам вопрос «перенастроить»
        # в пакете молча становился «нет» — ответ пропадал зря
        echo ""
        log_warn_t "zram активен, но приоритет ${ZRAM_PRIO} (рекомендуется 100) — похоже, настраивали вручную" \
"zram is active but its priority is ${ZRAM_PRIO} (100 recommended) — looks hand-tuned"
        # shellcheck disable=SC2034  # ZRAM_RECONF_BULK читается через ask_bulk_yn
        if ask_yn_t "Перенастроить zram под рекомендованные значения?" "Reconfigure zram to the recommended values?" N; then
            ZRAM_RECONF_BULK=Y
            zram_default_pct
            ZRAM_BULK_PERCENT="$(zram_ask_percent "$REPLY_ZRAM_PCT_DEF")"
        else
            ZRAM_RECONF_BULK=N
        fi
    elif [ "$ZRAM_ACTIVE" != true ]; then
        echo ""
        log_info_t "zram — сжатая память вместо свопа на диске: быстрее и не треплет SSD. 75% — разумный дефолт" \
"zram is compressed memory instead of on-disk swap: faster, and it spares the SSD. 75% is a sensible default"
        ZRAM_BULK_PERCENT="$(zram_ask_percent 75)"
    fi
    if [ "$SWAP_ACTIVE" != true ]; then
        echo ""
        log_info_t "Своп-файл — запас на диске на случай, если zram кончится" \
"A swap file is the on-disk reserve for when zram runs out"
        SWAP_BULK_MB="$(ask_value_t "Размер резервного swap-файла, МБ?" "Backup swap file size, MB?" "$(suggest_swap_mb)")"
    elif [ "$SWAP_TYPE" = "file" ]; then
        local sw_want
        sw_want="$(suggest_swap_mb "$SWAP_SIZE_MB")"
        if swap_needs_resize "$SWAP_SIZE_MB" "$sw_want"; then
            log_info_t "Своп ${SWAP_PATH}: сейчас ${SWAP_SIZE_MB} МБ, рекомендуется ${sw_want} МБ" \
"Swap ${SWAP_PATH}: currently ${SWAP_SIZE_MB} MB, recommended ${sw_want} MB"
            SWAP_BULK_MB="$(ask_value_t "Размер резервного swap-файла, МБ?" "Backup swap file size, MB?" "$sw_want")"
        fi
    fi
    # sysctl — такая же рекомендация пункта. Прежний дефолт вычислялся из
    # текущих значений и выпадал в «нет» на любой машине, где их хоть немного
    # трогали, — рекомендация тихо не применялась (tests/test_sysctl.sh)
    # Явный --swappiness — уже ответ: спрашивать «применить рекомендованные?»
    # поверх него значило бы предложить перетереть его же
    [ -n "${SWAPPINESS_BULK:-}" ] && return 0
    local cur_sw cur_vfs
    cur_sw="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null || echo '?')"
    cur_vfs="$(cat "${USFC_PROC_VM}"/vfs_cache_pressure 2>/dev/null || echo '?')"
    zram_sysctl_target
    if ! { [ "$cur_sw" = "$REPLY_SW_TARGET" ] && [ "$cur_vfs" = "$REPLY_VFS_TARGET" ]; }; then
        echo ""
        log_info_t "Сейчас swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs}. Под zram рекомендуются ${REPLY_SW_TARGET} и ${REPLY_VFS_TARGET}: своп быстрый, и отдавать в него страницы охотнее выгодно" \
"Currently swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs}. With zram ${REPLY_SW_TARGET} and ${REPLY_VFS_TARGET} are recommended: swap is fast here, so paging out more eagerly pays off"
        if ask_yn_t "Применить рекомендованные значения sysctl?" "Apply the recommended sysctl values?"; then
            SYSCTL_BULK=Y
        else
            SYSCTL_BULK=N
        fi
    fi
}

# zram_fix_swap_prios <путь_основного_свопа> <его_приоритет> — довести приоритет 10 у ВСЕХ
# активных дисковых свопов (SWAP_PATHS из read_swap_state) и в fstab, и сейчас.
# REPLY_SWAP_LAST_PRIO — приоритет свопа, который read_swap_state считает
# основным (по нему apply_zram решает, предлагать ли менять размер)
REPLY_SWAP_LAST_PRIO=''
zram_fix_swap_prios() {
    # Дисковых свопов может быть несколько (/swap.img и раздел провайдера):
    # статус требует приоритет 10 у каждого, поэтому и чиним каждый
    local sw_i sw_path sw_cur
    REPLY_SWAP_LAST_PRIO="$2"
    for (( sw_i = 0; sw_i < ${#SWAP_PATHS[@]}; sw_i++ )); do
        sw_path="${SWAP_PATHS[sw_i]}"; sw_cur="${SWAP_PRIOS[sw_i]}"
        if [ "$sw_cur" != "10" ]; then
            log_warn_t "Своп на диске (${sw_path}) активен, но приоритет ${sw_cur} (рекомендуется 10)" \
"On-disk swap (${sw_path}) is active but its priority is ${sw_cur} (10 recommended)"
            if ask_yn_t "Исправить приоритет ${sw_path} на 10 (в fstab и сейчас)?" "Set the priority of ${sw_path} to 10 (in fstab and right now)?"; then
                if swap_set_pri "$sw_path" 10; then
                    log_success_t "Приоритет исправлен" \
"Priority fixed"
                    [ "$sw_path" = "$1" ] && REPLY_SWAP_LAST_PRIO=10
                fi
            fi
        else
            # Рабочий приоритет 10 ещё не значит, что он переживёт перезагрузку:
            # его могли выставить `swapon -p` руками. Смотрим и в fstab
            fstab_swap_pri "$sw_path"
            if [ "$REPLY_FSTAB_PRI" != "10" ]; then
                log_warn_t "${sw_path}: сейчас приоритет 10, но в ${USFC_FSTAB} он не записан — после перезагрузки сбросится" \
"${sw_path}: priority is 10 right now, but ${USFC_FSTAB} does not record it — a reboot would reset it"
                if fstab_set_swap_pri "$sw_path" 10; then
                    log_success_t "Приоритет 10 записан в ${USFC_FSTAB}" \
"Priority 10 written to ${USFC_FSTAB}"
                else
                    log_error_t "Не удалось записать приоритет в ${USFC_FSTAB}" \
"Could not write the priority to ${USFC_FSTAB}"
                fi
            fi
        fi
    done
}

status_zram() {
    local zram_ok=false swap_ok=false fstab_ok=true zram_sz='' swap_sz=''
    local n t s u p
    while read -r n t s u p; do
        case "$n" in
            /dev/zram*) [ "$p" = "100" ] && zram_ok=true; zram_sz="$s" ;;
            *)
                [ "$p" = "10" ] && swap_ok=true; [ -z "$swap_sz" ] && swap_sz="$s"
                # Рабочий приоритет без записи в fstab после перезагрузки
                # пропадает. Считать такое «настроено» нельзя: пункт —
                # переключатель, и повторный выбор выключил бы его, вместо
                # того чтобы починить
                fstab_swap_pri "$n"
                [ "$REPLY_FSTAB_PRI" = "10" ] || fstab_ok=false
                ;;
        esac
    done < <(swapon --show --noheadings --raw 2>/dev/null)
    if [ "$swap_ok" = true ] && [ "$fstab_ok" = false ]; then
        st "$YELLOW" "! приоритет свопа не записан в fstab" "! swap priority not in fstab"; return 1
    fi
    if [ "$zram_ok" = true ] && [ "$swap_ok" = true ]; then
        # Цифры прямо в таблице: размер zram, алгоритм и размер свопа видны
        # без захода в пункт. Всё из уже прочитанного swapon и sysfs — без
        # лишних процессов, статус пересчитывается после каждого действия
        zram_kernel_algos
        st "$GREEN" "✓ zram ${zram_sz} ${REPLY_ZRAM_CUR_ALGO:-} · своп ${swap_sz}" "✓ zram ${zram_sz} ${REPLY_ZRAM_CUR_ALGO:-} · swap ${swap_sz}"; return 0
    elif [ "$zram_ok" = true ] || [ "$swap_ok" = true ]; then
        st "$YELLOW" "! настроено частично" "! partially configured"; return 1
    else
        st "$DIM" "○ не настроено" "○ not configured"; return 1
    fi
}

apply_zram() {
    read_swap_state
    local zram_active="$ZRAM_ACTIVE" zram_prio="$ZRAM_PRIO" \
          swap_active="$SWAP_ACTIVE" swap_prio="$SWAP_PRIO" swap_path="$SWAP_PATH" \
          zram_algo
    # Алгоритм по умолчанию — уже записанный в конфиг, а не всегда lz4: иначе
    # любая перенастройка молча сбрасывала выбранный когда-то zstd
    zram_default_algo; zram_algo="$REPLY_ZRAM_ALGO"
    zram_default_pct

    if [ "$zram_active" = true ]; then
        if [ "$zram_prio" = "100" ]; then
            # Перенастраиваем, только если явно попросили другое: флаг или
            # файл ответов с алгоритмом или процентом, отличным от текущего
            local cur_algo='' want_reconf=false
            zram_kernel_algos && cur_algo="$REPLY_ZRAM_CUR_ALGO"
            zram_read_conf
            # Сравниваем с тем, что ядро реально примет: флаг с алгоритмом,
            # которого ядро не знает, всё равно кончится lz4 — и без этого
            # zram перезапускался бы на каждом прогоне впустую
            if [ -n "${ZRAM_ALGO_BULK:-}" ] && [ -n "$cur_algo" ]; then
                zram_check_algo "$zram_algo"; zram_algo="$REPLY_ZRAM_ALGO"
            fi
            if [ -n "${ZRAM_ALGO_BULK:-}" ] && [ -n "$cur_algo" ] && [ "$cur_algo" != "$zram_algo" ]; then
                log_info_t "zram работает на ${cur_algo}, переключаю на ${zram_algo}" \
"zram runs with ${cur_algo}, switching to ${zram_algo}"
                want_reconf=true
            fi
            if [ -n "${ZRAM_BULK_PERCENT:-}" ] && [ "${REPLY_ZRAM_PCT:-}" != "$REPLY_ZRAM_PCT_DEF" ]; then
                log_info_t "Размер zram: ${REPLY_ZRAM_PCT:-?}% → ${REPLY_ZRAM_PCT_DEF}% RAM" \
"zram size: ${REPLY_ZRAM_PCT:-?}% → ${REPLY_ZRAM_PCT_DEF}% of RAM"
                want_reconf=true
            fi
            if [ "$want_reconf" = true ]; then
                if zram_swapoff_fits; then
                    local zram_percent
                    zram_percent="$(zram_ask_percent "$REPLY_ZRAM_PCT_DEF")"
                    if zram_configure "$zram_percent" "$zram_algo"; then
                        log_success_t "zram перенастроен (${zram_percent}% RAM, ${REPLY_ZRAM_ALGO})" \
"zram reconfigured (${zram_percent}% of RAM, ${REPLY_ZRAM_ALGO})"
                    else
                        zram_report_start_failure
                    fi
                fi
            else
                log_success_t "zram уже настроен (приоритет 100) — пропускаю" \
"zram is already configured (priority 100) — skipping"
            fi
        else
            log_warn_t "zram активен, но приоритет ${zram_prio} (рекомендуется 100), похоже настраивали вручную" \
"zram is active but its priority is ${zram_prio} (100 recommended) — looks hand-tuned"
            if ask_bulk_yn ZRAM_RECONF_BULK "Перенастроить под рекомендованные значения?" "Reconfigure it to the recommended values?" N \
                && zram_swapoff_fits; then
                local zram_percent
                zram_percent="$(zram_ask_percent "$REPLY_ZRAM_PCT_DEF")"
                if zram_configure "$zram_percent" "$zram_algo"; then
                    log_success_t "zram перенастроен (${zram_percent}% RAM, ${REPLY_ZRAM_ALGO})" \
"zram reconfigured (${zram_percent}% of RAM, ${REPLY_ZRAM_ALGO})"
                else
                    zram_report_start_failure
                fi
            fi
        fi
    elif ask_yn_t "Установить и настроить zram (${zram_algo}, приоритет 100)?" "Install and configure zram (${zram_algo}, priority 100)?"; then
        # Модуль проверяем ПЕРВЫМ делом: без него zram-tools встанет, служба
        # будет падать при каждой загрузке, а пользователь получит совет
        # «попробуйте вручную», который заведомо не поможет
        if zram_ensure_module; then
            local zram_percent
            zram_percent="$(zram_ask_percent "$REPLY_ZRAM_PCT_DEF")"
            if zram_configure "$zram_percent" "$zram_algo"; then
                log_success_t "zram установлен и настроен (${zram_percent}% RAM, ${REPLY_ZRAM_ALGO})" \
"zram installed and configured (${zram_percent}% of RAM, ${REPLY_ZRAM_ALGO})"
            else
                zram_report_start_failure
            fi
        fi
    fi

    if [ "$swap_active" = true ]; then
        # Сначала приоритет, потом размер. Раньше это были две разные ветки, и
        # заранее заданный в пакетном режиме размер терялся, если приоритет
        # был не 10: до вопроса о размере дело просто не доходило
        zram_fix_swap_prios "$swap_path" "$swap_prio"
        swap_prio="$REPLY_SWAP_LAST_PRIO"

        if [ "$swap_prio" = "10" ]; then
            local sw_suggest
            sw_suggest="$(suggest_swap_mb "$SWAP_SIZE_MB")"
            log_success_t "Резервный своп: ${swap_path}, ${SWAP_SIZE_MB} МБ, приоритет 10 ${DIM}(занято ${SWAP_USED_MB} МБ)${NC}" \
"Backup swap: ${swap_path}, ${SWAP_SIZE_MB} MB, priority 10 ${DIM}(${SWAP_USED_MB} MB used)${NC}"

            local sw_target="${SWAP_BULK_MB:-$sw_suggest}"
            if [ "$SWAP_TYPE" != "file" ]; then
                # раздел или LVM: менять его размер — это про parted/lvresize и
                # риск для данных, такое не место в меню быстрой настройки
                log_info_t "Тип свопа — ${SWAP_TYPE:-?}, размер разделов этот скрипт не меняет" \
"Swap type is ${SWAP_TYPE:-?}; this script does not resize partitions"
            # Явно заданный размер (--swap, файл ответов) применяется всегда, а
            # не только при расхождении с рекомендацией больше 10%: человек
            # попросил конкретное число. Порог — только для собственного совета
            elif { [ -n "${SWAP_BULK_MB:-}" ] && [ "$SWAP_SIZE_MB" != "$SWAP_BULK_MB" ]; } \
                 || swap_needs_resize "$SWAP_SIZE_MB" "$sw_target"; then
                if [ -n "${SWAP_BULK_MB:-}" ]; then
                    log_info_t "Задан размер swap-файла: ${BOLD}${SWAP_BULK_MB} МБ${NC} (сейчас ${SWAP_SIZE_MB} МБ)" \
"Requested swap file size: ${BOLD}${SWAP_BULK_MB} MB${NC} (currently ${SWAP_SIZE_MB} MB)"
                else
                    log_info_t "Рекомендуемый размер для этой машины: ${BOLD}${sw_suggest} МБ${NC} ${DIM}(min(RAM, свободно/4))${NC}" \
"Recommended size for this machine: ${BOLD}${sw_suggest} MB${NC} ${DIM}(min(RAM, free/4))${NC}"
                fi
                # В пакетном режиме ask_yn всегда вернёт дефолт N, поэтому
                # согласием считаем сам факт того, что размер уже спросили
                # заранее в main() — иначе предзаданное значение пропало бы зря
                local want_resize=false
                if [ "$BULK_MODE" = true ]; then
                    [ -n "${SWAP_BULK_MB:-}" ] && want_resize=true
                # bulk-ok: пакетная ветка — строкой выше
                elif ask_yn_t "Изменить размер swap-файла?" "Resize the swap file?" N; then
                    want_resize=true
                fi
                if [ "$want_resize" = true ]; then
                    local new_mb
                    new_mb="$(ask_value_t "Размер swap-файла, МБ?" "Swap file size, MB?" "$sw_target")"
                    if [ "$new_mb" -lt 64 ]; then
                        log_error_t "Слишком мало (${new_mb} МБ) — размер не меняю" \
"Too small (${new_mb} MB) — leaving the size alone"
                    else
                        resize_swapfile "$swap_path" "$new_mb" "$SWAP_SIZE_MB" "$SWAP_USED_MB"
                    fi
                fi
            else
                log_success_t "Размер близок к целевому (${sw_target} МБ) — оставляю как есть" \
"Close enough to the target (${sw_target} MB) — leaving it as is"
            fi
        fi
    else
        local suggested_mb
        suggested_mb="$(suggest_swap_mb)"
        if ask_yn_t "Создать резервный swap-файл (по умолчанию ${suggested_mb} МБ, приоритет 10)?" "Create a backup swap file (${suggested_mb} MB by default, priority 10)?"; then
            local swap_mb
            swap_mb="$(ask_value_t "Размер swap-файла, МБ?" "Swap file size, MB?" "${SWAP_BULK_MB:-$suggested_mb}")"
            if [ "$swap_mb" -lt 64 ]; then
                log_error_t "Слишком мало (${swap_mb} МБ) — swap-файл не создаю" \
"Too small (${swap_mb} MB) — not creating a swap file"
            elif create_swapfile /swapfile "$swap_mb"; then
                if swap_set_pri /swapfile 10; then
                    log_success_t "swapfile создан (${swap_mb} МБ, приоритет 10)" \
"swapfile created (${swap_mb} MB, priority 10)"
                else
                    log_warn_t "swapfile создан (${swap_mb} МБ), но приоритет 10 выставить не удалось" \
"swapfile created (${swap_mb} MB), but priority 10 could not be set"
                fi
            else
                log_error_t "Не удалось создать /swapfile на ${swap_mb} МБ — подробности выше" \
"Could not create a ${swap_mb} MB /swapfile — details above"
            fi
        fi
    fi

    zram_apply_sysctl

    if systemctl is-enabled earlyoom &>/dev/null 2>&1; then
        log_success_t "earlyoom уже включён" \
"earlyoom is already enabled"
    elif ask_yn_t "Установить earlyoom (защита от полного падения при нехватке памяти)?" "Install earlyoom (keeps the box alive when memory runs out)?"; then
        if ensure_pkg "earlyoom" earlyoom; then
            systemctl enable --now earlyoom >/dev/null
            log_success_t "earlyoom включён" \
"earlyoom enabled"
        fi
        refresh_pkg_cache
    fi

    echo ""
    log_info_t "Текущее состояние свопа:" \
"Current swap state:"
    swapon --show 2>/dev/null | sed 's/^/      /'
}

disable_zram() {
    if ask_yn_t "Выключить zram-устройство (swapfile на диске НЕ трогается)?" "Disable the zram device (the on-disk swapfile is NOT touched)?" N; then
        # Выключение распаковывает всё содержимое zram обратно в RAM — та же
        # опасность, что у перенастройки, и та же проверка. До 5.4 её здесь
        # не было: на маленьком VPS это был прямой путь к OOM-killer
        zram_swapoff_fits || return 1
        if zram_uses_generator; then
            # у генератора нет «disable»: устройство описывает конфиг, без
            # него после перезагрузки zram просто не создаётся
            remove_file /etc/systemd/zram-generator.conf
            systemctl stop systemd-zram-setup@zram0.service &>/dev/null || true
            log_info_t "Если zram-size задан в /usr/lib/systemd/zram-generator.conf, zram вернётся после перезагрузки — уберите пакет systemd-zram-generator" \
"If zram-size is set in /usr/lib/systemd/zram-generator.conf, zram comes back after a reboot — remove the systemd-zram-generator package"
        else
            systemctl disable --now zramswap &>/dev/null || true
        fi
        log_success_t "zram выключен. swapfile (если есть) продолжает работать" \
"zram disabled. The swapfile, if any, keeps working"
    fi
}

# Блок вынесен из apply_zram отдельно, чтобы его можно было проверить
# тестом, не поднимая zram и не трогая /proc. Тест — tests/test_sysctl.sh
zram_apply_sysctl() {
    local cur_sw cur_vfs
    cur_sw="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null || echo '?')"
    cur_vfs="$(cat "${USFC_PROC_VM}"/vfs_cache_pressure 2>/dev/null || echo '?')"
    zram_sysctl_target
    local sw_t="$REPLY_SW_TARGET" vfs_t="$REPLY_VFS_TARGET"
    if [ "$cur_sw" = "$sw_t" ] && [ "$cur_vfs" = "$vfs_t" ]; then
        log_success_t "sysctl уже настроен: swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs}" \
"sysctl already set: swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs}"
    else
        log_info_t "Сейчас: swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs} ${DIM}(цель ${sw_t}/${vfs_t})${NC}" \
"Currently: swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs} ${DIM}(target ${sw_t}/${vfs_t})${NC}"
        # Ответ из предзапроса, если он был: в пакетном прогоне ask_yn вопросов
        # не задаёт, и решать за человека, глядя на текущие значения, — плохая
        # замена тому, чтобы спросить заранее
        local want_sysctl=false
        if [ -n "${SWAPPINESS_BULK:-}" ]; then
            # явное число из --swappiness — это и есть согласие
            want_sysctl=true
        elif [ -n "$SYSCTL_BULK" ]; then
            [ "$SYSCTL_BULK" = Y ] && want_sysctl=true
        else
            # Дефолт «да»: это рекомендация пункта, и на машине, где значения
            # заводские или уже рекомендованные, спорить не о чем.
            #
            # «Нет» ставим, только когда значения НЕ заводские и НЕ
            # рекомендованные, то есть их кто-то выставлял руками, — и тогда
            # говорим об этом вслух, а не молча решаем за него.
            #
            # Прежняя строка была `[ A ] || [ B ] && default=N` и разбиралась
            # как (A || B) && C: «нет» выпадало на ЛЮБОМ отклонении хоть одного
            # значения. Плюс при исходе «да» функция возвращала 1, потому что
            # последней командой оставался ложный [ ]
            local sysctl_default=Y
            if [ "$cur_sw" = '?' ] || [ "$cur_vfs" = '?' ]; then
                log_warn_t "Не удалось прочитать текущие значения из /proc — по умолчанию не трогаю" \
"Could not read the current values from /proc — leaving them alone by default"
                sysctl_default=N
            elif [ "$cur_sw" != 60 ] && [ "$cur_vfs" != 100 ]; then
                log_info_t "Значения не заводские — похоже, их настраивали вручную" \
"These are not the stock values — they look hand-tuned"
                sysctl_default=N
            fi
            ask_yn_t "Применить swappiness=${sw_t}, vfs_cache_pressure=${vfs_t}?" \
                     "Apply swappiness=${sw_t}, vfs_cache_pressure=${vfs_t}?" "$sysctl_default" && want_sysctl=true
        fi
        if [ "$want_sysctl" = true ]; then
            zram_write_sysctl "$sw_t" "$vfs_t"
        else
            log_info_t "Оставляю sysctl как есть (swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs})" \
"Leaving sysctl alone (swappiness=${cur_sw}, vfs_cache_pressure=${cur_vfs})"
        fi
    fi
}

# ═══════════════════════════════════════════════════════════════
# Экран «Память»: повторный выбор уже настроенного пункта
# ═══════════════════════════════════════════════════════════════
# До 5.4 повторный выбор zram вёл прямо в «выключить», а поменять размер
# свопа, алгоритм сжатия или swappiness было негде: ресайз предлагался, только
# если размер расходится с рекомендацией больше чем на 10%, алгоритм — только
# флагом, swappiness — только «рекомендованные 80, да или нет». Теперь всё это —
# один экран с текущими значениями и действиями. Пакет и `usfc apply` его не
# видят: process_item зовёт manage_zram только в одиночном выборе из меню.

# manage_ready_zram — есть ли чем управлять: zram или любой своп уже работает.
# process_item спрашивает это только у настроенного пункта (item_applied):
# «частично» и голая машина идут обычным apply_zram
manage_ready_zram() {
    read_swap_state
    [ "$ZRAM_ACTIVE" = true ] || [ "$SWAP_ACTIVE" = true ]
}

# zram_find_swapfile → REPLY_SWF_PATH/REPLY_SWF_MB/REPLY_SWF_USED_MB/REPLY_SWF_PRIO —
# ПОСЛЕДНИЙ своп-файл в swapon, как SWAP_PATH у read_swap_state и apply_zram
# (менять размер можно только у файла). Один и тот же файл и для экрана, и для
# export SWAP_MB, и для повторного apply с --swap — иначе при двух файлах
# выгрузка брала бы размер одного, а применение меняло бы другой.
# REPLY_SWF_PART — раздел или LVM, если он есть: о нём надо сказать, но
# трогать его нельзя
REPLY_SWF_PATH=''; REPLY_SWF_MB=0; REPLY_SWF_USED_MB=0; REPLY_SWF_PRIO=''; REPLY_SWF_PART=''
zram_find_swapfile() {
    REPLY_SWF_PATH=''; REPLY_SWF_MB=0; REPLY_SWF_USED_MB=0; REPLY_SWF_PRIO=''; REPLY_SWF_PART=''
    local n t s u p bytes
    while read -r n t s u p; do
        case "$n" in /dev/zram*) continue ;; esac
        if [ "$t" = file ]; then
            REPLY_SWF_PATH="$n"; REPLY_SWF_PRIO="$p"
            REPLY_SWF_MB="$(human_to_mb "$s")"; REPLY_SWF_USED_MB="$(human_to_mb "$u")"
            bytes="$(stat -c %s "$n" 2>/dev/null)"
            [[ "$bytes" =~ ^[0-9]+$ ]] && REPLY_SWF_MB=$(( bytes / 1048576 ))
        elif [ "$t" != file ] && [ -z "$REPLY_SWF_PART" ]; then
            REPLY_SWF_PART="$n"
        fi
    done < <(swapon --show --noheadings --raw 2>/dev/null)
    return 0
}

# _mem_row <подпись> <значение> — строка сводки с выровненной подписью.
# Не printf %-12s: в C.UTF-8 bash считает ширину в байтах, и русские подписи
# разъехались бы с английскими
_mem_row() {
    visible_len "$1"
    local pad=$(( 12 - REPLY_LEN ))
    [ "$pad" -lt 1 ] && pad=1
    printf '  %b%s%b%*s%b\n' "$DIM" "$1" "$NC" "$pad" '' "$2"
}

# zram_mem_summary — что сейчас с памятью, одним блоком
zram_mem_summary() {
    local sys="${USFC_SYSFS}/block/zram0" line f=() v ratio='' val lbl
    zram_read_conf; zram_kernel_algos; zram_find_swapfile
    echo ""
    t "zram" "zram"; lbl="$REPLY_T"
    if [ "$ZRAM_ACTIVE" = true ]; then
        local disk_mb=0 orig=0 compr=0
        [ -r "${sys}/disksize" ] && read -r v < "${sys}/disksize" && [[ "$v" =~ ^[0-9]+$ ]] && disk_mb=$(( v / 1048576 ))
        if [ -r "${sys}/mm_stat" ] && read -r line < "${sys}/mm_stat"; then
            read -ra f <<< "$line"
            orig="${f[0]:-0}"; compr="${f[1]:-0}"
            [[ "$orig" =~ ^[0-9]+$ ]] || orig=0
            [[ "$compr" =~ ^[0-9]+$ ]] || compr=0
            if [ "$compr" -gt 0 ]; then
                local r10=$(( orig * 10 / compr ))
                t "сжатие" "ratio"; ratio=" · ${REPLY_T} $(( r10 / 10 )).$(( r10 % 10 ))×"
            fi
        fi
        val="$(fmt_size_mb "$disk_mb")"
        [ -n "$REPLY_ZRAM_PCT" ] && val="${val} (${REPLY_ZRAM_PCT}% RAM)"
        t "занято" "used"
        val="${val} · ${REPLY_ZRAM_CUR_ALGO:-?} · ${REPLY_T} $(fmt_size_mb $(( orig / 1048576 )))${ratio}"
        [ "$ZRAM_PRIO" != 100 ] && { t "приоритет" "priority"; val="${val} · ${REPLY_T} ${ZRAM_PRIO}"; }
        _mem_row "$lbl" "$val"
    else
        t "○ выключен" "○ off"; _mem_row "$lbl" "${DIM}${REPLY_T}${NC}"
    fi
    t "своп-файл" "swap file"; lbl="$REPLY_T"
    if [ -n "$REPLY_SWF_PATH" ]; then
        t "приоритет" "priority"; val="${REPLY_SWF_PATH} · $(fmt_size_mb "$REPLY_SWF_MB") · ${REPLY_T} ${REPLY_SWF_PRIO}"
        t "занято" "used"; val="${val} · ${REPLY_T} $(fmt_size_mb "$REPLY_SWF_USED_MB")"
        _mem_row "$lbl" "$val"
    else
        t "○ нет" "○ none"; _mem_row "$lbl" "${DIM}${REPLY_T}${NC}"
    fi
    if [ -n "$REPLY_SWF_PART" ]; then
        t "раздел" "partition"; lbl="$REPLY_T"
        t "размер разделов usfc не меняет" "usfc does not resize partitions"
        _mem_row "$lbl" "${REPLY_SWF_PART} ${DIM}(${REPLY_T})${NC}"
    fi
    local sw vfs
    sw="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null || echo '?')"
    vfs="$(cat "${USFC_PROC_VM}"/vfs_cache_pressure 2>/dev/null || echo '?')"
    _mem_row "swappiness" "${BOLD}${sw}${NC} ${DIM}(vfs_cache_pressure ${vfs})${NC}"
    if systemctl is-active earlyoom >/dev/null 2>&1; then t "✓ работает" "✓ running"; val="${GREEN}${REPLY_T}${NC}"
    else t "○ выключен" "○ off"; val="${DIM}${REPLY_T}${NC}"; fi
    _mem_row "earlyoom" "$val"
}

# zram_algo_note <алгоритм> → REPLY_T: чем он хорош, одной строкой
zram_algo_note() {
    case "$1" in
        lz4)     t "самый быстрый, сжатие ~2–2.5× — хороший выбор по умолчанию" "fastest, ~2–2.5× compression — a good default" ;;
        zstd)    t "сжимает сильнее (~3×), немного больше нагрузка на CPU — выгоден при малой RAM" "compresses harder (~3×) at a bit more CPU — pays off when RAM is small" ;;
        lzo-rle) t "заводской у ядра, по скорости и сжатию близок к lz4" "the kernel default, close to lz4 in speed and ratio" ;;
        lz4hc)   t "сжимает медленнее, распаковывает так же быстро, сжатие чуть лучше lz4" "slower to compress, just as fast to decompress, slightly better ratio than lz4" ;;
        lzo)     t "старый вариант, без особой причины не нужен" "the old one, no reason to pick it without a specific need" ;;
        *)       REPLY_T='' ;;
    esac
}

# zram_reconfigure <процент> <алгоритм> — перезапустить zram с новыми параметрами
zram_reconfigure() {
    zram_swapoff_fits || return 1
    if zram_configure "$1" "$2"; then
        log_success_t "zram перенастроен (${1}% RAM, ${REPLY_ZRAM_ALGO})" \
"zram reconfigured (${1}% of RAM, ${REPLY_ZRAM_ALGO})"
        return 0
    fi
    zram_report_start_failure
    return 1
}

# zram_current_algo → REPLY_ZRAM_ALGO: что сейчас в ядре, иначе в конфиге, иначе lz4
zram_current_algo() {
    local a=''
    zram_kernel_algos && a="$REPLY_ZRAM_CUR_ALGO"
    if ! zram_algo_known "$a"; then zram_read_conf; a="$REPLY_ZRAM_CONF_ALGO"; fi
    zram_algo_known "$a" || a=lz4
    REPLY_ZRAM_ALGO="$a"
}

# zram_enable_now — включить zram с нуля (с экрана, когда он выключен)
zram_enable_now() {
    zram_ensure_module || return 1
    zram_default_pct; zram_default_algo
    local pct algo="$REPLY_ZRAM_ALGO"
    pct="$(zram_ask_percent "$REPLY_ZRAM_PCT_DEF")"
    if zram_configure "$pct" "$algo"; then
        log_success_t "zram включён (${pct}% RAM, ${REPLY_ZRAM_ALGO})" "zram enabled (${pct}% of RAM, ${REPLY_ZRAM_ALGO})"
        return 0
    fi
    zram_report_start_failure
    return 1
}

# zram_current_pct → REPLY_ZRAM_PCT_CUR: текущий размер zram в % RAM. Из конфига,
# а если там процента нет (SIZE= руками, конфиг генератора только в /usr/lib,
# формула вроде min(ram / 2, 4096)) — по факту, disksize / MemTotal. Иначе
# «Enter — оставить» подставлял бы 75, и zram молча перезапускался бы с другим
# размером. USFC_SYSFS и USFC_PROC_MEMINFO — для тестов
REPLY_ZRAM_PCT_CUR=75
zram_current_pct() {
    local ds mem_kb k v _
    zram_read_conf
    if [ -n "${REPLY_ZRAM_PCT:-}" ]; then REPLY_ZRAM_PCT_CUR="$REPLY_ZRAM_PCT"; return 0; fi
    REPLY_ZRAM_PCT_CUR=75
    ds="$(cat "${USFC_SYSFS}/block/zram0/disksize" 2>/dev/null)"
    mem_kb=''
    while read -r k v _; do
        [ "$k" = "MemTotal:" ] && { mem_kb="$v"; break; }
    done 2>/dev/null < "${USFC_PROC_MEMINFO:-/proc/meminfo}"
    [[ "$ds" =~ ^[0-9]+$ ]] && [[ "$mem_kb" =~ ^[0-9]+$ ]] && [ "$ds" -gt 0 ] && [ "$mem_kb" -gt 0 ] || return 0
    v=$(( (ds / 1024 * 100 + mem_kb / 2) / mem_kb ))
    [ "$v" -lt 1 ] && v=1
    [ "$v" -gt 400 ] && v=400
    REPLY_ZRAM_PCT_CUR="$v"
}

mem_action_zram_size() {
    read_swap_state
    if [ "$ZRAM_ACTIVE" != true ]; then
        log_info_t "zram сейчас выключен" "zram is off right now"
        ask_yn_t "Включить zram?" "Enable zram?" Y && zram_enable_now
        return 0
    fi
    zram_current_pct; zram_current_algo
    local algo="$REPLY_ZRAM_ALGO" pct
    log_info_t "Сколько RAM zram может занять под сжатые страницы. Реально он съедает в 2–3 раза меньше: 75% RAM данных — это ~30% RAM памяти" \
"How much RAM zram may hold as compressed pages. It actually uses 2–3× less: 75% of RAM worth of data takes ~30% of RAM"
    pct="$(zram_ask_percent "$REPLY_ZRAM_PCT_CUR")"
    if [ "$pct" = "$REPLY_ZRAM_PCT_CUR" ]; then
        log_info_t "Размер не изменился" "Size unchanged"
        return 0
    fi
    zram_reconfigure "$pct" "$algo"
}

mem_action_zram_algo() {
    read_swap_state
    local avail='' a i=0 def='' cur='' choice opts=()
    zram_kernel_algos && { avail="$REPLY_ZRAM_ALGOS"; cur="$REPLY_ZRAM_CUR_ALGO"; }
    [ -n "$avail" ] || avail='lz4 zstd lzo-rle'
    for a in $ZRAM_ALGOS_KNOWN; do
        case " $avail " in *" $a "*) opts+=("$a") ;; esac
    done
    if [ "${#opts[@]}" -eq 0 ]; then
        log_warn_t "Ядро не предлагает ни одного известного usfc алгоритма (${avail})" \
"The kernel offers none of the algorithms usfc knows (${avail})"
        return 0
    fi
    echo ""
    log_info_t "Алгоритм сжатия zram. Чем сильнее жмёт, тем больше влезает, но тем больше работы процессору:" \
"zram compression algorithm. The harder it compresses, the more fits, and the more CPU it costs:"
    for a in "${opts[@]}"; do
        i=$((i + 1))
        zram_algo_note "$a"
        local mark=''
        [ "$a" = "$cur" ] && { t "  ← сейчас" "  ← current"; mark="${GREEN}${REPLY_T}${NC}"; }
        printf '    %b%d)%b %-8s %b%s%b%b\n' "$BOLD" "$i" "$NC" "$a" "$DIM" "$REPLY_T" "$NC" "$mark"
        [ "$a" = "$cur" ] && def="$i"
    done
    [ -n "$def" ] || def=1
    ask_text_t "Номер или имя (Enter — оставить)" "Number or name (Enter — keep)" ""
    choice="${REPLY_TEXT,,}"
    [ -z "$choice" ] && return 0
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#opts[@]}" ]; then
        choice="${opts[$((choice - 1))]}"
    fi
    case " ${opts[*]} " in
        *" $choice "*) ;;
        *) log_warn_t "Нет такого варианта: «${REPLY_TEXT}»" "No such option: \"${REPLY_TEXT}\""; return 0 ;;
    esac
    if [ "$choice" = "$cur" ]; then
        log_info_t "Уже ${cur} — ничего не меняю" "Already ${cur} — changing nothing"
        return 0
    fi
    if [ "$ZRAM_ACTIVE" != true ]; then
        # zram выключен — алгоритм запомнится и включится вместе с ним
        ZRAM_ALGO_BULK="$choice" zram_enable_now
        return $?
    fi
    # Размер — прежний: из конфига или по факту, а не молчаливые 75%
    zram_current_pct
    zram_reconfigure "$REPLY_ZRAM_PCT_CUR" "$choice"
}

mem_action_swapfile() {
    read_swap_state; zram_find_swapfile
    local new_mb
    if [ -z "$REPLY_SWF_PATH" ]; then
        if [ -n "$REPLY_SWF_PART" ]; then
            log_info_t "Своп на разделе ${REPLY_SWF_PART} — его размер usfc не меняет. Можно добавить swap-файл рядом" \
"Swap lives on partition ${REPLY_SWF_PART} — usfc does not resize it. A swap file can be added next to it"
        fi
        local sug; sug="$(suggest_swap_mb)"
        ask_yn_t "Создать /swapfile (${sug} МБ, приоритет 10)?" "Create /swapfile (${sug} MB, priority 10)?" Y || return 0
        new_mb="$(ask_value_t "Размер swap-файла, МБ?" "Swap file size, MB?" "$sug")"
        if [ "$new_mb" -lt 64 ]; then
            log_warn_t "Слишком мало (${new_mb} МБ) — swap-файл не создаю" "Too small (${new_mb} MB) — not creating a swap file"
            return 0
        fi
        if create_swapfile /swapfile "$new_mb" && swap_set_pri /swapfile 10; then
            log_success_t "swapfile создан (${new_mb} МБ, приоритет 10)" "swapfile created (${new_mb} MB, priority 10)"
            return 0
        fi
        log_error_t "Не удалось создать /swapfile на ${new_mb} МБ — подробности выше" \
"Could not create a ${new_mb} MB /swapfile — details above"
        return 1
    fi
    local sug; sug="$(suggest_swap_mb "$REPLY_SWF_MB")"
    log_info_t "${REPLY_SWF_PATH}: сейчас ${REPLY_SWF_MB} МБ, занято ${REPLY_SWF_USED_MB} МБ. Рекомендуется ${sug} МБ ${DIM}(min(RAM, свободно/4), 512–4096)${NC}" \
"${REPLY_SWF_PATH}: now ${REPLY_SWF_MB} MB, ${REPLY_SWF_USED_MB} MB used. Recommended ${sug} MB ${DIM}(min(RAM, free/4), 512–4096)${NC}"
    new_mb="$(ask_value_t "Новый размер, МБ (Enter — ${REPLY_SWF_MB}, оставить)" "New size, MB (Enter — ${REPLY_SWF_MB}, keep)" "$REPLY_SWF_MB")"
    if [ "$new_mb" = "$REPLY_SWF_MB" ]; then
        log_info_t "Размер не изменился" "Size unchanged"
        return 0
    fi
    if [ "$new_mb" -lt 64 ]; then
        log_warn_t "Слишком мало (${new_mb} МБ) — размер не меняю" "Too small (${new_mb} MB) — leaving the size alone"
        return 0
    fi
    resize_swapfile "$REPLY_SWF_PATH" "$new_mb" "$REPLY_SWF_MB" "$REPLY_SWF_USED_MB"
}

mem_action_swappiness() {
    local cur choice vfs
    cur="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null || echo '?')"
    zram_sysctl_target; vfs="$REPLY_VFS_TARGET"
    echo ""
    log_info_t "${BOLD}swappiness${NC} (0–200) — насколько охотно ядро выносит редко используемую память программ в своп, вместо того чтобы выбрасывать файловый кэш." \
"${BOLD}swappiness${NC} (0–200) — how eagerly the kernel moves rarely used program memory to swap instead of dropping the file cache."
    log_info_t "Меньше — программы дольше держатся в RAM; больше — своп используется активнее. С zram своп — это та же RAM, только сжатая, поэтому высокие значения выгодны." \
"Lower keeps programs in RAM longer; higher uses swap more readily. With zram, swap is just compressed RAM, so higher values pay off."
    t "  ← сейчас" "  ← current"; local now_mark="${GREEN}${REPLY_T}${NC}" m
    local presets=(10 60 80 150) i
    for i in 0 1 2 3; do
        case "$i" in
            0) t "почти не свопить: своп только на диске, базы данных" "barely swap: disk-only swap, databases" ;;
            1) t "заводское значение ядра" "the kernel default" ;;
            2) t "рекомендуется с zram" "recommended with zram" ;;
            3) t "мало RAM (до 1–2 ГБ): активно жать в zram" "low RAM (up to 1–2 GB): lean hard on zram" ;;
        esac
        m=''; [ "${presets[$i]}" = "$cur" ] && m="$now_mark"
        printf '    %b%-4s%b %b%s%b%b\n' "$BOLD" "${presets[$i]}" "$NC" "$DIM" "$REPLY_T" "$NC" "$m"
    done
    # Вводится само значение, а не номер варианта: с номерами 1–4 нельзя было
    # бы задать swappiness=1…4 (а 1 — частый выбор для баз данных)
    ask_text_t "Значение 0–200 (Enter — оставить ${cur})" "Value 0–200 (Enter — keep ${cur})" ""
    choice="$REPLY_TEXT"
    [ -z "$choice" ] && return 0
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "${#choice}" -gt 3 ] || [ "$((10#$choice))" -gt 200 ]; then
        log_warn_t "Нужно число от 0 до 200, а не «${choice}»" "Expected a number from 0 to 200, not \"${choice}\""
        return 0
    fi
    choice="$((10#$choice))"
    if [ "$choice" = "$cur" ] && [ -f "$ZRAM_SYSCTL_CONF" ]; then
        log_info_t "Уже ${cur} — ничего не меняю" "Already ${cur} — changing nothing"
        return 0
    fi
    zram_write_sysctl "$choice" "$vfs"
}

mem_action_earlyoom() {
    if systemctl is-active earlyoom >/dev/null 2>&1; then
        log_info_t "earlyoom убивает самый прожорливый процесс раньше, чем сервер намертво зависнет от нехватки памяти" \
"earlyoom kills the hungriest process before the server freezes solid from lack of memory"
        # bulk-ok: экран «Память» бывает только в одиночном выборе из меню
        if ask_yn_t "Выключить earlyoom?" "Turn earlyoom off?" N; then
            systemctl disable --now earlyoom >/dev/null 2>&1
            log_success_t "earlyoom выключен" "earlyoom turned off"
        fi
    elif ask_yn_t "Установить и включить earlyoom (защита от зависания при нехватке памяти)?" "Install and enable earlyoom (keeps the box alive when memory runs out)?" Y; then
        local rc=0
        if ensure_pkg "earlyoom" earlyoom; then
            systemctl enable --now earlyoom >/dev/null
            log_success_t "earlyoom включён" "earlyoom enabled"
        else
            rc=1
        fi
        refresh_pkg_cache
        return "$rc"
    fi
    return 0
}

# Код возврата: 1, если хоть одно действие за сеанс не удалось (тогда итог
# в меню — «✗ ошибка» со ссылкой на лог, а не «✓ готово»). Неверный ввод —
# не сбой: действия сами предупреждают и возвращают 0
manage_zram() {
    local choice acted=false failed=false
    while :; do
        read_swap_state
        echo ""
        t "Память" "Memory"; echo -e "  ${CYAN}${BOLD}${REPLY_T}${NC}"
        zram_mem_summary
        echo ""
        local b="$BOLD" n="$NC"
        t "размер zram" "zram size";               local o1="$REPLY_T"
        t "алгоритм сжатия" "compression algorithm"; local o2="$REPLY_T"
        t "размер swap-файла" "swap file size";     local o3="$REPLY_T"
        t "выключить zram" "turn zram off";         local o6="$REPLY_T"
        echo -e "  ${b}1${n}) ${o1}   ${b}2${n}) ${o2}   ${b}3${n}) ${o3}"
        if [ "$ZRAM_ACTIVE" = true ]; then
            echo -e "  ${b}4${n}) swappiness   ${b}5${n}) earlyoom   ${b}6${n}) ${o6}"
        else
            echo -e "  ${b}4${n}) swappiness   ${b}5${n}) earlyoom"
        fi
        ask_text_t "Действие (Enter — назад)" "Action (Enter — back)" ""
        choice="$REPLY_TEXT"
        [[ "$choice" =~ ^[1-6]$ ]] && acted=true
        case "$choice" in
            '') [ "$acted" = true ] || ITEM_BACK=true
                [ "$failed" = true ] && return 1
                return 0 ;;
            1) mem_action_zram_size  || failed=true ;;
            2) mem_action_zram_algo  || failed=true ;;
            3) mem_action_swapfile   || failed=true ;;
            4) mem_action_swappiness || failed=true ;;
            5) mem_action_earlyoom   || failed=true ;;
            6) if [ "$ZRAM_ACTIVE" = true ]; then disable_zram || failed=true
               else log_warn_t "Нет такого действия: «${choice}»" "No such action: \"${choice}\""; fi ;;
            *) log_warn_t "Нет такого действия: «${choice}»" "No such action: \"${choice}\"" ;;
        esac
        invalidate_statuses 2>/dev/null
    done
}
