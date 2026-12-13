/* str_build - C twin of benchmarks/xlang/str_build.miko.
 *
 * Doubling buffer with amortised appends. The appended byte is derived from the
 * accumulated state (a constant payload lets the compiler fold the loop away) and
 * mapped through the same 95-character alphabet as every other column.
 */
#include <stdio.h>
#include <stdlib.h>

static const char alphabet[95] = {' ', '!', '"', '#', '$', '%', '&', '~', '(', ')', '*', '+', ',', '-', '.', '/', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', ':', ';', '<', '=', '>', '?', '@', 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M', 'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z', '[', '~', ']', '^', '_', '~', 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z', '{', '|', '}', '~'};

int main(int argc, char **argv) {
    long long n = argc >= 2 ? atoll(argv[1]) : 400000LL;

    long long cap = 16;
    long long len = 0;
    char *buf = (char *)malloc((size_t)cap);
    if (!buf) { return 1; }

    long long state = 1;
    for (long long i = 0; i < n; i++) {
        state = (state * 31 + i) % 1000000007LL;
        if (len + 2 > cap) {
            cap *= 2;
            char *grown = (char *)realloc(buf, (size_t)cap);
            if (!grown) { free(buf); return 1; }
            buf = grown;
        }
        buf[len++] = alphabet[state % 95];
        buf[len] = '\0';
    }

    printf("%lld\n", len);
    printf("%lld\n", state);
    free(buf);
    return 0;
}
