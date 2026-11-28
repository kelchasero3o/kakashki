#!/usr/bin/env bash
# Вычисляет квадратные корни из чётных элементов массива.
# Ввод: одна строка целых чисел, разделённых пробелами.
# Вывод: корни чётных элементов с точностью 6 знаков после запятой.

set -u

printf 'Введите числа через пробел: '
if ! IFS= read -r line; then
    printf '\nОшибка: массив пуст.\n'
    exit 1
fi

read -r -a nums <<< "$line"

if ((${#nums[@]} == 0)); then
    printf 'Ошибка: массив пуст.\n'
    exit 1
fi

int_re='^[+-]?[0-9]+$'
found=0

for num in "${nums[@]}"; do
    if [[ ! $num =~ $int_re ]]; then
        printf 'Ошибка: "%s" не является целым числом.\n' "$num"
        exit 1
    fi

    # Чётность по последней цифре не зависит от размера числа.
    [[ $num =~ [02468]$ ]] || continue

    found=1

    if [[ $num == -* && $num =~ [1-9] ]]; then
        printf 'Корень из %s: действительного корня нет.\n' "$num"
        continue
    fi

    value=${num#+}   # bc не понимает унарный плюс

    root=$(printf 'scale=6; sqrt(%s)\n' "$value" | bc -l)

    root=${root/#./0.}   # bc печатает .5 вместо 0.5

    # Убираем хвостовые нули: 2.000000 -> 2, 1.500000 -> 1.5
    if [[ $root == *.* ]]; then
        root=${root%"${root##*[!0]}"}
        root=${root%.}
    fi

    printf 'Корень из %s = %s\n' "$num" "$root"
done

if ((found == 0)); then
    printf 'Чётных элементов не найдено.\n'
fi
