/* array_walk - C twin of benchmarks/xlang/array_walk.miko.
 *
 * Indexed traversal of a 256-element stack array, same shape as the Miko side.
 */
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    long long rounds = argc >= 2 ? atoll(argv[1]) : 2000000LL;

    long long xs[256];
    for (long long k = 0; k < 256; k++) {
        xs[k] = k;
    }

    long long total = 0;
    long long n = 256;
    for (long long r = 0; r < rounds; r++) {
        for (long long j = 0; j < n; j++) {
            total += xs[j];
        }
    }

    printf("%lld\n", n);
    printf("%lld\n", total);
    return 0;
}
