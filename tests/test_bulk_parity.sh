#!/usr/bin/env bash
# Пакетный режим задаёт те же вопросы, что ручной, — только заранее.
#
# Жалоба: раздел целиком (S — docker, nginx, certbot) применялся не так, как
# те же пункты, выбранные по одному. Причина — ask_yn в пакетном прогоне
# молча возвращает дефолт, и всякий вопрос с дефолтом «нет» внутри apply_*
# превращался в «нет»: TLS-заготовки certbot не ставились никогда, UFW не
# включался даже в профилях, где он есть, nginx оставался выключенным.
#
# Инвариант: вопрос с дефолтом N вне preask_/disable_/status_ либо идёт через
# ask_bulk_yn (ответ задаётся заранее), либо помечен `# bulk-ok: <причина>`
# на строке выше — например, когда пункт целиком исключён из пакета.
# Плюс: каждая переменная, которую читает ask_bulk_yn, обнуляется
# reset_bulk_answers — иначе ответ протёк бы в следующий прогон.
set -uo pipefail
ROOT="$(dirname "${1:-src/setup.sh}")"
export USFC_SOURCE_ONLY=1
# shellcheck disable=SC1090,SC1091
source "${1:-src/setup.sh}"

fail=0
ok()  { printf '  ✓ %s\n' "$1"; }
bad() { printf '  ✗ %s\n' "$1"; fail=1; }

echo "вопросы с дефолтом «нет» в apply_*"
hits="$(awk '
    FNR == 1 { fn = "" }
    /^[a-zA-Z_][a-zA-Z0-9_]*\(\) *\{/ { fn = $1; sub(/\(\).*/, "", fn) }
    /ask_yn_t / && / N(;|\)| *$| *&&| *\|\||; then)/ {
        if (fn !~ /^(preask_|disable_|status_)/ && $0 !~ /bulk-ok/ && prev !~ /bulk-ok/)
            print FILENAME ":" FNR " [" fn "]"
    }
    { prev = $0 }' "$ROOT"/lib/items/*.sh)"
if [ -z "$hits" ]; then ok "каждый либо ask_bulk_yn, либо помечен bulk-ok"; else
    bad "вопрос молча станет «нет» в пакетном режиме:"; printf '      %s\n' "$hits"; fi

echo ""
echo "переменные ask_bulk_yn обнуляются между прогонами"
missing=""
while IFS= read -r v; do
    [[ " ${USFC_BULK_VARS[*]} " == *" $v "* ]] || missing="${missing} ${v}"
done < <(grep -ohE 'ask_bulk_yn [A-Z_]+' "$ROOT"/lib/items/*.sh | awk '{print $2}' | sort -u)
[ -z "$missing" ] && ok "все в USFC_BULK_VARS" || bad "нет в USFC_BULK_VARS:${missing}"

# и сама очистка работает
for v in "${USFC_BULK_VARS[@]}"; do printf -v "$v" '%s' 'Y'; done
reset_bulk_answers
left=""
for v in "${USFC_BULK_VARS[@]}"; do [ -z "${!v}" ] || left="${left} ${v}"; done
[ -z "$left" ] && ok "reset_bulk_answers очищает все" || bad "не очищены:${left}"

echo ""
echo "ask_bulk_yn: заготовленный ответ сильнее дефолта"
# shellcheck disable=SC2034  # читаются через ask_bulk_yn по имени
BULK_MODE=true
# shellcheck disable=SC2034
UFW_BULK=Y
ask_bulk_yn UFW_BULK "в" "q" N && ok "Y при дефолте N → да" || bad "Y проигнорирован"
# shellcheck disable=SC2034
UFW_BULK=N
ask_bulk_yn UFW_BULK "в" "q" Y && bad "N при дефолте Y проигнорирован" || ok "N при дефолте Y → нет"
# shellcheck disable=SC2034
UFW_BULK=''
ask_bulk_yn UFW_BULK "в" "q" N && bad "без ответа в пакете не дефолт" || ok "без ответа в пакете — дефолт"

echo ""
echo "предзапрос вызывается для каждого пункта, у которого он есть"
called=""
preask_tmux() { called="${called} tmux"; }   # у tmux своего нет — подставим
preask_bulk_answers tmux nosuchitem >/dev/null 2>&1
[ "$called" = " tmux" ] && ok "preask_<id> вызван, отсутствующий пропущен" || bad "вызвано: «${called}»"
[[ "$USFC_PREASK_IDS" == *" nosuchitem "* ]] && ok "весь список доступен предзапросам" || bad "USFC_PREASK_IDS: ${USFC_PREASK_IDS}"

echo ""
echo "применённый пункт с новыми ответами прогоняется ещё раз"
# каждая строка: <id> <переменная> <значение> — ответ, ради которого
# filter_pending не должен отсеять уже применённый пункт
while read -r id var val; do
    reset_bulk_answers
    _item_has_new_answers "$id" && bad "${id}: без ответов считается «есть новые»"
    printf -v "$var" '%s' "$val"
    _item_has_new_answers "$id" && ok "${id}: ${var}" || bad "${id}: ${var} не заставил прогнать пункт"
done <<'ROWS'
hostname HOSTNAME_BULK node-1
hostname TIMEZONE_BULK UTC
journald JOURNAL_MAX_BULK 200
cli STARSHIP_PRESET_BULK git
cli STARSHIP_PROD_BULK Y
notify TG_CHAT_BULK 12345
notify NOTIFY_EVENTS_BULK ssh
motd MOTD_CLEAN_BULK Y
docker LAZYDOCKER_BULK Y
zram ZRAM_RECONF_BULK Y
zram SWAP_BULK_MB 1024
unattended REBOOT_TIME_BULK 04:00
zram SWAPPINESS_BULK 30
sshhardening SSH_PORT_NEW_BULK 2222
ROWS
reset_bulk_answers

echo ""
echo "меню: повторный выбор настроенного пункта"
# process_item на применённом ⇄-пункте: у перенастраиваемого сначала
# выбор «1 — настроить заново / 2 — выключить / Enter — назад», у остальных —
# сразу disable_<id>. До 5.4 был вопрос да/нет, и «нет» выключало пункт
TMP_PI="$(mktemp)"
saved_pi="$(declare -f item_applied ask_yn_t ask_text_t apply_unattended disable_unattended apply_bbr disable_bbr manage_zram manage_ready_zram apply_zram disable_zram)"
ran=""
item_applied() { return 0; }
apply_unattended()   { ran="apply"; }
disable_unattended() { ran="disable"; }
apply_bbr()          { ran="apply"; }
disable_bbr()        { ran="disable"; }
# shellcheck disable=SC2034  # читается process_item
BULK_MODE=false
ua_n=0; bbr_n=0; zr_n=0
for i in "${!ITEM_IDS[@]}"; do
    [ "${ITEM_IDS[$i]}" = unattended ] && ua_n=$((i + 1))
    [ "${ITEM_IDS[$i]}" = bbr ] && bbr_n=$((i + 1))
    [ "${ITEM_IDS[$i]}" = zram ] && zr_n=$((i + 1))
done
reply_with() { ANSWER="$1"; }
# shellcheck disable=SC2034  # REPLY_TEXT читает reconf_choice
ask_text_t() { REPLY_TEXT="$ANSWER"; }
reply_with 1; ran=""; process_item "$ua_n" >/dev/null 2>&1
[ "$ran" = apply ] && ok "unattended: «1» — настроить заново" || bad "unattended, «1»: ${ran}"
reply_with 2; ran=""; process_item "$ua_n" >/dev/null 2>&1
[ "$ran" = disable ] && ok "unattended: «2» — выключить" || bad "unattended, «2»: ${ran}"
reply_with ''; ran=""; process_item "$ua_n" >/dev/null 2>&1
[ -z "$ran" ] && ok "unattended: Enter — назад, ничего не трогаем" || bad "unattended, Enter: ${ran}"
reply_with 'n'; ran=""; process_item "$ua_n" >/dev/null 2>&1
[ -z "$ran" ] && ok "unattended: непонятный ввод — тоже назад" || bad "unattended, «n»: ${ran}"
ask_yn_t() { return 0; }
ran=""; process_item "$bbr_n" >/dev/null 2>&1
[ "$ran" = disable ] && ok "bbr: без вопроса — переключатель" || bad "bbr: ${ran}"
item_supports_reconf notify && ok "notify перенастраивается" || bad "notify не помечен usfc_item_reconf"

# zram: свой экран управления вместо «выключить»
manage_zram()  { ran="manage"; }
apply_zram()   { ran="apply"; }
disable_zram() { ran="disable"; }
manage_ready_zram() { return 0; }
ran=""; process_item "$zr_n" >/dev/null 2>&1
[ "$ran" = manage ] && ok "zram: повторный выбор открывает экран «Память»" || bad "zram: ${ran}"
manage_ready_zram() { return 1; }
item_applied() { return 1; }
ran=""; process_item "$zr_n" >/dev/null 2>&1
[ "$ran" = apply ] && ok "zram: на голой машине — обычная настройка" || bad "zram без zram и свопа: ${ran}"
# Ревью 5.4: «частично» (чужой своп работает, приоритет не в fstab) — экран
# это не чинит, нужен полный apply_zram, хотя своп есть
manage_ready_zram() { return 0; }
ran=""; process_item "$zr_n" >/dev/null 2>&1
[ "$ran" = apply ] && ok "zram: «частично» со свопом — полная настройка, не экран" || bad "zram частично: ${ran}"
item_applied() { return 0; }
# Предпросмотр (V): интерактивный экран под dry-run не показываем
ran=""
# shellcheck disable=SC2034  # читается process_item
( USFC_PREVIEW=true; process_item "$zr_n" >/dev/null 2>&1; echo "$ran" > "$TMP_PI" )
[ "$(cat "$TMP_PI")" = apply ] && ok "zram: предпросмотр — apply, а не экран «Память»" || bad "zram в предпросмотре: $(cat "$TMP_PI")"
# Неудачное действие на экране — итог «ошибка», а не «готово»
manage_zram() { ran="manage"; return 1; }
process_item "$zr_n" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "zram: сбой действия на экране — код ошибки наружу" || bad "zram: сбой экрана потерян"
manage_zram() { ran="manage"; }
# shellcheck disable=SC2034
BULK_MODE=true
ran=""; process_item "$zr_n" >/dev/null 2>&1
[ "$ran" != manage ] && ok "zram: в пакете экрана нет" || bad "zram в пакете: ${ran}"
# shellcheck disable=SC2034
BULK_MODE=false; SWAPPINESS_BULK=30
ran=""; process_item "$zr_n" >/dev/null 2>&1
[ "$ran" = apply ] && ok "zram: --swappiness — применить, а не экран" || bad "zram с --swappiness: ${ran}"
# shellcheck disable=SC2034
SWAPPINESS_BULK=''
eval "$saved_pi"
rm -f "$TMP_PI"
# shellcheck disable=SC2034
BULK_MODE=true

echo ""
[ "$fail" -eq 0 ] && echo "паритет пакетного режима: все проверки пройдены" || echo "паритет пакетного режима: ЕСТЬ ОШИБКИ"
exit "$fail"
