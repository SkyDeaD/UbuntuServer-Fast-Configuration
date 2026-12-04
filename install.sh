#!/bin/bash
# usfc — быстрая установка
# Использование: curl -fsSL https://raw.githubusercontent.com/SkyDeaD/UbuntuServer-Fast-Configuration/main/install.sh | sudo bash && source ~/.bashrc
# "&& source ~/.bashrc" — не косметика: это выполняется уже в ТВОЕЙ оболочке
# (в отличие от того, что делает изнутри сам скрипт), поэтому реально
# подхватывает новые алиасы/промпт сразу после первой установки
set -uo pipefail

REPO="SkyDeaD/UbuntuServer-Fast-Configuration"
# Переменной, а не константой: так путь подменяет tests/test_install_args.sh
# и не трогает при этом настоящий /opt
INSTALL_DIR="${USFC_INSTALL_DIR:-/opt/vps-setup}"
BRANCH="${USFC_BRANCH:-main}"

# Всё, что не наше, уезжает в setup.sh. Раньше здесь стоял `exit 2` на любой
# незнакомый аргумент, и `curl … | sudo bash -s -- --apply web` падал, не начав
# установку: поставить с аргументами было нельзя в принципе — только поставить
# без них, дождаться меню, выйти и запустить usfc заново.
# Язык справки — по всем аргументам сразу: в цикле ниже на -h видны только
# те, что после него, и `--lang en -h` давал русскую справку
HELP_LANG="${USFC_LANG:-ru}"
_prev=''
for _a in "$@"; do
    case "$_a" in --lang=en) HELP_LANG=en ;; --lang=ru) HELP_LANG=ru ;; esac
    [ "$_prev" = --lang ] && case "$_a" in en|ru) HELP_LANG="$_a" ;; esac
    _prev="$_a"
done
unset _a _prev

_it() { if [ "$HELP_LANG" = en ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }

REST=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        -b|--branch)
            [ -n "${2:-}" ] || { echo "$(_it "--branch требует имя ветки" "--branch requires a branch name")" >&2; exit 2; }
            BRANCH="$2"; shift 2 ;;
        --branch=*) BRANCH="${1#*=}"; shift ;;
        -h|--help)
            if [ "$HELP_LANG" = en ]; then
                echo "Usage: install.sh [--branch <branch>] [usfc command and options...]"
                echo ""
                echo "  --branch <branch>  install from that branch (main by default)"
                echo ""
                echo "Everything else goes to the installed usfc. With a command, the menu"
                echo "does not open and no terminal is needed (cloud-init). Full list: usfc help"
                echo "  curl -fsSL .../install.sh | sudo bash -s -- apply web --yes"
                echo "  curl -fsSL .../install.sh | sudo bash -s -- apply docker,zram,ufw --swap 2048 --ufw"
                echo "  curl -fsSL .../install.sh | sudo bash -s -- audit"
            else
                echo "Использование: install.sh [--branch <ветка>] [команда usfc и опции...]"
                echo ""
                echo "  --branch <ветка>  ставить из указанной ветки (по умолчанию main)"
                echo ""
                echo "Остальное передаётся установленному usfc. С командой меню не открывается"
                echo "и терминал не нужен (cloud-init). Полный список — usfc help. Примеры:"
                echo "  curl -fsSL .../install.sh | sudo bash -s -- apply web --yes"
                echo "  curl -fsSL .../install.sh | sudo bash -s -- apply docker,zram,ufw --swap 2048 --ufw"
                echo "  curl -fsSL .../install.sh | sudo bash -s -- audit"
            fi
            exit 0 ;;
        # Явный разделитель: всё после него — аргументы usfc, даже если совпадают
        # с нашими. Нужен, чтобы можно было передать вниз собственный --branch
        --) shift; while [ "$#" -gt 0 ]; do REST+=("$1"); shift; done ;;
        *) REST+=("$1"); shift ;;
    esac
done

RAW="https://raw.githubusercontent.com/${REPO}/${BRANCH}/src"

if [ "$(id -u)" -ne 0 ]; then
    echo "$(_it "Запустите от root: curl -fsSL .../install.sh | sudo bash && source ~/.bashrc" "Run as root: curl -fsSL .../install.sh | sudo bash && source ~/.bashrc")" >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
    echo "  $(_it "curl не найден, ставлю..." "curl not found, installing...")"
    apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq curl >/dev/null 2>&1
    command -v curl >/dev/null 2>&1 || { echo "  $(_it "Не удалось поставить curl" "Failed to install curl")" >&2; exit 1; }
fi

# ── Загрузка ─────────────────────────────────────────────────────────────────
# Ставим в отдельный каталог и переносим на место одним движением в конце.
# Иначе оборванная на середине установка оставила бы половину модулей —
# то есть точку входа, которая грузит несуществующие файлы.
STAGE="$(mktemp -d)"
cleanup() { rm -rf "$STAGE"; }
trap cleanup EXIT

fetch() {  # fetch <хвост пути> <куда>
    local rel="$1" dest="$2" tmp
    tmp="$(mktemp)" || return 1
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "${RAW}/${rel}" -o "$tmp" 2>/dev/null; then
        rm -f "$tmp"; return 1
    fi
    case "$rel" in
        *.sh) bash -n "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; } ;;
    esac
    mkdir -p "$(dirname "$dest")" && mv "$tmp" "$dest"
}

# now_ms → NOW_MS: время в миллисекундах. EPOCHREALTIME — с bash 5; на bash 4
# date +%s%N, а если и он не умеет — целые секунды
NOW_MS=0
now_ms() {
    local s
    if [ -n "${EPOCHREALTIME:-}" ]; then
        s="${EPOCHREALTIME/[.,]/}"
        NOW_MS=$(( 10#${s} / 1000 )); return 0
    fi
    s="$(date +%s%N 2>/dev/null)"
    case "$s" in
        ''|*[!0-9]*) NOW_MS=$(( SECONDS * 1000 )) ;;
        *) NOW_MS=$(( 10#${s} / 1000000 )) ;;
    esac
}

# Тусклый цвет для списка модулей — только на терминале и без NO_COLOR
DIM=''; NC=''
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then DIM=$'\033[2m'; NC=$'\033[0m'; fi

# fetch_many <каталог> <хвост пути>... — все файлы одним curl --parallel:
# по curl на файл — это TLS-рукопожатие на каждый, 47 модулей шли ~25 с.
# Что не пришло этим заходом (старый curl без --parallel, сбой отдельного
# файла), докачивается по одному через fetch. FETCH_FAILED — первый
# файл, который так и не удалось получить.
# На терминале строка прогресса перезаписывается по мере завершения файлов;
# без терминала (cloud-init, труба) \r не печатается вовсе. После успеха
# FETCH_BYTES и FETCH_MS — для fetch_summary
FETCH_FAILED=""
FETCH_BYTES=0
FETCH_MS=0
fetch_many() {
    local dir="$1" rel args=() total
    shift
    total=$#
    FETCH_BYTES=0; FETCH_MS=0
    for rel in "$@"; do
        mkdir -p "$(dirname "${dir}/${rel}")" || { FETCH_FAILED="$rel"; return 1; }
        args+=("${RAW}/${rel}" -o "${dir}/${rel}.part")
    done
    # Общий код возврата не годится — судим по каждому файлу: curl печатает
    # «код размер путь» на каждую передачу в stderr (%{stderr}: stdout через
    # трубу буферизуется до конца, а stderr — построчно, по мере готовности),
    # принимаем только с кодом 0. Обрыв ровно на границе команд bash -n не
    # заметил бы. Прочие строки stderr (ошибки -S, предупреждения retry)
    # для прогресса игнорируются
    local done_ok="" line code size fname shown n=0 bytes=0 unit tty=false t0
    local re='^([0-9]+) ([0-9]+) (.+\.part)$'
    [ -t 1 ] && tty=true
    unit="$(_it "КБ" "KB")"
    now_ms; t0=$NOW_MS
    while IFS= read -r line; do
        [[ $line =~ $re ]] || continue
        code="${BASH_REMATCH[1]}"; size="${BASH_REMATCH[2]}"; fname="${BASH_REMATCH[3]}"
        n=$(( n + 1 ))
        done_ok+="${code} ${fname}"$'\n'
        [ "$code" = 0 ] && bytes=$(( bytes + size ))
        if $tty; then
            shown="${fname#"${dir}"/}"; shown="${shown%.part}"; shown="${shown#lib/}"
            printf '\r\033[K  %s↓%s [%d/%d] %s  %d %s' "$DIM" "$NC" "$n" "$total" "$shown" \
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
        fetch "$rel" "${dir}/${rel}" || { FETCH_FAILED="$rel"; return 1; }
    done
    now_ms
    FETCH_BYTES=$bytes
    FETCH_MS=$(( NOW_MS - t0 ))
    return 0
}

# wrap_dim <префикс> <имя>... — имена тусклым цветом, перенос по ширине
# терминала; продолжение выровнено под первое имя
wrap_dim() {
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
            printf '%s%s%s\n' "$DIM" "$line" "$NC"
            line="${indent}${name}"
        else
            line+=" ${name}"
        fi
    done
    [ "${#line}" -gt "${#prefix}" ] && printf '%s%s%s\n' "$DIM" "$line" "$NC"
    return 0
}

# fetch_summary <хвост пути>... — итог после успешного fetch_many:
# «✓ 47 модулей · 412 КБ · 1,3 с» и под ним имена в двух группах
fetch_summary() {
    local total=$# rel name kb tenth word lbl_core lbl_items pad grn='' nc=''
    local core=() items=()
    # Выравнивание считает ${#s}: под пустой локалью (curl | sudo bash на голой VPS)
    # это байты, и «ядро:»/«пункты:» разъезжаются. Локально, на время функции
    # (wrap_dim видит её по динамической области), берём C.UTF-8, как setup.sh
    if locale -a 2>/dev/null | grep -iE '^C\.utf-?8$' >/dev/null; then local LC_ALL=C.UTF-8; fi
    [ -n "$NC" ] && { grn=$'\033[32m'; nc="$NC"; }
    kb=$(( (FETCH_BYTES + 512) / 1024 ))
    tenth=$(( FETCH_MS / 1000 )).$(( FETCH_MS % 1000 / 100 ))
    if [ "$HELP_LANG" = en ]; then
        [ "$total" -eq 1 ] && word="module" || word="modules"
        printf '  %s✓%s %d %s · %d KB · %s s\n' "$grn" "$nc" "$total" "$word" "$kb" "$tenth"
    else
        # склонение: 1 модуль, 2–4 модуля, остальное — модулей
        case "$(( total % 100 ))" in 11|12|13|14) word="модулей" ;; *)
            case "$(( total % 10 ))" in 1) word="модуль" ;; 2|3|4) word="модуля" ;; *) word="модулей" ;; esac ;;
        esac
        printf '  %s✓%s %d %s · %d КБ · %s с\n' "$grn" "$nc" "$total" "$word" "$kb" "${tenth/./,}"
    fi
    for rel in "$@"; do
        name="${rel#lib/}"; name="${name%.sh}"
        case "$name" in
            items/*) items+=("${name#items/}") ;;
            *) core+=("$name") ;;
        esac
    done
    lbl_core="$(_it "ядро:" "core:")"
    lbl_items="$(_it "пункты:" "items:")"
    pad=""
    while [ $(( ${#lbl_core} + ${#pad} )) -lt "${#lbl_items}" ]; do pad+=" "; done
    lbl_core+="$pad"
    pad=""
    while [ $(( ${#lbl_items} + ${#pad} )) -lt "${#lbl_core}" ]; do pad+=" "; done
    lbl_items+="$pad"
    [ "${#core[@]}" -gt 0 ] && wrap_dim "    ${lbl_core} " "${core[@]}"
    [ "${#items[@]}" -gt 0 ] && wrap_dim "    ${lbl_items} " "${items[@]}"
    return 0
}

echo ""
echo "  $(_it "usfc — установка" "usfc — install")"
echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
[ "$BRANCH" != "main" ] && echo "  $(_it "Ветка" "Branch"): ${BRANCH}"
echo ""

for f in setup.sh VERSION MODULES; do
    if ! fetch "$f" "${STAGE}/${f}"; then
        echo "  $(_it "Не удалось скачать ${f}. Проверьте сеть и доступность github.com" "Could not download ${f}. Check network access to github.com")" >&2
        exit 1
    fi
done

# Список модулей — из скачанного манифеста, а не зашитый здесь: иначе
# установщик разойдётся с репозиторием при первом же добавлении модуля
MODULES=()
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    # строка манифеста становится путём на диске — только lib/….sh
    case "$line" in
        *..*|*[!A-Za-z0-9_./-]*) ;;
        lib/*.sh) MODULES+=("$line"); continue ;;
    esac
    echo "  $(_it "В манифесте недопустимая строка «${line}» — установка прервана" "Invalid line in manifest: \"${line}\" — install aborted")" >&2
    exit 1
done < "${STAGE}/MODULES"

if [ "${#MODULES[@]}" -eq 0 ]; then
    echo "  $(_it "Пустой список модулей — установка прервана" "Empty module list — install aborted")" >&2
    exit 1
fi

if fetch_many "$STAGE" "${MODULES[@]}"; then
    fetch_summary "${MODULES[@]}"
else
    printf '  ✗ %s (%d)\n' "$(_it "Скачивание модулей" "Downloading modules")" "${#MODULES[@]}"
    echo "  $(_it "Не удалось скачать ${FETCH_FAILED}. Ничего не установлено." "Could not download ${FETCH_FAILED}. Nothing was installed.")" >&2
    exit 1
fi
fetch "config.jsonc" "${STAGE}/config.jsonc" 2>/dev/null || rm -f "${STAGE}/config.jsonc"

# ── Установка на место ───────────────────────────────────────────────────────
mkdir -p "$INSTALL_DIR"
OLD_LIB=""
# Прежние setup.sh, MODULES и VERSION сохраняются рядом с old lib: при сбое
# возвращаются все четыре вещи, иначе новый setup.sh остался бы с чужим lib
OLD_FILES="${INSTALL_DIR}/files.old.$$"
rm -rf "$OLD_FILES"
mkdir -p "$OLD_FILES" || { echo "  Не удалось создать ${OLD_FILES}" >&2; exit 1; }
for f in setup.sh MODULES VERSION; do
    if [ -f "${INSTALL_DIR}/${f}" ] && ! cp -p "${INSTALL_DIR}/${f}" "${OLD_FILES}/${f}"; then
        echo "  Не удалось сохранить ${f}" >&2; rm -rf "$OLD_FILES"; exit 1
    fi
done
if [ -d "${INSTALL_DIR}/lib" ]; then
    OLD_LIB="${INSTALL_DIR}/lib.old.$$"
    mv "${INSTALL_DIR}/lib" "$OLD_LIB" || { echo "  Не удалось освободить ${INSTALL_DIR}/lib" >&2; rm -rf "$OLD_FILES"; exit 1; }
fi
# старое удаляется только после полного успеха, иначе возвращается всё
if ! { mv "${STAGE}/lib" "${INSTALL_DIR}/lib" && mv "${STAGE}/setup.sh" "${INSTALL_DIR}/setup.sh" \
       && mv "${STAGE}/VERSION" "${INSTALL_DIR}/VERSION" && mv "${STAGE}/MODULES" "${INSTALL_DIR}/MODULES"; }; then
    echo "  Не удалось разложить файлы в ${INSTALL_DIR}" >&2
    rm -rf "${INSTALL_DIR:?}/lib"
    [ -n "$OLD_LIB" ] && mv "$OLD_LIB" "${INSTALL_DIR}/lib"
    # cp, а не mv: сбоить мог именно mv. Файла, которого не было, не будет и после
    for f in setup.sh MODULES VERSION; do
        if [ -f "${OLD_FILES}/${f}" ]; then cp -p "${OLD_FILES}/${f}" "${INSTALL_DIR}/${f}"; else rm -f "${INSTALL_DIR:?}/${f}"; fi
    done
    rm -rf "$OLD_FILES"
    exit 1
fi
# Читать установку может любой: без +r у setup.sh голый `usfc` от пользователя
# падал невнятно (на 26.04 — ошибкой env из uutils), а не просьбой о sudo.
# mktemp создаёт файлы 0600, поэтому права выставляются явно
chmod 755 "${INSTALL_DIR}/setup.sh"
chmod -R u=rwX,go=rX "${INSTALL_DIR}/lib"
if [ -f "${STAGE}/config.jsonc" ]; then
    mv "${STAGE}/config.jsonc" "${INSTALL_DIR}/config.jsonc" 2>/dev/null && chmod 644 "${INSTALL_DIR}/config.jsonc" 2>/dev/null || true
fi
chmod 644 "${INSTALL_DIR}/VERSION" "${INSTALL_DIR}/MODULES"
[ -n "$OLD_LIB" ] && rm -rf "$OLD_LIB"
rm -rf "$OLD_FILES"

ln -sf "${INSTALL_DIR}/setup.sh" /usr/local/bin/usfc

echo "  usfc $(cat "${INSTALL_DIR}/VERSION") $(_it "установлен" "installed")"
echo ""

# Три ветки вместо одной.
#
# 1. Есть аргументы — значит человек уже сказал, чего хочет, и меню открывать
#    незачем. Терминал такому запуску не нужен: это и есть путь для cloud-init.
# 2. Аргументов нет, терминал есть — обычная установка, открываем меню. Ввод
#    берём от терминала: при `curl | bash` stdin занят пайпом, и без этого
#    первый же вопрос молча проскочил бы. Перенаправление вешается ТОЛЬКО
#    на запускаемую команду: `exec < /dev/tty` для текущей оболочки заставляет
#    bash дочитывать оставшиеся команды с терминала — ровно это и повесило
#    установку в 4.0.0.
# 3. Ни аргументов, ни терминала — раньше здесь безусловно шёл `</dev/tty`
#    и установка падала на последнем шаге с «No such device or address»,
#    хотя файлы уже разложены. Теперь честно отчитываемся и выходим нулём.
#
# Терминал проверяем ПОПЫТКОЙ ОТКРЫТЬ, а не `[ -e /dev/tty ]`: в контейнере
# файл существует, а открытие не удаётся. Редирект берём в группу — иначе
# bash печатает «/dev/tty: No such device or address» мимо 2>/dev/null,
# потому что об ошибке редиректа отчитывается сам шелл, а не команда.
#
# «Есть аргументы» — это есть КОМАНДА (apply, audit…). Одни модификаторы
# (`--lang en`, `--verbose`) означают меню, и раньше оно открывалось без
# терминала — то есть зависало или падало на первом вопросе.
# Команда — первое слово, не являющееся опцией и не являющееся значением
# опции. Раньше имя искалось среди ВСЕХ аргументов, и значение флага
# (`--hostname list`, `--timezone help`) принималось за команду. Любое первое
# слово считаем командой (неверную назовёт сам usfc кодом 2 — в cloud-init это
# лучше тихого «терминала нет»). Значения берут --lang, --config, --set, --deny
# и все не-yn флаги ответов: их список читаем из таблицы только что
# установленной версии (lib/profiles.sh), чтобы не держать второй список здесь
VALUE_OPTS=" --lang --config --set --deny --keep "
if [ -f "${INSTALL_DIR}/lib/profiles.sh" ]; then
    while IFS='|' read -r _k _v _ty _fl _; do
        [ -n "$_fl" ] && [ "$_ty" != yn ] && VALUE_OPTS="${VALUE_OPTS}${_fl} "
    done < <(sed -n 's/^    "\([A-Z_]*|[A-Za-z_]*|[a-z]*|.*\)"[[:space:]]*$/\1/p' "${INSTALL_DIR}/lib/profiles.sh")
fi
HAS_CMD=false
_skip=false
for a in "${REST[@]+"${REST[@]}"}"; do
    if [ "$_skip" = true ]; then _skip=false; continue; fi
    case "$a" in
        -V|--version) HAS_CMD=true; break ;;
        -*=*) ;;
        -*) case "$VALUE_OPTS" in *" ${a} "*) _skip=true ;; esac ;;
        *) HAS_CMD=true; break ;;
    esac
done
if [ "$HAS_CMD" = true ]; then
    exec "${INSTALL_DIR}/setup.sh" "${REST[@]}"
elif { : </dev/tty; } 2>/dev/null; then
    exec "${INSTALL_DIR}/setup.sh" "${REST[@]+"${REST[@]}"}" </dev/tty
else
    echo "  Терминала нет — меню не открываю. / No terminal — not opening the menu."
    echo "  Меню / Menu:              sudo usfc"
    echo "  Без меню / Without menu:  sudo usfc apply web"
    exit 0
fi
