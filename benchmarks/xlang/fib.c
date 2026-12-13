/* fib - C twin of benchmarks/xlang/fib.miko.
 *
 * Depth and rounds from argv, depth varying by one on alternate rounds so the call
 * is not loop-invariant.
 */
#include <stdio.h>
#include <stdlib.h>

static long long fib(long long n) {
    if (n <= 1) {
        return n;
    }
    return fib(n - 1) + fib(n - 2);
}

int main(int argc, char **argv) {
    long long n = argc >= 2 ? atoll(argv[1]) : 30LL;
    long long rounds = argc >= 3 ? atoll(argv[2]) : 1LL;

    long long total = 0;
    for (long long r = 0; r < rounds; r++) {
        total += fib(n + (r % 2));
    }
    printf("%lld\n", total);
    return 0;
}
