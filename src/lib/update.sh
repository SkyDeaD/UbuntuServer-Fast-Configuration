# shellcheck shell=bash
# Модуль usfc: подключается из setup.sh, отдельно не запускается.
# Порядок загрузки — в src/MODULES.

# ═══════════════════════════════════════════════════════════════
# Самообновление — сверяется при каждом запуске
# ═══════════════════════════════════════════════════════════════
# Проверка обязательна на КАЖДОМ запуске, кэша по времени тут нет специально.
# Ускорение достигается иначе: curl уходит в фон первой же строкой main(), пока
# считается кэш пакетов и статусы. Итоговая цена — max(сеть, локальная работа),
# а не их сумма, как было раньше.
UPDATE_CHECK_FILE=""
UPDATE_CHECK_PID=""
USFC_UPDATE_CHECK_ONLY=false

# Убрать временный файл и фоновый curl проверки обновлений (зовётся в trap EXIT)
cleanup_update_check() {
    if [ -n "$UPDATE_CHECK_PID" ] && kill -0 "$UPDATE_CHECK_PID" 2>/dev/null; then
        kill -CONT "$UPDATE_CHECK_PID" 2>/dev/null
        kill -TERM "$UPDATE_CHECK_PID" 2>/dev/null
    fi
    UPDATE_CHECK_PID=""
    [ -n "$UPDATE_CHECK_FILE" ] && rm -f "$UPDATE_CHECK_FILE"
    UPDATE_CHECK_FILE=""
}

# Проверка уходит в ОТДЕЛЬНУЮ СЕССИЮ, и это не перестраховка, а лечение
# зависания. Симптом: `curl … | sudo bash` на чистой машине доходил до
# «SSH-порт: 22» и вставал намертво — ни меню, ни ошибки. Замер на Ubuntu
# 26.04 (там уже sudo-rs и `Defaults use_pty`):
#
#     strace: --- SIGTTIN {si_signo=SIGTTIN, si_code=SI_KERNEL} ---
#             --- stopped by SIGTTIN ---
#     ps:     T+  curl -fsSL --max-time 5 …
#
# Механика: sudo крутит скрипт в своей псевдотерминальной сессии, и на первом
# же чтении терминала (вопрос о языке при первом запуске) группа процессов
# оказывается фоновой. Ядро шлёт SIGTTIN ВСЕЙ ГРУППЕ, а не одному читателю, —
# вместе со скриптом его получает и фоновая проверка. Скрипт sudo затем
# оживляет, а про проверку не знает: она остаётся в состоянии T навсегда,
# и `wait` за ней не возвращается никогда.
#
# Условие воспроизведения — ровно два слагаемых: скрипт пришёл в sudo по трубе
# И задаётся вопрос о языке. Поэтому запуск установленного usfc работал, а
# установка одной командой из README — нет.
#
# Проверено перебором, а не рассуждением: увод дескрипторов от терминала
# НЕ помогает (дело в группе, а не в fd), `setsid` помогает, `trap '' TTIN`
# тоже. Выбран setsid: SIGSTOP не игнорируется вовсе, а до чужой сессии он
# и не дойдёт. Тем же движением снимается прежняя болячка с Ctrl+C —
# сигнал терминала до чужой сессии не доходит.
start_update_check() {
    [ -n "${USFC_NO_UPDATE:-}" ] && return 0
    UPDATE_CHECK_FILE="$(mktemp)"
    if command -v setsid >/dev/null 2>&1; then
        setsid curl -fsSL --max-time 5 "${REPO_RAW_BASE}/VERSION" \
            -o "$UPDATE_CHECK_FILE" </dev/null >/dev/null 2>&1 &
    else
        # Запасной путь, если setsid вдруг нет: гасим сигналы управления
        # заданиями внутри подоболочки. Игнорируемые диспозиции переживают
        # exec, так что curl наследует их вместе с запуском
        ( trap '' INT TSTP TTIN TTOU
          curl -fsSL --max-time 5 "${REPO_RAW_BASE}/VERSION" \
              -o "$UPDATE_CHECK_FILE" ) </dev/null >/dev/null 2>&1 &
    fi
    UPDATE_CHECK_PID=$!
}

# Ожидание фоновой проверки ВСЕГДА конечно. Голый `wait` бесконечен по своей
# природе: остановленный процесс не завершится никогда, и пользователь получит
# не «проверка не удалась», а мёртвый экран. Один такой запуск уже случился,
# и цена ошибки здесь несимметрична — пропущенная проверка стоит строки
# в выводе, зависший старт стоит всего инструмента.
#
# Срок с запасом к --max-time 5 у самого curl: на здоровом запуске цикл
# отрабатывает за первую же итерацию, sleep не вызывается ни разу.
UPDATE_CHECK_WAIT_DS=80

# usfc_wait_check <pid> — 0 если дождались, 1 если вышел срок
usfc_wait_check() {
    local pid="$1" left="$UPDATE_CHECK_WAIT_DS"
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$left" -le 0 ]; then
            # Остановленный процесс не увидит TERM, пока его не разбудят,
            # поэтому сперва CONT — иначе он останется висеть до перезагрузки
            kill -CONT "$pid" 2>/dev/null
            kill -TERM "$pid" 2>/dev/null
            return 1
        fi
        sleep 0.1
        left=$((left - 1))
    done
    wait "$pid" 2>/dev/null
    return 0
}

# Синхронная попытка — вторая и последняя. Одна фоновая проверка не переживала
# ничего: ни Ctrl+C, ни моргнувшую сеть, ни случайный 429 от GitHub, — и до
# следующего запуска пользователь оставался без проверки вовсе.
REPLY_REMOTE_VERSION=''
fetch_remote_version() {
    REPLY_REMOTE_VERSION="$(curl -fsSL --retry 1 --connect-timeout 5 --max-time 15 \
        "${REPO_RAW_BASE}/VERSION" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$REPLY_REMOTE_VERSION" ]
}

# ── Транзакционная установка новой версии ─────────────────────────────────────
# Скрипт состоит из точки входа и трёх десятков модулей, и обновлять их по
# одному поверх работающей установки нельзя: оборвётся сеть на середине —
# останется новый setup.sh со старыми модулями, то есть код, зовущий функции,
# которых ещё нет. Именно так устроено обновление в MTProxyL, откуда взята идея
# раскладки по lib/, и там это признают прямо в выводе: «часть библиотек
# не обновилась, можно продолжать работу». Продолжать нельзя.
#
# Поэтому здесь всё или ничего:
#   1. качаем ВСЁ в отдельный каталог lib.new, каждый файл через временный
#      и с bash -n;
#   2. любая осечка — rm -rf lib.new и выход, рабочая установка не тронута;
#   3. только когда всё на месте — короткая серия переименований.
#
# Побочная польза от подмены каталога целиком: модули, исчезнувшие из нового
# манифеста, пропадают сами. При пофайловом обновлении они оставались бы
# висеть и грузиться.

# usfc_fetch_to <url-хвост> <куда> — скачать, проверить синтаксис, положить.
# Через временный файл: оборванная закачка не должна оставить обрубок.
usfc_fetch_to() {
    local rel="$1" dest="$2" tmp
    tmp="$(mktemp)" || return 1
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
            "${REPO_RAW_BASE}/${rel}" -o "$tmp" 2>/dev/null; then
        rm -f "$tmp"; return 1
    fi
    # .sh проверяем на синтаксис: битый модуль лучше не класть вовсе
    case "$rel" in
        *.sh) bash -n "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; } ;;
    esac
    mkdir -p "$(dirname "$dest")" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$dest" || { rm -f "$tmp"; return 1; }
}

# usfc_now_ms → REPLY_MS: текущее время в миллисекундах. EPOCHREALTIME есть
# с bash 5; на bash 4 — date +%s%N, а если и он не умеет (BSD) — целые секунды
REPLY_MS=0
usfc_now_ms() {
    local s
    if [ -n "${EPOCHREALTIME:-}" ]; then
        s="${EPOCHREALTIME/[.,]/}"   # микросекунды; разделитель зависит от локали
        REPLY_MS=$(( 10#${s} / 1000 )); return 0
    fi
    s="$(date +%s%N 2>/dev/null)"
    case "$s" in
        ''|*[!0-9]*) REPLY_MS=$(( SECONDS * 1000 )) ;;
        *) REPLY_MS=$(( 10#${s} / 1000000 )) ;;
    esac
}

# usfc_fetch_many <каталог> <url-хвост>... — скачать все файлы разом.
# По одному curl на файл — это TLS-рукопожатие на каждый: 47 модулей шли
# ~25 с. Один curl --parallel тянет их за секунду. Что не пришло этим
# заходом (нет --parallel в curl, сбой на отдельном файле), докачивается
# по одному через usfc_fetch_to. В REPLY_FETCH_FAILED — первый файл,
# который не удалось получить и проверить.
# На терминале строка прогресса перезаписывается по мере завершения файлов;
# без терминала (cloud-init, труба) \r не печатается вовсе. После успеха
# USFC_FETCH_BYTES и USFC_FETCH_MS — для usfc_fetch_summary
REPLY_FETCH_FAILED=""
USFC_FETCH_BYTES=0
USFC_FETCH_MS=0
usfc_fetch_many() {
    local dir="$1" rel args=() total
    shift
    total=$#
    REPLY_FETCH_FAILED=""
    USFC_FETCH_BYTES=0; USFC_FETCH_MS=0
    for rel in "$@"; do
        mkdir -p "$(dirname "${dir}/${rel}")" || { REPLY_FETCH_FAILED="$rel"; return 1; }
        args+=("${REPO_RAW_BASE}/${rel}" -o "${dir}/${rel}.part")
    done
    # Общий код возврата не годится — судим по каждому файлу: curl печатает
    # «код размер путь» на каждую передачу в stderr (%{stderr}: stdout через
    # трубу буферизуется до конца, а stderr — построчно, по мере готовности),
    # принимаем только с кодом 0. Обрыв ровно на границе команд bash -n не
    # заметил бы. Прочие строки stderr (ошибки -S, предупреждения retry) для
    # прогресса игнорируются
    local done_ok="" line code size fname shown n=0 bytes=0 unit tty=false t0
    local re='^([0-9]+) ([0-9]+) (.+\.part)$'
    [ -t 1 ] && tty=true
    t "КБ" "KB"; unit="$REPLY_T"
    usfc_now_ms; t0=$REPLY_MS
    while IFS= read -r line; do
        [[ $line =~ $re ]] || continue
        code="${BASH_REMATCH[1]}"; size="${BASH_REMATCH[2]}"; fname="${BASH_REMATCH[3]}"
        n=$(( n + 1 ))
        done_ok+="${code} ${fname}"$'\n'
        [ "$code" = 0 ] && bytes=$(( bytes + size ))
        if $tty; then
            shown="${fname#"${dir}"/}"; shown="${shown%.part}"; shown="${shown#lib/}"
            printf '\r\033[K  %b↓%b [%d/%d] %s  %d %s' "$DIM" "$NC" "$n" "$total" "$shown" \
                "$(( (size + 512) / 1024 ))" "$unit"
        fi
    done < <(curl -fsSL --no-progress-meter --parallel --parallel-max 8 --remove-on-error \
        --retry 3 --retry-delay 2 --max-time 30 \
        -w '%{stderr}%{exitcode} %{size_download} %{filename_effective}\n' "${args[@]}" 2>&1 >/dev/null)
    $tty && [ "$n" -gt 0 ] && printf '\r\033[K'
    for rel in "$@"; do
        case $'\n'"${done_ok}" in
            *$'\n'"0 ${dir}/${rel}.part"$'\n'*) ;;
            *) rm -f "${dir}/${rel}.part" ;;
        esac
        if [ -s "${dir}/${rel}.part" ]; then
            case "$rel" in
                *.sh) bash -n "${dir}/${rel}.part" 2>/dev/null || rm -f "${dir}/${rel}.part" ;;
            esac
        fi
        if [ -s "${dir}/${rel}.part" ] && mv "${dir}/${rel}.part" "${dir}/${rel}"; then
            continue
        fi
        rm -f "${dir}/${rel}.part"
        usfc_fetch_to "$rel" "${dir}/${rel}" || { REPLY_FETCH_FAILED="$rel"; return 1; }
    done
    usfc_now_ms
    USFC_FETCH_BYTES=$bytes
    USFC_FETCH_MS=$(( REPLY_MS - t0 ))
    return 0
}

# usfc_wrap_dim <префикс> <имя>... — имена через пробел, тусклым цветом,
# с переносом по ширине терминала; продолжение выровнено под первое имя
usfc_wrap_dim() {
    local prefix="$1" indent name line w
    shift
    w="${COLUMNS:-}"
    case "$w" in ''|*[!0-9]*) w="$(tput cols 2>/dev/null)" ;; esac
    case "$w" in ''|*[!0-9]*) w=80 ;; esac
    [ "$w" -lt 40 ] && w=40
    indent="${prefix//?/ }"
    line="$prefix"
    for name in "$@"; do
        if [ "${#line}" -eq "${#prefix}" ]; then
            line+="$name"
        elif [ $(( ${#line} + 1 + ${#name} )) -gt "$w" ]; then
            printf '%b%s%b\n' "$DIM" "$line" "$NC"
            line="${indent}${name}"
        else
            line+=" ${name}"
        fi
    done
    [ "${#line}" -gt "${#prefix}" ] && printf '%b%s%b\n' "$DIM" "$line" "$NC"
    return 0
}

# usfc_fetch_summary <url-хвост>... — итог после успешного usfc_fetch_many:
# «✓ 47 модулей · 412 КБ · 1,3 с» и под ним имена в двух группах
usfc_fetch_summary() {
    local total=$# rel name kb tenth word unit secs lbl_core lbl_items pad
    local fs_core=() fs_items=()
    kb=$(( (USFC_FETCH_BYTES + 512) / 1024 ))
    tenth=$(( USFC_FETCH_MS / 1000 )).$(( USFC_FETCH_MS % 1000 / 100 ))
    # склонение (ru): 1 модуль, 2–4 модуля, остальное — модулей
    case "$(( total % 100 ))" in
        11|12|13|14) t "модулей" "modules" ;;
        *) case "$(( total % 10 ))" in
               1) t "модуль" "module" ;;
               2|3|4) t "модуля" "modules" ;;
               *) t "модулей" "modules" ;;
           esac ;;
    esac
    word="$REPLY_T"
    if [ "$USFC_LANG" = en ]; then
        [ "$total" -eq 1 ] && word="module" || word="modules"
    else
        tenth="${tenth/./,}"
    fi
    t "КБ" "KB"; unit="$REPLY_T"
    t "с" "s"; secs="$REPLY_T"
    printf '  %b✓%b %d %s · %d %s · %s %s\n' "$GREEN" "$NC" "$total" "$word" "$kb" "$unit" "$tenth" "$secs"
    for rel in "$@"; do
        name="${rel#lib/}"; name="${name%.sh}"
        case "$name" in
            items/*) fs_items+=("${name#items/}") ;;
            *) fs_core+=("$name") ;;
        esac
    done
    t "ядро:" "core:"; lbl_core="$REPLY_T"
    t "пункты:" "items:"; lbl_items="$REPLY_T"
    # метки выравниваем по длинной
    pad=""
    while [ $(( ${#lbl_core} + ${#pad} )) -lt "${#lbl_items}" ]; do pad+=" "; done
    lbl_core+="$pad"
    pad=""
    while [ $(( ${#lbl_items} + ${#pad} )) -lt "${#lbl_core}" ]; do pad+=" "; done
    lbl_items+="$pad"
    [ "${#fs_core[@]}" -gt 0 ] && usfc_wrap_dim "    ${lbl_core} " "${fs_core[@]}"
    [ "${#fs_items[@]}" -gt 0 ] && usfc_wrap_dim "    ${lbl_items} " "${fs_items[@]}"
    return 0
}

# usfc_stage_diff <stage> — что поменялось против живой установки. Новый
# список — REPLY_MANIFEST (скачанный), старый — живой MODULES
usfc_stage_diff() {
    local stage="$1" rel short total msg
    local mf_new=("${REPLY_MANIFEST[@]}") mf_old=() mf_chg=() nl_new=$'\n' nl_old=$'\n'
    local added=0 removed=0
    if [ -f "${USFC_ROOT}/MODULES" ] && usfc_parse_manifest "${USFC_ROOT}/MODULES"; then
        mf_old=("${REPLY_MANIFEST[@]}")
    fi
    REPLY_MANIFEST=("${mf_new[@]}")
    total="${#mf_new[@]}"
    for rel in ${mf_old[@]+"${mf_old[@]}"}; do nl_old+="${rel}"$'\n'; done
    for rel in "${mf_new[@]}"; do
        nl_new+="${rel}"$'\n'
        short="${rel#lib/}"; short="${short%.sh}"; short="${short#items/}"
        case "$nl_old" in
            *$'\n'"${rel}"$'\n'*)
                cmp -s "${stage}/${rel}" "${USFC_ROOT}/${rel}" || mf_chg+=("$short") ;;
            *) added=$(( added + 1 )) ;;
        esac
    done
    for rel in ${mf_old[@]+"${mf_old[@]}"}; do
        case "$nl_new" in *$'\n'"${rel}"$'\n'*) ;; *) removed=$(( removed + 1 )) ;; esac
    done
    if [ "${#mf_chg[@]}" -eq 0 ] && [ "$added" -eq 0 ] && [ "$removed" -eq 0 ]; then
        log_info_t "Модули не изменились" "Modules unchanged"
        return 0
    fi
    t "изменено ${#mf_chg[@]} из ${total}" "changed ${#mf_chg[@]} of ${total}"
    msg="$REPLY_T"
    if [ "${#mf_chg[@]}" -gt 0 ]; then
        if [ "${#mf_chg[@]}" -gt 12 ]; then
            msg+=": ${mf_chg[*]:0:12} …"
        else
            msg+=": ${mf_chg[*]}"
        fi
    fi
    if [ "$added" -gt 0 ]; then t "новых ${added}" "new ${added}"; msg+="; ${REPLY_T}"; fi
    if [ "$removed" -gt 0 ]; then t "удалено ${removed}" "removed ${removed}"; msg+="; ${REPLY_T}"; fi
    log_info "$msg"
}

# Читает список модулей из файла манифеста в массив REPLY_MANIFEST
REPLY_MANIFEST=()
usfc_parse_manifest() {
    REPLY_MANIFEST=()
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) continue ;; esac
        # та же проверка, что в setup.sh: строка — это путь внутри установки
        case "$line" in
            *..*|*[!A-Za-z0-9_./-]*) REPLY_MANIFEST=(); return 1 ;;
            lib/*.sh) REPLY_MANIFEST+=("$line") ;;
            *) REPLY_MANIFEST=(); return 1 ;;
        esac
    done < "$1"
    [ "${#REPLY_MANIFEST[@]}" -gt 0 ]
}

# usfc_stage_loads <setup.sh> — скачанная версия загружается целиком. Код
# возврата source — это код последней команды, а не «всё загрузилось»,
# поэтому спрашиваем у загруженного кода сам результат: main и parse_args
# на месте. Вывод «OK» сравниваем целиком: exit внутри модуля его не даст
usfc_stage_loads() {
    local out
    out="$(USFC_SOURCE_ONLY=1 USFC_NO_UPDATE=1 bash -c \
        'source "$1" >/dev/null 2>&1; declare -F main parse_args >/dev/null && echo OK' \
        _ "$1" 2>/dev/null)"
    [ "$out" = OK ]
}

# usfc_install_target <файл> — где файл установки лежит на диске
usfc_install_target() {
    case "$1" in
        setup.sh) printf '%s' "$SCRIPT_PATH" ;;
        *)        printf '%s' "${USFC_ROOT}/$1" ;;
    esac
}

# usfc_rollback_install <old_lib> <old_files> <live_lib> — вернуть установку
# как была: lib, setup.sh, MODULES и VERSION. Файлы возвращаются cp, а не mv:
# именно переименование могло упасть, и откат не должен зависеть от него.
# Файла, которого раньше не было, не будет и после
usfc_rollback_install() {
    local old_lib="$1" old_files="$2" live_lib="$3" f dest
    rm -rf "$live_lib"
    [ -d "$old_lib" ] && mv "$old_lib" "$live_lib"
    for f in setup.sh MODULES VERSION; do
        dest="$(usfc_install_target "$f")"
        if [ -f "${old_files}/${f}" ]; then cp -p "${old_files}/${f}" "$dest"; else rm -f "$dest"; fi
    done
}

# install_update <новая версия> — 0 если установили и можно перезапускаться
# _usfc_release_base <версия> → REPLY_RELEASE_BASE
# Если идём из основного main (без USFC_REPO_RAW_BASE) и в репозитории есть
# иммутабельный тег v<версия> — качаем весь релиз с тега: это исключает
# смешивание старых и новых модулей в 5-минутном окне кэша Fastly CDN.
REPLY_RELEASE_BASE=""
_usfc_release_base() {
    local ver="$1" tag_base tag_ver
    REPLY_RELEASE_BASE="$REPO_RAW_BASE"
    [ -n "${USFC_REPO_RAW_BASE:-}" ] && return 0
    case "$REPO_RAW_BASE" in
        */main/src)
            tag_base="${REPO_RAW_BASE%/main/src}/v${ver}/src"
            tag_ver="$(curl -fsSL --connect-timeout 3 --max-time 6 "${tag_base}/VERSION" 2>/dev/null | tr -d '[:space:]')"
            [ "$tag_ver" = "$ver" ] && REPLY_RELEASE_BASE="$tag_base"
            ;;
    esac
}

# Краткий список изменений между текущей и новой версией из CHANGELOG (best-effort)
usfc_show_changelog_diff() {
    local from_ver="$1" to_ver="$2" base cl_file out line
    _usfc_release_base "$to_ver"
    base="${REPLY_RELEASE_BASE%/src}"
    if [ "$USFC_LANG" = en ]; then cl_file="CHANGELOG.en.md"; else cl_file="CHANGELOG.md"; fi
    out="$(curl -fsSL --connect-timeout 3 --max-time 6 "${base}/${cl_file}" 2>/dev/null | awk -v to="$to_ver" -v from="$from_ver" '
        /^## \[/ {
            ver = $0; sub(/^## \[/, "", ver); sub(/\].*/, "", ver)
            if (ver == to) { on = 1 }
            else if (on && ver == from) { exit }
        }
        on && n < 25 { print; n++ }
    ')"
    [ -n "$out" ] || return 0
    echo ""
    log_info_t "Что изменилось (${from_ver} → ${to_ver}):" "What changed (${from_ver} → ${to_ver}):"
    while IFS= read -r line; do
        printf '    %b%s%b\n' "$DIM" "$line" "$NC"
    done <<< "$out"
    echo ""
}

install_update() {
    local new_version="$1"
    local stage="${USFC_ROOT}/.usfc-stage"
    local live_lib="${USFC_ROOT}/lib"
    _usfc_release_base "$new_version"
    local REPO_RAW_BASE="$REPLY_RELEASE_BASE"

    # хвост прерванной попытки нам не нужен
    rm -rf "$stage"
    mkdir -p "$stage/lib" || { log_error_t "Не удалось создать ${stage}" \
"Could not create ${stage}"; return 1; }

    # Манифест берём СКАЧАННЫЙ, а не свой: список модулей в новой версии может
    # отличаться. Выковыривать его регуляркой из кода (как делает MTProxyL)
    # значит однажды разойтись с реальностью
    if ! usfc_fetch_to "MODULES" "${stage}/MODULES" || ! usfc_parse_manifest "${stage}/MODULES"; then
        log_error_t "Не удалось получить список модулей — остаюсь на ${VERSION}" \
"Could not fetch the module list — staying on ${VERSION}"
        rm -rf "$stage"; return 1
    fi

    if ! usfc_fetch_to "setup.sh" "${stage}/setup.sh"; then
        log_error_t "Не удалось скачать setup.sh — остаюсь на ${VERSION}" \
"Could not download setup.sh — staying on ${VERSION}"
        rm -rf "$stage"; return 1
    fi

    local total="${#REPLY_MANIFEST[@]}"
    if usfc_fetch_many "$stage" "${REPLY_MANIFEST[@]}"; then
        usfc_fetch_summary "${REPLY_MANIFEST[@]}"
        usfc_stage_diff "$stage"
    else
        t "Скачивание модулей (${total})" "Downloading modules (${total})"
        printf '  %b✗%b %s\n' "$RED" "$NC" "$REPLY_T"
        log_error_t "Модуль ${REPLY_FETCH_FAILED} не скачался или не прошёл проверку синтаксиса" \
"Module ${REPLY_FETCH_FAILED} failed to download or failed the syntax check"
        log_info_t "Ничего не меняю: установка ${VERSION} осталась как была" \
"Changing nothing: the ${VERSION} install is untouched"
        rm -rf "$stage"
        return 1
    fi

    # VERSION — из той же выкачки, что и модули: фоновая проверка была
    # раньше, и пуш между ними дал бы версию, не совпадающую с кодом
    if ! usfc_fetch_to "VERSION" "${stage}/VERSION" \
       || ! usfc_valid_version "$(tr -d '[:space:]' < "${stage}/VERSION")"; then
        log_error_t "Не удалось получить версию — остаюсь на ${VERSION}" \
"Could not fetch the version — staying on ${VERSION}"
        rm -rf "$stage"; return 1
    fi
    [ "$(tr -d '[:space:]' < "${stage}/VERSION")" = "$new_version" ] || \
        new_version="$(tr -d '[:space:]' < "${stage}/VERSION")"

    # config.jsonc — необязательный ассет для fastfetch (не валит обновление, если его нет в ветке/фикстуре)
    usfc_fetch_to "config.jsonc" "${stage}/config.jsonc" 2>/dev/null || rm -f "${stage}/config.jsonc"

    # Синтаксис каждого модуля проверен, но этого мало: модуль с ошибкой на
    # верхнем уровне (не та функция, не тот порядок) проходит bash -n. Новый
    # код загружается целиком до того, как заменит рабочий
    if ! usfc_stage_loads "${stage}/setup.sh"; then
        log_error_t "Новая версия ${new_version} не загружается — остаюсь на ${VERSION}" \
"Version ${new_version} fails to load — staying on ${VERSION}"
        rm -rf "$stage"; return 1
    fi

    # ── Точка невозврата: дальше только переименования ────────────────────
    # Всё скачано и проверено. mv в пределах одной ФС атомарен на каждый файл,
    # а между ними нет ни сети, ни проверок — окно, в котором установка
    # смешанная, схлопнуто до нескольких системных вызовов.
    local old_lib="${USFC_ROOT}/lib.old.$$"
    # Прежние setup.sh, MODULES и VERSION — рядом, как old_lib: если замена
    # оборвётся посреди, возвращаются все четыре вещи, а не один lib. Иначе
    # новый setup.sh остался бы с чужим MODULES — смешанная установка
    local old_files="${USFC_ROOT}/files.old.$$" f
    rm -rf "$old_files"
    if ! mkdir -p "$old_files"; then
        log_error_t "Не удалось создать ${old_files} — остаюсь на ${VERSION}" \
"Could not create ${old_files} — staying on ${VERSION}"
        rm -rf "$stage"; return 1
    fi
    for f in setup.sh MODULES VERSION; do
        if [ -f "$(usfc_install_target "$f")" ] && ! cp -p "$(usfc_install_target "$f")" "${old_files}/${f}"; then
            log_error_t "Не удалось сохранить ${f} — остаюсь на ${VERSION}" \
"Could not back up ${f} — staying on ${VERSION}"
            rm -rf "$stage" "$old_files"; return 1
        fi
    done
    if [ -d "$live_lib" ] && ! mv "$live_lib" "$old_lib"; then
        log_error_t "Не удалось освободить ${live_lib} — остаюсь на ${VERSION}" \
"Could not move ${live_lib} aside — staying on ${VERSION}"
        rm -rf "$stage" "$old_files"; return 1
    fi
    # Старый lib удаляется только после полного успеха. Любой сбой ниже —
    # откат всего: lib, setup.sh, MODULES, VERSION
    if ! mv "${stage}/lib" "$live_lib"; then
        usfc_rollback_install "$old_lib" "$old_files" "$live_lib"
        log_error_t "Не удалось поставить новые модули — вернул ${VERSION}" \
"Could not put the new modules in place — restored ${VERSION}"
        rm -rf "$stage" "$old_files"; return 1
    fi
    if ! mv "${stage}/setup.sh" "$SCRIPT_PATH" || ! mv "${stage}/MODULES" "${USFC_ROOT}/MODULES" \
       || ! mv "${stage}/VERSION" "${USFC_ROOT}/VERSION"; then
        usfc_rollback_install "$old_lib" "$old_files" "$live_lib"
        log_error_t "Обновление прервано на замене файлов — ${VERSION} возвращена целиком (модули, setup.sh, MODULES, VERSION); если usfc не запускается, переустановите: curl -fsSL ${USFC_INSTALL_URL} | sudo bash" \
"The update stopped while replacing files — ${VERSION} restored in full (modules, setup.sh, MODULES, VERSION); if usfc fails to start, reinstall: curl -fsSL ${USFC_INSTALL_URL} | sudo bash"
        rm -rf "$stage" "$old_files"; return 1
    fi
    # права — как в install.sh: файлы из mktemp приходят 0600
    if [ -f "${stage}/config.jsonc" ]; then
        mv "${stage}/config.jsonc" "${USFC_ROOT}/config.jsonc" 2>/dev/null && chmod 644 "${USFC_ROOT}/config.jsonc" 2>/dev/null || true
    fi
    chmod 755 "$SCRIPT_PATH"
    chmod -R u=rwX,go=rX "$live_lib"
    chmod 644 "${USFC_ROOT}/MODULES" "${USFC_ROOT}/VERSION"
    rm -rf "$stage" "$old_lib" "$old_files"
    return 0
}

# Права установки: setup.sh 755, модули и MODULES/VERSION 644. Зовётся из main
# на каждом запуске. Обновление выполняет код ПРЕЖНЕЙ версии, а до 5.2.1 он
# оставлял setup.sh 0711 (mktemp + chmod +x): без +r голый `usfc` от
# пользователя падал невнятно, а не просьбой о sudo. Без этого вызова
# исправленные права доехали бы только со следующим обновлением
usfc_fix_install_perms() {
    chmod 755 "${USFC_ROOT}/setup.sh" 2>/dev/null
    chmod -R u=rwX,go=rX "${USFC_ROOT}/lib" 2>/dev/null
    chmod 644 "${USFC_ROOT}/MODULES" "${USFC_ROOT}/VERSION" 2>/dev/null
    [ -f "${USFC_ROOT}/config.jsonc" ] && chmod 644 "${USFC_ROOT}/config.jsonc" 2>/dev/null
    return 0
}

# Версия — только цифры и точки: строка попадает в файл и в сравнение
# sort -V, а обрывок ответа или HTML-страница ошибки версией не являются
usfc_valid_version() {
    [[ "${1:-}" =~ ^[0-9]+(\.[0-9]+)*$ ]]
}

check_for_update() {
    if [ -n "${USFC_NO_UPDATE:-}" ]; then
        log_info_t "Проверка обновлений отключена (--no-update)" \
"Update check disabled (--no-update)"
        return 1
    fi

    local remote_version=""
    if [ -n "$UPDATE_CHECK_PID" ]; then
        usfc_wait_check "$UPDATE_CHECK_PID"
        UPDATE_CHECK_PID=""
        remote_version="$(tr -d '[:space:]' < "$UPDATE_CHECK_FILE" 2>/dev/null)"
        rm -f "$UPDATE_CHECK_FILE"
    fi

    # Пусто — пробуем ещё раз, уже синхронно. Причину при этом не выдумываем:
    # прежний текст называл сеть и отсутствие файла, хотя не проверял ни того,
    # ни другого, — и врал ровно в том случае, когда проверку просто прервали
    if [ -z "$remote_version" ]; then
        log_info_t "Проверяю обновления ещё раз..." "Retrying the update check..."
        if fetch_remote_version; then
            remote_version="$REPLY_REMOTE_VERSION"
        else
            log_warn_t "Не удалось проверить обновления — остаюсь на ${VERSION}" \
"Could not check for updates — staying on ${VERSION}"
            log_info_t "Отключить проверку: ${BOLD}usfc --no-update${NC}" \
"Skip the check with: ${BOLD}usfc --no-update${NC}"
            return 0
        fi
    fi

    if [ -n "$remote_version" ] && ! usfc_valid_version "$remote_version"; then
        log_warn_t "Ответ сервера не похож на номер версии — проверка обновлений пропущена" \
"The server reply does not look like a version number — skipping the update check"
        return 1
    fi
    if [ "$remote_version" = "$VERSION" ]; then
        return 1
    fi

    # sort -V — версии сравниваются по-настоящему (4.2.0 > 4.1.1), а не строковым "!="
    local newest
    newest="$(printf '%s\n%s\n' "$VERSION" "$remote_version" | sort -V | tail -n1)"
    if [ "$newest" = "$VERSION" ]; then
        # Локальная версия новее той, что в репозитории. Обновляться назад мы не
        # станем — молча откатить себя хуже, чем ничего не сделать. Но и молчать
        # тут нельзя: ровно это молчание сделало бы невидимой перенумерацию
        # релизов (в репозитории номер стал бы ниже, а на экране — «всё свежее»).
        log_info_t "В репозитории ${remote_version}, у вас ${VERSION} — обновляться некуда" \
"Repository has ${remote_version}, you have ${VERSION} — nothing to update to"
        return 1
    fi

    log_info_t "Доступна новая версия: ${BOLD}${remote_version}${NC} ${DIM}(у вас ${VERSION})${NC}" \
"New version available: ${BOLD}${remote_version}${NC} ${DIM}(you have ${VERSION})${NC}"
    usfc_show_changelog_diff "$VERSION" "$remote_version"
    if ask_yn_t "Обновить usfc до ${remote_version} сейчас?" "Update usfc to ${remote_version} now?"; then
        if install_update "$remote_version"; then
            log_success_t "Обновлено до ${remote_version}, перезапускаю..." \
"Updated to ${remote_version}, restarting..."
            exec "$SCRIPT_PATH" "${USFC_ORIG_ARGS[@]+"${USFC_ORIG_ARGS[@]}"}"
        fi
    fi
    return 0
}

# Команда `usfc update [--check] [--yes]`
update_cmd() {
    local remote_version="" newest
    if ! fetch_remote_version; then
        log_error_t "Не удалось проверить обновления (проверьте сеть и доступность github.com)" "Could not check for updates (check network access to github.com)"
        return 1
    fi
    remote_version="$REPLY_REMOTE_VERSION"
    if ! usfc_valid_version "$remote_version"; then
        log_error_t "Ответ сервера не похож на номер версии: ${remote_version}" "The server reply does not look like a version number: ${remote_version}"
        return 1
    fi
    if [ "$remote_version" = "$VERSION" ]; then
        log_success_t "Установлена актуальная версия: ${VERSION}" "Already on the latest version: ${VERSION}"
        return 0
    fi
    newest="$(printf '%s\n%s\n' "$VERSION" "$remote_version" | sort -V | tail -n1)"
    if [ "$newest" = "$VERSION" ]; then
        log_info_t "В репозитории ${remote_version}, у вас ${VERSION} — обновляться некуда" "Repository has ${remote_version}, you have ${VERSION} — nothing to update to"
        return 0
    fi
    log_info_t "Доступна новая версия: ${BOLD}${remote_version}${NC} ${DIM}(у вас ${VERSION})${NC}" "New version available: ${BOLD}${remote_version}${NC} ${DIM}(you have ${VERSION})${NC}"
    usfc_show_changelog_diff "$VERSION" "$remote_version"
    if [ "$USFC_UPDATE_CHECK_ONLY" = true ]; then
        log_info_t "Обновить: ${BOLD}sudo usfc update${NC}" "Update with: ${BOLD}sudo usfc update${NC}"
        return 0
    fi
    if [ "$USFC_ASSUME_YES" != true ]; then
        ask_yn_t "Обновить usfc до ${remote_version} сейчас?" "Update usfc to ${remote_version} now?" || {
            log_info_t "Отменено" "Cancelled"
            return 0
        }
    fi
    if install_update "$remote_version"; then
        log_success_t "usfc обновлён до ${remote_version}" "usfc updated to ${remote_version}"
        return 0
    fi
    return 1
}
