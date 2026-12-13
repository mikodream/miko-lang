/* vec_growth - C twin of benchmarks/xlang/vec_growth.miko.
 *
 * Doubling realloc, starting small so the growth actually happens. Starting at
 * capacity n would remove the thing being measured.
 */
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    long long n = argc >= 2 ? atoll(argv[1]) : 200000LL;

    long long cap = 4;
    long long len = 0;
    long long *xs = (long long *)malloc((size_t)cap * sizeof(long long));
    if (!xs) { return 1; }

    for (long long i = 0; i < n; i++) {
        if (len == cap) {
            cap *= 2;
            long long *grown = (long long *)realloc(xs, (size_t)cap * sizeof(long long));
            if (!grown) { free(xs); return 1; }
            xs = grown;
        }
        xs[len++] = i;
    }

    long long total = 0;
    for (long long j = 0; j < len; j++) {
        total += xs[j];
    }

    printf("%lld\n", len);
    printf("%lld\n", total);
    free(xs);
    return 0;
}
