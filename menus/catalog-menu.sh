#!/bin/bash
# warper menu: catalog-menu.sh
# Интерактивное меню каталога доменов.
# Те же операции, что у `warper catalog`, но с подсказками и подтверждениями.
# Подключается через source из warper.sh

catalog_menu() {
    while true; do
        clear
        echo -e "${CYAN}================================================${NC}"
        echo -e "        📚 ${YELLOW}КАТАЛОГ ДОМЕНОВ${NC}"
        echo -e "${CYAN}================================================${NC}"

        local installed
        installed=$(catalog_list_installed 2>/dev/null | awk 'NF{c++} END{print c+0}')
        if [ "$installed" -eq 0 ]; then
            echo -e " ${CYAN}Установлено каталогов:${NC} 0 ${YELLOW}(нажмите 1 для поиска или 3 для установки)${NC}"
        else
            echo -e " ${CYAN}Установлено каталогов:${NC} $installed"
        fi
        echo -e "${CYAN}------------------------------------------------${NC}"
        echo -e " ${GREEN}1.${NC} 🔍 Поиск категорий"
        echo -e " ${CYAN}2.${NC} 👁  Предпросмотр категории"
        echo -e " ${GREEN}3.${NC} ➕ Установить категорию"
        echo -e " ${RED}4.${NC} ➖ Удалить категорию"
        echo -e " ${CYAN}5.${NC} 🔄 Обновить установленные"
        echo -e " ${CYAN}6.${NC} 📋 Список установленных"
        echo -e " ${CYAN}7.${NC} ♻️  Обновить кэш категорий"
        echo -e " ${CYAN}0.${NC} ⬅️  Назад"
        echo -e "${CYAN}================================================${NC}"

        local choice name
        read -r -e -p "Выбор: " choice
        choice=$(echo "${choice:-}" | tr -d ' ')

        case "$choice" in
            1)
                read -r -e -p "Запрос (Enter — популярные): " name
                echo ""
                catalog_search "$name"
                read -r -p "Нажмите Enter..."
                ;;
            2)
                read -r -e -p "Имя категории: " name
                [ -z "$name" ] && continue
                echo ""
                catalog_show "$name"
                read -r -p "Нажмите Enter..."
                ;;
            3)
                read -r -e -p "Имя категории: " name
                [ -z "$name" ] && continue
                echo ""
                catalog_add "$name" || echo -e "${RED}Не удалось установить категорию '$name'.${NC}"
                read -r -p "Нажмите Enter..."
                ;;
            4)
                read -r -e -p "Имя категории: " name
                [ -z "$name" ] && continue
                if prompt_confirm; then
                    echo ""
                    catalog_remove "$name" || echo -e "${RED}Не удалось удалить категорию '$name'.${NC}"
                fi
                read -r -p "Нажмите Enter..."
                ;;
            5)
                read -r -e -p "Имя категории (Enter — все): " name
                echo ""
                catalog_update_installed "$name" || echo -e "${RED}Обновление завершилось с ошибками.${NC}"
                read -r -p "Нажмите Enter..."
                ;;
            6)
                echo ""
                local list
                list=$(catalog_list_installed 2>/dev/null)
                if [ -n "$list" ]; then
                    echo "$list"
                else
                    echo -e "${YELLOW}Каталоги не установлены.${NC}"
                fi
                read -r -p "Нажмите Enter..."
                ;;
            7)
                echo ""
                catalog_refresh_cache
                read -r -p "Нажмите Enter..."
                ;;
            0) return ;;
            *) ;;
        esac
    done
}
