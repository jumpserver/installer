#!/usr/bin/env bash
#

LANGS="zh_CN en zh_Hant"
POT_FILE=/tmp/jumpserver-installer.pot

function extract_messages() {
    find . -iname "*.sh" -print0 | xargs -0 xgettext --output="${POT_FILE}" --from-code=UTF-8
}

function init_message() {
    extract_messages
    for lang in $LANGS; do
        mkdir -p "locale/${lang}/LC_MESSAGES"
        msginit --no-translator --locale="${lang}" --input="${POT_FILE}" \
            --output-file="locale/${lang}/LC_MESSAGES/jumpserver-installer.po"
    done
}

function make_message() {
    extract_messages
    local po_file

    for lang in $LANGS; do
        po_file="locale/${lang}/LC_MESSAGES/jumpserver-installer.po"
        if [[ -f "${po_file}" ]]; then
            msgmerge --update --backup=none "${po_file}" "${POT_FILE}"
        else
            mkdir -p "locale/${lang}/LC_MESSAGES"
            msginit --no-translator --locale="${lang}" --input="${POT_FILE}" --output-file="${po_file}"
        fi
    done
}

function compile_message() {
    for lang in $LANGS; do
        msgfmt --output-file=locale/${lang}/LC_MESSAGES/jumpserver-installer.mo locale/${lang}/LC_MESSAGES/jumpserver-installer.po
    done
}

action=$1
if [ -z "$action" ]; then
    action="make"
fi

case $action in
    m|make)
        make_message;;
    i|init)
        init_message;;
    c|compile)
        compile_message;;
    *)
        echo "Usage: $0 [m|make i|init | c|compile]"
        exit 1
        ;;
esac
