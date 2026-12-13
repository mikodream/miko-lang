/* call_overhead - C twin of benchmarks/xlang/call_overhead.miko.
 *
 * The function is in its own translation unit boundary via the definition ordering
 * plus `static` - kept as a real definition so a compiler cannot delete the call.
 * (gcc/clang can still inline within the TU; that is the same freedom the Miko side
 * gives clang, and it is what the ratio is measuring.)
 */
#include <stdio.h>
#include <stdlib.h>

static long long step(long long x) {
    return x * 3 + 1;
}

int main(int argc, char **argv) {
    long long n = argc >= 2 ? atoll(argv[1]) : 20000000LL;

    long long acc = 0;
    for (long long i = 0; i < n; i++) {
        acc = step(acc % 1000 + i % 7);
    }
    printf("%lld\n", acc);
    return 0;
}
