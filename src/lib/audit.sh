# shellcheck shell=bash
# Модуль usfc: подключается из setup.sh, отдельно не запускается.
# Порядок загрузки — в src/MODULES.

# ═══════════════════════════════════════════════════════════════
# Аудит: что с сервером прямо сейчас
# ═══════════════════════════════════════════════════════════════
# Инструмент умел настраивать, но никогда не отвечал на вопрос «как оно
# живёт». Аудит только ЧИТАЕТ: ни одной изменяющей команды здесь нет и быть
# не должно — это его главное свойство, на нём держится доверие к нему.
#
# Почти всё собирается из уже написанного: status_*, read_swap_state,
# разбор sshd -T, детект занятых портов из пункта UFW.

# Каждая проверка кладёт строку в отчёт с одним из трёх уровней.
AUDIT_OK=0
AUDIT_WARN=0
AUDIT_CRIT=0

# Машинный вывод. Находки копятся в параллельных массивах, а печатаются одним
# куском в audit_emit_json: печатать по ходу нельзя — до последней проверки
# неизвестны итоговые счётчики, а они идут в шапке документа.
# Присваивание =() обязательно: без него set -u роняет первое же ${#x[@]}
USFC_AUDIT_JSON=false
USFC_AUDIT_ONLY_PROBLEMS=false
AUDIT_J_ID=(); AUDIT_J_SECTION=(); AUDIT_J_LEVEL=()
AUDIT_J_TEXT=(); AUDIT_J_HINT=(); AUDIT_J_VALUE=(); AUDIT_J_UNIT=(); AUDIT_J_SUBJECT=()
AUDIT_FIX_ITEMS=()
AUDIT_SECTION=""
AUDIT_SECTION_TITLE=""
AUDIT_SECTION_PRINTED=false
AUDIT_PRINTED_ANY=false

# audit_fix_item <id> — запомнить уникальный id пункта usfc, который поможет
# исправить найденную warn/crit проблему (порядок обнаружения сохраняется)
audit_fix_item() {
    local id="$1" x
    [ -n "$id" ] || return 0
    for x in "${AUDIT_FIX_ITEMS[@]+"${AUDIT_FIX_ITEMS[@]}"}"; do
        [ "$x" = "$id" ] && return 0
    done
    AUDIT_FIX_ITEMS+=("$id")
}

# _audit_line <id> <уровень> <текст> [подсказка]
#
# Единственная воронка отчёта — поэтому машинный вывод врезается сюда, а не
# в каждую проверку. id идёт ЯВНЫМ аргументом, а не «липкой» переменной:
# забытую переменную следующая находка молча унаследовала бы, и потребитель
# JSON получил бы чужой ключ, ничего не заметив.
_audit_line() {
    local id="$1" lvl="$2" text="$3" hint="${4:-}"
    local val="${REPLY_AUDIT_VALUE:-}" unit="${REPLY_AUDIT_UNIT:-}" subj="${REPLY_AUDIT_SUBJECT:-}"
    REPLY_AUDIT_VALUE=''; REPLY_AUDIT_UNIT=''; REPLY_AUDIT_SUBJECT=''
    case "$lvl" in
        ok)   AUDIT_OK=$((AUDIT_OK + 1)) ;;
        warn) AUDIT_WARN=$((AUDIT_WARN + 1)) ;;
        crit) AUDIT_CRIT=$((AUDIT_CRIT + 1)) ;;
    esac
    if [ "$USFC_AUDIT_ONLY_PROBLEMS" = true ] && [ "$lvl" = ok ]; then
        return 0
    fi
    if [ "$USFC_AUDIT_JSON" = true ]; then
        AUDIT_J_ID+=("$id");        AUDIT_J_SECTION+=("$AUDIT_SECTION")
        AUDIT_J_LEVEL+=("$lvl");    AUDIT_J_TEXT+=("$text")
        AUDIT_J_HINT+=("$hint");    AUDIT_J_VALUE+=("$val")
        AUDIT_J_UNIT+=("$unit");    AUDIT_J_SUBJECT+=("$subj")
        return 0
    fi
    if [ "$AUDIT_SECTION_PRINTED" != true ] && [ -n "$AUDIT_SECTION_TITLE" ]; then
        _audit_section "$AUDIT_SECTION_TITLE"
        AUDIT_SECTION_PRINTED=true
    fi
    AUDIT_PRINTED_ANY=true
    case "$lvl" in
        ok)   printf '  %b✓%b %s\n' "$GREEN" "$NC" "$text" ;;
        warn) printf '  %b!%b %s\n' "$YELLOW" "$NC" "$text" ;;
        crit) printf '  %b✗%b %s\n' "$RED" "$NC" "$text" ;;
    esac
    [ -n "$hint" ] && printf '      %b%s%b\n' "$DIM" "$hint" "$NC"
    return 0
}

# Числовое значение и субъект находки — необязательные. Ставятся ПЕРЕД вызовом
# и потребляются первым же _audit_line, чтобы не протечь в следующую находку
REPLY_AUDIT_VALUE=''
REPLY_AUDIT_UNIT=''
audit_value() { REPLY_AUDIT_VALUE="$1"; REPLY_AUDIT_UNIT="$2"; }
REPLY_AUDIT_SUBJECT=''
audit_subject() { REPLY_AUDIT_SUBJECT="$1"; }

# _audit_t <id> <уровень> <ru> <en> [подсказка-ru] [подсказка-en]
# Обёртка над _audit_line: аудит — самый «текстовый» экран, и без неё каждая
# строка обрастала бы четырьмя вызовами t()
_audit_t() {
    local id="$1" lvl="$2" ru="$3" en="$4" hru="${5:-}" hen="${6:-}"
    local text hint=""
    t "$ru" "$en"; text="$REPLY_T"
    if [ -n "$hru" ]; then t "$hru" "$hen"; hint="$REPLY_T"; fi
    _audit_line "$id" "$lvl" "$text" "$hint"
}

_audit_section() { echo ""; echo -e "  ${BOLD}${1}${NC}"; }
# _audit_section_t <машинный ключ> <ru> <en>. Ключ нужен машинному выводу:
# отображаемое имя там было бы бесполезно, оно меняется вместе с языком.
# В текстовом режиме заголовок печатается лениво — перед первой выведенной
# строкой раздела, чтобы при --only-problems пустые разделы не засоряли экран
_audit_section_t() {
    AUDIT_SECTION="$1"
    AUDIT_SECTION_PRINTED=false
    AUDIT_SECTION_TITLE=""
    [ "$USFC_AUDIT_JSON" = true ] && return 0
    t "$2" "$3"; AUDIT_SECTION_TITLE="$REPLY_T"
}

# ── Место на диске и inode ────────────────────────────────────────────────────
audit_disk() {
    local use inodes
    use="$(df -P / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
    inodes="$(df -Pi / 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5); print $5}')"
    [[ "$use" =~ ^[0-9]+$ ]] || use=0
    [[ "$inodes" =~ ^[0-9]+$ ]] || inodes=0

    audit_value "$use" percent
    if   [ "$use" -ge 90 ]; then
        [ -f "${JOURNALD_DROPIN:-/etc/systemd/journald.conf.d/usfc.conf}" ] || audit_fix_item journald
        _audit_t disk.usage crit "Диск / занят на ${use}%" "Disk / is ${use}% full" "Кончится место — встанут и apt, и логи, и базы" "When it fills up, apt, logs and databases all stop"
    elif [ "$use" -ge 75 ]; then
        [ -f "${JOURNALD_DROPIN:-/etc/systemd/journald.conf.d/usfc.conf}" ] || audit_fix_item journald
        _audit_t disk.usage warn "Диск / занят на ${use}%" "Disk / is ${use}% full" "Посмотреть, что съело: ncdu /" "See what ate it: ncdu /"
    else
        _audit_t disk.usage ok "Диск / занят на ${use}%" "Disk / is ${use}% full"
    fi

    # inode кончаются раньше места там, где много мелких файлов, и ошибка
    # при этом выглядит как «нет места» при свободных гигабайтах
    audit_value "$inodes" percent
    if   [ "$inodes" -ge 90 ]; then _audit_t disk.inodes crit "Inode на / израсходованы на ${inodes}%" "Inodes on / are ${inodes}% used" "Место может быть, а файл не создастся" "There may be free space, yet no new file can be created"
    elif [ "$inodes" -ge 75 ]; then _audit_t disk.inodes warn "Inode на / израсходованы на ${inodes}%" "Inodes on / are ${inodes}% used"
    else                             _audit_t disk.inodes ok "Inode на / израсходованы на ${inodes}%" "Inodes on / are ${inodes}% used"
    fi

    # Логи Docker без лимита — частая причина забитого диска. Читаем только
    # daemon.json и НЕ вызываем docker CLI, чтобы не будить docker.socket
    if command -v docker >/dev/null 2>&1; then
        local dj="${DOCKER_DAEMON_JSON:-/etc/docker/daemon.json}" capped=false
        if [ -f "$dj" ]; then
            if command -v python3 >/dev/null 2>&1; then
                python3 -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    drv = d.get("log-driver")
    ok = (drv not in (None, "json-file", "local")) or bool((d.get("log-opts") or {}).get("max-size"))
    sys.exit(0 if ok else 1)
except Exception:
    sys.exit(1)
' "$dj" 2>/dev/null && capped=true
            elif grep -E '"max-size"[[:space:]]*:' "$dj" >/dev/null 2>&1; then
                capped=true
            fi
        fi
        if [ "$capped" = true ]; then
            _audit_t docker.logs ok "Логи Docker ограничены" "Docker logs are capped"
        else
            audit_fix_item dockerlog
            _audit_t docker.logs warn "Логи Docker не ограничены" "Docker logs are not capped" "Один разговорчивый контейнер способен забить диск. Пункт $(item_number dockerlog)" "One chatty container can fill the disk. Item $(item_number dockerlog)"
        fi
    fi
}

# ── Память и своп ─────────────────────────────────────────────────────────────
audit_memory() {
    read_swap_state
    local ram_mb avail_mb
    ram_mb="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    avail_mb="$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    [[ "$ram_mb" =~ ^[0-9]+$ ]] || ram_mb=0
    [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=0

    if [ "$ram_mb" -gt 0 ] && [ "$((avail_mb * 100 / ram_mb))" -lt 10 ]; then
        audit_value "$avail_mb" mb
        _audit_t mem.available warn "Свободно памяти: ${avail_mb} из ${ram_mb} МБ" "Free memory: ${avail_mb} of ${ram_mb} MB" "Меньше 10% — следующая нагрузка упрётся в OOM" "Under 10% — the next spike will hit the OOM killer"
    else
        audit_value "$avail_mb" mb
        _audit_t mem.available ok "Свободно памяти: ${avail_mb} из ${ram_mb} МБ" "Free memory: ${avail_mb} of ${ram_mb} MB"
    fi

    if [ "$SWAP_ACTIVE" = true ] || [ "$ZRAM_ACTIVE" = true ]; then
        # НЕ ${ZRAM_ACTIVE:+ (zram)}: эта подстановка срабатывает на любую
        # непустую строку, а там лежит слово «false». Пометка (zram) стояла
        # всегда — в том числе на машине, где zram выключен или сломан
        local kind=""
        [ "$ZRAM_ACTIVE" = true ] && kind=" (zram)"
        _audit_t swap.present ok "Подкачка есть${kind}" "Swap is present${kind}"
    else
        audit_fix_item zram
        _audit_t swap.present warn "Подкачки нет совсем" "No swap at all" "Пик нагрузки убьёт процесс вместо того, чтобы притормозить. Пункт $(item_number zram)" "A load spike kills a process instead of slowing down. Item $(item_number zram)"
    fi

    audit_zram
}

# ── zram: включён, но не работает ─────────────────────────────────────────────
# Отдельно от строки про подкачку, потому что одно другое маскирует: на машине
# с рабочим swap-файлом и падающим zram аудит бодро писал «подкачка есть»
# и молчал о том, что половина настройки не работает.
#
# Молчим на машинах, где zram не включали: сообщать «zram не настроен» — работа
# пункта меню, а не аудита. Аудит говорит только о том, что сломано.
audit_zram() {
    if [ "$ZRAM_ACTIVE" = true ]; then
        _audit_t zram.running ok "zram работает" "zram is running"
        audit_sysctl
        return 0
    fi
    systemctl is-enabled zramswap.service >/dev/null 2>&1 || return 0

    zram_module_state
    case "$REPLY_ZRAM_MOD" in
        container)
            _audit_t zram.running warn "zram включён, но не работает: машина в контейнере" \
                          "zram is enabled but not running: this machine is a container" \
                          "Ядро общее с хозяином, модуль туда не загрузить. Выключить: systemctl disable --now zramswap" \
                          "The kernel is shared with the host, the module cannot be loaded. Turn it off: systemctl disable --now zramswap" ;;
        stale)
            _audit_t zram.running warn "zram включён, но не работает: ядро обновлено без перезагрузки" \
                          "zram is enabled but not running: the kernel was upgraded without a reboot" \
                          "Каталога модулей для $(uname -r) больше нет — нужна перезагрузка" \
                          "The module directory for $(uname -r) is gone — a reboot is needed" ;;
        absent)
            audit_fix_item zram
            _audit_t zram.running warn "zram включён, но не работает: модуля ядра нет" \
                          "zram is enabled but not running: the kernel module is missing" \
                          "Служба падает при каждой загрузке. Пункт $(item_number zram) доставит недостающий пакет" \
                          "The service fails on every boot. Item $(item_number zram) will pull in the missing package" ;;
        *)
            _audit_t zram.running warn "zram включён, но устройство не поднято" \
                          "zram is enabled but no device is up" \
                          "Причина в журнале: journalctl -u zramswap -n 20 --no-pager" \
                          "The reason is in the journal: journalctl -u zramswap -n 20 --no-pager" ;;
    esac
}

# Рекомендованные значения под zram. Спрашиваются пунктом и легко остаются
# неприменёнными: до 4.2.0 в пакетном прогоне вопрос вообще не показывался.
# В статус пункта это не входит осознанно — иначе у отказавшегося пункт
# навсегда застрял бы в «настроено частично». Проверяем только когда zram
# реально работает: без него совет про swappiness — шум.
audit_sysctl() {
    local sw vfs
    sw="$(cat "${USFC_PROC_VM}"/swappiness 2>/dev/null)"
    vfs="$(cat "${USFC_PROC_VM}"/vfs_cache_pressure 2>/dev/null)"
    [[ "$sw" =~ ^[0-9]+$ ]] && [[ "$vfs" =~ ^[0-9]+$ ]] || return 0
    # Цель — из нашего 99-zram.conf, если там своё значение: swappiness,
    # выбранный на экране «Память», — не отклонение, а решение человека
    zram_sysctl_target
    local sw_t="$REPLY_SW_TARGET" vfs_t="$REPLY_VFS_TARGET"
    if [ "$sw" = "$sw_t" ] && [ "$vfs" = "$vfs_t" ]; then
        _audit_t vm.tunables ok "sysctl под zram: swappiness=${sw}, vfs_cache_pressure=${vfs}" \
                    "sysctl for zram: swappiness=${sw}, vfs_cache_pressure=${vfs}"
    elif [ -f "$ZRAM_SYSCTL_CONF" ]; then
        audit_fix_item zram
        _audit_t vm.tunables warn "sysctl не совпадает с ${ZRAM_SYSCTL_CONF}: swappiness=${sw}, vfs_cache_pressure=${vfs}" \
                      "sysctl differs from ${ZRAM_SYSCTL_CONF}: swappiness=${sw}, vfs_cache_pressure=${vfs}" \
                      "В файле ${sw_t} и ${vfs_t} — его что-то перебивает, смотри sysctl --system" \
                      "The file says ${sw_t} and ${vfs_t} — something overrides it, check sysctl --system"
    else
        audit_fix_item zram
        _audit_t vm.tunables warn "sysctl не под zram: swappiness=${sw}, vfs_cache_pressure=${vfs}" \
                      "sysctl not tuned for zram: swappiness=${sw}, vfs_cache_pressure=${vfs}" \
                      "Рекомендуется 80 и 50 — своп в памяти быстрый. Пункт $(item_number zram)" \
                      "80 and 50 are recommended — swap in RAM is fast. Item $(item_number zram)"
    fi
}

# ── Упавшие юниты ─────────────────────────────────────────────────────────────
audit_units() {
    local failed n=0
    failed="$(systemctl list-units --state=failed --no-legend --plain 2>/dev/null | awk '{print $1}')"
    # НЕ через `grep -c . || echo 0`: на пустом вводе grep печатает 0 И выходит
    # с кодом 1, поэтому || дописывает второй ноль. Получается «0\n0», и
    # дальше [ -eq ] падает с «integer expected»
    [ -n "$failed" ] && n="$(printf '%s\n' "$failed" | wc -l | tr -d ' ')"
    if [ "$n" -eq 0 ]; then
        audit_value 0 count
        _audit_t units.failed ok "Упавших systemd-юнитов нет" "No failed systemd units"
    else
        audit_value "$n" count
        _audit_t units.failed crit "Упавших юнитов: ${n}" "Failed units: ${n}" "$(printf '%s' "$failed" | tr '\n' ' ')" "$(printf '%s' "$failed" | tr '\n' ' ')"
        # Раньше здесь печаталась вторая находка и тут же откручивался счётчик.
        # В машинном выводе это дало бы фантомную запись и расхождение
        # len(findings) с суммой счётчиков
        if [ "$USFC_AUDIT_JSON" != true ]; then
            t "Подробности: systemctl --failed" "Details: systemctl --failed"
            printf '      %b%s%b\n' "$DIM" "$REPLY_T" "$NC"
        fi
    fi
}

# ── Порты наружу против правил файрвола ───────────────────────────────────────
# TCP и UDP: до 5.0 аудит смотрел только TCP и не видел WireGuard/Hysteria
audit_ports() {
    local p proc open='' unlisted='' rules
    fw_listening
    while read -r p proc; do [ -n "$p" ] && open="${open}${p} "; done <<< "$REPLY_FW_LISTEN"
    if [ -z "$open" ]; then
        _audit_t ports.public ok "Наружу ничего не слушает" "Nothing is listening on public interfaces"
        return 0
    fi

    if ! ufw_active; then
        audit_fix_item ufw
        _audit_t ports.public warn "Порты наружу: ${open}" "Public ports: ${open}" "Файрвол выключен — доступны все. Пункт $(item_number ufw)" "The firewall is off, so all of them are reachable. Item $(item_number ufw)"
        return 0
    fi

    rules="$(ufw status 2>/dev/null)"
    for p in $open; do
        # «443/tcp», «443» (оба протокола) или диапазон с этим портом не ищем:
        # расхождение лишь подсказка, а не дыра
        grep -E "^(${p}|${p%/*})[[:space:]]" <<< "$rules" >/dev/null && continue
        # профиль OpenSSH (ufw allow OpenSSH) — это и есть 22/tcp
        [ "$p" = 22/tcp ] && grep -E "^OpenSSH[[:space:]]" <<< "$rules" >/dev/null && continue
        unlisted="${unlisted}${p} "
    done
    if [ -z "$unlisted" ]; then
        _audit_t ports.firewalled ok "Все открытые порты (${open% }) есть в правилах UFW" "Every open port (${open% }) has a UFW rule"
    else
        # Не «дыра»: UFW их и так режет. Но расхождение стоит увидеть —
        # обычно это сервис, который подняли уже после настройки файрвола
        _audit_t ports.firewalled warn "Слушают, но правил в UFW нет: ${unlisted}" "Listening without a UFW rule: ${unlisted}" "Снаружи закрыты. Если нужны — sudo usfc firewall --allow <порт>" "Blocked from outside. If you need them: sudo usfc firewall --allow <port>"
    fi

    fw_ping_state
    case "$REPLY_FW_PING" in
        off) _audit_t ports.ping ok "Ping: сервер не отвечает" "Ping: the server does not reply" ;;
        on)  _audit_t ports.ping ok "Ping: сервер отвечает" "Ping: the server replies" "Выключить: sudo usfc firewall ping off" "To turn off: sudo usfc firewall ping off" ;;
    esac

    fw_docker_published
    if [ -n "$REPLY_FW_DOCKER" ] && ! fw_docker_on; then
        audit_fix_item ufw
        _audit_t ports.docker warn "Порты Docker-контейнеров открыты мимо UFW" "Docker container ports bypass UFW" "Закрыть: sudo usfc firewall docker on" "To close them: sudo usfc firewall docker on"
    fi
}

# ── SSH ───────────────────────────────────────────────────────────────────────
audit_ssh() {
    local out pa rl
    out="$(sshd -T 2>/dev/null)" || { _audit_t ssh.config warn "Не удалось прочитать конфиг sshd" "Could not read the sshd config"; return 0; }
    pa="$(printf '%s' "$out"  | awk '/^passwordauthentication /{print $2}')"
    rl="$(printf '%s' "$out"  | awk '/^permitrootlogin /{print $2}')"

    if [ "$pa" = "no" ]; then
        _audit_t ssh.password_auth ok "Вход по паролю выключен" "Password login is disabled"
    else
        audit_fix_item sshhardening
        _audit_t ssh.password_auth warn "Вход по паролю разрешён" "Password login is allowed" "Перебор по SSH идёт круглосуточно. Пункт $(item_number sshhardening)" "SSH brute-forcing runs around the clock. Item $(item_number sshhardening)"
    fi

    case "$rl" in
        no|prohibit-password|forced-commands-only)
            _audit_t ssh.root_login ok "Root-логин: ${rl}" "Root login: ${rl}" ;;
        *)
            audit_fix_item sshhardening
            _audit_t ssh.root_login warn "Root-логин разрешён (${rl:-?})" "Root login is allowed (${rl:-?})" "Пункт $(item_number sshhardening)" "Item $(item_number sshhardening)" ;;
    esac

    # Пароль «выключен», но при UsePAM yes он по-прежнему принимается через
    # keyboard-interactive — так выглядит половина «закрытых» серверов
    local kbd pam
    kbd="$(printf '%s' "$out" | awk '/^kbdinteractiveauthentication /{print $2}')"
    pam="$(printf '%s' "$out" | awk '/^usepam /{print $2}')"
    if [ "$pa" = "no" ] && [ "$kbd" = "yes" ] && [ "$pam" = "yes" ]; then
        audit_fix_item sshhardening
        _audit_t ssh.kbd_interactive warn "Пароль принимается через keyboard-interactive" "Passwords are accepted via keyboard-interactive" "KbdInteractiveAuthentication no. Пункт $(item_number sshhardening)" "KbdInteractiveAuthentication no. Item $(item_number sshhardening)"
    fi

    # Кто перебьёт наш drop-in, если его применить (или уже перебивает).
    # Без Include sshd_config.d «конфликтом» оказывается любой ключ основного
    # файла, но пункт сначала вставит Include в начало, и их не будет
    sshd_conflicts
    if [ "$REPLY_SSHD_INCLUDED" = true ] && [ "${#REPLY_SSHD_CONFLICTS[@]}" -gt 0 ]; then
        local first="${REPLY_SSHD_CONFLICTS[0]}" f n k v
        IFS=$'\t' read -r f n k v <<< "$first"
        audit_fix_item sshhardening
        _audit_t ssh.dropin_order warn "Чужой конфиг перебивает hardening: ${f}:${n} (${k} ${v})" "A foreign config overrides hardening: ${f}:${n} (${k} ${v})" "Пункт $(item_number sshhardening) найдёт и закомментирует" "Item $(item_number sshhardening) finds and comments it out"
    fi

    if systemctl is-active fail2ban >/dev/null 2>&1; then
        # Проверяем именно jail sshd, только если fail2ban-client реально отвечает
        # (в контейнере или без доступа к сокету status вернёт ошибку, и ложный warn не нужен)
        if command -v fail2ban-client >/dev/null 2>&1 \
           && fail2ban-client status >/dev/null 2>&1 \
           && ! fail2ban-client status sshd >/dev/null 2>&1; then
            audit_fix_item fail2ban
            _audit_t ssh.fail2ban warn "fail2ban запущен, но jail sshd не активен" \
"fail2ban is running, but the sshd jail is not active" \
"Пункт $(item_number fail2ban)" "Item $(item_number fail2ban)"
        else
            _audit_t ssh.fail2ban ok "fail2ban работает" "fail2ban is running"
        fi
    else
        audit_fix_item fail2ban
        _audit_t ssh.fail2ban warn "fail2ban не работает" "fail2ban is not running" "Пункт $(item_number fail2ban)" "Item $(item_number fail2ban)"
    fi
}

# ── Обновления и перезагрузка ─────────────────────────────────────────────────
audit_updates() {
    local sec
    # Без списков apt имитация upgrade всегда выдаёт ноль — не показываем фальшивый ✓
    if compgen -G '/var/lib/apt/lists/*_Packages*' >/dev/null || compgen -G '/var/lib/apt/lists/*_InRelease' >/dev/null; then
        # apt-get -s: имитация, ничего не ставит — аудиту менять систему нельзя
        sec="$(apt-get -s upgrade 2>/dev/null | grep -ci '^Inst .*security' || true)"
        [[ "$sec" =~ ^[0-9]+$ ]] || sec=0
        audit_value "$sec" count
        if [ "$sec" -gt 0 ]; then
            _audit_t updates.security warn "Не установлено security-обновлений: ${sec}" "Pending security updates: ${sec}" "sudo apt update && sudo apt upgrade" "sudo apt update && sudo apt upgrade"
        else
            _audit_t updates.security ok "Security-обновления установлены" "Security updates are up to date"
        fi
    else
        _audit_t updates.security warn "Списки apt пусты — число обновлений неизвестно" "apt lists are empty — pending updates unknown" "sudo apt update" "sudo apt update"
    fi

    if _ua_enabled; then
        _audit_t updates.unattended ok "unattended-upgrades включён" "unattended-upgrades is enabled"
    else
        audit_fix_item unattended
        _audit_t updates.unattended warn "unattended-upgrades выключен" "unattended-upgrades is disabled" "Пункт $(item_number unattended)" "Item $(item_number unattended)"
    fi

    if [ -f /var/run/reboot-required ]; then
        _audit_t updates.reboot_required warn "Нужна перезагрузка" "Reboot required" "$(cat /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ' | cut -c1-70)" "$(cat /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ' | cut -c1-70)"
    else
        _audit_t updates.reboot_required ok "Перезагрузка не требуется" "No reboot required"
    fi
}

# ── Сертификаты ───────────────────────────────────────────────────────────────
audit_certs() {
    local live=/etc/letsencrypt/live d cert name days end found_cert=false
    [ -d "$live" ] || return 0
    for d in "$live"/*/; do
        [ -d "$d" ] || continue
        cert="${d}cert.pem"
        [ -f "$cert" ] || continue
        name="$(basename "$d")"
        end="$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)"
        [ -n "$end" ] || continue
        found_cert=true
        days=$(( ( $(date -d "$end" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
        audit_subject "$name"
        audit_value "$days" days
        if   [ "$days" -lt 0 ];  then _audit_t cert.expiry crit "Сертификат ${name} просрочен" "Certificate ${name} has expired"
        elif [ "$days" -lt 14 ]; then _audit_t cert.expiry crit "Сертификат ${name}: осталось ${days} дн." "Certificate ${name}: ${days} days left" "Автопродление, похоже, не работает: systemctl status certbot.timer" "Auto-renewal looks broken: systemctl status certbot.timer"
        elif [ "$days" -lt 30 ]; then _audit_t cert.expiry warn "Сертификат ${name}: осталось ${days} дн." "Certificate ${name}: ${days} days left"
        else                          _audit_t cert.expiry ok "Сертификат ${name}: осталось ${days} дн." "Certificate ${name}: ${days} days left"
        fi
    done
    if [ "$found_cert" = true ] && [ -d /run/systemd/system ]; then
        if systemctl is-active certbot.timer >/dev/null 2>&1 && systemctl is-enabled certbot.timer >/dev/null 2>&1; then
            _audit_t cert.timer ok "Таймер certbot.timer включён и активен" "certbot.timer is enabled and active"
        else
            _audit_t cert.timer warn "Таймер автопродления certbot.timer не активен или выключен" \
"Auto-renewal timer certbot.timer is not active or disabled" \
"Включить: sudo systemctl enable --now certbot.timer" "Enable it: sudo systemctl enable --now certbot.timer"
        fi
    fi
}

# Список проверок — в одном месте. Человеческий экран и машинный вывод зовут
# его оба: заведи два экземпляра, и они разъедутся на первой же новой проверке.
run_audit_checks() {
    AUDIT_OK=0; AUDIT_WARN=0; AUDIT_CRIT=0
    AUDIT_J_ID=(); AUDIT_J_SECTION=(); AUDIT_J_LEVEL=()
    AUDIT_J_TEXT=(); AUDIT_J_HINT=(); AUDIT_J_VALUE=(); AUDIT_J_UNIT=(); AUDIT_J_SUBJECT=()
    AUDIT_FIX_ITEMS=()
    REPLY_AUDIT_VALUE=''; REPLY_AUDIT_UNIT=''; REPLY_AUDIT_SUBJECT=''
    AUDIT_SECTION=''; AUDIT_SECTION_TITLE=''; AUDIT_SECTION_PRINTED=false; AUDIT_PRINTED_ANY=false

    _audit_section_t resources "Ресурсы" "Resources";        audit_disk; audit_memory
    _audit_section_t services  "Сервисы" "Services";         audit_units
    _audit_section_t network   "Сеть" "Network";             audit_ports
    _audit_section_t access    "Доступ" "Access";            audit_ssh
    _audit_section_t updates   "Обновления" "Updates";       audit_updates
    if [ -d /etc/letsencrypt/live ]; then
        _audit_section_t certs "Сертификаты" "Certificates"; audit_certs
    fi
}

show_audit() {
    refresh_term_width
    show_header
    t "Аудит сервера" "Server audit"; local _title="$REPLY_T"
    t "— только чтение, ничего не меняется" "— read-only, nothing is changed"
    echo -e "  ${BOLD}${_title}${NC} ${DIM}${REPLY_T}${NC}"
    run_audit_checks
    if [ "$USFC_AUDIT_ONLY_PROBLEMS" = true ] && [ "$AUDIT_PRINTED_ANY" != true ]; then
        echo ""
        t "Замечаний нет" "No issues found"
        printf '  %b✓%b %s\n' "$GREEN" "$NC" "$REPLY_T"
    fi

    echo ""
    hr
    # «3 замечаний» и «1 важных» — согласование по-русски требует трёх форм.
    # Двоеточие обходит проблему и читается не хуже
    t "Итог:" "Summary:";      local _sum="$REPLY_T"
    t "в норме"  "healthy";    local _ok="$REPLY_T"
    t "замечаний" "warnings";  local _wn="$REPLY_T"
    t "важных"   "critical";   local _cr="$REPLY_T"
    printf '  %b%s%b  %s: %b%d%b   %s: %b%d%b   %s: %b%d%b\n' \
        "$BOLD" "$_sum" "$NC" "$_ok" "$GREEN" "$AUDIT_OK" "$NC" "$_wn" "$YELLOW" "$AUDIT_WARN" "$NC" "$_cr" "$RED" "$AUDIT_CRIT" "$NC"
    echo ""
    return 0
}

# ── Машинный вывод ────────────────────────────────────────────────────────────
# jq здесь нельзя: audit обязан работать на свежем сервере, ДО того как
# поставили базовые пакеты. Поэтому экранируем сами.
#
# strip_ansi берём готовый из lib/layout.sh — он снимает оба вида цветовых
# кодов, и настоящий \x1b[, и буквальный текст \033[, который попадает в строки
# из переменных вроде $BOLD. Цветам в JSON делать нечего.
REPLY_JSON=''
_json_esc() {
    strip_ansi "${1-}"
    local s="$REPLY_PLAIN"
    # Обратный слэш ПЕРВЫМ: иначе следующие замены экранировали бы уже
    # собственный вывод и получилось бы \\" вместо \"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    REPLY_JSON="$s"
}

# audit_emit_json — весь отчёт одним документом в stdout.
#
# text и hint остаются на языке интерфейса: машиночитаем здесь id, а текст
# читает человек, открывший файл. Поэтому набор (id, level) обязан совпадать
# на обоих языках — это проверяется тестом.
audit_emit_json() {
    local prev_json="$USFC_AUDIT_JSON"
    USFC_AUDIT_JSON=true
    run_audit_checks
    USFC_AUDIT_JSON="$prev_json"
    local i n="${#AUDIT_J_ID[@]}" total=$((AUDIT_OK + AUDIT_WARN + AUDIT_CRIT))

    printf '{\n'
    _json_esc "${VERSION:-}";        printf '  "usfc": "%s",\n'    "$REPLY_JSON"
    _json_esc "$(date -Is 2>/dev/null)"; printf '  "generated_at": "%s",\n' "$REPLY_JSON"
    _json_esc "$(hostname 2>/dev/null)"; printf '  "host": "%s",\n' "$REPLY_JSON"
    _json_esc "${OS_PRETTY:-}";      printf '  "os": "%s",\n'      "$REPLY_JSON"
    _json_esc "${USFC_LANG:-ru}";    printf '  "lang": "%s",\n'    "$REPLY_JSON"
    printf '  "summary": { "ok": %d, "warn": %d, "crit": %d, "total": %d },\n' \
        "$AUDIT_OK" "$AUDIT_WARN" "$AUDIT_CRIT" "$total"
    printf '  "findings": [\n'
    for ((i = 0; i < n; i++)); do
        printf '    {'
        _json_esc "${AUDIT_J_ID[$i]}";      printf '"id": "%s", '      "$REPLY_JSON"
        _json_esc "${AUDIT_J_SECTION[$i]}"; printf '"section": "%s", ' "$REPLY_JSON"
        _json_esc "${AUDIT_J_LEVEL[$i]}";   printf '"level": "%s", '   "$REPLY_JSON"
        if [ -n "${AUDIT_J_SUBJECT[$i]}" ]; then
            _json_esc "${AUDIT_J_SUBJECT[$i]}"; printf '"subject": "%s", ' "$REPLY_JSON"
        fi
        _json_esc "${AUDIT_J_TEXT[$i]}";    printf '"text": "%s"'      "$REPLY_JSON"
        if [ -n "${AUDIT_J_HINT[$i]}" ]; then
            _json_esc "${AUDIT_J_HINT[$i]}"; printf ', "hint": "%s"' "$REPLY_JSON"
        fi
        # value и unit — только когда число действительно есть. Потребитель
        # проверяет наличие ключа, а не сравнивает с выдуманным -1
        if [ -n "${AUDIT_J_VALUE[$i]}" ]; then
            printf ', "value": %s' "${AUDIT_J_VALUE[$i]}"
            _json_esc "${AUDIT_J_UNIT[$i]}"; printf ', "unit": "%s"' "$REPLY_JSON"
        fi
        if [ "$i" -lt "$((n - 1))" ]; then printf '},\n'; else printf '}\n'; fi
    done
    printf '  ]\n}\n'
}
