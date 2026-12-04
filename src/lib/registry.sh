# shellcheck shell=bash
# Модуль usfc: подключается из setup.sh, отдельно не запускается.
# Порядок загрузки — в src/MODULES.

# ═══════════════════════════════════════════════════════════════
# Реестр пунктов меню
# ═══════════════════════════════════════════════════════════════
# Раньше пункт был размазан по шести параллельным массивам, которые
# приходилось держать синхронными руками (в CI была отдельная проверка длин).
# Теперь каждый файл lib/items/*.sh регистрирует себя сам, а массивы ниже
# собираются из этих вызовов — рассинхронизировать больше нечего.
#
# Оба языка (ru/en) хранятся рядом, а usfc_registry_apply_lang() переключает
# активные массивы без перезапуска скрипта. Благодаря этому `--lang en`,
# выбор English на первом запуске и смена языка клавишей L сразу переводят
# названия, описания и подсказки отката — без полурусского экрана и без
# потери флагов запуска.
#
# Порядок пунктов в меню = порядок модулей items/* в src/MODULES.
ITEM_IDS=()
ITEM_TITLES=()
ITEM_TITLES_RU=()
ITEM_TITLES_EN=()
ITEM_SECTIONS=()
ITEM_SHORT=()
ITEM_SHORT_RU=()
ITEM_SHORT_EN=()
ITEM_FULL=()
ITEM_FULL_RU=()
ITEM_FULL_EN=()
ROLLBACK_NOTES=()
ROLLBACK_NOTES_RU=()
ROLLBACK_NOTES_EN=()
DISABLE_SUPPORTED=()
RECONF_SUPPORTED=()

# usfc_item <id> <раздел> <название> <краткое> [англ. название] [англ. краткое]
# Английские варианты необязательны: пока их нет, показывается русский —
# это лучше пустой ячейки в таблице, и видно, что ещё не переведено.
usfc_item() {
    ITEM_IDS+=("$1")
    ITEM_SECTIONS+=("$2")
    ITEM_TITLES_RU+=("$3")
    ITEM_TITLES_EN+=("${5:-$3}")
    ITEM_SHORT_RU+=("$4")
    ITEM_SHORT_EN+=("${6:-$4}")
    if [ "$USFC_LANG" = en ]; then
        ITEM_TITLES+=("${5:-$3}")
        ITEM_SHORT+=("${6:-$4}")
    else
        ITEM_TITLES+=("$3")
        ITEM_SHORT+=("$4")
    fi
    ITEM_FULL+=(""); ITEM_FULL_RU+=(""); ITEM_FULL_EN+=("")
    ROLLBACK_NOTES+=(""); ROLLBACK_NOTES_RU+=(""); ROLLBACK_NOTES_EN+=("")
}

# Пересобрать активные массивы под текущий $USFC_LANG (ноль форков).
usfc_registry_apply_lang() {
    local i
    if [ "$USFC_LANG" = en ]; then
        for i in "${!ITEM_IDS[@]}"; do
            ITEM_TITLES[$i]="${ITEM_TITLES_EN[$i]}"
            ITEM_SHORT[$i]="${ITEM_SHORT_EN[$i]}"
            ITEM_FULL[$i]="${ITEM_FULL_EN[$i]}"
            ROLLBACK_NOTES[$i]="${ROLLBACK_NOTES_EN[$i]}"
        done
    else
        for i in "${!ITEM_IDS[@]}"; do
            ITEM_TITLES[$i]="${ITEM_TITLES_RU[$i]}"
            ITEM_SHORT[$i]="${ITEM_SHORT_RU[$i]}"
            ITEM_FULL[$i]="${ITEM_FULL_RU[$i]}"
            ROLLBACK_NOTES[$i]="${ROLLBACK_NOTES_RU[$i]}"
        done
    fi
}

# Названия разделов. Раздел хранится по-русски (он же ключ для букв C/B/S/P),
# а показывается на языке интерфейса
section_label() {
    case "${1}" in
        система) t "система" "system"  ;;
        база)    t "база"    "base"    ;;
        сервисы) t "сервисы" "services";;
        защита)  t "защита"  "security";;
        *)       REPLY_T="$1" ;;
    esac
}

# Индекс пункта → REPLY_ITEM_IDX. Отдельно от item_number: тому нужен
# человеческий номер с единицы, а здесь нужен индекс массива
REPLY_ITEM_IDX=-1
_usfc_item_idx() {
    local i
    REPLY_ITEM_IDX=-1
    for i in "${!ITEM_IDS[@]}"; do
        [ "${ITEM_IDS[$i]}" = "$1" ] && { REPLY_ITEM_IDX="$i"; return 0; }
    done
    echo "usfc_item: пункт '$1' не зарегистрирован" >&2   # i18n-ok: для разработчика, ловится в CI
    return 1
}

# Полное описание для экрана справки. Третий аргумент — английский вариант;
# пока его нет, показывается русский: пустой экран хуже непереведённого.
usfc_item_full() {
    _usfc_item_idx "$1" || return 1
    ITEM_FULL_RU[$REPLY_ITEM_IDX]="$2"
    ITEM_FULL_EN[$REPLY_ITEM_IDX]="${3:-$2}"
    if [ "$USFC_LANG" = en ]; then ITEM_FULL[$REPLY_ITEM_IDX]="${3:-$2}"
    else                           ITEM_FULL[$REPLY_ITEM_IDX]="$2"; fi
}

# Команды «удалить совсем» для экрана справки. Сами команды одинаковые,
# переводятся только комментарии внутри них
usfc_item_rollback() {
    _usfc_item_idx "$1" || return 1
    ROLLBACK_NOTES_RU[$REPLY_ITEM_IDX]="$2"
    ROLLBACK_NOTES_EN[$REPLY_ITEM_IDX]="${3:-$2}"
    if [ "$USFC_LANG" = en ]; then ROLLBACK_NOTES[$REPLY_ITEM_IDX]="${3:-$2}"
    else                           ROLLBACK_NOTES[$REPLY_ITEM_IDX]="$2"; fi
}

# Пункт умеет выключаться повторным выбором (метка ⇄ в таблице)
usfc_item_toggle() {
    DISABLE_SUPPORTED+=("$1")
}

# ⇄-пункт, у которого есть что настроить заново (окно перезагрузки,
# получатель уведомлений, UFW, journald, Docker): повторный выбор в меню
# сначала спрашивает «настроить заново?» и только на «нет» ведёт к disable_<id>
usfc_item_reconf() {
    RECONF_SUPPORTED+=("$1")
}

# Пункт со своим экраном управления (zram → «Память»): повторный выбор в меню
# открывает manage_<id>, если manage_ready_<id> говорит, что есть чем управлять.
# Выключение — одно из действий на этом экране, а не ответ «нет» на вопрос
MANAGE_SUPPORTED=()
usfc_item_manage() {
    MANAGE_SUPPORTED+=("$1")
}

# Буквы разделов. Раньше раскрытие B/S/P было зашито числами прямо в main()
# ("B) valid+=(1 2 3 4)"), и любой новый пункт молча ломал его. Теперь это
# единственный источник истины, а номера выводятся из ITEM_SECTIONS.
SECTION_NAMES=(система база сервисы защита)
SECTION_LETTERS=(C B S P)

# item_number <id> → номер пункта в меню. Нужен сообщениям вида «настройте
# отдельно пунктом N»: захардкоженные там числа разъезжались с меню при каждом
# добавлении пункта, причём молча
# item_skip_t <ru> <en> — пункт сознательно ничего не сделал, и вот почему.
# Сводка прогона показывает причину рядом с «пропущено»: без неё пропуск
# в пакете выглядел поломкой. Сбрасывается в process_item перед каждым пунктом
ITEM_SKIP_REASON=''
item_skip_t() { t "$1" "$2"; ITEM_SKIP_REASON="$REPLY_T"; }
# ITEM_DONE=true — пункт сделал то, о чём его просили, хотя status_ это не
# отражает: перенос SSH-порта под root, где сам hardening неприменим и
# статус честно остаётся «нужен обычный пользователь»
ITEM_DONE=false
# ITEM_BACK=true — человек вернулся назад, ничего не выбрав: итог «без изменений»
ITEM_BACK=false

item_number() {
    local id="${1:-}" i
    for i in "${!ITEM_IDS[@]}"; do
        [ "${ITEM_IDS[$i]}" = "$id" ] && { printf '%s' "$((i + 1))"; return 0; }
    done
    printf '?'
    return 1
}

# expand_section_letter <буква> → номера пунктов этого раздела (через пробел)
REPLY_SECTION_ITEMS=''

expand_section_letter() {
    local letter="${1:-}" i sec want=''
    for i in "${!SECTION_LETTERS[@]}"; do
        [ "${SECTION_LETTERS[$i]}" = "$letter" ] && { want="${SECTION_NAMES[$i]}"; break; }
    done
    REPLY_SECTION_ITEMS=''
    [ -z "$want" ] && return 1
    for i in "${!ITEM_SECTIONS[@]}"; do
        sec="${ITEM_SECTIONS[$i]}"
        [ "$sec" = "$want" ] && REPLY_SECTION_ITEMS="${REPLY_SECTION_ITEMS}${REPLY_SECTION_ITEMS:+ }$((i + 1))"
    done
    return 0
}

item_supports_disable() {
    local id="${1:-}" d
    for d in "${DISABLE_SUPPORTED[@]}"; do [ "$d" = "$id" ] && return 0; done
    return 1
}

item_supports_manage() {
    local id="${1:-}" d
    for d in "${MANAGE_SUPPORTED[@]+"${MANAGE_SUPPORTED[@]}"}"; do [ "$d" = "$id" ] && return 0; done
    return 1
}

item_supports_reconf() {
    local id="${1:-}" d
    for d in "${RECONF_SUPPORTED[@]+"${RECONF_SUPPORTED[@]}"}"; do [ "$d" = "$id" ] && return 0; done
    return 1
}
