#include <stdio.h>

int main(void) {
    double a, b, result;
    char op;

    printf("Введите выражение (например, 12.5 + 3.5): ");
    if (scanf("%lf %c %lf", &a, &op, &b) != 3) {
        printf("Ошибка: некорректный ввод.\n");
        return 1;
    }

    switch (op) {
        case '+':
            result = a + b;
            printf("Результат: %.6g\n", result);
            break;
        case '-':
            result = a - b;
            printf("Результат: %.6g\n", result);
            break;
        case '*':
            result = a * b;
            printf("Результат: %.6g\n", result);
            break;
        case '/':
            if (b == 0.0) {
                printf("Ошибка: деление на ноль.\n");
                return 1;
            }
            result = a / b;
            printf("Результат: %.6g\n", result);
            break;
        default:
            printf("Ошибка: неизвестная операция '%c'.\n", op);
            return 1;
    }

    return 0;
}

