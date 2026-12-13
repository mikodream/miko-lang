/* perf_compare - C twin of benchmarks/xlang/perf_compare.miko.
 *
 * Compiles to the same shape as the Miko side. Signed overflow is technically UB in
 * C; both compilers are invoked without -fwrapv because Miko's i64 also wraps
 * without a check, and adding the flag would hand the C column a different contract.
 * The value stays inside range at the sizes the harness uses.
 */
#include <stdio.h>
#include <stdlib.h>

static long long mix(long long n) {
    long long acc = 1;
    long long i = 1;

    while (i <= n) {
        acc = acc + (i * 3) % 97;
        if (i % 2 == 0) {
            acc = acc - i / 3;
        } else {
            acc = acc + i / 5;
        }
        i = i + 1;
    }
    return acc;
}

int main(int argc, char **argv) {
    long long rounds = argc >= 2 ? atoll(argv[1]) : 8LL;

    long long total = 0;
    for (long long r = 0; r < rounds; r++) {
        total = total + mix(20000000);
    }
    printf("%lld\n", total);
    return 0;
}
